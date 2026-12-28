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

/// Placement for the exported Channel Legend: either an external darkroom matte strip above/below
/// the image (zero pixel occlusion) or an in-image frosted pill in one of the four corners.
public enum ExportLegendPlacement: String, CaseIterable, Sendable, Identifiable {
    case topStrip = "Top Strip"
    case bottomStrip = "Bottom Strip"
    case topLeft = "Top-Left"
    case topRight = "Top-Right"
    case bottomLeft = "Bottom-Left"
    case bottomRight = "Bottom-Right"

    public var id: String { rawValue }

    public var isExternalStrip: Bool {
        self == .topStrip || self == .bottomStrip
    }

    public var corner: ExportScaleBarCorner? {
        switch self {
        case .topLeft: return .topLeft
        case .topRight: return .topRight
        case .bottomLeft: return .bottomLeft
        case .bottomRight: return .bottomRight
        case .topStrip, .bottomStrip: return nil
        }
    }

    public var shortLabel: String {
        switch self {
        case .topStrip: return "Top Strip"
        case .bottomStrip: return "Bottom Strip"
        case .topLeft: return "TL"
        case .topRight: return "TR"
        case .bottomLeft: return "BL"
        case .bottomRight: return "BR"
        }
    }

    public init(corner: ExportScaleBarCorner) {
        switch corner {
        case .topLeft: self = .topLeft
        case .topRight: self = .topRight
        case .bottomLeft: self = .bottomLeft
        case .bottomRight: self = .bottomRight
        }
    }
}

/// Background matte color for figure gutters, external tile headers, and external legend/scale-bar margin strips.
/// Defaults to pure optical black (`#000000`), with pure paper white (`#FFFFFF` + dark ink) for print journals
/// and darkroom graphite (`#0B0E13`) for UI-matched slides.
public enum ExportFigureBackground: String, CaseIterable, Sendable, Codable, Identifiable {
    case black = "Black"
    case white = "White"
    case dark = "Graphite"

    public var id: String { rawValue }

    /// sRGB fill components in `[0, 1]`.
    public var fillRGB: (r: CGFloat, g: CGFloat, b: CGFloat) {
        switch self {
        case .black: return (CGFloat(0.0), CGFloat(0.0), CGFloat(0.0))
        case .white: return (CGFloat(1.0), CGFloat(1.0), CGFloat(1.0))
        case .dark: return (CGFloat(0.0431), CGFloat(0.0549), CGFloat(0.0745))
        }
    }

    /// True when the background is light (`#FFFFFF`), requiring dark ink typography & scale bars on external chrome.
    public var isLight: Bool {
        self == .white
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

    // MARK: Publication Polish & Multi-Layer Spot Parity Extensions (all defaulted for 100% backward compatibility)
    public var externalTileHeaders: Bool
    public var showColorbarLegend: Bool
    public var spotLayers: [ExportSpotLayerSpec]
    public var manualHiddenSpotChannels: Set<String>
    public var insetZoomConnectors: Bool

    // MARK: External Strip & Small-Crop Crisp Upscaling Extensions (all defaulted for 100% backward compatibility)
    /// Explicit channel legend placement (`.topStrip`, `.bottomStrip`, or one of the 4 image corners).
    /// When `nil`, falls back to `ExportLegendPlacement(corner: channelLegendCorner)` for 100% backward compatibility.
    public var channelLegendPlacement: ExportLegendPlacement?
    /// Minimum short-edge output resolution in pixels (`0` = disabled). When `> 0` and `outputScale <= 1`,
    /// computes an exact integer upscale factor `k = min(6, max(1, ceil(minOutputEdgePx / min(baseW, baseH))))`
    /// using crisp nearest-neighbor scaling so diffraction-limited spots stay razor-sharp while vector overlays
    /// and typography render cleanly at `k×` resolution.
    public var minOutputEdgePx: Int
    /// When `true`, renders the calibrated scale bar inside an external bottom margin strip
    /// (shared with the legend when using `.bottomStrip`, or as a dedicated footer bar) with zero image occlusion.
    public var scaleBarInExternalStrip: Bool
    /// Figure canvas, gutter, external header, and external margin strip background matte
    /// (defaults to pure optical black `#000000`; use `.white` for print journals or `.dark` for `#0B0E13`).
    public var figureBackground: ExportFigureBackground

    /// Resolved channel legend placement honoring `channelLegendPlacement` when set, else `channelLegendCorner`.
    public var effectiveChannelLegendPlacement: ExportLegendPlacement {
        channelLegendPlacement ?? ExportLegendPlacement(corner: channelLegendCorner)
    }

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
        partnerSpec: ExportPartnerSpec? = nil,
        externalTileHeaders: Bool = true,
        showColorbarLegend: Bool = false,
        spotLayers: [ExportSpotLayerSpec] = [],
        manualHiddenSpotChannels: Set<String> = [],
        insetZoomConnectors: Bool = true,
        channelLegendPlacement: ExportLegendPlacement? = nil,
        minOutputEdgePx: Int = 0,
        scaleBarInExternalStrip: Bool = false,
        figureBackground: ExportFigureBackground = .black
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
        self.externalTileHeaders = externalTileHeaders
        self.showColorbarLegend = showColorbarLegend
        self.spotLayers = spotLayers
        self.manualHiddenSpotChannels = manualHiddenSpotChannels
        self.insetZoomConnectors = insetZoomConnectors
        self.channelLegendPlacement = channelLegendPlacement
        self.minOutputEdgePx = max(0, minOutputEdgePx)
        self.scaleBarInExternalStrip = scaleBarInExternalStrip
        self.figureBackground = figureBackground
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
        let croppedMask32: MaskPlane? = bundle.maskPlane32.map { m32 in
            var sub = [UInt32](repeating: 0, count: crop.width * crop.height)
            for row in 0..<crop.height {
                let sy = crop.y + row
                guard sy >= 0, sy < m32.height else { continue }
                let srcRow = sy * m32.width
                let dstRow = row * crop.width
                for col in 0..<crop.width {
                    let sx = crop.x + col
                    if sx >= 0, sx < m32.width {
                        sub[dstRow + col] = m32.labels[srcRow + sx]
                    }
                }
            }
            return MaskPlane(url: m32.url, width: crop.width, height: crop.height, labels: sub, sourceFormat: m32.sourceFormat)
        }
        let croppedMaskCount: Int = {
            if let m32 = croppedMask32 { return m32.uniqueCellCount }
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
            maskPlane32: croppedMask32,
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
            floatMin: m.floatMin, floatMax: m.floatMax,
            isSignedInt16Source: m.isSignedInt16Source,
            intensityCalibration: m.intensityCalibration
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

    private static func shiftROI(_ roi: ImageJROI, dx: CGFloat, dy: CGFloat) -> ImageJROI {
        var copy = roi
        copy.bounds = roi.bounds.offsetBy(dx: dx, dy: dy)
        copy.points = roi.points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        copy.lineStart = roi.lineStart.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        copy.lineEnd = roi.lineEnd.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        return copy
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
        if let shape = s.roiShape {
            let shifted = shiftROI(shape, dx: CGFloat(-crop.x), dy: CGFloat(-crop.y))
            let cropBounds = CGRect(x: 0, y: 0, width: crop.width, height: crop.height)
            guard shifted.bounds.intersects(cropBounds) else { return nil }
            s.roiShape = shifted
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

    // MARK: - Shared Exact Output Layout Geometry (Renderer & UI Preview Single Source of Truth)

    private struct SplitGridGeometry {
        let cols: Int
        let rows: Int
        let tileW: Int
        let tileH: Int
        let headerH: Int
        let headerGap: Int
        let gap: Int
        let totalW: Int
        let totalH: Int
        let effScale: Double
    }

    private struct FigureInsetGeometry {
        let panelH: Int
        let headerH: Int
        let ovW: Int
        let insetPanelW: Int
        let insetDrawW: Int
        let insetDrawH: Int
        let ovScale: Double
        let insetScale: Double
        let gap: Int
        let totalW: Int
        let totalH: Int
    }

    private static func effectiveIntegerScale(
        width: Int,
        height: Int,
        outputScale: Int,
        minOutputEdgePx: Int
    ) -> Int {
        let s = min(max(outputScale, 1), 4)
        if s <= 1, minOutputEdgePx > 0 {
            let minBase = max(1, min(width, height))
            return min(6, max(1, Int(ceil(Double(minOutputEdgePx) / Double(minBase)))))
        }
        return s
    }

    private static func computeScaledDimensions(
        width: Int,
        height: Int,
        outputScale: Int,
        minOutputEdgePx: Int = 0,
        maxEdge: Int?
    ) -> (width: Int, height: Int, crisp: Bool) {
        let s = effectiveIntegerScale(width: width, height: height, outputScale: outputScale, minOutputEdgePx: minOutputEdgePx)
        var targetW = max(1, width) * s
        var targetH = max(1, height) * s
        var crisp = s > 1
        if let maxEdge, maxEdge >= 64, max(targetW, targetH) > maxEdge {
            let ratio = Double(maxEdge) / Double(max(targetW, targetH))
            targetW = max(1, Int((Double(targetW) * ratio).rounded()))
            targetH = max(1, Int((Double(targetH) * ratio).rounded()))
            crisp = false
        }
        return (targetW, targetH, crisp)
    }

    private static func externalHeaderHeight(
        panelWidth: Int,
        panelHeight: Int,
        config: ExportConfiguration
    ) -> Int {
        guard config.externalTileHeaders && config.showChannelLabels else { return 0 }
        let m = ExportOverlayMetrics(width: panelWidth, height: panelHeight, labelSize: config.labelSize)
        return max(18, Int((m.badgeFont * 1.85).rounded()))
    }

    private static func computeSplitGridGeometry(
        tileCount: Int,
        baseWidth: Int,
        baseHeight: Int,
        config: ExportConfiguration
    ) -> SplitGridGeometry {
        let safeW = max(1, baseWidth)
        let safeH = max(1, baseHeight)
        let cols = tileCount <= 3 ? max(1, tileCount) : (tileCount <= 4 ? 2 : (tileCount <= 6 ? 3 : 4))
        let rows = max(1, (tileCount + cols - 1) / cols)
        var scaleInit = Double(min(max(config.outputScale, 1), 4))

        func build(scale: Double) -> SplitGridGeometry {
            let tileW = max(16, Int((Double(safeW) * scale).rounded()))
            let tileH = max(16, Int((Double(safeH) * scale).rounded()))
            let headerH = externalHeaderHeight(panelWidth: tileW, panelHeight: tileH, config: config)
            let headerGap = headerH > 0 ? 4 : 0
            let gap = max(4, tileW / 160)
            let totalW = cols * tileW + (cols - 1) * gap
            let totalH = rows * (tileH + headerGap + headerH) + (rows - 1) * gap
            let effScale = Double(tileW) / Double(safeW)
            return SplitGridGeometry(
                cols: cols, rows: rows, tileW: tileW, tileH: tileH,
                headerH: headerH, headerGap: headerGap, gap: gap, totalW: totalW, totalH: totalH, effScale: effScale
            )
        }

        var geom = build(scale: scaleInit)
        if config.outputScale <= 1, config.minOutputEdgePx > 0 {
            let minGridEdge = max(1, min(geom.totalW, geom.totalH))
            let k = min(6, max(1, Int(ceil(Double(config.minOutputEdgePx) / Double(minGridEdge)))))
            if k > 1 {
                scaleInit = Double(k)
                geom = build(scale: scaleInit)
            }
        }
        if let maxEdge = config.maxOutputEdge, maxEdge >= 64, max(geom.totalW, geom.totalH) > maxEdge {
            let ratio = Double(maxEdge) / Double(max(geom.totalW, geom.totalH))
            let scaled = scaleInit * ratio
            geom = build(scale: scaled)
            if max(geom.totalW, geom.totalH) > maxEdge {
                let refine = Double(maxEdge) / Double(max(geom.totalW, geom.totalH))
                geom = build(scale: scaled * refine)
            }
        }
        return geom
    }

    private static func computeFigureInsetGeometry(
        fullWidth: Int,
        fullHeight: Int,
        cropWidth: Int,
        cropHeight: Int,
        config: ExportConfiguration
    ) -> FigureInsetGeometry {
        let safeFullW = max(1, fullWidth)
        let safeFullH = max(1, fullHeight)
        let safeCropW = max(1, cropWidth)
        let safeCropH = max(1, cropHeight)
        let s = min(max(config.outputScale, 1), 4)
        let minPanelFloor = (s <= 1 && config.minOutputEdgePx > 0) ? max(420, config.minOutputEdgePx) : 420
        var panelH = max(safeFullH, minPanelFloor) * s

        func build(forH h: Int) -> FigureInsetGeometry {
            let ovScale = Double(h) / Double(safeFullH)
            let ovW = max(16, Int((Double(safeFullW) * ovScale).rounded()))
            let rawInsetScale = Double(h) / Double(safeCropH)
            let rawInsetW = Double(safeCropW) * rawInsetScale
            let maxInsetW = max(Double(ovW) * 1.6, 512.0)
            let insetScale: Double
            let insetDrawW: Int
            let insetDrawH: Int
            if rawInsetW > maxInsetW {
                insetScale = maxInsetW / Double(safeCropW)
                insetDrawW = max(16, Int(maxInsetW.rounded()))
                insetDrawH = max(16, Int((Double(safeCropH) * insetScale).rounded()))
            } else {
                insetScale = rawInsetScale
                insetDrawW = max(16, Int(rawInsetW.rounded()))
                insetDrawH = h
            }
            let gap = max(6, h / 90)
            let headerH = externalHeaderHeight(panelWidth: ovW, panelHeight: h, config: config)
            let totalW = ovW + gap + insetDrawW
            let totalH = h + headerH
            return FigureInsetGeometry(
                panelH: h, headerH: headerH, ovW: ovW,
                insetPanelW: insetDrawW, insetDrawW: insetDrawW, insetDrawH: insetDrawH,
                ovScale: ovScale, insetScale: insetScale, gap: gap,
                totalW: totalW, totalH: totalH
            )
        }

        var geom = build(forH: panelH)
        if let maxEdge = config.maxOutputEdge, maxEdge >= 64, max(geom.totalW, geom.totalH) > maxEdge {
            let ratio = Double(maxEdge) / Double(max(geom.totalW, geom.totalH))
            panelH = max(64, Int((Double(panelH) * ratio).rounded()))
            geom = build(forH: panelH)
            if max(geom.totalW, geom.totalH) > maxEdge {
                let refine = Double(maxEdge) / Double(max(geom.totalW, geom.totalH))
                panelH = max(64, Int((Double(panelH) * refine).rounded()))
                geom = build(forH: panelH)
            }
        }
        return geom
    }

    private static func splitGridTileDescriptors(
        bundle: ChannelBundle,
        partner: ChannelBundle?,
        partnerSpec: ExportPartnerSpec?,
        config: ExportConfiguration
    ) -> [SplitTileDescriptor] {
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
            let rawCustom = config.customChannelNames[ch.index] ?? config.customChannelNames[idx]
            let custom = rawCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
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
        return tiles
    }

    /// Predicts the exact final pixel dimensions and optional Split Grid `(cols, rows)` produced by
    /// `renderConfiguredCGImage` / `exportConfigured` for any `ExportConfiguration`.
    /// For `.individualChannels`, predicts each single-channel exported file's exact dimensions
    /// (matching `exportConfigured`'s single-channel external legend strip).
    public static func predictedOutputLayout(
        bundle: ChannelBundle,
        partner: ChannelBundle? = nil,
        config: ExportConfiguration
    ) -> PredictedOutputLayout {
        let activeCrop = config.cropRect?.clamped(toWidth: bundle.width, height: bundle.height)
        let isCropped = activeCrop.map { !$0.coversFullImage(width: bundle.width, height: bundle.height) } ?? false
        let targetW = isCropped ? activeCrop!.width : bundle.width
        let targetH = isCropped ? activeCrop!.height : bundle.height

        if config.format == .rawTIFF16 {
            return PredictedOutputLayout(width: max(1, targetW), height: max(1, targetH), gridCols: nil, gridRows: nil)
        }

        if config.layout == .figureInset, let crop = activeCrop, isCropped {
            let geom = computeFigureInsetGeometry(
                fullWidth: bundle.width,
                fullHeight: bundle.height,
                cropWidth: crop.width,
                cropHeight: crop.height,
                config: config
            )
            let stripPlan = computeExternalStripPlan(
                canvasWidth: geom.totalW,
                canvasHeight: geom.totalH,
                legendChannels: visibleLegendChannels(in: bundle, singleChannel: nil, config: config),
                scaleBarTargets: externalScaleBarTargets(
                    bundle: bundle,
                    config: config,
                    panels: [
                        (viewportWidthPx: Double(geom.ovW), pxScale: geom.ovScale, panelMinX: 0, panelWidth: CGFloat(geom.ovW)),
                        (viewportWidthPx: Double(geom.insetDrawW), pxScale: geom.insetScale, panelMinX: CGFloat(geom.ovW + geom.gap), panelWidth: CGFloat(geom.insetDrawW))
                    ]
                ),
                config: config
            )
            return PredictedOutputLayout(
                width: geom.totalW,
                height: geom.totalH + stripPlan.topHeight + stripPlan.bottomHeight,
                gridCols: nil,
                gridRows: nil
            )
        }

        let canSplit = !bundle.isLabelMask && (bundle.channels.count >= 2 || (partner != nil && config.splitGridIncludePartner))
        if config.layout == .splitGrid && canSplit {
            let tiles = splitGridTileDescriptors(
                bundle: bundle,
                partner: partner,
                partnerSpec: config.partnerSpec,
                config: config
            )
            let geom = computeSplitGridGeometry(
                tileCount: tiles.count,
                baseWidth: targetW,
                baseHeight: targetH,
                config: config
            )
            let stripPlan = computeExternalStripPlan(
                canvasWidth: geom.totalW,
                canvasHeight: geom.totalH,
                legendChannels: splitGridLegendChannels(tiles: tiles, in: bundle, config: config),
                scaleBarTargets: externalScaleBarTargets(
                    bundle: bundle,
                    config: config,
                    panels: [(viewportWidthPx: Double(geom.tileW), pxScale: geom.effScale, panelMinX: nil, panelWidth: nil)]
                ),
                config: config
            )
            return PredictedOutputLayout(
                width: geom.totalW,
                height: geom.totalH + stripPlan.topHeight + stripPlan.bottomHeight,
                gridCols: geom.cols,
                gridRows: geom.rows
            )
        }

        if config.layout == .individualChannels && bundle.channels.count > 1 && !bundle.isLabelMask {
            let dims = computeScaledDimensions(
                width: targetW,
                height: targetH,
                outputScale: config.outputScale,
                minOutputEdgePx: config.minOutputEdgePx,
                maxEdge: config.maxOutputEdge
            )
            let effScale = Double(dims.width) / Double(max(1, targetW))
            let chosenIndices: [Int] = {
                if config.splitGridVisibleOnly {
                    let vis = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
                    if !vis.isEmpty { return vis }
                }
                return Array(bundle.channels.indices)
            }()
            let representativeChannel = chosenIndices.first.map { bundle.channels[$0] }
            let stripPlan = computeExternalStripPlan(
                canvasWidth: dims.width,
                canvasHeight: dims.height,
                legendChannels: visibleLegendChannels(in: bundle, singleChannel: representativeChannel, config: config),
                scaleBarTargets: externalScaleBarTargets(
                    bundle: bundle,
                    config: config,
                    panels: [(viewportWidthPx: Double(dims.width), pxScale: effScale, panelMinX: nil, panelWidth: nil)]
                ),
                config: config
            )
            return PredictedOutputLayout(
                width: dims.width,
                height: dims.height + stripPlan.topHeight + stripPlan.bottomHeight,
                gridCols: nil,
                gridRows: nil
            )
        }

        let dims = computeScaledDimensions(
            width: targetW,
            height: targetH,
            outputScale: config.outputScale,
            minOutputEdgePx: config.minOutputEdgePx,
            maxEdge: config.maxOutputEdge
        )
        let effScale = Double(dims.width) / Double(max(1, targetW))
        let stripPlan = computeExternalStripPlan(
            canvasWidth: dims.width,
            canvasHeight: dims.height,
            legendChannels: visibleLegendChannels(in: bundle, singleChannel: nil, config: config),
            scaleBarTargets: externalScaleBarTargets(
                bundle: bundle,
                config: config,
                panels: [(viewportWidthPx: Double(dims.width), pxScale: effScale, panelMinX: nil, panelWidth: nil)]
            ),
            config: config
        )
        return PredictedOutputLayout(
            width: dims.width,
            height: dims.height + stripPlan.topHeight + stripPlan.bottomHeight,
            gridCols: nil,
            gridRows: nil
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
        let fullImageSize = CGSize(width: bundle.width, height: bundle.height)
        let stitchOverlayForPostScale: DIPSStitchOverlay? = (config.showStitchSeams && config.layout != .stageDifference)
            ? bundle.stitchOverlay
            : nil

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
        // If partner has a non-identity manual nudge, warpField, affineFit, or distinct dimensions,
        // pass uncropped partner so transformed/shifted coordinates stay intact!
        let useUncroppedPartner = (effectivePartnerSpec?.partnerNudge.isIdentity == false
            || effectivePartnerSpec?.warpField != nil
            || effectivePartnerSpec?.affineFit != nil
            || (partner != nil && (partner!.width != bundle.width || partner!.height != bundle.height)))
        let targetPartner: ChannelBundle? = {
            guard let p = partner else { return nil }
            if isCropped && !useUncroppedPartner { return cropBundle(p, to: activeCrop!) }
            return p
        }()
        let partnerIsUncropped = (targetPartner != nil) && (!isCropped || useUncroppedPartner)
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
                    partner: p, partnerSpec: diffSpec, labelSize: config.labelSize,
                    partnerIsUncropped: partnerIsUncropped
                )
            } else if target.hasAnyRawSibling {
                let rawSpec = ExportPartnerSpec(mode: .difference(gain: config.diffGain), useRawSiblingAsPartner: true)
                baseImage = try renderCGImage(
                    bundle: target, showRaw: false, showClipOverlay: false,
                    showMasks: config.showMasks, showScaleBar: false, showStitchSeams: false,
                    maskLayers: croppedMasks, thresholdOverlay: croppedThreshold,
                    partner: nil, partnerSpec: rawSpec, labelSize: config.labelSize,
                    partnerIsUncropped: false
                )
            } else {
                baseImage = try renderCGImage(
                    bundle: target, showRaw: config.showRaw, showClipOverlay: config.showClipOverlay,
                    showMasks: config.showMasks, showScaleBar: false, showStitchSeams: false,
                    maskLayers: croppedMasks, thresholdOverlay: croppedThreshold,
                    partner: targetPartner, partnerSpec: effectivePartnerSpec, labelSize: config.labelSize,
                    partnerIsUncropped: partnerIsUncropped
                )
            }
        case .splitGrid where canSplit:
            return try renderConfiguredSplitGrid(
                bundle: target,
                partner: targetPartner,
                cropOrigin: cropOrigin,
                fullImageSize: fullImageSize,
                stitchOverlay: stitchOverlayForPostScale,
                croppedMasks: croppedMasks,
                croppedThreshold: croppedThreshold,
                partnerSpec: effectivePartnerSpec,
                partnerIsUncropped: partnerIsUncropped,
                config: config
            )
        case .composite, .splitGrid, .figureInset, .individualChannels:
            baseImage = try renderCGImage(
                bundle: target, showRaw: config.showRaw, showClipOverlay: config.showClipOverlay,
                showMasks: config.showMasks, showScaleBar: false, showStitchSeams: false,
                maskLayers: croppedMasks, thresholdOverlay: croppedThreshold,
                partner: targetPartner, partnerSpec: effectivePartnerSpec, labelSize: config.labelSize,
                partnerIsUncropped: partnerIsUncropped
            )
        }

        // Scale pixels FIRST so vector overlays (stitch seams, scale bar, ROIs, ruler, Spotiflow, legend, colorbar) render razor-sharp at final resolution!
        let scaled = applyOutputScaling(
            baseImage,
            outputScale: config.outputScale,
            minOutputEdgePx: config.minOutputEdgePx,
            maxEdge: config.maxOutputEdge
        )
        let effectiveScale = Double(scaled.width) / Double(max(1, target.width))
        let stripPlan = computeExternalStripPlan(
            canvasWidth: scaled.width,
            canvasHeight: scaled.height,
            legendChannels: visibleLegendChannels(in: target, singleChannel: nil, config: config),
            scaleBarTargets: externalScaleBarTargets(
                bundle: target,
                config: config,
                panels: [(viewportWidthPx: Double(scaled.width), pxScale: effectiveScale, panelMinX: nil, panelWidth: nil)]
            ),
            config: config
        )
        let decorated = try decorateImage(
            scaled,
            bundle: target,
            spotChannelFilter: nil,
            config: config,
            drawBar: config.showScaleBar && !stripPlan.scaleBarInBottomStrip,
            pxScale: effectiveScale,
            cropOrigin: cropOrigin,
            allowLegend: config.showChannelLegend && !stripPlan.usesExternalLegend,
            reservedCorners: [:],
            stitchOverlay: stitchOverlayForPostScale,
            fullImageSize: fullImageSize
        )
        return try attachExternalStrips(to: decorated, plan: stripPlan)
    }

    // MARK: - Split-Channel Grid (Visible-Only Default, Partner Support & External Publication Headers)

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
        fullImageSize: CGSize,
        stitchOverlay: DIPSStitchOverlay?,
        croppedMasks: [ExportMaskLayerSpec],
        croppedThreshold: ExportThresholdSpec?,
        partnerSpec: ExportPartnerSpec?,
        partnerIsUncropped: Bool,
        config: ExportConfiguration
    ) throws -> CGImage {
        let includePartner = (partner != nil && config.splitGridIncludePartner)
        let tiles = splitGridTileDescriptors(
            bundle: bundle,
            partner: partner,
            partnerSpec: partnerSpec,
            config: config
        )
        let geom = computeSplitGridGeometry(
            tileCount: tiles.count,
            baseWidth: bundle.width,
            baseHeight: bundle.height,
            config: config
        )
        let cols = geom.cols
        let rows = geom.rows
        let tileW = geom.tileW
        let tileH = geom.tileH
        let headerH = geom.headerH
        let headerGap = geom.headerGap
        let gap = geom.gap
        let totalW = geom.totalW
        let totalH = geom.totalH
        let effScale = geom.effScale

        let splitGridLegend = splitGridLegendChannels(tiles: tiles, in: bundle, config: config)
        let stripPlan = computeExternalStripPlan(
            canvasWidth: totalW,
            canvasHeight: totalH,
            legendChannels: splitGridLegend,
            scaleBarTargets: externalScaleBarTargets(
                bundle: bundle,
                config: config,
                panels: [(viewportWidthPx: Double(tileW), pxScale: effScale, panelMinX: nil, panelWidth: nil)]
            ),
            config: config
        )

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8,
                                  bytesPerRow: totalW * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw FieldglassError.exportFailed("Could not allocate split-grid canvas.") }
        let bg = config.figureBackground.fillRGB
        ctx.setFillColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)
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
                    showStitchSeams: false,
                    maskLayers: croppedMasks,
                    thresholdOverlay: croppedThreshold,
                    partner: includePartner ? partner : nil,
                    partnerSpec: compPartnerSpec,
                    labelSize: config.labelSize,
                    partnerIsUncropped: includePartner ? partnerIsUncropped : false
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
                    cropOriginY: partnerSpec?.cropOriginY ?? 0,
                    warpField: partnerSpec?.warpField,
                    affineFit: partnerSpec?.affineFit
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
                    labelSize: config.labelSize,
                    partnerIsUncropped: partnerIsUncropped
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

            // When external headers are enabled, .topLeft inside the tile stays 100% free (fixing TL Channel Legend collision!).
            let tileLocalRect = CGRect(x: 0, y: 0, width: tileW, height: tileH)
            var reserved: [ExportScaleBarCorner: CGRect] = [:]
            if config.showChannelLabels && !config.externalTileHeaders {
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

            // On individual channel tiles with Panel Labels ON, NEVER duplicate a single-channel legend on top of the label!
            let allowLegendOnTile: Bool = stripPlan.usesExternalLegend
                ? false
                : (desc.isComposite
                    ? config.showChannelLegend
                    : (config.showChannelLegend && !config.showChannelLabels && !desc.isPartnerTile))

            let tileImg = try decorateImage(
                scaledTile,
                bundle: desc.isComposite ? bundle : tileBundle,
                spotChannelFilter: desc.isPartnerTile ? nil : desc.spotFilter,
                config: config,
                drawBar: desc.isComposite && config.showScaleBar && !stripPlan.scaleBarInBottomStrip,
                pxScale: effScale,
                cropOrigin: cropOrigin,
                allowLegend: allowLegendOnTile,
                legendEntriesOverride: (desc.isComposite && includePartner) ? splitGridLegend : nil,
                reservedCorners: reserved,
                allowSpots: !desc.isPartnerTile,
                allowROIsAndRuler: desc.isComposite,
                stitchOverlay: desc.isComposite ? stitchOverlay : nil,
                fullImageSize: fullImageSize
            )

            let col = tileIndex % cols
            let rowFromTop = tileIndex / cols
            let rowFromBottom = (rows - 1) - rowFromTop
            let cellX = col * (tileW + gap)
            let cellY = rowFromBottom * (tileH + headerGap + headerH + gap)
            let rect = CGRect(x: cellX, y: cellY, width: tileW, height: tileH)
            ctx.draw(tileImg, in: rect)

            if config.showChannelLabels {
                if config.externalTileHeaders && headerH > 0 {
                    let headerRect = CGRect(x: cellX, y: cellY + tileH + headerGap, width: tileW, height: headerH)
                    drawConfiguredExternalTileHeader(
                        ctx,
                        in: headerRect,
                        title: desc.title,
                        tint: desc.tint,
                        isComposite: desc.isComposite,
                        display: desc.display,
                        labelSize: config.labelSize,
                        figureBackground: config.figureBackground
                    )
                } else {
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
        }
        guard let out = ctx.makeImage() else {
            throw FieldglassError.exportFailed("Could not finalize split-grid image.")
        }
        return try attachExternalStrips(to: out, plan: stripPlan)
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
            showStitchSeams: false,
            maskLayers: config.maskLayers,
            thresholdOverlay: config.thresholdOverlay,
            partner: partner,
            partnerSpec: fullPartnerSpec,
            labelSize: config.labelSize,
            partnerIsUncropped: partner != nil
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
        let useUncroppedPartner = (insetPartnerSpec?.partnerNudge.isIdentity == false
            || insetPartnerSpec?.warpField != nil
            || insetPartnerSpec?.affineFit != nil
            || (partner != nil && (partner!.width != fullBundle.width || partner!.height != fullBundle.height)))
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
            labelSize: config.labelSize,
            partnerIsUncropped: insetPartner != nil && useUncroppedPartner
        )

        let geom = computeFigureInsetGeometry(
            fullWidth: overviewRaw.width,
            fullHeight: overviewRaw.height,
            cropWidth: insetRaw.width,
            cropHeight: insetRaw.height,
            config: config
        )
        let panelH = geom.panelH
        let headerH = geom.headerH
        let totalW = geom.totalW
        let totalH = geom.totalH
        let isInvGray = isPureInvertedGray(bundle: fullBundle)
        let stripPlan = computeExternalStripPlan(
            canvasWidth: totalW,
            canvasHeight: totalH,
            legendChannels: visibleLegendChannels(in: fullBundle, singleChannel: nil, config: config),
            scaleBarTargets: externalScaleBarTargets(
                bundle: fullBundle,
                config: config,
                panels: [
                    (viewportWidthPx: Double(geom.ovW), pxScale: geom.ovScale, panelMinX: 0, panelWidth: CGFloat(geom.ovW)),
                    (viewportWidthPx: Double(geom.insetDrawW), pxScale: geom.insetScale, panelMinX: CGFloat(geom.ovW + geom.gap), panelWidth: CGFloat(geom.insetDrawW))
                ]
            ),
            config: config
        )

        var data = Data(count: totalW * totalH * 4)
        let outImg: CGImage? = try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: totalW, height: totalH,
                                      bitsPerComponent: 8, bytesPerRow: totalW * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not allocate figure-inset canvas.") }
            let bg = config.figureBackground.fillRGB
            ctx.setFillColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))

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
            let cropOrigin = CGPoint(x: crop.x, y: crop.y)

            // Post-scale Stitch Seams on BOTH Overview and Inset
            if config.showStitchSeams, let overlay = fullBundle.stitchOverlay, !overlay.seams.isEmpty {
                drawStitchSeams(
                    ctx: ctx, overlay: overlay,
                    fullWidth: fullBundle.width, fullHeight: fullBundle.height,
                    cropOrigin: .zero, pxScale: geom.ovScale, canvasRect: ovRect,
                    labelSize: config.labelSize
                )
                drawStitchSeams(
                    ctx: ctx, overlay: overlay,
                    fullWidth: fullBundle.width, fullHeight: fullBundle.height,
                    cropOrigin: cropOrigin, pxScale: geom.insetScale, canvasRect: inImgRect,
                    labelSize: config.labelSize
                )
            }

            // Overview vector overlays: Spotiflow, ROIs, Ruler
            if config.showSpotiflow {
                drawSpotiflowOverlays(
                    ctx: ctx, bundle: fullBundle, channelFilter: nil,
                    canvasRect: ovRect, pxScale: geom.ovScale, cropOrigin: .zero, config: config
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

            // Inset vector overlays: Spotiflow (cropped), ROIs (shifted), Ruler (shifted)
            if config.showSpotiflow {
                drawSpotiflowOverlays(
                    ctx: ctx, bundle: cropped, channelFilter: nil,
                    canvasRect: inImgRect, pxScale: geom.insetScale, cropOrigin: cropOrigin, config: config
                )
            }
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

            // Crop box callout rect on Overview (CGContext Y is flipped relative to image top-left!)
            let boxRect = CGRect(
                x: Double(crop.x) * geom.ovScale,
                y: Double(fullBundle.height - crop.y - crop.height) * geom.ovScale,
                width: Double(crop.width) * geom.ovScale,
                height: Double(crop.height) * geom.ovScale
            )

            // Crisp emerald zoom connector lines with dark halo connecting boxRect -> inImgRect
            let connectorSegments: [(CGPoint, CGPoint)]
            if config.insetZoomConnectors {
                let topStart = CGPoint(x: boxRect.maxX, y: boxRect.maxY)
                let topEnd = CGPoint(x: inImgRect.minX, y: inImgRect.maxY)
                let botStart = CGPoint(x: boxRect.maxX, y: boxRect.minY)
                let botEnd = CGPoint(x: inImgRect.minX, y: inImgRect.minY)
                connectorSegments = [(topStart, topEnd), (botStart, botEnd)]
                let connPath = CGMutablePath()
                connPath.move(to: topStart); connPath.addLine(to: topEnd)
                connPath.move(to: botStart); connPath.addLine(to: botEnd)

                ctx.saveGState()
                ctx.setLineCap(.round)
                ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.72)
                ctx.setLineWidth(strokeW + 2.0)
                ctx.addPath(connPath)
                ctx.strokePath()
                ctx.setStrokeColor(red: 0.22, green: 0.90, blue: 0.58, alpha: 0.90)
                ctx.setLineWidth(max(1.4, strokeW * 0.85))
                ctx.addPath(connPath)
                ctx.strokePath()
                ctx.restoreGState()
            } else {
                connectorSegments = []
            }

            // Crisp crop box callout on Overview + emerald border on Inset
            ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.78)
            ctx.setLineWidth(strokeW + 2.0)
            ctx.stroke(boxRect)
            ctx.setStrokeColor(red: 0.22, green: 0.90, blue: 0.58, alpha: 1)
            ctx.setLineWidth(strokeW)
            ctx.stroke(boxRect)

            ctx.setStrokeColor(red: 0.22, green: 0.90, blue: 0.58, alpha: 0.85)
            ctx.setLineWidth(strokeW)
            ctx.stroke(inImgRect.insetBy(dx: strokeW * 0.5, dy: strokeW * 0.5))

            let umNote: String
            if let umX = fullBundle.physicalSizeXUm, umX.isFinite, umX > 0 {
                let umY = fullBundle.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? umX
                umNote = String(format: "Inset · %.1f × %.1f µm", Double(crop.width) * umX, Double(crop.height) * umY)
            } else {
                umNote = "Inset · \(crop.width) × \(crop.height) px"
            }

            // External publication headers (zero pixel occlusion, frees .topLeft on both panels!)
            if config.showChannelLabels && config.externalTileHeaders && headerH > 0 {
                let ovHeaderRect = CGRect(x: ovRect.minX, y: CGFloat(panelH), width: ovRect.width, height: CGFloat(headerH))
                let inHeaderRect = CGRect(x: inImgRect.minX, y: CGFloat(panelH), width: inImgRect.width, height: CGFloat(headerH))
                drawConfiguredExternalTileHeader(
                    ctx, in: ovHeaderRect, title: "Overview",
                    tint: .gray, isComposite: true, labelSize: config.labelSize,
                    figureBackground: config.figureBackground
                )
                drawConfiguredExternalTileHeader(
                    ctx, in: inHeaderRect, title: umNote,
                    tint: .green, isComposite: true, labelSize: config.labelSize,
                    accentDotRGB: (CGFloat(0.22), CGFloat(0.90), CGFloat(0.58)),
                    figureBackground: config.figureBackground
                )
            }

            // 3. Collision-free corner annotations on Overview (Badge [if internal] -> Scale Bar -> Channel Legend -> Colorbar)
            let ovMetrics = ExportOverlayMetrics(width: ovRect.width, height: ovRect.height, labelSize: config.labelSize)
            var ovAlloc = ExportCornerAllocator(bounds: ovRect, margin: ovMetrics.margin)
            if config.showChannelLabels && !config.externalTileHeaders {
                let badgeRect = drawTileBadge(ctx, in: ovRect, title: "Overview", tint: .gray, isComposite: true, labelSize: config.labelSize)
                ovAlloc.reserve(.topLeft, rect: badgeRect)
            }
            if config.showScaleBar && !stripPlan.scaleBarInBottomStrip, fullBundle.hasValidCalibration,
               let ovSpec = computeAdaptiveScaleBar(
                   viewportWidthPx: Double(ovRect.width),
                   scalePxPerImagePx: geom.ovScale,
                   physicalSizeXUm: fullBundle.physicalSizeXUm
               ) {
                let estRect = measureScaleBarRect(ovSpec, in: ovRect, corner: config.scaleBarCorner, showLabel: config.showScaleBarLabel, labelSize: config.labelSize)
                let chosen = chooseConnectorSafeCorner(
                    preferred: config.scaleBarCorner,
                    size: estRect.size,
                    allocator: ovAlloc,
                    connectorSegments: connectorSegments,
                    avoidRect: boxRect,
                    clearance: strokeW + 6.0
                )
                let drawn = drawScaleBar(
                    ctx: ctx, spec: ovSpec, in: ovRect,
                    scalePxPerImagePx: geom.ovScale, physicalSizeXUm: fullBundle.physicalSizeXUm,
                    corner: chosen, showLabel: config.showScaleBarLabel, labelSize: config.labelSize,
                    invertedLightBackground: isInvGray
                )
                ovAlloc.reserve(chosen, rect: drawn)
            }
            if config.showChannelLegend && !stripPlan.usesExternalLegend {
                let legendEntries = visibleLegendChannels(in: fullBundle, singleChannel: nil, config: config)
                if !legendEntries.isEmpty {
                    drawChannelLegend(
                        ctx: ctx,
                        in: ovRect,
                        entries: legendEntries,
                        preferredCorner: config.effectiveChannelLegendPlacement.corner ?? config.channelLegendCorner,
                        labelSize: config.labelSize,
                        allocator: &ovAlloc
                    )
                }
            }
            if config.showColorbarLegend, let colorbarCh = dominantColorbarChannel(in: fullBundle, singleChannel: nil) {
                drawIntensityColorbar(
                    ctx: ctx,
                    in: ovRect,
                    display: colorbarCh.display,
                    labelSize: config.labelSize,
                    preferredAvoidCorner: config.scaleBarCorner,
                    allocator: &ovAlloc
                )
            }

            // 4. Collision-free corner annotations on Inset strictly inside inImgRect (NEVER black letterbox padding!)
            let inMetrics = ExportOverlayMetrics(width: inImgRect.width, height: inImgRect.height, labelSize: config.labelSize)
            var inAlloc = ExportCornerAllocator(bounds: inImgRect, margin: inMetrics.margin)
            if config.showChannelLabels && !config.externalTileHeaders {
                let badgeRect = drawTileBadge(ctx, in: inImgRect, title: umNote, tint: .green, isComposite: true, labelSize: config.labelSize)
                inAlloc.reserve(.topLeft, rect: badgeRect)
            }
            if config.showScaleBar && !stripPlan.scaleBarInBottomStrip, fullBundle.hasValidCalibration,
               let inSpec = computeAdaptiveScaleBar(
                   viewportWidthPx: Double(inImgRect.width),
                   scalePxPerImagePx: geom.insetScale,
                   physicalSizeXUm: fullBundle.physicalSizeXUm
               ) {
                let estRect = measureScaleBarRect(inSpec, in: inImgRect, corner: config.scaleBarCorner, showLabel: config.showScaleBarLabel, labelSize: config.labelSize)
                let chosen = chooseConnectorSafeCorner(
                    preferred: config.scaleBarCorner,
                    size: estRect.size,
                    allocator: inAlloc,
                    connectorSegments: connectorSegments,
                    avoidRect: nil,
                    clearance: strokeW + 6.0
                )
                let drawn = drawScaleBar(
                    ctx: ctx, spec: inSpec, in: inImgRect,
                    scalePxPerImagePx: geom.insetScale, physicalSizeXUm: fullBundle.physicalSizeXUm,
                    corner: chosen, showLabel: config.showScaleBarLabel, labelSize: config.labelSize,
                    invertedLightBackground: isInvGray
                )
                inAlloc.reserve(chosen, rect: drawn)
            }

            return ctx.makeImage()
        }
        guard let outImg else {
            throw FieldglassError.exportFailed("Could not finalize figure inset.")
        }
        return try attachExternalStrips(to: outImg, plan: stripPlan)
    }

    /// Selects a free corner for the Overview/Inset scale bar that avoids crossing inset zoom
    /// connector lines and (when possible) avoids the overview crop callout box.
    private static func chooseConnectorSafeCorner(
        preferred: ExportScaleBarCorner,
        size: CGSize,
        allocator: ExportCornerAllocator,
        connectorSegments: [(CGPoint, CGPoint)],
        avoidRect: CGRect?,
        clearance: CGFloat
    ) -> ExportScaleBarCorner {
        let order: [ExportScaleBarCorner] = [
            preferred,
            preferred.oppositeHorizontal,
            preferred.oppositeVertical,
            preferred.oppositeHorizontal.oppositeVertical
        ]
        var seen = Set<ExportScaleBarCorner>()
        let candidates = order.filter { seen.insert($0).inserted }

        func hitsConnectors(_ rect: CGRect) -> Bool {
            guard !connectorSegments.isEmpty else { return false }
            let padded = rect.insetBy(dx: -clearance, dy: -clearance)
            return connectorSegments.contains { segmentIntersectsRect($0.0, $0.1, rect: padded) }
        }
        func hitsAvoidRect(_ rect: CGRect) -> Bool {
            guard let avoidRect else { return false }
            return rect.insetBy(dx: -clearance, dy: -clearance).intersects(avoidRect)
        }

        for corner in candidates {
            let rect = allocator.rectFor(size: size, in: corner)
            if allocator.fits(rect, in: corner), !hitsConnectors(rect), !hitsAvoidRect(rect) {
                return corner
            }
        }
        for corner in candidates {
            let rect = allocator.rectFor(size: size, in: corner)
            if allocator.fits(rect, in: corner), !hitsConnectors(rect) {
                return corner
            }
        }
        return allocator.chooseCorner(preferred: preferred, size: size).corner
    }

    // MARK: - Unified Decoration Pass (Seams, Spots, ROIs, Ruler, Scale Bar, Collision-Free Channel Legend, Colorbar)

    private static func decorateImage(
        _ image: CGImage,
        bundle: ChannelBundle,
        spotChannelFilter: LoadedChannel?,
        config: ExportConfiguration,
        drawBar: Bool,
        pxScale: Double = 1.0,
        cropOrigin: CGPoint = .zero,
        allowLegend: Bool = true,
        legendEntriesOverride: [LegendChannelEntry]? = nil,
        reservedCorners: [ExportScaleBarCorner: CGRect] = [:],
        allowSpots: Bool = true,
        allowROIsAndRuler: Bool = true,
        stitchOverlay: DIPSStitchOverlay? = nil,
        fullImageSize: CGSize? = nil
    ) throws -> CGImage {
        let needSeams = (stitchOverlay?.seams.isEmpty == false)
        let hasConfiguredSpots: Bool = !config.spotLayers.isEmpty
            ? config.spotLayers.contains(where: { !$0.spots.isEmpty || !($0.compareOnlyBSpots?.isEmpty ?? true) })
            : (bundle.spotiflow?.spots.isEmpty == false)
        let needSpots = allowSpots && config.showSpotiflow && hasConfiguredSpots
        let needROIs = allowROIsAndRuler && config.showManagedROIs && !config.managedROIs.isEmpty
        let needRuler = allowROIsAndRuler && config.showRuler && config.rulerStart != nil && config.rulerEnd != nil
        let needBar = drawBar && bundle.hasValidCalibration
        let legendEntries: [LegendChannelEntry] = allowLegend
            ? (legendEntriesOverride ?? visibleLegendChannels(in: bundle, singleChannel: spotChannelFilter, config: config))
            : []
        let needLegend = !legendEntries.isEmpty
        let colorbarChannel: LoadedChannel? = config.showColorbarLegend
            ? dominantColorbarChannel(in: bundle, singleChannel: spotChannelFilter)
            : nil
        let needColorbar = (colorbarChannel != nil)
        guard needSeams || needSpots || needROIs || needRuler || needBar || needLegend || needColorbar else {
            return image
        }

        let width = image.width, height = image.height
        let fullRect = CGRect(x: 0, y: 0, width: width, height: height)
        let isInvGray = isPureInvertedGray(bundle: bundle, singleChannel: spotChannelFilter)
        var data = Data(count: width * height * 4)
        try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not create decoration context.") }
            ctx.draw(image, in: fullRect)

            if needSeams, let overlay = stitchOverlay {
                let fw = Int((fullImageSize?.width ?? CGFloat(bundle.width)).rounded())
                let fh = Int((fullImageSize?.height ?? CGFloat(bundle.height)).rounded())
                drawStitchSeams(
                    ctx: ctx, overlay: overlay,
                    fullWidth: max(1, fw), fullHeight: max(1, fh),
                    cropOrigin: cropOrigin, pxScale: pxScale, canvasRect: fullRect,
                    labelSize: config.labelSize
                )
            }
            if needSpots {
                drawSpotiflowOverlays(
                    ctx: ctx, bundle: bundle, channelFilter: spotChannelFilter,
                    canvasRect: fullRect, pxScale: pxScale, cropOrigin: cropOrigin, config: config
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

            // Priority order: Reserved Panel Badges -> Scale Bar -> Channel Legend -> Calibrated Colorbar!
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
                    corner: chosen, showLabel: config.showScaleBarLabel, labelSize: config.labelSize,
                    invertedLightBackground: isInvGray
                )
                allocator.reserve(chosen, rect: drawn)
            }

            if needLegend {
                drawChannelLegend(
                    ctx: ctx,
                    in: fullRect,
                    entries: legendEntries,
                    preferredCorner: config.effectiveChannelLegendPlacement.corner ?? config.channelLegendCorner,
                    labelSize: config.labelSize,
                    allocator: &allocator
                )
            }

            if let cbCh = colorbarChannel {
                drawIntensityColorbar(
                    ctx: ctx,
                    in: fullRect,
                    display: cbCh.display,
                    labelSize: config.labelSize,
                    preferredAvoidCorner: config.scaleBarCorner,
                    allocator: &allocator
                )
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

    // MARK: - Calibrated Vertical Intensity Colorbar (Fire / Viridis / CyanHot / Custom Fiji LUT)

    private static func usesScientificColorbarLUT(_ display: ChannelDisplaySettings) -> Bool {
        if FijiLUTLibrary.lookup(name: display.customLUTName, path: display.customLUTPath) != nil {
            return true
        }
        switch display.lut {
        case .fire, .viridis, .cyanHot:
            return true
        case .tint, .grayscale, .invertedGray:
            return false
        }
    }

    private static func dominantColorbarChannel(in bundle: ChannelBundle, singleChannel: LoadedChannel?) -> LoadedChannel? {
        guard !bundle.isLabelMask && !bundle.isStandardRGB else { return nil }
        if let single = singleChannel {
            return usesScientificColorbarLUT(single.display) ? single : nil
        }
        let visible = bundle.channels.filter(\.display.isVisible)
        return visible.first(where: { usesScientificColorbarLUT($0.display) })
    }

    private static func drawIntensityColorbar(
        ctx: CGContext,
        in rect: CGRect,
        display: ChannelDisplaySettings,
        labelSize: ExportLabelSize,
        preferredAvoidCorner: ExportScaleBarCorner,
        allocator: inout ExportCornerAllocator
    ) {
        guard rect.width >= 64, rect.height >= 64 else { return }
        let m = ExportOverlayMetrics(width: rect.width, height: rect.height, labelSize: labelSize)
        let fontSize = max(8.0, (m.legendFont * 0.82).rounded())
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        let gammaFont = CTFontCreateWithName("Menlo-Regular" as CFString, max(7.5, (fontSize * 0.88).rounded()), nil)

        let hiText = "\(display.whitePoint)"
        let loText = "\(display.blackPoint)"
        let showGamma = abs(display.gamma - 1.0) > 0.02
        let gammaText = showGamma ? String(format: "γ %.2f", display.gamma) : ""

        func makeLine(_ str: String, font f: CTFont, color: CGColor) -> (CTLine, CGFloat, CGFloat, CGFloat) {
            let attr = NSAttributedString(string: str, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): f,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ])
            let line = CTLineCreateWithAttributedString(attr)
            var asc: CGFloat = 0, desc: CGFloat = 0
            let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
            return (line, w, asc, desc)
        }

        let whiteCol = CGColor(gray: 0.96, alpha: 1.0)
        let mutedCol = CGColor(red: 0.80, green: 0.84, blue: 0.90, alpha: 0.95)
        let hiLine = makeLine(hiText, font: font, color: whiteCol)
        let loLine = makeLine(loText, font: font, color: whiteCol)
        let gLine = showGamma ? makeLine(gammaText, font: gammaFont, color: mutedCol) : nil

        let maxLabelW = max(hiLine.1, max(loLine.1, gLine?.1 ?? 0))
        let padX = max(5.0, (fontSize * 0.55).rounded())
        let padY = max(5.0, (fontSize * 0.50).rounded())
        let barW = max(8.0, (fontSize * 0.95).rounded())
        let gapX = max(4.0, (fontSize * 0.45).rounded())
        let barH = min(rect.height * 0.34, max(48.0, (fontSize * 6.4).rounded()))

        let pillW = (padX * 2.0 + barW + gapX + maxLabelW).rounded()
        let pillH = (padY * 2.0 + barH).rounded()
        guard pillW < rect.width * 0.5 && pillH < rect.height * 0.65 else { return }

        let preferred: ExportScaleBarCorner = (preferredAvoidCorner == .topRight) ? .bottomRight : .topRight
        let pick = allocator.chooseCorner(preferred: preferred, size: CGSize(width: pillW, height: pillH))
        let pill = allocator.rectFor(size: CGSize(width: pillW, height: pillH), in: pick.corner)
        allocator.reserve(pick.corner, rect: pill)

        ctx.saveGState()
        let cornerR = min(8.0, max(5.0, fontSize * 0.45))
        let pillPath = CGPath(roundedRect: pill, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        ctx.setFillColor(red: 0.03, green: 0.045, blue: 0.068, alpha: 0.84)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.16)
        ctx.setLineWidth(max(0.8, fontSize * 0.055))
        ctx.addPath(pillPath)
        ctx.strokePath()

        // Vertical gradient bar (bottom = blackPoint, top = whitePoint, folding gamma!)
        let barRect = CGRect(x: (pill.minX + padX).rounded(), y: (pill.minY + padY).rounded(), width: barW, height: barH)
        let stopCount = 16
        let custom = FijiLUTLibrary.lookup(name: display.customLUTName, path: display.customLUTPath)
        let linear = abs(display.gamma - 1.0) < 0.0001
        let gamma = max(0.05, display.gamma)
        var cgColors: [CGColor] = []
        var locations: [CGFloat] = []
        cgColors.reserveCapacity(stopCount)
        locations.reserveCapacity(stopCount)
        for i in 0..<stopCount {
            let t = Float(i) / Float(stopCount - 1)
            let g = linear ? t : pow(t, gamma)
            let rgb: SIMD3<Float>
            if let custom {
                rgb = custom.sample(g)
            } else {
                switch display.lut {
                case .fire: rgb = ChannelLUT.evaluateFire(g)
                case .viridis: rgb = ChannelLUT.evaluateViridis(g)
                case .cyanHot: rgb = ChannelLUT.evaluateCyanHot(g)
                case .grayscale: rgb = SIMD3(repeating: g)
                case .invertedGray: rgb = SIMD3(repeating: 1.0 - g)
                case .tint: rgb = SIMD3(display.tint.r * g, display.tint.g * g, display.tint.b * g)
                }
            }
            cgColors.append(CGColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1.0))
            locations.append(CGFloat(t))
        }
        if let space = CGColorSpace(name: CGColorSpace.sRGB),
           let gradient = CGGradient(colorsSpace: space, colors: cgColors as CFArray, locations: locations) {
            ctx.saveGState()
            let barPath = CGPath(roundedRect: barRect, cornerWidth: 2.5, cornerHeight: 2.5, transform: nil)
            ctx.addPath(barPath)
            ctx.clip()
            ctx.drawLinearGradient(
                gradient,
                start: CGPoint(x: barRect.midX, y: barRect.minY),
                end: CGPoint(x: barRect.midX, y: barRect.maxY),
                options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
            )
            ctx.restoreGState()
            ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.32)
            ctx.setLineWidth(0.8)
            ctx.addPath(barPath)
            ctx.strokePath()
        }

        let labelX = (barRect.maxX + gapX).rounded()
        ctx.textPosition = CGPoint(x: labelX, y: (barRect.maxY - hiLine.2).rounded())
        CTLineDraw(hiLine.0, ctx)

        ctx.textPosition = CGPoint(x: labelX, y: (barRect.minY + loLine.3).rounded())
        CTLineDraw(loLine.0, ctx)

        if let gl = gLine {
            let midBaseY = (barRect.midY - (gl.2 - gl.3) * 0.5).rounded()
            ctx.textPosition = CGPoint(x: labelX, y: midBaseY)
            CTLineDraw(gl.0, ctx)
        }
        ctx.restoreGState()
    }

    // MARK: - External Figure Tile Headers & Margin Strips (Honor `ExportFigureBackground`)

    private static func drawConfiguredExternalTileHeader(
        _ ctx: CGContext,
        in headerRect: CGRect,
        title: String,
        tint: ChannelTint,
        isComposite: Bool,
        display: ChannelDisplaySettings? = nil,
        labelSize: ExportLabelSize = .standard,
        accentDotRGB: (r: CGFloat, g: CGFloat, b: CGFloat)? = nil,
        figureBackground: ExportFigureBackground
    ) {
        guard headerRect.width > 4, headerRect.height > 4 else { return }
        let bg = figureBackground.fillRGB
        let isLight = figureBackground.isLight
        let inkColor = isLight
            ? CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0)
            : CGColor(gray: 0.96, alpha: 1.0)

        ctx.saveGState()
        ctx.setFillColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)
        ctx.fill(headerRect)

        // Subtle crisp separator hairline between header strip and image pixels
        if isLight {
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.12)
        } else {
            ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.12)
        }
        ctx.fill(CGRect(x: headerRect.minX, y: headerRect.minY, width: headerRect.width, height: 1.0))

        ctx.clip(to: headerRect)

        var fontSize = max(8.5, (headerRect.height * 0.54).rounded())
        let padX = max(5.0, (headerRect.height * 0.30).rounded())
        let useGrad = (!isComposite && (display?.usesGradientLUT ?? false))
        let hasDot = !isComposite || accentDotRGB != nil
        let swatchW: CGFloat = !hasDot ? 0 : (useGrad ? (fontSize * 1.45) : (fontSize * 0.62))
        let swatchGap: CGFloat = !hasDot ? 0 : (fontSize * 0.38)
        let maxTextW = max(12.0, headerRect.width - padX * 2.0 - swatchW - swatchGap)

        func makeLine(_ sz: CGFloat) -> (CTLine, CGFloat, CGFloat, CGFloat) {
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, sz, nil)
            let attr = NSAttributedString(string: title, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): inkColor
            ])
            let line = CTLineCreateWithAttributedString(attr)
            var asc: CGFloat = 0, desc: CGFloat = 0
            let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
            return (line, w, asc, desc)
        }

        var (line, textW, asc, desc) = makeLine(fontSize)
        if textW > maxTextW {
            fontSize = max(7.5, fontSize * max(0.72, maxTextW / max(1, textW)))
            (line, textW, asc, desc) = makeLine(fontSize)
            if textW > maxTextW {
                let truncFont = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
                let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): truncFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): inkColor
                ]))
                if let truncated = CTLineCreateTruncatedLine(line, Double(maxTextW), .end, ellipsis) {
                    line = truncated
                    _ = CTLineGetTypographicBounds(line, &asc, &desc, nil)
                }
            }
        }

        let centerY = headerRect.midY + 0.5
        if hasDot {
            if useGrad, let disp = display {
                let barH = max(4.0, (fontSize * 0.48).rounded())
                let barRect = CGRect(x: headerRect.minX + padX, y: centerY - barH * 0.5, width: swatchW, height: barH)
                drawMiniGradientSwatch(ctx, in: barRect, stops: disp.gradientStopsRGB(count: 8))
                if isLight {
                    ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.25)
                    ctx.setLineWidth(0.75)
                    ctx.stroke(barRect)
                }
            } else {
                let rgb = accentDotRGB ?? display?.representativeRGB() ?? (r: CGFloat(tint.r), g: CGFloat(tint.g), b: CGFloat(tint.b))
                let dotR = max(2.5, swatchW * 0.46)
                let dotRect = CGRect(x: headerRect.minX + padX, y: centerY - dotR, width: dotR * 2, height: dotR * 2)
                ctx.setFillColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
                ctx.fillEllipse(in: dotRect)
                if isLight {
                    ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.25)
                    ctx.setLineWidth(0.75)
                    ctx.strokeEllipse(in: dotRect)
                }
            }
        }
        let baselineY = centerY - (asc - desc) * 0.5
        ctx.textPosition = CGPoint(x: (headerRect.minX + padX + swatchW + swatchGap).rounded(), y: baselineY.rounded())
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private struct ExternalScaleBarTarget {
        let viewportWidthPx: Double
        let pxScale: Double
        let physicalSizeXUm: Double?
        let panelMinX: CGFloat?
        let panelWidth: CGFloat?
    }

    private struct ExternalLegendChip {
        let name: String
        let line: CTLine
        let textW: CGFloat
        let asc: CGFloat
        let desc: CGFloat
        let color: CGColor
        let textColor: CGColor
        let display: ChannelDisplaySettings
        let useGrad: Bool
        let swatchW: CGFloat
        let totalW: CGFloat
    }

    private struct ExternalScaleBarItem {
        let spec: ScaleBarSpec
        let alignLeft: Bool
        let panelMinX: CGFloat?
        let panelWidth: CGFloat?
        let labelLine: CTLine?
        let labelW: CGFloat
        let labelAsc: CGFloat
        let labelDesc: CGFloat
        let blockW: CGFloat
        let blockH: CGFloat
        let barThickness: CGFloat
        let labelGap: CGFloat
    }

    private struct ExternalStripPlan {
        let topHeight: Int
        let bottomHeight: Int
        let legendInTopStrip: Bool
        let legendInBottomStrip: Bool
        let scaleBarInBottomStrip: Bool
        let figureBackground: ExportFigureBackground
        let fontSize: CGFloat
        let padX: CGFloat
        let padY: CGFloat
        let swatchGap: CGFloat
        let chipGap: CGFloat
        let rowH: CGFloat
        let rowGap: CGFloat
        let legendRows: [[ExternalLegendChip]]
        let scaleBarItems: [ExternalScaleBarItem]
        let stackScaleBarBelowLegend: Bool
        let legendBlockH: CGFloat
        let scaleBlockH: CGFloat
        let tierGap: CGFloat

        var usesExternalLegend: Bool { legendInTopStrip || legendInBottomStrip }

        static var none: ExternalStripPlan {
            ExternalStripPlan(
                topHeight: 0, bottomHeight: 0,
                legendInTopStrip: false, legendInBottomStrip: false, scaleBarInBottomStrip: false,
                figureBackground: .black,
                fontSize: 10, padX: 10, padY: 7, swatchGap: 4, chipGap: 10, rowH: 16, rowGap: 3,
                legendRows: [], scaleBarItems: [], stackScaleBarBelowLegend: false,
                legendBlockH: 0, scaleBlockH: 0, tierGap: 0
            )
        }
    }

    private struct LegendChannelEntry {
        let name: String
        let display: ChannelDisplaySettings
    }

    private static func visibleLegendChannels(
        in bundle: ChannelBundle,
        singleChannel: LoadedChannel?,
        config: ExportConfiguration
    ) -> [LegendChannelEntry] {
        guard config.showChannelLegend, !bundle.isLabelMask, !bundle.isStandardRGB else { return [] }
        func makeEntry(idx: Int, ch: LoadedChannel) -> LegendChannelEntry {
            let rawCustom = config.customChannelNames[ch.index] ?? config.customChannelNames[idx]
            let custom = rawCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (custom?.isEmpty == false ? custom! : nil) ?? ch.label
            return LegendChannelEntry(name: name, display: ch.display)
        }
        if let single = singleChannel {
            let idx = bundle.channels.firstIndex(where: { $0.id == single.id }) ?? 0
            return [makeEntry(idx: idx, ch: single)]
        }
        return bundle.channels.enumerated()
            .filter { $0.element.display.isVisible }
            .map { makeEntry(idx: $0.offset, ch: $0.element) }
    }

    private static func splitGridLegendChannels(
        tiles: [SplitTileDescriptor],
        in bundle: ChannelBundle,
        config: ExportConfiguration
    ) -> [LegendChannelEntry] {
        guard config.showChannelLegend, !bundle.isLabelMask, !bundle.isStandardRGB else { return [] }
        return tiles.compactMap { tile in
            guard !tile.isComposite, let disp = tile.display else { return nil }
            return LegendChannelEntry(name: tile.title, display: disp)
        }
    }

    private static func externalScaleBarTargets(
        bundle: ChannelBundle,
        config: ExportConfiguration,
        panels: [(viewportWidthPx: Double, pxScale: Double, panelMinX: CGFloat?, panelWidth: CGFloat?)]
    ) -> [ExternalScaleBarTarget] {
        guard config.showScaleBar, bundle.hasValidCalibration else { return [] }
        return panels.map {
            ExternalScaleBarTarget(
                viewportWidthPx: $0.viewportWidthPx,
                pxScale: $0.pxScale,
                physicalSizeXUm: bundle.physicalSizeXUm,
                panelMinX: $0.panelMinX,
                panelWidth: $0.panelWidth
            )
        }
    }

    private static func computeExternalStripPlan(
        canvasWidth: Int,
        canvasHeight: Int,
        legendChannels: [LegendChannelEntry],
        scaleBarTargets: [ExternalScaleBarTarget],
        config: ExportConfiguration
    ) -> ExternalStripPlan {
        let placement = config.effectiveChannelLegendPlacement
        let hasLegend = !legendChannels.isEmpty
        let legendInTopStrip = hasLegend && placement == .topStrip
        let legendInBottomStrip = hasLegend && placement == .bottomStrip
        let wantsExternalScaleBar = !scaleBarTargets.isEmpty && (
            config.scaleBarInExternalStrip
            || (legendInBottomStrip && canvasWidth < 420)
        )
        guard legendInTopStrip || legendInBottomStrip || wantsExternalScaleBar else {
            return .none
        }

        let w = CGFloat(max(1, canvasWidth))
        let h = CGFloat(max(1, canvasHeight))
        let m = ExportOverlayMetrics(width: w, height: h, labelSize: config.labelSize)
        var fontSize = max(10.0, (m.legendFont * 0.96).rounded())
        let padX = max(10.0, min(32.0, (w * 0.024).rounded()))
        let padY = max(7.0, (fontSize * 0.56).rounded())
        let availFullW = max(24.0, w - padX * 2.0)

        let isLightBG = config.figureBackground.isLight
        let lightInkColor = CGColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0)

        // 1. Build calibrated external scale bar items (physically exact lengthDisplayPixels!)
        var scaleBarItems: [ExternalScaleBarItem] = []
        if wantsExternalScaleBar {
            let barFontSize = max(9.5, (m.scaleBarFont * 0.96).rounded())
            let barFont = CTFontCreateWithName("Menlo-Bold" as CFString, barFontSize, nil)
            let barThickness = max(3.0, m.barThickness)
            let labelGap = max(3.0, (barFontSize * 0.32).rounded())
            let labelColor = isLightBG ? lightInkColor : CGColor(gray: 0.96, alpha: 1.0)

            for target in scaleBarTargets {
                let panelAvailW = max(24.0, (target.panelWidth ?? w) - padX * 2.0)
                guard var spec = computeAdaptiveScaleBar(
                    viewportWidthPx: target.viewportWidthPx,
                    scalePxPerImagePx: target.pxScale,
                    physicalSizeXUm: target.physicalSizeXUm
                ) else { continue }
                if spec.lengthDisplayPixels > Double(panelAvailW),
                   let smaller = computeAdaptiveScaleBar(
                       viewportWidthPx: target.viewportWidthPx,
                       scalePxPerImagePx: target.pxScale,
                       physicalSizeXUm: target.physicalSizeXUm,
                       maxFraction: Double(panelAvailW / max(1.0, CGFloat(target.viewportWidthPx)))
                   ) {
                    spec = smaller
                }

                var labelLine: CTLine?
                var labelW: CGFloat = 0
                var labelAsc: CGFloat = 0
                var labelDesc: CGFloat = 0
                if config.showScaleBarLabel {
                    let attr = NSAttributedString(string: spec.label, attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): barFont,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): labelColor
                    ])
                    let line = CTLineCreateWithAttributedString(attr)
                    labelW = CGFloat(CTLineGetTypographicBounds(line, &labelAsc, &labelDesc, nil))
                    labelLine = line
                }
                let barLen = CGFloat(spec.lengthDisplayPixels).rounded()
                let blockW = max(barLen, labelW.rounded(.up))
                let blockH = barThickness + (labelLine != nil ? (labelGap + (labelAsc + labelDesc).rounded(.up)) : 0)
                let alignLeft = (target.panelMinX == nil) && config.scaleBarCorner.isLeft && !legendInBottomStrip
                scaleBarItems.append(ExternalScaleBarItem(
                    spec: spec,
                    alignLeft: alignLeft,
                    panelMinX: target.panelMinX,
                    panelWidth: target.panelWidth,
                    labelLine: labelLine,
                    labelW: labelW,
                    labelAsc: labelAsc,
                    labelDesc: labelDesc,
                    blockW: blockW,
                    blockH: blockH,
                    barThickness: barThickness,
                    labelGap: labelGap
                ))
            }
        }
        let scaleBarInBottomStrip = !scaleBarItems.isEmpty
        guard legendInTopStrip || legendInBottomStrip || scaleBarInBottomStrip else {
            return .none
        }
        let scaleBlockH = scaleBarItems.map(\.blockH).max() ?? 0

        // 2. Build & wrap horizontal channel chips (never truncating short labels!)
        var swatchGap = max(4.0, (fontSize * 0.36).rounded())
        var chipGap = max(10.0, (fontSize * 1.15).rounded())
        var rowH = max(16.0, (fontSize * 1.50).rounded())
        var rowGap = max(3.0, (fontSize * 0.28).rounded())

        func buildChips(size sz: CGFloat, swGap: CGFloat) -> [ExternalLegendChip] {
            let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, sz, nil)
            return legendChannels.map { entry in
                let name = entry.name
                let rgb = entry.display.representativeRGB()
                let col = CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
                let textCol = isLightBG ? lightInkColor : col
                let attr = NSAttributedString(string: name, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): textCol
                ])
                let line = CTLineCreateWithAttributedString(attr)
                var asc: CGFloat = 0, desc: CGFloat = 0
                let textW = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
                let useGrad = entry.display.usesGradientLUT
                let sw: CGFloat = useGrad ? (sz * 1.45).rounded() : max(7.0, (sz * 0.62).rounded())
                return ExternalLegendChip(
                    name: name, line: line, textW: textW, asc: asc, desc: desc,
                    color: col, textColor: textCol, display: entry.display, useGrad: useGrad,
                    swatchW: sw, totalW: sw + swGap + textW
                )
            }
        }

        var legendRows: [[ExternalLegendChip]] = []
        var stackScaleBarBelowLegend = false
        var legendBlockH: CGFloat = 0

        if legendInTopStrip || legendInBottomStrip {
            var chips = buildChips(size: fontSize, swGap: swatchGap)
            let widestAtBase = chips.map(\.totalW).max() ?? 0
            var legendAvailW = availFullW

            if legendInBottomStrip && scaleBarInBottomStrip {
                if scaleBarItems.count > 1 {
                    stackScaleBarBelowLegend = true
                } else {
                    let scaleW = scaleBarItems[0].blockW
                    let dividerGap = max(14.0, (fontSize * 1.35).rounded())
                    let sideW = availFullW - scaleW - dividerGap
                    if sideW >= max(68.0, min(widestAtBase, availFullW * 0.45)) {
                        legendAvailW = sideW
                    } else {
                        stackScaleBarBelowLegend = true
                    }
                }
            }

            // Step font down gently if even a single chip exceeds available row width so short labels never truncate
            if let widest = chips.map(\.totalW).max(), widest > legendAvailW, fontSize > 8.5 {
                let ratio = max(0.70, legendAvailW / max(1.0, widest))
                fontSize = max(8.5, (fontSize * ratio).rounded(.down))
                swatchGap = max(3.5, (fontSize * 0.36).rounded())
                chipGap = max(8.0, (fontSize * 1.05).rounded())
                rowH = max(14.0, (fontSize * 1.48).rounded())
                rowGap = max(2.5, (fontSize * 0.26).rounded())
                chips = buildChips(size: fontSize, swGap: swatchGap)
            }

            // Greedy horizontal wrap (typically 1 row; wraps cleanly to 2 rows on compact crops)
            var currentRow: [ExternalLegendChip] = []
            var currentW: CGFloat = 0
            for chip in chips {
                let needed = currentRow.isEmpty ? chip.totalW : (currentW + chipGap + chip.totalW)
                if !currentRow.isEmpty && needed > legendAvailW {
                    legendRows.append(currentRow)
                    currentRow = [chip]
                    currentW = chip.totalW
                } else {
                    currentRow.append(chip)
                    currentW = needed
                }
            }
            if !currentRow.isEmpty { legendRows.append(currentRow) }
            legendBlockH = CGFloat(legendRows.count) * rowH + CGFloat(max(0, legendRows.count - 1)) * rowGap
        }

        let tierGap: CGFloat = (legendInBottomStrip && scaleBarInBottomStrip && stackScaleBarBelowLegend)
            ? max(6.0, (fontSize * 0.60).rounded())
            : 0.0
        let topHeight = legendInTopStrip
            ? Int((padY * 2.0 + legendBlockH + 1.0).rounded(.up))
            : 0
        let bottomHeight: Int = {
            if legendInBottomStrip && scaleBarInBottomStrip {
                let bodyH = stackScaleBarBelowLegend
                    ? (legendBlockH + tierGap + scaleBlockH)
                    : max(legendBlockH, scaleBlockH)
                return Int((padY * 2.0 + bodyH + 1.0).rounded(.up))
            } else if legendInBottomStrip {
                return Int((padY * 2.0 + legendBlockH + 1.0).rounded(.up))
            } else if scaleBarInBottomStrip {
                return Int((padY * 2.0 + scaleBlockH + 1.0).rounded(.up))
            }
            return 0
        }()

        return ExternalStripPlan(
            topHeight: topHeight,
            bottomHeight: bottomHeight,
            legendInTopStrip: legendInTopStrip,
            legendInBottomStrip: legendInBottomStrip,
            scaleBarInBottomStrip: scaleBarInBottomStrip,
            figureBackground: config.figureBackground,
            fontSize: fontSize,
            padX: padX,
            padY: padY,
            swatchGap: swatchGap,
            chipGap: chipGap,
            rowH: rowH,
            rowGap: rowGap,
            legendRows: legendRows,
            scaleBarItems: scaleBarItems,
            stackScaleBarBelowLegend: stackScaleBarBelowLegend,
            legendBlockH: legendBlockH,
            scaleBlockH: scaleBlockH,
            tierGap: tierGap
        )
    }

    private static func attachExternalStrips(to image: CGImage, plan: ExternalStripPlan) throws -> CGImage {
        guard plan.topHeight > 0 || plan.bottomHeight > 0 else { return image }
        let width = image.width
        let totalH = image.height + plan.topHeight + plan.bottomHeight
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: width, height: totalH,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            throw FieldglassError.exportFailed("Could not allocate external margin strip canvas.")
        }

        let bg = plan.figureBackground.fillRGB
        let isLight = plan.figureBackground.isLight
        ctx.setFillColor(red: bg.r, green: bg.g, blue: bg.b, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: totalH))

        // 1:1 exact pixel copy of the decorated microscopy image
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: CGFloat(plan.bottomHeight), width: CGFloat(width), height: CGFloat(image.height)))

        let truncFont = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, plan.fontSize, nil)

        func drawLegendRows(in contentRect: CGRect) {
            ctx.saveGState()
            ctx.clip(to: contentRect)
            let startTopY = contentRect.midY + plan.legendBlockH * 0.5
            for (rIdx, row) in plan.legendRows.enumerated() {
                let rowTop = startTopY - CGFloat(rIdx) * (plan.rowH + plan.rowGap)
                let rowBottom = rowTop - plan.rowH
                let midY = rowBottom + plan.rowH * 0.5
                var curX = contentRect.minX
                for chip in row {
                    if chip.useGrad {
                        let barH = max(4.0, (plan.fontSize * 0.48).rounded())
                        let r = CGRect(x: curX, y: midY - barH * 0.5, width: chip.swatchW, height: barH)
                        drawMiniGradientSwatch(ctx, in: r, stops: chip.display.gradientStopsRGB(count: 8))
                        if isLight {
                            ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.25)
                            ctx.setLineWidth(0.75)
                            ctx.stroke(r)
                        }
                    } else {
                        let dotR = chip.swatchW * 0.46
                        let dotRect = CGRect(x: curX, y: midY - dotR, width: dotR * 2.0, height: dotR * 2.0)
                        ctx.setFillColor(chip.color)
                        ctx.fillEllipse(in: dotRect)
                        ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: isLight ? 0.25 : 0.55)
                        ctx.setLineWidth(isLight ? 0.75 : 0.85)
                        ctx.strokeEllipse(in: dotRect)
                    }
                    curX += chip.swatchW + plan.swatchGap
                    let remW = max(8.0, contentRect.maxX - curX)
                    var drawLine = chip.line
                    if chip.textW > remW + 1.0 {
                        let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                            NSAttributedString.Key(kCTFontAttributeName as String): truncFont,
                            NSAttributedString.Key(kCTForegroundColorAttributeName as String): chip.textColor
                        ]))
                        drawLine = CTLineCreateTruncatedLine(chip.line, Double(remW), .end, ellipsis) ?? chip.line
                    }
                    let baseY = (rowBottom + (plan.rowH - (chip.asc + chip.desc)) * 0.5 + chip.desc).rounded()
                    ctx.textPosition = CGPoint(x: curX.rounded(), y: baseY)
                    CTLineDraw(drawLine, ctx)
                    curX += chip.textW + plan.chipGap
                }
            }
            ctx.restoreGState()
        }

        func drawExternalScaleBar(_ item: ExternalScaleBarItem, bandMinY: CGFloat, bandHeight: CGFloat) {
            let pMinX = item.panelMinX ?? 0
            let pMaxX = (item.panelMinX ?? 0) + (item.panelWidth ?? CGFloat(width))
            let barLen = CGFloat(item.spec.lengthDisplayPixels).rounded()
            let contentBottom = (bandMinY + (bandHeight - item.blockH) * 0.5).rounded()

            let rawBarX: CGFloat = item.alignLeft
                ? (pMinX + plan.padX)
                : (pMaxX - plan.padX - barLen)
            let barX = max(pMinX + plan.padX, min(rawBarX, pMaxX - plan.padX - barLen))
            let barRect = CGRect(x: barX.rounded(), y: contentBottom, width: barLen, height: item.barThickness)

            ctx.saveGState()
            let r = min(item.barThickness * 0.5, 2.0)
            let barPath = CGPath(roundedRect: barRect, cornerWidth: r, cornerHeight: r, transform: nil)
            if isLight {
                ctx.setFillColor(red: 0.07, green: 0.08, blue: 0.10, alpha: 1.0)
            } else {
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            }
            ctx.addPath(barPath)
            ctx.fillPath()

            if let line = item.labelLine {
                let rawLabelX: CGFloat
                if item.labelW > barLen {
                    rawLabelX = item.alignLeft ? barRect.minX : (barRect.maxX - item.labelW)
                } else {
                    rawLabelX = barRect.midX - item.labelW * 0.5
                }
                let labelX = max(pMinX + plan.padX, min(rawLabelX, pMaxX - plan.padX - item.labelW))
                let baselineY = (barRect.maxY + item.labelGap + item.labelDesc).rounded()
                ctx.textPosition = CGPoint(x: labelX.rounded(), y: baselineY)
                CTLineDraw(line, ctx)
            }
            ctx.restoreGState()
        }

        // Top external strip
        if plan.topHeight > 0 {
            let topRect = CGRect(
                x: 0,
                y: CGFloat(plan.bottomHeight + image.height),
                width: CGFloat(width),
                height: CGFloat(plan.topHeight)
            )
            // Subtle 1 px divider separating strip from microscopy pixels
            if isLight {
                ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.14)
            } else {
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.14)
            }
            ctx.fill(CGRect(x: 0, y: topRect.minY, width: CGFloat(width), height: 1.0))

            let contentRect = CGRect(
                x: plan.padX,
                y: topRect.minY + 1.0 + plan.padY,
                width: max(8.0, CGFloat(width) - plan.padX * 2.0),
                height: max(8.0, topRect.height - 1.0 - plan.padY * 2.0)
            )
            drawLegendRows(in: contentRect)
        }

        // Bottom external strip
        if plan.bottomHeight > 0 {
            let botRect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(plan.bottomHeight))
            // Subtle 1 px divider separating microscopy pixels from footer bar
            if isLight {
                ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.14)
            } else {
                ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.14)
            }
            ctx.fill(CGRect(x: 0, y: botRect.maxY - 1.0, width: CGFloat(width), height: 1.0))

            let usableMinY = plan.padY
            let usableH = max(8.0, botRect.height - 1.0 - plan.padY * 2.0)

            if plan.legendInBottomStrip && plan.scaleBarInBottomStrip {
                if plan.stackScaleBarBelowLegend {
                    let scaleBandY = usableMinY
                    let legendBandY = usableMinY + plan.scaleBlockH + plan.tierGap
                    let legendRect = CGRect(
                        x: plan.padX,
                        y: legendBandY,
                        width: max(8.0, CGFloat(width) - plan.padX * 2.0),
                        height: max(8.0, plan.legendBlockH)
                    )
                    drawLegendRows(in: legendRect)
                    for item in plan.scaleBarItems {
                        drawExternalScaleBar(item, bandMinY: scaleBandY, bandHeight: plan.scaleBlockH)
                    }
                } else {
                    let scaleW = plan.scaleBarItems.first?.blockW ?? 0
                    let dividerGap = max(14.0, (plan.fontSize * 1.35).rounded())
                    let legendRect = CGRect(
                        x: plan.padX,
                        y: usableMinY,
                        width: max(8.0, CGFloat(width) - plan.padX * 2.0 - scaleW - dividerGap),
                        height: usableH
                    )
                    drawLegendRows(in: legendRect)
                    for item in plan.scaleBarItems {
                        drawExternalScaleBar(item, bandMinY: usableMinY, bandHeight: usableH)
                    }
                }
            } else if plan.legendInBottomStrip {
                let legendRect = CGRect(
                    x: plan.padX,
                    y: usableMinY,
                    width: max(8.0, CGFloat(width) - plan.padX * 2.0),
                    height: usableH
                )
                drawLegendRows(in: legendRect)
            } else if plan.scaleBarInBottomStrip {
                for item in plan.scaleBarItems {
                    drawExternalScaleBar(item, bandMinY: usableMinY, bandHeight: usableH)
                }
            }
        }

        guard let finalImg = ctx.makeImage() else {
            throw FieldglassError.exportFailed("Could not finalize image with external margin strips.")
        }
        return finalImg
    }

    // MARK: - Collision-Free In-Image Channel Legend (Exact CoreText Measurement + 2-Col Narrow Fallback + Same-Corner Stacking)

    private static func drawChannelLegend(
        ctx: CGContext,
        in rect: CGRect,
        entries legendEntries: [LegendChannelEntry],
        preferredCorner: ExportScaleBarCorner,
        labelSize: ExportLabelSize,
        allocator: inout ExportCornerAllocator
    ) {
        let m = ExportOverlayMetrics(width: rect.width, height: rect.height, labelSize: labelSize)
        let minEdge = min(rect.width, rect.height)
        let margin: CGFloat = minEdge < 120
            ? max(4.0, (minEdge * 0.04).rounded())
            : max(10.0, (minEdge * 0.025).rounded())
        let minFont: CGFloat = rect.width < 160 ? 7.5 : 9.0
        var fontSize = max(minFont, m.legendFont)
        let hardMaxW = max(32.0, rect.width - margin * 2.0)
        let maxHeight = max(28.0, rect.height * 0.52)

        struct Entry {
            let name: String
            let line: CTLine
            let textW: CGFloat
            let asc: CGFloat
            let desc: CGFloat
            let color: CGColor
            let display: ChannelDisplaySettings
            let useGrad: Bool
        }

        enum LegendArrangement {
            case inline
            case stacked
            case twoColumn
        }

        func buildEntries(size sz: CGFloat) -> [Entry] {
            let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, sz, nil)
            return legendEntries.map { item in
                let name = item.name
                let rgb = item.display.representativeRGB()
                let col = CGColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1.0)
                let attr = NSAttributedString(string: name, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): col
                ])
                let line = CTLineCreateWithAttributedString(attr)
                var asc: CGFloat = 0, desc: CGFloat = 0
                let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
                return Entry(name: name, line: line, textW: w, asc: asc, desc: desc, color: col, display: item.display, useGrad: item.display.usesGradientLUT)
            }
        }

        func swatchWidth(for e: Entry, sz: CGFloat) -> CGFloat {
            e.useGrad ? (sz * 1.45).rounded() : max(6.5, (sz * 0.60).rounded())
        }

        var entries = buildEntries(size: fontSize)
        var padX = max(6.0, (fontSize * 0.62).rounded())
        var padY = max(4.0, (fontSize * 0.42).rounded())
        var swatchGap = max(4.0, (fontSize * 0.38).rounded())
        var itemGap = max(8.0, (fontSize * 0.90).rounded())
        var rowH = (fontSize * 1.48).rounded()

        func updateMetrics(for sz: CGFloat) {
            fontSize = sz
            entries = buildEntries(size: sz)
            padX = max(5.0, (sz * 0.60).rounded())
            padY = max(3.5, (sz * 0.40).rounded())
            swatchGap = max(3.5, (sz * 0.38).rounded())
            itemGap = max(7.0, (sz * 0.88).rounded())
            rowH = (sz * 1.48).rounded()
        }

        func entryWidth(_ e: Entry) -> CGFloat {
            swatchWidth(for: e, sz: fontSize) + swatchGap + e.textW
        }

        func inlineSize() -> CGSize {
            let w = entries.reduce(CGFloat(0)) { $0 + entryWidth($1) }
                + CGFloat(max(0, entries.count - 1)) * itemGap + padX * 2.0
            let h = rowH + padY * 2.0
            return CGSize(width: w.rounded(.up), height: h.rounded(.up))
        }

        func stackedSize() -> CGSize {
            let maxRowW = entries.map(entryWidth).max() ?? 40
            let w = maxRowW + padX * 2.0
            let h = CGFloat(entries.count) * rowH + padY * 2.0
            return CGSize(width: w.rounded(.up), height: h.rounded(.up))
        }

        func twoColumnMetrics() -> (col0W: CGFloat, col1W: CGFloat, rows: Int, size: CGSize) {
            var col0W: CGFloat = 0
            var col1W: CGFloat = 0
            for (i, e) in entries.enumerated() {
                if i % 2 == 0 { col0W = max(col0W, entryWidth(e)) }
                else { col1W = max(col1W, entryWidth(e)) }
            }
            let rowCount = (entries.count + 1) / 2
            let w = col0W + (col1W > 0 ? itemGap + col1W : 0) + padX * 2.0
            let h = CGFloat(rowCount) * rowH + padY * 2.0
            return (col0W, col1W, rowCount, CGSize(width: w.rounded(.up), height: h.rounded(.up)))
        }

        func sizeFor(_ arrangement: LegendArrangement) -> CGSize {
            switch arrangement {
            case .inline: return inlineSize()
            case .stacked: return stackedSize()
            case .twoColumn: return twoColumnMetrics().size
            }
        }

        // Choose cleanest arrangement with exact CoreText widths before any truncation!
        var arrangement: LegendArrangement = .inline
        let inSz = inlineSize()
        let inlineWidthBudget = min(hardMaxW, max(rect.width * 0.65, inSz.width))

        if inSz.width > min(hardMaxW, rect.width * 0.88) || inSz.width > inlineWidthBudget {
            if entries.count >= 3 && (rect.width < 280 || stackedSize().height > maxHeight) {
                // On narrow canvases (< 280 px) or tall stacks, step font gently and prefer 2-column compact chip grid before truncating!
                var twoCol = twoColumnMetrics()
                while twoCol.size.width > hardMaxW && fontSize > minFont {
                    updateMetrics(for: max(minFont, (fontSize * 0.88).rounded(.down)))
                    twoCol = twoColumnMetrics()
                }
                if twoCol.size.width <= hardMaxW {
                    arrangement = .twoColumn
                } else {
                    arrangement = .stacked
                }
            } else if entries.count > 1 {
                arrangement = .stacked
            }
        }

        // Ensure stacked / twoColumn fits comfortably in width & height without prematurely truncating short labels
        if arrangement == .stacked {
            while (stackedSize().width > hardMaxW || stackedSize().height > maxHeight) && fontSize > minFont {
                updateMetrics(for: max(minFont, (fontSize * 0.88).rounded(.down)))
            }
            if entries.count >= 3 && stackedSize().height > maxHeight && twoColumnMetrics().size.width <= hardMaxW {
                arrangement = .twoColumn
            }
        } else if arrangement == .inline {
            while inlineSize().width > hardMaxW && fontSize > minFont {
                updateMetrics(for: max(minFont, (fontSize * 0.88).rounded(.down)))
            }
            if inlineSize().width > hardMaxW && entries.count > 1 {
                arrangement = (entries.count >= 3 && twoColumnMetrics().size.width <= hardMaxW) ? .twoColumn : .stacked
            }
        }

        // Place pill with breathing-room margin AND same-corner vertical collision avoidance above Scale Bar!
        func cornerRect(for sz: CGSize, in corner: ExportScaleBarCorner) -> CGRect {
            let x: CGFloat = corner.isLeft ? (rect.minX + margin) : (rect.maxX - margin - sz.width)
            let y: CGFloat = corner.isTop ? (rect.maxY - margin - sz.height) : (rect.minY + margin)
            return CGRect(x: x.rounded(), y: y.rounded(), width: sz.width.rounded(), height: sz.height.rounded())
        }

        func intersectsOther(_ candidate: CGRect, ignoring ignoredCorner: ExportScaleBarCorner?) -> Bool {
            let padded = candidate.insetBy(dx: -margin * 0.45, dy: -margin * 0.45)
            for (c, existing) in allocator.occupied {
                if c == ignoredCorner { continue }
                if padded.intersects(existing) { return true }
            }
            return false
        }

        func computePillSize(for arr: LegendArrangement) -> CGSize {
            let raw = sizeFor(arr)
            let allowedW = min(hardMaxW, max(rect.width * 0.65, raw.width))
            return CGSize(width: min(allowedW, raw.width), height: min(maxHeight, raw.height))
        }

        var pillSize = computePillSize(for: arrangement)
        var chosenCorner = preferredCorner
        var pill = cornerRect(for: pillSize, in: preferredCorner)
        var placed = false

        // 1. If preferredCorner is already occupied (e.g. Scale Bar + Legend both in Bottom-Right or Bottom-Left),
        //    offset the legend cleanly ABOVE the bottom-corner scale bar (or BELOW a top-corner occupant)!
        if let existing = allocator.occupied[preferredCorner] {
            let stackGap = max(8.0, (margin * 0.70).rounded())
            let x: CGFloat = preferredCorner.isLeft
                ? (rect.minX + margin)
                : (rect.maxX - margin - pillSize.width)
            let y: CGFloat = preferredCorner.isTop
                ? (existing.minY - stackGap - pillSize.height)
                : (existing.maxY + stackGap)
            let stackedAbove = CGRect(x: x.rounded(), y: y.rounded(), width: pillSize.width.rounded(), height: pillSize.height.rounded())
            let safeRect = rect.insetBy(dx: margin * 0.4, dy: margin * 0.4)
            if safeRect.contains(stackedAbove) && !intersectsOther(stackedAbove, ignoring: preferredCorner) {
                pill = stackedAbove
                chosenCorner = preferredCorner
                placed = true
            }
        } else {
            // 2. Preferred corner is free: check for horizontal collision with opposite corner
            let direct = cornerRect(for: pillSize, in: preferredCorner)
            if !intersectsOther(direct, ignoring: nil) {
                pill = direct
                chosenCorner = preferredCorner
                placed = true
            } else if arrangement == .inline && entries.count > 1 {
                // Switch to narrower vertical/2-col layout to stay in the user's preferred corner without colliding!
                let altArr: LegendArrangement = (entries.count >= 3 && stackedSize().height > maxHeight && twoColumnMetrics().size.width <= hardMaxW) ? .twoColumn : .stacked
                let altSize = computePillSize(for: altArr)
                let altDirect = cornerRect(for: altSize, in: preferredCorner)
                if !intersectsOther(altDirect, ignoring: nil) {
                    arrangement = altArr
                    pillSize = altSize
                    pill = altDirect
                    chosenCorner = preferredCorner
                    placed = true
                }
            }
        }

        // 3. Fallback: pick an unoccupied corner via allocator (or keep stacked vertical offset if all corners tight)
        if !placed {
            let pick = allocator.chooseCorner(preferred: preferredCorner, size: pillSize)
            chosenCorner = pick.corner
            pill = cornerRect(for: pillSize, in: chosenCorner)
            // If even chosenCorner collides horizontally with opposite corner on a narrow crop, offset vertically
            if let opp = allocator.occupied[chosenCorner.oppositeHorizontal], pill.insetBy(dx: -4, dy: -4).intersects(opp) {
                let stackGap = max(8.0, (margin * 0.70).rounded())
                let shiftedY: CGFloat = chosenCorner.isTop
                    ? (opp.minY - stackGap - pill.height)
                    : (opp.maxY + stackGap)
                let shifted = CGRect(x: pill.minX, y: shiftedY.rounded(), width: pill.width, height: pill.height)
                if rect.insetBy(dx: 2, dy: 2).contains(shifted) {
                    pill = shifted
                }
            }
        }

        allocator.reserve(chosenCorner, rect: pill)

        ctx.saveGState()
        let cornerR = min(min(pill.width, pill.height) * 0.45, max(6.0, fontSize * 0.50))
        let path = CGPath(roundedRect: pill, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        ctx.setFillColor(red: 9.0 / 255.0, green: 11.0 / 255.0, blue: 16.0 / 255.0, alpha: 0.80)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.12)
        ctx.setLineWidth(1.0)
        ctx.addPath(path)
        ctx.strokePath()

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
                let dotRect = CGRect(x: x, y: midY - dotR, width: dotR * 2.0, height: dotR * 2.0)
                ctx.setFillColor(e.color)
                ctx.fillEllipse(in: dotRect)
                ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.55)
                ctx.setLineWidth(0.85)
                ctx.strokeEllipse(in: dotRect)
            }
        }

        func drawEntry(_ e: Entry, x: CGFloat, rowBottom: CGFloat, maxW: CGFloat) {
            let midY = rowBottom + rowH * 0.5
            let sw = swatchWidth(for: e, sz: fontSize)
            drawSwatch(e, x: x, midY: midY, sw: sw)
            let textX = x + sw + swatchGap
            let maxTextW = max(8.0, maxW - sw - swatchGap)
            var drawLine = e.line
            if e.textW > maxTextW + 1.0 {
                let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): truncFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): e.color
                ]))
                drawLine = CTLineCreateTruncatedLine(e.line, Double(maxTextW), .end, ellipsis) ?? e.line
            }
            let baseY = (rowBottom + (rowH - (e.asc + e.desc)) * 0.5 + e.desc).rounded()
            ctx.textPosition = CGPoint(x: textX.rounded(), y: baseY)
            CTLineDraw(drawLine, ctx)
        }

        switch arrangement {
        case .stacked:
            let innerW = max(8.0, pill.width - padX * 2.0)
            for (i, e) in entries.enumerated() {
                let rowBottom = pill.maxY - padY - CGFloat(i + 1) * rowH
                drawEntry(e, x: pill.minX + padX, rowBottom: rowBottom, maxW: innerW)
            }
        case .twoColumn:
            let metrics = twoColumnMetrics()
            let innerW = max(8.0, pill.width - padX * 2.0)
            let col0Max = min(metrics.col0W, innerW)
            let col1Start = pill.minX + padX + col0Max + itemGap
            let col1Max = max(8.0, pill.maxX - padX - col1Start)
            for (i, e) in entries.enumerated() {
                let rowIdx = i / 2
                let rowBottom = pill.maxY - padY - CGFloat(rowIdx + 1) * rowH
                if i % 2 == 0 {
                    drawEntry(e, x: pill.minX + padX, rowBottom: rowBottom, maxW: col0Max)
                } else {
                    drawEntry(e, x: col1Start, rowBottom: rowBottom, maxW: col1Max)
                }
            }
        case .inline:
            var curX = pill.minX + padX
            let rowBottom = pill.minY + (pill.height - rowH) * 0.5
            for e in entries {
                let remW = max(8.0, pill.maxX - padX - curX)
                drawEntry(e, x: curX, rowBottom: rowBottom, maxW: remW)
                curX += entryWidth(e) + itemGap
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
                // Match live canvas .point ROI rendering: filled circle + crisp black rim!
                let pts = roi.points.isEmpty ? [roi.centroid] : roi.points
                let dotR = max(3.5, min(10.0, m.spotRingRadius * 1.05))
                let rimW = max(1.4, lw * 0.85)
                for pt in pts {
                    let mp = mapPoint(pt)
                    let dotRect = CGRect(x: mp.x - dotR, y: mp.y - dotR, width: dotR * 2.0, height: dotR * 2.0)
                    ctx.setFillColor(strokeCol)
                    ctx.fillEllipse(in: dotRect)
                    ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.92))
                    ctx.setLineWidth(rimW)
                    ctx.strokeEllipse(in: dotRect)
                }
            case .noRoi:
                continue
            }

            if roi.type != .point {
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
            }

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

    private static func segmentIntersectsRect(_ a: CGPoint, _ b: CGPoint, rect: CGRect) -> Bool {
        var t0: CGFloat = 0.0
        var t1: CGFloat = 1.0
        let dx = b.x - a.x
        let dy = b.y - a.y
        let checks: [(CGFloat, CGFloat)] = [
            (-dx, a.x - rect.minX),
            (dx, rect.maxX - a.x),
            (-dy, a.y - rect.minY),
            (dy, rect.maxY - a.y),
        ]
        for (p, q) in checks {
            if abs(p) < 1e-9 {
                if q < 0 { return false }
            } else {
                let t = q / p
                if p < 0 {
                    if t > t1 { return false }
                    if t > t0 { t0 = t }
                } else {
                    if t < t0 { return false }
                    if t < t1 { t1 = t }
                }
            }
        }
        return t0 <= t1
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

        // Early-return unless the ruler line segment (or width corridor) intersects canvasRect
        // so cropped exports of unrelated regions never render disembodied length pills!
        let padBand = widthPx > 1 ? CGFloat(Double(widthPx) * 0.5) * s : 0.0
        let testRect = padBand > 0 ? canvasRect.insetBy(dx: -padBand, dy: -padBand) : canvasRect
        guard segmentIntersectsRect(a, b, rect: testRect) else { return }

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

    private static func drawSpotiflowOverlays(
        ctx: CGContext,
        bundle: ChannelBundle,
        channelFilter: LoadedChannel?,
        canvasRect: CGRect,
        pxScale: Double,
        cropOrigin: CGPoint,
        config: ExportConfiguration
    ) {
        let m = ExportOverlayMetrics(width: canvasRect.width, height: canvasRect.height, labelSize: config.labelSize)
        let radius = min(14.0, max(2.5, m.spotRingRadius))
        let lw = max(1.1, min(3.2, radius * 0.30))
        let s = CGFloat(pxScale)
        let emeraldRGB: (CGFloat, CGFloat, CGFloat) = (0.204, 0.827, 0.600)
        let cyanRGB: (CGFloat, CGFloat, CGFloat) = (0.140, 0.880, 0.980)
        let amberRGB: (CGFloat, CGFloat, CGFloat) = (0.980, 0.750, 0.140)
        let redRGB: (CGFloat, CGFloat, CGFloat) = (0.960, 0.300, 0.280)

        var tintByNm: [Int: ChannelTint] = [:]
        for ch in bundle.channels {
            if let nm = ch.wavelengthNm { tintByNm[nm] = ch.display.tint }
        }

        func argbRGB(_ argb: UInt32) -> (CGFloat, CGFloat, CGFloat) {
            (
                CGFloat((argb >> 16) & 0xFF) / 255.0,
                CGFloat((argb >> 8) & 0xFF) / 255.0,
                CGFloat(argb & 0xFF) / 255.0
            )
        }

        func channelColor(for spot: SpotiflowSpot) -> (CGFloat, CGFloat, CGFloat) {
            if let matchedCh = bundle.channels.first(where: { SpotiflowReader.spotMatchesChannel(spot, channel: $0) }) {
                let rgb = matchedCh.display.representativeRGB()
                return (rgb.r, rgb.g, rgb.b)
            }
            if let nm = spot.wavelengthNm {
                if let t = tintByNm[nm] {
                    return (CGFloat(t.r), CGFloat(t.g), CGFloat(t.b))
                }
                let t = ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: 0)
                return (CGFloat(t.r), CGFloat(t.g), CGFloat(t.b))
            }
            return emeraldRGB
        }

        func probabilityColor(for prob: Double) -> (CGFloat, CGFloat, CGFloat) {
            if prob >= 0.85 { return emeraldRGB }
            if prob >= 0.60 { return amberRGB }
            return redRGB
        }

        let clipBounds = canvasRect.insetBy(dx: -radius * 2.5, dy: -radius * 2.5)
        let dashLengths: [CGFloat] = [max(2.5, lw * 2.2), max(1.8, lw * 1.5)]

        func drawMarker(style: Int, cx: CGFloat, cy: CGFloat, rgb: (CGFloat, CGFloat, CGFloat), dashed: Bool) {
            guard clipBounds.contains(CGPoint(x: cx, y: cy)) else { return }
            let haloWidth = lw + max(1.4, min(2.4, lw * 0.9))
            if style == 1 {
                let dotR = max(2.0, radius * 0.62)
                let rect = CGRect(x: cx - dotR, y: cy - dotR, width: dotR * 2, height: dotR * 2)
                ctx.saveGState()
                ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.72)
                ctx.setLineWidth(max(1.2, lw * 0.85))
                ctx.strokeEllipse(in: rect)
                ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.88)
                ctx.fillEllipse(in: rect)
                if dashed {
                    ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.65)
                    ctx.setLineWidth(max(0.8, lw * 0.65))
                    ctx.strokeEllipse(in: rect)
                }
                ctx.restoreGState()
            } else if style == 2 {
                let arm = max(3.0, radius * 1.15)
                ctx.saveGState()
                if dashed { ctx.setLineDash(phase: 0, lengths: dashLengths) }
                // Subtle dark halo behind crosshair arms so markers stay legible on bright same-color signal.
                ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.68)
                ctx.setLineWidth(haloWidth)
                ctx.move(to: CGPoint(x: cx - arm, y: cy))
                ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
                ctx.move(to: CGPoint(x: cx, y: cy - arm))
                ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
                ctx.strokePath()
                ctx.setStrokeColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.94)
                ctx.setLineWidth(lw)
                ctx.move(to: CGPoint(x: cx - arm, y: cy))
                ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
                ctx.move(to: CGPoint(x: cx, y: cy - arm))
                ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
                ctx.strokePath()
                ctx.restoreGState()
            } else {
                let rect = CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2)
                ctx.saveGState()
                if dashed { ctx.setLineDash(phase: 0, lengths: dashLengths) }
                // Subtle dark halo behind exported spot rings (matching ROI dark outlines)
                // so rings remain readable over bright fluorescence of the same color.
                ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.72)
                ctx.setLineWidth(haloWidth)
                ctx.strokeEllipse(in: rect)
                ctx.setStrokeColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 0.94)
                ctx.setLineWidth(lw)
                ctx.strokeEllipse(in: rect)
                ctx.restoreGState()
            }
        }

        func passesChannelVisibility(_ spot: SpotiflowSpot) -> Bool {
            // Always honor manualHiddenSpotChannels even on single-channel Split Grid / Per-Channel tiles!
            if config.manualHiddenSpotChannels.contains(spot.channelLabel) { return false }
            if let filter = channelFilter {
                return SpotiflowReader.spotMatchesChannel(spot, channel: filter)
            }
            return !config.hiddenSpotChannels.contains(spot.channelLabel)
        }

        ctx.saveGState()
        ctx.clip(to: canvasRect)
        ctx.setLineCap(.round)

        if !config.spotLayers.isEmpty {
            // Multi-layer WYSIWYG path: ExportSpotLayerSpec coordinates are in full-image pixel space.
            for layer in config.spotLayers {
                let isCompare = (layer.compareSharedIDs != nil || layer.compareOnlyBSpots != nil)
                let filterRaw = (layer.compareFilterRaw ?? "All").trimmingCharacters(in: .whitespacesAndNewlines)
                let showConsensus = (filterRaw == "All" || filterRaw == "Consensus")
                let showOnlyA = (filterRaw == "All" || filterRaw == "A Only")
                let showOnlyB = (filterRaw == "All" || filterRaw == "B Only")
                let layerRGB = argbRGB(layer.layerColorARGB)

                for spot in layer.spots {
                    let effThresh = config.spotChannelThresholds[spot.channelLabel] ?? config.spotProbThreshold
                    guard spot.probability >= effThresh else { continue }
                    if layer.isActiveLayer, let allowed = config.spotColocAllowedIDs, !allowed.contains(spot.id) { continue }
                    if config.spotCellFilterMode == 1 && !spot.isInsideCell { continue }
                    if config.spotCellFilterMode == 2 && spot.isInsideCell { continue }
                    guard passesChannelVisibility(spot) else { continue }

                    let cx = canvasRect.minX + CGFloat(spot.xPx - Double(cropOrigin.x) + 0.5) * s
                    let cy = canvasRect.maxY - CGFloat(spot.yPx - Double(cropOrigin.y) + 0.5) * s

                    if isCompare {
                        let isShared = layer.compareSharedIDs?.contains(spot.id) ?? false
                        if isShared && !showConsensus { continue }
                        if !isShared && !showOnlyA { continue }
                        drawMarker(style: layer.markerStyle, cx: cx, cy: cy, rgb: isShared ? emeraldRGB : cyanRGB, dashed: false)
                    } else {
                        let rgb: (CGFloat, CGFloat, CGFloat)
                        switch layer.colorModeRaw {
                        case "By Layer":
                            rgb = layerRGB
                        case "By Prob":
                            rgb = probabilityColor(for: spot.probability)
                        default:
                            rgb = channelColor(for: spot)
                        }
                        drawMarker(style: layer.markerStyle, cx: cx, cy: cy, rgb: rgb, dashed: false)
                    }
                }

                if isCompare && showOnlyB, let onlyB = layer.compareOnlyBSpots {
                    for spot in onlyB {
                        if config.spotCellFilterMode == 1 && !spot.isInsideCell { continue }
                        if config.spotCellFilterMode == 2 && spot.isInsideCell { continue }
                        guard passesChannelVisibility(spot) else { continue }
                        let cx = canvasRect.minX + CGFloat(spot.xPx - Double(cropOrigin.x) + 0.5) * s
                        let cy = canvasRect.maxY - CGFloat(spot.yPx - Double(cropOrigin.y) + 0.5) * s
                        drawMarker(style: layer.markerStyle, cx: cx, cy: cy, rgb: amberRGB, dashed: true)
                    }
                }
            }
        } else if let sf = bundle.spotiflow, !sf.spots.isEmpty {
            // Legacy single-dataset path: bundle.spotiflow coordinates are already shifted to bundle's crop origin.
            for spot in sf.spots {
                let effThresh = config.spotChannelThresholds[spot.channelLabel] ?? config.spotProbThreshold
                guard spot.probability >= effThresh else { continue }
                if let allowed = config.spotColocAllowedIDs, !allowed.contains(spot.id) { continue }
                if config.spotCellFilterMode == 1 && !spot.isInsideCell { continue }
                if config.spotCellFilterMode == 2 && spot.isInsideCell { continue }
                guard passesChannelVisibility(spot) else { continue }

                let cx = canvasRect.minX + CGFloat(spot.xPx + 0.5) * s
                let cy = canvasRect.maxY - CGFloat(spot.yPx + 0.5) * s
                drawMarker(style: 0, cx: cx, cy: cy, rgb: channelColor(for: spot), dashed: false)
            }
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

    private static func applyOutputScaling(
        _ image: CGImage,
        outputScale: Int,
        minOutputEdgePx: Int = 0,
        maxEdge: Int?
    ) -> CGImage {
        let dims = computeScaledDimensions(
            width: image.width,
            height: image.height,
            outputScale: outputScale,
            minOutputEdgePx: minOutputEdgePx,
            maxEdge: maxEdge
        )
        return resizeImage(image, toWidth: dims.width, toHeight: dims.height, crisp: dims.crisp)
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
                    let rawCustom = config.customChannelNames[ch.index] ?? config.customChannelNames[origIdx]
                    let custom = rawCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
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
                let scaled = applyOutputScaling(
                    rawImg,
                    outputScale: config.outputScale,
                    minOutputEdgePx: config.minOutputEdgePx,
                    maxEdge: config.maxOutputEdge
                )
                let effScale = Double(scaled.width) / Double(max(1, single.width))
                let stripPlan = computeExternalStripPlan(
                    canvasWidth: scaled.width,
                    canvasHeight: scaled.height,
                    legendChannels: visibleLegendChannels(in: single, singleChannel: ch, config: config),
                    scaleBarTargets: externalScaleBarTargets(
                        bundle: single,
                        config: config,
                        panels: [(viewportWidthPx: Double(scaled.width), pxScale: effScale, panelMinX: nil, panelWidth: nil)]
                    ),
                    config: config
                )
                let decBase = try decorateImage(
                    scaled, bundle: single, spotChannelFilter: ch,
                    config: config, drawBar: config.showScaleBar && !stripPlan.scaleBarInBottomStrip,
                    pxScale: effScale, cropOrigin: cropOrigin,
                    allowLegend: config.showChannelLegend && !stripPlan.usesExternalLegend,
                    allowROIsAndRuler: false
                )
                let dec = try attachExternalStrips(to: decBase, plan: stripPlan)
                let rawCustom = config.customChannelNames[ch.index] ?? config.customChannelNames[idx]
                let custom = rawCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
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
        if format == .png {
            guard let pngData = encodePNGData(image, dpi: Double(dpi)) else {
                throw FieldglassError.exportFailed("Could not encode \(outputURL.lastPathComponent).")
            }
            do {
                try pngData.write(to: outputURL, options: .atomic)
            } catch {
                throw FieldglassError.exportFailed(error.localizedDescription)
            }
            return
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
            break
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
            let hi = max(Double(sole.display.whitePoint), Double(sole.display.blackPoint) + 1.0)
            descLines.append(String(format: "min=%.1f", lo))
            descLines.append(String(format: "max=%.1f", hi))
        }
        if let um = bundle.physicalSizeXUm, um.isFinite, um > 0 {
            descLines.append("unit=um")
        }
        if let zUm = bundle.stackDimensions?.spacingZUm, zUm.isFinite, zUm > 0 {
            descLines.append(String(format: "spacing=%.6g", zUm))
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
            let rawCustom = customChannelNames[ch.index]
            let custom = rawCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (custom?.isEmpty == false ? custom! : ch.label)
            let units = Array(label.utf16)
            ijCounts.append(UInt32(units.count * 2))
            for u in units { appendLE16(u, to: &ijMeta) }
        }
        // 2. Per-channel display ranges (2 * C doubles: black_c, white_c)
        ijCounts.append(UInt32(numPages * 2 * 8))
        for ch in channelsToWrite {
            appendLE64(Double(ch.display.blackPoint), to: &ijMeta)
            appendLE64(max(Double(ch.display.whitePoint), Double(ch.display.blackPoint) + 1.0), to: &ijMeta)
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
