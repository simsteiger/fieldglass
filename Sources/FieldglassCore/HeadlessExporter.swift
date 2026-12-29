import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd

// MARK: - Export Parity & Adaptive Overlay Types

public enum ExportLabelSize: String, CaseIterable, Sendable, Identifiable {
    case compact = "Compact"
    case standard = "Standard"
    case large = "Large (Talk)"

    public var id: String { rawValue }

    public var multiplier: CGFloat {
        switch self {
        case .compact: return 0.78
        case .standard: return 1.0
        case .large: return 1.32
        }
    }
}

public struct ExportOverlayMetrics: Sendable, Equatable {
    public let width: CGFloat
    public let height: CGFloat
    public let shortSide: CGFloat
    public let longSide: CGFloat
    public let labelSize: ExportLabelSize
    public let scaleBarFont: CGFloat
    public let badgeFont: CGFloat
    public let legendFont: CGFloat
    public let margin: CGFloat
    public let barThickness: CGFloat
    public let strokeHalo: CGFloat
    public let spotRingRadius: CGFloat

    public init(width: Int, height: Int, labelSize: ExportLabelSize = .standard) {
        self.init(width: CGFloat(max(1, width)), height: CGFloat(max(1, height)), labelSize: labelSize)
    }

    public init(width: CGFloat, height: CGFloat, labelSize: ExportLabelSize = .standard) {
        let w = max(1, width)
        let h = max(1, height)
        let s = min(w, h)
        let l = max(w, h)
        let mult = labelSize.multiplier
        self.width = w
        self.height = h
        self.shortSide = s
        self.longSide = l
        self.labelSize = labelSize
        self.scaleBarFont = max(9.0, (0.020 * s * mult).rounded())
        self.badgeFont = max(9.0, (0.022 * s * mult).rounded())
        self.legendFont = max(8.5, (0.020 * s * mult).rounded())
        self.margin = max(4.0, (0.018 * s).rounded())
        self.barThickness = max(3.0, (0.0065 * s * mult).rounded())
        self.strokeHalo = max(1.5, (0.14 * self.scaleBarFont).rounded())
        self.spotRingRadius = min(14.0, max(2.8, (0.0045 * l).rounded()))
    }
}

public struct PredictedOutputLayout: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let gridCols: Int?
    public let gridRows: Int?

    public init(width: Int, height: Int, gridCols: Int? = nil, gridRows: Int? = nil) {
        self.width = width
        self.height = height
        self.gridCols = gridCols
        self.gridRows = gridRows
    }
}

public struct ExportSpotLayerSpec: Sendable, Equatable {
    public let name: String
    public let spots: [SpotiflowSpot]
    public let layerColorARGB: UInt32
    public let markerStyle: Int // 0 ring, 1 dot, 2 cross
    public let colorModeRaw: String // "By Channel", "By Layer", "By Prob"
    public let isActiveLayer: Bool
    public let compareSharedIDs: Set<Int>?
    public let compareOnlyBSpots: [SpotiflowSpot]?
    public let compareFilterRaw: String? // "All", "Consensus", "A Only", "B Only"

    public init(
        name: String,
        spots: [SpotiflowSpot],
        layerColorARGB: UInt32,
        markerStyle: Int = 0,
        colorModeRaw: String = "By Channel",
        isActiveLayer: Bool = true,
        compareSharedIDs: Set<Int>? = nil,
        compareOnlyBSpots: [SpotiflowSpot]? = nil,
        compareFilterRaw: String? = nil
    ) {
        self.name = name
        self.spots = spots
        self.layerColorARGB = layerColorARGB
        self.markerStyle = markerStyle
        self.colorModeRaw = colorModeRaw
        self.isActiveLayer = isActiveLayer
        self.compareSharedIDs = compareSharedIDs
        self.compareOnlyBSpots = compareOnlyBSpots
        self.compareFilterRaw = compareFilterRaw
    }
}

public struct ExportMaskLayerSpec: Sendable, Equatable {
    public var plane: TIFFPlane
    /// Optional effective 32-bit label plane preserving label IDs and exclusions > 65,535.
    public var mask32: MaskPlane?
    /// ARGB32 color (`0xAARRGGBB`); if `0`, falls back to per-label golden-angle palette.
    public var colorARGB: UInt32
    public var opacity: Float
    /// `0` = outline + subtle 0.14 fill, `1` = outlines only, `2` = solid translucent fill.
    public var style: Int

    public init(
        plane: TIFFPlane,
        mask32: MaskPlane? = nil,
        colorARGB: UInt32,
        opacity: Float = 0.85,
        style: Int = 0
    ) {
        self.plane = plane
        self.mask32 = mask32
        self.colorARGB = colorARGB
        self.opacity = opacity
        self.style = style
    }
}

public struct ExportThresholdSpec: Sendable, Equatable {
    public var channelIndex: Int
    public var lower: UInt16
    public var upper: UInt16
    /// `0` = red fill, `1` = over/under (blue below lower, red above upper), `2` = cyan boundary outline.
    public var mode: Int
    public var opacity: Float
    /// Optional ROI bounding box in image pixel coordinates (clipped strictly to this rectangle when set).
    public var roiBounds: ExportCropRect?
    /// Optional exact ROI shape (`.oval`, `.polygon`, `.freehand`, `.traced`, `.rect`) for exact threshold clipping.
    public var roiShape: ImageJROI?

    public init(
        channelIndex: Int,
        lower: UInt16,
        upper: UInt16 = 65535,
        mode: Int = 0,
        opacity: Float = 0.55,
        roiBounds: ExportCropRect? = nil,
        roiShape: ImageJROI? = nil
    ) {
        self.channelIndex = channelIndex
        self.lower = lower
        self.upper = upper
        self.mode = mode
        self.opacity = opacity
        self.roiBounds = roiBounds
        self.roiShape = roiShape
    }
}

public enum ExportPartnerMode: Sendable, Equatable {
    case wipe(position: Double)
    case anaglyph
    case partnerOverlay(opacity: Float)
    case difference(gain: Float)
    case blinkPartner
}

public struct ExportPartnerSpec: Sendable, Equatable {
    public var mode: ExportPartnerMode
    public var partnerNudge: SpatialManualNudge
    /// Per-channel display settings matching partner's live sidebar state (`empty` = use partner bundle's own display settings).
    public var partnerChannelDisplay: [ChannelDisplaySettings]
    /// Per-channel opacity multipliers (`0...1`) matching `PartnerChannelState.opacity` (`empty` = `1.0`).
    public var partnerChannelOpacities: [Float]
    /// When `partner` bundle is `nil`, synthesize partner planes from `bundle.channels[i].rawPlane`.
    public var useRawSiblingAsPartner: Bool
    /// Full-image dimensions & crop origin so manual nudge rotation/scale maps identically on cropped exports.
    public var fullImageWidth: Int?
    public var fullImageHeight: Int?
    public var cropOriginX: Int
    public var cropOriginY: Int
    /// Optional non-rigid GPU warp displacement field (Live TPS or Fiji `bUnwarpJ`) taking priority over affine/nudge.
    public var warpField: WarpDisplacementField?
    /// Optional 2D landmark affine fit taking priority over manual nudge when `warpField == nil`.
    public var affineFit: Affine2DFitResult?

    public init(
        mode: ExportPartnerMode,
        partnerNudge: SpatialManualNudge = .identity,
        partnerChannelDisplay: [ChannelDisplaySettings] = [],
        partnerChannelOpacities: [Float] = [],
        useRawSiblingAsPartner: Bool = false,
        fullImageWidth: Int? = nil,
        fullImageHeight: Int? = nil,
        cropOriginX: Int = 0,
        cropOriginY: Int = 0,
        warpField: WarpDisplacementField? = nil,
        affineFit: Affine2DFitResult? = nil
    ) {
        self.mode = mode
        self.partnerNudge = partnerNudge
        self.partnerChannelDisplay = partnerChannelDisplay
        self.partnerChannelOpacities = partnerChannelOpacities
        self.useRawSiblingAsPartner = useRawSiblingAsPartner
        self.fullImageWidth = fullImageWidth
        self.fullImageHeight = fullImageHeight
        self.cropOriginX = cropOriginX
        self.cropOriginY = cropOriginY
        self.warpField = warpField
        self.affineFit = affineFit
    }
}

// MARK: - Headless CPU Renderer & Export Primitives

public enum HeadlessExporter {
    private static let obsidianBG = SIMD3<Float>(0.0431, 0.0549, 0.0745)

    // Use the same golden-angle hue walk as the Metal compositor, once per possible ID.
    private static let palette: [SIMD3<Float>] = (0...65535).map { label in
        let id = Float(label)
        func fract(_ x: Float) -> Float { x - floor(x) }
        let h = fract(id * 0.6180339887)
        let s = 0.62 + 0.30 * fract(id * 0.3819660113)
        let v = 0.88 + 0.12 * fract(id * 0.7548776662)
        func component(_ offset: Float) -> Float {
            let p = abs(fract(h + offset) * 6 - 3)
            return v * (1 - s + s * min(1, max(0, p - 1)))
        }
        return SIMD3(component(0), component(2 / 3), component(1 / 3))
    }

    @inline(__always)
    private static func argbToRGB(_ argb: UInt32) -> SIMD3<Float> {
        let r = Float((argb >> 16) & 0xFF) / 255.0
        let g = Float((argb >> 8) & 0xFF) / 255.0
        let b = Float(argb & 0xFF) / 255.0
        return SIMD3(r, g, b)
    }

    @inline(__always)
    private static func isMaskBorder(_ pixels: [UInt16], at i: Int, id: UInt16, width: Int) -> Bool {
        let x = i % width
        return (x > 0 && pixels[i - 1] != id)
            || (x + 1 < width && pixels[i + 1] != id)
            || (i >= width && pixels[i - width] != id)
            || (i + width < pixels.count && pixels[i + width] != id)
    }

    @inline(__always)
    private static func isMaskBorder32(_ labels: [UInt32], at i: Int, id: UInt32, width: Int) -> Bool {
        let x = i % width
        return (x > 0 && labels[i - 1] != id)
            || (x + 1 < width && labels[i + 1] != id)
            || (i >= width && labels[i - width] != id)
            || (i + width < labels.count && labels[i + width] != id)
    }

    static func labelPixel(_ pixels: [UInt16], at i: Int, width: Int, over base: SIMD3<Float>? = nil) -> SIMD4<UInt8> {
        let id = pixels[i]
        let color: SIMD3<Float>
        if id == 0 {
            color = base ?? obsidianBG
        } else {
            let edge = isMaskBorder(pixels, at: i, id: id, width: width)
            let label = palette[Int(id)]
            if let base {
                // Match Metal's 0.90 border / 0.14 interior fill alpha!
                let alpha: Float = edge ? 0.90 : 0.14
                color = base * (1 - alpha) + label * alpha
            } else {
                // Match Metal's standalone label mask look: #0B0E13 bg, col * 0.78 interior, bright mixed borders!
                color = edge ? (label * 0.65 + SIMD3(repeating: 0.35)) : (label * 0.78)
            }
        }
        let clamped = simd_clamp(color, .zero, SIMD3(repeating: 1))
        return SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
    }

    static func labelPixel32(_ labels: [UInt32], at i: Int, width: Int, over base: SIMD3<Float>? = nil) -> SIMD4<UInt8> {
        let id = labels[i]
        let color: SIMD3<Float>
        if id == 0 {
            color = base ?? obsidianBG
        } else {
            let edge = isMaskBorder32(labels, at: i, id: id, width: width)
            let paletteIdx = Int(id <= UInt32(UInt16.max) ? id : ((id - 1) % 65535) + 1)
            let label = palette[paletteIdx]
            if let base {
                let alpha: Float = edge ? 0.90 : 0.14
                color = base * (1 - alpha) + label * alpha
            } else {
                color = edge ? (label * 0.65 + SIMD3(repeating: 0.35)) : (label * 0.78)
            }
        }
        let clamped = simd_clamp(color, .zero, SIMD3(repeating: 1))
        return SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
    }

    @inline(__always)
    private static func applyMaskLayers(
        _ baseRGB: SIMD3<Float>,
        at i: Int,
        width: Int,
        layers: [ExportMaskLayerSpec]
    ) -> SIMD3<Float> {
        var color = baseRGB
        for layer in layers {
            let id32: UInt32
            let edge: Bool
            if let m32 = layer.mask32, i < m32.labels.count, m32.width == width {
                id32 = m32.labels[i]
                guard id32 > 0 else { continue }
                edge = isMaskBorder32(m32.labels, at: i, id: id32, width: width)
            } else {
                guard i < layer.plane.pixels.count else { continue }
                let id16 = layer.plane.pixels[i]
                guard id16 > 0 else { continue }
                id32 = UInt32(id16)
                edge = isMaskBorder(layer.plane.pixels, at: i, id: id16, width: width)
            }
            let paletteIdx = Int(id32 <= UInt32(UInt16.max) ? id32 : ((id32 - 1) % 65535) + 1)
            let tint = layer.colorARGB == 0 ? palette[paletteIdx] : argbToRGB(layer.colorARGB)
            let k = min(1.0, max(0.0, layer.opacity))
            switch layer.style {
            case 1: // Outlines only
                if edge {
                    let a = min(1.0, 0.92 * k)
                    color = color * (1 - a) + tint * a
                }
            case 2: // Solid translucent fill + brightened edge
                if edge {
                    let bright = tint * 0.75 + SIMD3(repeating: 0.25)
                    let a = min(1.0, 0.95 * k)
                    color = color * (1 - a) + bright * a
                } else {
                    let a = min(1.0, 0.50 * k)
                    color = color * (1 - a) + tint * a
                }
            default: // 0: Outline + Metal's subtle 0.14 interior fill
                let a = min(1.0, (edge ? 0.90 : 0.14) * k)
                color = color * (1 - a) + tint * a
            }
        }
        return simd_clamp(color, .zero, SIMD3(repeating: 1))
    }

    private enum ThresholdROIClip: Sendable {
        case none
        case rect(x0: Int, y0: Int, x1: Int, y1: Int)
        case oval(cx: Double, cy: Double, invRx2: Double, invRy2: Double, x0: Int, y0: Int, x1: Int, y1: Int)
        case bitmap([UInt8])

        @inline(__always)
        func contains(x: Int, y: Int, index: Int) -> Bool {
            switch self {
            case .none:
                return true
            case .rect(let x0, let y0, let x1, let y1):
                return x >= x0 && x < x1 && y >= y0 && y < y1
            case .oval(let cx, let cy, let invRx2, let invRy2, let x0, let y0, let x1, let y1):
                guard x >= x0 && x < x1 && y >= y0 && y < y1 else { return false }
                let dx = (Double(x) + 0.5) - cx
                let dy = (Double(y) + 0.5) - cy
                return dx * dx * invRx2 + dy * dy * invRy2 <= 1.0
            case .bitmap(let mask):
                return index >= 0 && index < mask.count && mask[index] != 0
            }
        }

        static func build(from spec: ExportThresholdSpec, width: Int, height: Int) -> ThresholdROIClip {
            if let roi = spec.roiShape {
                switch roi.type {
                case .oval:
                    let cx = Double(roi.bounds.midX)
                    let cy = Double(roi.bounds.midY)
                    let rx = max(0.5, Double(roi.bounds.width) * 0.5)
                    let ry = max(0.5, Double(roi.bounds.height) * 0.5)
                    let x0 = max(0, min(width, Int(floor(roi.bounds.minX))))
                    let y0 = max(0, min(height, Int(floor(roi.bounds.minY))))
                    let x1 = max(x0, min(width, Int(ceil(roi.bounds.maxX))))
                    let y1 = max(y0, min(height, Int(ceil(roi.bounds.maxY))))
                    return .oval(cx: cx, cy: cy, invRx2: 1.0 / (rx * rx), invRy2: 1.0 / (ry * ry), x0: x0, y0: y0, x1: x1, y1: y1)
                case .polygon, .freehand, .traced:
                    var mask = [UInt8](repeating: 0, count: width * height)
                    let indices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: width, height: height)
                    mask.withUnsafeMutableBufferPointer { buf in
                        guard let ptr = buf.baseAddress else { return }
                        let total = buf.count
                        for idx in indices where idx >= 0 && idx < total {
                            ptr[idx] = 1
                        }
                    }
                    return .bitmap(mask)
                case .rect:
                    let b = roi.bounds.standardized
                    let x0 = max(0, min(width, Int(ceil(b.minX - 0.5))))
                    let y0 = max(0, min(height, Int(ceil(b.minY - 0.5))))
                    let x1 = max(x0, min(width, Int(ceil(b.maxX - 0.5))))
                    let y1 = max(y0, min(height, Int(ceil(b.maxY - 0.5))))
                    return .rect(x0: x0, y0: y0, x1: x1, y1: y1)
                default:
                    break
                }
            }
            if let roi = spec.roiBounds {
                return .rect(x0: roi.x, y0: roi.y, x1: roi.x + roi.width, y1: roi.y + roi.height)
            }
            return .none
        }
    }

    @inline(__always)
    private static func applyThresholdOverlay(
        _ baseRGB: SIMD3<Float>,
        at i: Int,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        plane: [UInt16],
        spec: ExportThresholdSpec,
        roiClip: ThresholdROIClip
    ) -> SIMD3<Float> {
        guard roiClip.contains(x: x, y: y, index: i) else {
            return baseRGB
        }
        let lo = min(spec.lower, spec.upper)
        let hi = max(spec.lower, spec.upper)
        let rawV = plane[i]
        let op = min(0.95, max(0.05, spec.opacity))
        switch spec.mode {
        case 1: // Over/Under (blue below lower, red above upper)
            if rawV < lo {
                let a = op * 0.72
                return baseRGB * (1 - a) + SIMD3<Float>(0.14, 0.44, 1.0) * a
            } else if rawV > hi {
                let a = op * 0.85
                return baseRGB * (1 - a) + SIMD3<Float>(1.0, 0.22, 0.18) * a
            }
            return baseRGB
        case 2: // Cyan boundary outline
            guard rawV >= lo && rawV <= hi else { return baseRGB }
            var edge = false
            if x == 0 || !roiClip.contains(x: x - 1, y: y, index: i - 1) { edge = true }
            else { let nv = plane[i - 1]; if nv < lo || nv > hi { edge = true } }
            if !edge {
                if x + 1 >= width || !roiClip.contains(x: x + 1, y: y, index: i + 1) { edge = true }
                else { let nv = plane[i + 1]; if nv < lo || nv > hi { edge = true } }
            }
            if !edge {
                if y == 0 || !roiClip.contains(x: x, y: y - 1, index: i - width) { edge = true }
                else { let nv = plane[i - width]; if nv < lo || nv > hi { edge = true } }
            }
            if !edge {
                if y + 1 >= height || !roiClip.contains(x: x, y: y + 1, index: i + width) { edge = true }
                else { let nv = plane[i + width]; if nv < lo || nv > hi { edge = true } }
            }
            let a = edge ? min(1.0, op * 1.45) : (op * 0.18)
            return baseRGB * (1 - a) + SIMD3<Float>(0.10, 0.94, 0.96) * a
        default: // 0: Red fill
            guard rawV >= lo && rawV <= hi else { return baseRGB }
            return baseRGB * (1 - op) + SIMD3<Float>(1.0, 0.22, 0.24) * op
        }
    }

    private struct Layer: Sendable {
        let pixels: [UInt16]
        let width: Int
        let height: Int
        let lut: [SIMD4<Float>]
        let hasBlackFloor: Bool
        let isInvertedGray: Bool
        let opacity: Float
        let black: Float
        let invRange: Float

        init(plane: TIFFPlane, settings: ChannelDisplaySettings, overlay: Bool, opacity: Float = 1.0) {
            pixels = plane.pixels
            width = plane.width
            height = plane.height
            hasBlackFloor = settings.blackPoint > 0
            let customLUT = FijiLUTLibrary.lookup(name: settings.customLUTName, path: settings.customLUTPath)
            isInvertedGray = (customLUT == nil && settings.lut == .invertedGray)
            self.opacity = min(1.0, max(0.0, opacity))
            let black = Float(settings.blackPoint)
            let range = max(1, Float(settings.whitePoint) - black)
            self.black = black
            self.invRange = 1.0 / range
            let tint = SIMD3<Float>(settings.tint.r, settings.tint.g, settings.tint.b)
            let linear = abs(settings.gamma - 1) < 0.0001
            let op = self.opacity
            lut = (0...65535).map { value in
                let t = min(1, max(0, (Float(value) - black) / range))
                let g = linear ? t : pow(t, settings.gamma)
                let rgb: SIMD3<Float>
                if let customLUT {
                    rgb = customLUT.sample(g) * op
                } else {
                    switch settings.lut {
                    case .tint: rgb = tint * (g * op)
                    case .grayscale: rgb = SIMD3(repeating: g * op)
                    case .fire: rgb = ChannelLUT.evaluateFire(g) * op
                    case .viridis: rgb = ChannelLUT.evaluateViridis(g) * op
                    case .cyanHot: rgb = ChannelLUT.evaluateCyanHot(g) * op
                    // Store positive signal g*op; compositing resolves pure-inverted vs mixed exactly like Metal!
                    case .invertedGray: rgb = SIMD3(repeating: g * op)
                    }
                }
                let clipFlag: Float
                if !overlay {
                    clipFlag = 0
                } else if value == 65535 {
                    clipFlag = 1000
                } else if settings.whitePoint < 65535 && value >= Int(settings.whitePoint) {
                    clipFlag = 10
                } else if settings.blackPoint > 0 && value <= Int(settings.blackPoint) {
                    clipFlag = -1
                } else {
                    clipFlag = 0
                }
                return SIMD4(rgb, clipFlag)
            }
        }

        @inline(__always)
        func sampleBilinear(x: Float, y: Float) -> UInt16? {
            if !x.isFinite || !y.isFinite || x < 0 || y < 0 || x >= Float(width) || y >= Float(height) { return nil }
            // Clamp to pixel-center index domain `[0, W-1] × [0, H-1]` before floor so edge subpixels
            // (e.g. `x = 0.25 -> px = -0.25`) clamp cleanly to edge pixel 0, matching Metal GPU & RegisteredPartnerSampler.
            let px = min(max(x - 0.5, 0), Float(width - 1))
            let py = min(max(y - 0.5, 0), Float(height - 1))
            let fx = floor(px)
            let fy = floor(py)
            let frX = px - fx
            let frY = py - fy
            let x0 = Int(fx)
            let y0 = Int(fy)
            let x1 = min(width - 1, x0 + 1)
            let y1 = min(height - 1, y0 + 1)
            let a = Float(pixels[y0 * width + x0])
            let b = Float(pixels[y0 * width + x1])
            let c = Float(pixels[y1 * width + x0])
            let d = Float(pixels[y1 * width + x1])
            let top = a + (b - a) * frX
            let bot = c + (d - c) * frX
            let v = top + (bot - top) * frY
            return UInt16(clamping: Int(v.rounded()))
        }
    }

    @inline(__always)
    private static func evaluateComposite(
        layers: [Layer],
        at pixelIndex: Int,
        invCount: Int
    ) -> (rgb: SIMD3<Float>, clipW: Float) {
        var normalSum = SIMD3<Float>.zero
        var invSum: Float = 0
        var clipW: Float = 0
        for layer in layers {
            let entry = layer.lut[Int(layer.pixels[pixelIndex])]
            clipW += entry.w
            if layer.isInvertedGray {
                invSum += entry.x
            } else {
                normalSum += SIMD3(entry.x, entry.y, entry.z)
            }
        }
        let rgb: SIMD3<Float>
        if invCount > 0 {
            if invCount == layers.count {
                let v = 1.0 - min(1.0, max(0.0, invSum))
                rgb = SIMD3(repeating: v)
            } else {
                rgb = simd_clamp(normalSum + SIMD3(repeating: invSum), .zero, SIMD3(repeating: 1))
            }
        } else {
            rgb = simd_clamp(normalSum, .zero, SIMD3(repeating: 1))
        }
        return (rgb, clipW)
    }

    @inline(__always)
    private static func evaluatePartnerComposite(
        layers: [Layer],
        invCount: Int,
        x: Float,
        y: Float,
        isIdentityNudge: Bool,
        pixelIndex: Int
    ) -> SIMD3<Float> {
        if isIdentityNudge {
            return evaluateComposite(layers: layers, at: pixelIndex, invCount: invCount).rgb
        }
        var normalSum = SIMD3<Float>.zero
        var invSum: Float = 0
        for layer in layers {
            guard let sample = layer.sampleBilinear(x: x, y: y) else { continue }
            let entry = layer.lut[Int(sample)]
            if layer.isInvertedGray {
                invSum += entry.x
            } else {
                normalSum += SIMD3(entry.x, entry.y, entry.z)
            }
        }
        if invCount > 0 {
            if invCount == layers.count {
                let v = 1.0 - min(1.0, max(0.0, invSum))
                return SIMD3(repeating: v)
            }
            return simd_clamp(normalSum + SIMD3(repeating: invSum), .zero, SIMD3(repeating: 1))
        }
        return simd_clamp(normalSum, .zero, SIMD3(repeating: 1))
    }

    private struct DifferencePair: Sendable {
        let cur: [UInt16]
        let par: [UInt16]
        let parWidth: Int
        let parHeight: Int
        let curCal: IntensityCalibration
        let parCal: IntensityCalibration
        let usePhysicalCalibration: Bool
        let invRange: Double

        init(
            curPlane: TIFFPlane,
            curDisplay: ChannelDisplaySettings,
            parPlane: TIFFPlane,
            parDisplay: ChannelDisplaySettings
        ) {
            self.cur = curPlane.pixels
            self.par = parPlane.pixels
            self.parWidth = parPlane.width
            self.parHeight = parPlane.height
            let cCal = curPlane.intensityCalibration
            let pCal = parPlane.intensityCalibration
            self.curCal = cCal
            self.parCal = pCal
            let calibrated = cCal != pCal
                || !cCal.isIdentity
                || !pCal.isIdentity
                || curPlane.metadata.isFloat32Source
                || parPlane.metadata.isFloat32Source
                || curPlane.metadata.isSignedInt16Source
                || parPlane.metadata.isSignedInt16Source
            self.usePhysicalCalibration = calibrated
            let params = HeadlessExporter.residualCalibrationParams(
                curPlane: curPlane,
                curDisplay: curDisplay,
                parPlane: parPlane,
                parDisplay: parDisplay
            )
            self.invRange = params.invRange
        }

        @inline(__always)
        func directDelta(at index: Int) -> Double {
            if usePhysicalCalibration {
                let cVal = curCal.physicalValue(forUInt16: cur[index])
                let pVal = parCal.physicalValue(forUInt16: par[index])
                return (cVal - pVal) * invRange
            }
            return (Double(cur[index]) - Double(par[index])) * invRange
        }

        @inline(__always)
        func sampledDelta(at index: Int, parX: Float, parY: Float) -> Double? {
            if !parX.isFinite || !parY.isFinite || parX < 0 || parY < 0 || parX >= Float(parWidth) || parY >= Float(parHeight) {
                return nil
            }
            // Clamp to `[0, parW-1] × [0, parH-1]` before floor to match Metal GPU & RegisteredPartnerSampler at subpixel edges.
            let px = min(max(parX - 0.5, 0), Float(parWidth - 1))
            let py = min(max(parY - 0.5, 0), Float(parHeight - 1))
            let fx = floor(px)
            let fy = floor(py)
            let frX = Double(px - fx)
            let frY = Double(py - fy)
            let x0 = Int(fx)
            let y0 = Int(fy)
            let x1 = min(parWidth - 1, x0 + 1)
            let y1 = min(parHeight - 1, y0 + 1)
            if usePhysicalCalibration {
                let cVal = curCal.physicalValue(forUInt16: cur[index])
                let a = parCal.physicalValue(forUInt16: par[y0 * parWidth + x0])
                let b = parCal.physicalValue(forUInt16: par[y0 * parWidth + x1])
                let c = parCal.physicalValue(forUInt16: par[y1 * parWidth + x0])
                let d = parCal.physicalValue(forUInt16: par[y1 * parWidth + x1])
                let top = a + (b - a) * frX
                let bot = c + (d - c) * frX
                let pVal = top + (bot - top) * frY
                return (cVal - pVal) * invRange
            }
            let cVal = Double(cur[index])
            let a = Double(par[y0 * parWidth + x0])
            let b = Double(par[y0 * parWidth + x1])
            let c = Double(par[y1 * parWidth + x0])
            let d = Double(par[y1 * parWidth + x1])
            let top = a + (b - a) * frX
            let bot = c + (d - c) * frX
            let pVal = top + (bot - top) * frY
            return (cVal - pVal) * invRange
        }
    }

    /// Backward-compatible single-call renderer (delegates to the full parity renderer).
    public static func renderCGImage(
        bundle: ChannelBundle,
        showRaw: Bool = false,
        showClipOverlay: Bool = false,
        showMasks: Bool = false,
        showScaleBar: Bool = false,
        showStitchSeams: Bool = false
    ) throws -> CGImage {
        try renderCGImage(
            bundle: bundle,
            showRaw: showRaw,
            showClipOverlay: showClipOverlay,
            showMasks: showMasks,
            showScaleBar: showScaleBar,
            showStitchSeams: showStitchSeams,
            maskLayers: [],
            thresholdOverlay: nil,
            partner: nil,
            partnerSpec: nil,
            labelSize: .standard
        )
    }

    /// Full canvas-parity CPU renderer supporting `.invertedGray` compositing, multi-layer custom-colored masks,
    /// live threshold overlays, and partner comparison modes (wipe, anaglyph, partner overlay, difference, blink)
    /// with subpixel `SpatialManualNudge` transforms.
    public static func renderCGImage(
        bundle: ChannelBundle,
        showRaw: Bool = false,
        showClipOverlay: Bool = false,
        showMasks: Bool = false,
        showScaleBar: Bool = false,
        showStitchSeams: Bool = false,
        maskLayers: [ExportMaskLayerSpec] = [],
        thresholdOverlay: ExportThresholdSpec? = nil,
        partner: ChannelBundle? = nil,
        partnerSpec: ExportPartnerSpec? = nil,
        labelSize: ExportLabelSize = .standard,
        partnerIsUncropped: Bool = false
    ) throws -> CGImage {
        let width = bundle.width
        let height = bundle.height
        guard width > 0, height > 0, width <= Int.max / 4 / height else {
            throw FieldglassError.exportFailed("Invalid image dimensions.")
        }
        let count = width * height
        let standaloneMask32: MaskPlane? = bundle.isLabelMask
            ? (maskLayers.first(where: {
                guard let m32 = $0.mask32 else { return false }
                return m32.width == width && m32.height == height && m32.labels.count == count
            })?.mask32 ?? bundle.maskPlane32.flatMap {
                ($0.width == width && $0.height == height && $0.labels.count == count) ? $0 : nil
            })
            : nil
        let standaloneLabels = bundle.isLabelMask ? bundle.channels.first?.plane : nil
        if bundle.isLabelMask && standaloneMask32 == nil {
            guard let sl = standaloneLabels, sl.width == width, sl.height == height, sl.pixels.count == count else {
                throw FieldglassError.exportFailed("Missing or mismatched label plane.")
            }
        }
        let validCustomMaskLayers: [ExportMaskLayerSpec] = showMasks
            ? maskLayers.filter {
                if let m32 = $0.mask32, m32.width == width, m32.height == height, m32.labels.count == count {
                    return true
                }
                return $0.plane.width == width && $0.plane.height == height && $0.plane.pixels.count == count
            }
            : []
        let legacyMask32: MaskPlane? = (showMasks && !bundle.isLabelMask && validCustomMaskLayers.isEmpty)
            ? bundle.maskPlane32.flatMap { ($0.width == width && $0.height == height && $0.labels.count == count) ? $0 : nil }
            : nil
        let legacyMaskPlane: TIFFPlane? = (showMasks && !bundle.isLabelMask && validCustomMaskLayers.isEmpty && legacyMask32 == nil) ? bundle.maskPlane : nil
        if let lm = legacyMaskPlane {
            guard lm.width == width, lm.height == height, lm.pixels.count == count else {
                throw FieldglassError.exportFailed("Invalid mask dimensions.")
            }
        }

        let layers = try (bundle.isLabelMask ? [] : bundle.channels).filter(\.display.isVisible).map { channel in
            let plane = showRaw ? (channel.rawPlane ?? channel.plane) : channel.plane
            guard plane.width == width, plane.height == height, plane.pixels.count == count else {
                throw FieldglassError.exportFailed("Invalid plane for \(channel.label).")
            }
            return Layer(plane: plane, settings: channel.display, overlay: showClipOverlay)
        }
        let invCount = layers.reduce(0) { $0 + ($1.isInvertedGray ? 1 : 0) }
        let crushableCount = layers.reduce(0) { $0 + ($1.hasBlackFloor ? 1 : 0) }

        // Build optional partner layers (either external/stage partner bundle OR raw sibling planes)
        let partnerLayers: [Layer] = {
            guard let pSpec = partnerSpec, !bundle.isLabelMask else { return [] }
            if let pBundle = partner {
                var built: [Layer] = []
                for (i, ch) in pBundle.channels.enumerated() {
                    let disp = i < pSpec.partnerChannelDisplay.count ? pSpec.partnerChannelDisplay[i] : ch.display
                    guard disp.isVisible else { continue }
                    let op = i < pSpec.partnerChannelOpacities.count ? pSpec.partnerChannelOpacities[i] : 1.0
                    built.append(Layer(plane: ch.plane, settings: disp, overlay: false, opacity: op))
                }
                return built
            } else if pSpec.useRawSiblingAsPartner || bundle.hasAnyRawSibling {
                return bundle.channels.filter(\.display.isVisible).compactMap { ch -> Layer? in
                    guard let rp = ch.rawPlane, rp.width == width, rp.height == height, rp.pixels.count == count else { return nil }
                    return Layer(plane: rp, settings: ch.display, overlay: false, opacity: 1.0)
                }
            }
            return []
        }()
        let partnerInvCount = partnerLayers.reduce(0) { $0 + ($1.isInvertedGray ? 1 : 0) }
        let differencePairs: [DifferencePair] = {
            guard let pSpec = partnerSpec, case .difference = pSpec.mode, !bundle.isLabelMask else { return [] }
            if let pBundle = partner {
                return bundle.channels.enumerated().compactMap { i, ch in
                    guard ch.display.isVisible else { return nil }
                    let curPlane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
                    guard curPlane.width == width, curPlane.height == height, curPlane.pixels.count == count else { return nil }
                    let partnerCh = matchingDifferencePartnerChannel(for: ch, at: i, in: pBundle)
                    guard let partnerCh,
                          partnerCh.plane.width > 0, partnerCh.plane.height > 0,
                          partnerCh.plane.pixels.count == partnerCh.plane.width * partnerCh.plane.height else { return nil }
                    let parDisp: ChannelDisplaySettings = {
                        if let pIdx = pBundle.channels.firstIndex(where: { $0.id == partnerCh.id }),
                           pIdx < pSpec.partnerChannelDisplay.count {
                            return pSpec.partnerChannelDisplay[pIdx]
                        }
                        return partnerCh.display
                    }()
                    return DifferencePair(curPlane: curPlane, curDisplay: ch.display, parPlane: partnerCh.plane, parDisplay: parDisp)
                }
            } else if pSpec.useRawSiblingAsPartner || bundle.hasAnyRawSibling {
                return bundle.channels.compactMap { ch in
                    guard ch.display.isVisible,
                          let rp = ch.rawPlane,
                          ch.plane.width == width, ch.plane.height == height, ch.plane.pixels.count == count,
                          rp.width == width, rp.height == height, rp.pixels.count == count else { return nil }
                    return DifferencePair(curPlane: ch.plane, curDisplay: ch.display, parPlane: rp, parDisplay: ch.display)
                }
            }
            return []
        }()
        let isDifferenceMode: Bool = {
            if let pSpec = partnerSpec, case .difference = pSpec.mode { return true }
            return false
        }()
        let effectivePartnerSpec: ExportPartnerSpec? = (!partnerLayers.isEmpty || !differencePairs.isEmpty || (isDifferenceMode && partner != nil)) ? partnerSpec : nil

        let warpField = effectivePartnerSpec?.warpField
        let affineFit = (warpField == nil) ? effectivePartnerSpec?.affineFit : nil
        let nudge = effectivePartnerSpec?.partnerNudge ?? .identity
        let cropOriginX = effectivePartnerSpec?.cropOriginX ?? 0
        let cropOriginY = effectivePartnerSpec?.cropOriginY ?? 0
        let partnerIsFullUnCropped = partnerIsUncropped
        let isCroppedTarget = cropOriginX != 0 || cropOriginY != 0
            || (effectivePartnerSpec?.fullImageWidth != nil && effectivePartnerSpec?.fullImageWidth != width)
            || (effectivePartnerSpec?.fullImageHeight != nil && effectivePartnerSpec?.fullImageHeight != height)
        let fixedRefW = Double(effectivePartnerSpec?.fullImageWidth ?? width)
        let fixedRefH = Double(effectivePartnerSpec?.fullImageHeight ?? height)
        let partnerRefW: Double = (partnerIsFullUnCropped || !isCroppedTarget)
            ? Double(partner?.width ?? effectivePartnerSpec?.fullImageWidth ?? width)
            : fixedRefW
        let partnerRefH: Double = (partnerIsFullUnCropped || !isCroppedTarget)
            ? Double(partner?.height ?? effectivePartnerSpec?.fullImageHeight ?? height)
            : fixedRefH
        let (nRow0, nRow1, nRow2) = nudge.inverseMatrixRows(
            fixedWidth: fixedRefW,
            fixedHeight: fixedRefH,
            partnerWidth: partnerRefW,
            partnerHeight: partnerRefH
        )
        let partnerPlaneW = partnerLayers.first?.width ?? differencePairs.first?.parWidth
        let partnerPlaneH = partnerLayers.first?.height ?? differencePairs.first?.parHeight
        let isIdentityNudge = warpField == nil && affineFit == nil
            && nudge.isIdentity
            && abs(fixedRefW - partnerRefW) < 1e-6
            && abs(fixedRefH - partnerRefH) < 1e-6
            && (!partnerIsFullUnCropped || (cropOriginX == 0 && cropOriginY == 0))
            && partnerPlaneW == width && partnerPlaneH == height
        let cropOX = Float(cropOriginX)
        let cropOY = Float(cropOriginY)

        // Optional threshold plane + exact ROI clip shape (oval/polygon/rect)
        let thresholdPlane: [UInt16]? = {
            guard let th = thresholdOverlay, !bundle.isLabelMask, bundle.channels.indices.contains(th.channelIndex) else { return nil }
            let ch = bundle.channels[th.channelIndex]
            let p = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
            return p.pixels.count == count ? p.pixels : nil
        }()
        let thresholdROIClip: ThresholdROIClip = {
            guard let th = thresholdOverlay, thresholdPlane != nil else { return .none }
            return ThresholdROIClip.build(from: th, width: width, height: height)
        }()

        var data = Data(count: count * 4)
        data.withUnsafeMutableBytes { bytes in
            nonisolated(unsafe) let output = bytes.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            let chunk = 4096
            let blocks = (count + chunk - 1) / chunk
            let workers = min(ProcessInfo.processInfo.activeProcessorCount, blocks)
            let negCol = SIMD3<Float>(0.12, 0.56, 1.00)
            let posCol = SIMD3<Float>(1.00, 0.34, 0.14)

            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for block in (worker * blocks / workers)..<((worker + 1) * blocks / workers) {
                    let start = block * chunk
                    let end = min(start + chunk, count)

                    if bundle.isLabelMask {
                        if let m32 = standaloneMask32 {
                            for i in start..<end {
                                output[i] = labelPixel32(m32.labels, at: i, width: width)
                            }
                            continue
                        } else if let sl = standaloneLabels {
                            for i in start..<end {
                                output[i] = labelPixel(sl.pixels, at: i, width: width)
                            }
                            continue
                        }
                    }

                    for i in start..<end {
                        let x = i % width
                        let y = i / width

                        var rgb: SIMD3<Float>
                        var clipW: Float = 0
                        var suppressClip = false

                        if let pSpec = effectivePartnerSpec {
                            let gx = Float(x) + 0.5 + cropOX
                            let gy = Float(y) + 0.5 + cropOY
                            var px: Float
                            var py: Float
                            if let wf = warpField {
                                // `WarpDisplacementField` maps fixed pixel-index `(x, y)` -> moving pixel-index `(mx, my)`;
                                // add `+ 0.5` so `sampleBilinear` / `sampledDelta` (which subtract `0.5`) hit exact `(mx, my)`.
                                let sampled = wf.sampleMovingCoord(
                                    fixedX: Double(x + cropOriginX),
                                    fixedY: Double(y + cropOriginY)
                                )
                                px = Float(sampled.x) + 0.5
                                py = Float(sampled.y) + 0.5
                            } else if let fit = affineFit,
                                      let inv = fit.inverseTransform(
                                        fixedX: Double(x + cropOriginX),
                                        fixedY: Double(y + cropOriginY)
                                      ) {
                                px = Float(inv.x) + 0.5
                                py = Float(inv.y) + 0.5
                            } else {
                                px = nRow0.x * gx + nRow0.y * gy + nRow0.z
                                py = nRow1.x * gx + nRow1.y * gy + nRow1.z
                                let pw = nRow2.x * gx + nRow2.y * gy + nRow2.z
                                if abs(pw) > 1e-6 && abs(pw - 1.0) > 1e-6 { px /= pw; py /= pw }
                            }
                            if !partnerIsFullUnCropped {
                                px -= cropOX
                                py -= cropOY
                            }

                            switch pSpec.mode {
                            case .wipe(let pos):
                                let wipeX = Int((Double(width) * min(max(pos, 0.0), 1.0)).rounded())
                                if x < wipeX {
                                    rgb = evaluatePartnerComposite(
                                        layers: partnerLayers, invCount: partnerInvCount,
                                        x: px, y: py, isIdentityNudge: isIdentityNudge, pixelIndex: i
                                    )
                                } else {
                                    let res = evaluateComposite(layers: layers, at: i, invCount: invCount)
                                    rgb = res.rgb
                                    clipW = res.clipW
                                }
                                let dxWipe = abs(x - wipeX)
                                if dxWipe == 0 {
                                    rgb = rgb * 0.08 + SIMD3(repeating: 0.92)
                                } else if dxWipe == 1 {
                                    rgb = rgb * 0.65
                                }

                            case .anaglyph:
                                suppressClip = true
                                let curRGB = evaluateComposite(layers: layers, at: i, invCount: invCount).rgb
                                let parRGB = evaluatePartnerComposite(
                                    layers: partnerLayers, invCount: partnerInvCount,
                                    x: px, y: py, isIdentityNudge: isIdentityNudge, pixelIndex: i
                                )
                                let lumCur = min(1, max(0, max(curRGB.x, max(curRGB.y, curRGB.z))))
                                let lumPar = min(1, max(0, max(parRGB.x, max(parRGB.y, parRGB.z))))
                                rgb = SIMD3(lumPar, lumCur, max(lumCur, lumPar))

                            case .partnerOverlay(let alpha):
                                let res = evaluateComposite(layers: layers, at: i, invCount: invCount)
                                clipW = res.clipW
                                let parRGB = evaluatePartnerComposite(
                                    layers: partnerLayers, invCount: partnerInvCount,
                                    x: px, y: py, isIdentityNudge: isIdentityNudge, pixelIndex: i
                                )
                                let clampedAlpha = min(1.0, max(0.0, alpha))
                                rgb = simd_clamp(res.rgb + parRGB * clampedAlpha, .zero, SIMD3(repeating: 1))

                            case .difference(let gain):
                                suppressClip = true
                                let effGain: Float = (gain.isFinite && gain > 0) ? gain : 0.5
                                var best: Float = 0
                                if !differencePairs.isEmpty {
                                    for pair in differencePairs {
                                        let delta: Double?
                                        if isIdentityNudge && pair.parWidth == width && pair.parHeight == height {
                                            delta = pair.directDelta(at: i)
                                        } else {
                                            delta = pair.sampledDelta(at: i, parX: px, parY: py)
                                        }
                                        if let delta {
                                            let d = Float(delta) * effGain
                                            if abs(d) > abs(best) { best = d }
                                        }
                                    }
                                }
                                let mag = min(1, abs(best))
                                rgb = obsidianBG * (1 - mag) + (best < 0 ? negCol : posCol) * mag

                            case .blinkPartner:
                                suppressClip = true
                                rgb = evaluatePartnerComposite(
                                    layers: partnerLayers, invCount: partnerInvCount,
                                    x: px, y: py, isIdentityNudge: isIdentityNudge, pixelIndex: i
                                )
                            }
                        } else {
                            let res = evaluateComposite(layers: layers, at: i, invCount: invCount)
                            rgb = res.rgb
                            clipW = res.clipW
                        }

                        // Apply multi-layer or legacy single-layer segmentation masks
                        if !validCustomMaskLayers.isEmpty {
                            rgb = applyMaskLayers(rgb, at: i, width: width, layers: validCustomMaskLayers)
                        } else if let lm32 = legacyMask32 {
                            let lp = labelPixel32(lm32.labels, at: i, width: width, over: rgb)
                            rgb = SIMD3(Float(lp.x) / 255.0, Float(lp.y) / 255.0, Float(lp.z) / 255.0)
                        } else if let lm = legacyMaskPlane {
                            let lp = labelPixel(lm.pixels, at: i, width: width, over: rgb)
                            rgb = SIMD3(Float(lp.x) / 255.0, Float(lp.y) / 255.0, Float(lp.z) / 255.0)
                        }

                        // Apply live threshold overlay if enabled
                        if let th = thresholdOverlay, let tPlane = thresholdPlane {
                            rgb = applyThresholdOverlay(
                                rgb, at: i, x: x, y: y, width: width, height: height,
                                plane: tPlane, spec: th, roiClip: thresholdROIClip
                            )
                        }

                        // Clipping overlay (matches Metal's priority)
                        if showClipOverlay && !suppressClip && clipW >= 500 {
                            output[i] = SIMD4(255, 20, 184, 255)   // true 65535 sensor saturation
                        } else if showClipOverlay && !suppressClip && clipW >= 5 {
                            output[i] = SIMD4(255, 61, 26, 255)    // display white-clipped (>= W)
                        } else if showClipOverlay && !suppressClip && crushableCount > 0 && clipW <= Float(-crushableCount) + 0.5 {
                            output[i] = SIMD4(26, 112, 255, 255)   // display black-crushed (<= B)
                        } else {
                            let clamped = simd_clamp(rgb, .zero, SIMD3(repeating: 1))
                            output[i] = SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
                        }
                    }
                }
            }
        }
        if showStitchSeams, let overlay = bundle.stitchOverlay, !overlay.seams.isEmpty {
            drawStitchSeams(overlay, width: width, height: height, data: &data)
        }
        if showScaleBar, let spec = computeAdaptiveScaleBar(
            viewportWidthPx: Double(width),
            scalePxPerImagePx: 1.0,
            physicalSizeXUm: bundle.physicalSizeXUm
        ) {
            try drawScaleBar(
                spec,
                width: width,
                height: height,
                data: &data,
                labelSize: labelSize,
                invertedLightBackground: isPureInvertedGray(bundle: bundle)
            )
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw FieldglassError.exportFailed("Could not create the composite image.")
        }
        return image
    }

    // MARK: - Scientifically Accurate Adaptive Scale Bar

    /// Full `1-2-5 × 10^k` scientific scale-bar ladder from `50 nm` (`0.05 µm`) to `100 mm` (`100,000 µm`).
    /// Never silently clamps `lengthDisplayPixels` without updating the label; adapts minimum pixel width on small crops.
    public static func computeAdaptiveScaleBar(
        viewportWidthPx: Double,
        scalePxPerImagePx: Double,
        physicalSizeXUm: Double?,
        maxFraction: Double = 0.24
    ) -> ScaleBarSpec? {
        guard let umPerPx = physicalSizeXUm,
              umPerPx.isFinite, umPerPx > 0,
              viewportWidthPx.isFinite, viewportWidthPx > 0,
              scalePxPerImagePx.isFinite, scalePxPerImagePx > 0 else { return nil }

        let ladderUm: [Double] = [
            0.05, 0.1, 0.2, 0.5,
            1, 2, 5, 10, 20, 50, 100, 200, 500,
            1_000, 2_000, 5_000, 10_000, 20_000, 50_000, 100_000
        ]
        let adaptiveMinPx = max(12.0, min(32.0, viewportWidthPx * 0.10))
        let maxDisplayPx = max(adaptiveMinPx, viewportWidthPx * min(max(maxFraction, 0.08), 0.45))
        let hardMaxPx = viewportWidthPx * 0.44

        var chosen = ladderUm.last { um in
            let px = (um / umPerPx) * scalePxPerImagePx
            return px <= maxDisplayPx && px >= adaptiveMinPx
        }
        if chosen == nil {
            chosen = ladderUm.first { um in
                let px = (um / umPerPx) * scalePxPerImagePx
                return px >= adaptiveMinPx && px <= hardMaxPx
            }
        }
        if chosen == nil {
            chosen = ladderUm.last { um in
                let px = (um / umPerPx) * scalePxPerImagePx
                return px <= hardMaxPx && px >= 6.0
            }
        }
        guard let um = chosen else { return nil }
        let imgPx = um / umPerPx
        let dispPx = imgPx * scalePxPerImagePx

        let label: String
        if um >= 1000.0 {
            let mm = um / 1000.0
            label = abs(mm - mm.rounded()) < 1e-6 ? "\(Int(mm.rounded())) mm" : String(format: "%.1f mm", mm)
        } else if um < 1.0 {
            let nm = (um * 1000.0).rounded()
            label = "\(Int(nm)) nm"
        } else {
            label = "\(Int(um.rounded())) µm"
        }
        return ScaleBarSpec(lengthUm: um, lengthImagePixels: imgPx, lengthDisplayPixels: dispPx, label: label)
    }

    static func scaleBarEdgeMargin(for rect: CGRect) -> CGFloat {
        let minEdge = min(rect.width, rect.height)
        if minEdge < 100 {
            return max(6.0, (minEdge * 0.06).rounded())
        }
        return CGFloat(max(12, min(48, Int((Double(minEdge) * 0.032).rounded()))))
    }

    private struct ScaleBarLayoutGeometry {
        let spec: ScaleBarSpec
        let barRect: CGRect
        let labelLine: CTLine?
        let labelOrigin: CGPoint
        let labelRect: CGRect?
        let pillRect: CGRect
        let metrics: ExportOverlayMetrics
    }

    private static func layoutScaleBar(
        spec rawSpec: ScaleBarSpec,
        in rect: CGRect,
        scalePxPerImagePx: Double? = nil,
        physicalSizeXUm: Double? = nil,
        corner: ExportScaleBarCorner,
        showLabel: Bool,
        labelSize: ExportLabelSize
    ) -> ScaleBarLayoutGeometry {
        let m = ExportOverlayMetrics(width: rect.width, height: rect.height, labelSize: labelSize)
        let margin = scaleBarEdgeMargin(for: rect)
        let availW = max(16.0, rect.width - margin * 2.0)

        // Never silently clamp bar length without changing its label! Recompute a smaller clean step if needed.
        var spec = rawSpec
        if spec.lengthDisplayPixels > Double(availW),
           let sp = scalePxPerImagePx, let um = physicalSizeXUm,
           let smaller = computeAdaptiveScaleBar(
               viewportWidthPx: Double(rect.width),
               scalePxPerImagePx: sp,
               physicalSizeXUm: um,
               maxFraction: Double(availW / max(1, rect.width))
           ) {
            spec = smaller
        }

        let length = CGFloat(spec.lengthDisplayPixels).rounded()
        let thickness = m.barThickness
        let size = m.scaleBarFont
        let isTop = (corner == .topLeft || corner == .topRight)
        let isLeft = (corner == .bottomLeft || corner == .topLeft)

        let rawBarX: CGFloat = isLeft ? (rect.minX + margin) : (rect.maxX - margin - length)
        let barX = max(rect.minX + margin, min(rawBarX, rect.maxX - margin - length))
        // CGContext origin is bottom-left!
        // For top corners, place bar cleanly at top margin and label BELOW the bar so top margins match optically.
        let barY: CGFloat = isTop ? (rect.maxY - margin - thickness) : (rect.minY + margin)
        let bar = CGRect(
            x: barX.rounded(),
            y: max(rect.minY + 2, min(barY.rounded(), rect.maxY - thickness - 2)),
            width: length,
            height: thickness
        )

        var labelLine: CTLine?
        var labelOrigin: CGPoint = .zero
        var labelRect: CGRect?
        var contentRect = bar

        if showLabel {
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
            let label = NSAttributedString(string: spec.label, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
            ])
            let line = CTLineCreateWithAttributedString(label)
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            let labelWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))

            // If label is wider than the bar, align flush with the bar's outer edge instead of overflowing off the border.
            let rawLabelX: CGFloat
            if labelWidth > length {
                rawLabelX = isLeft ? bar.minX : (bar.maxX - labelWidth)
            } else {
                rawLabelX = bar.midX - labelWidth * 0.5
            }
            let clampedLabelX = max(rect.minX + margin, min(rawLabelX, rect.maxX - margin - labelWidth))
            let gap = max(3.0, (size * 0.36).rounded())
            let rawBaselineY: CGFloat = isTop
                ? (bar.minY - gap - ascent)
                : (bar.maxY + gap + descent)
            let clampedBaselineY = max(rect.minY + margin + descent, min(rawBaselineY, rect.maxY - margin - ascent))
            let baseline = CGPoint(x: clampedLabelX.rounded(), y: clampedBaselineY.rounded())
            let lRect = CGRect(
                x: baseline.x,
                y: (baseline.y - descent).rounded(),
                width: labelWidth.rounded(.up),
                height: (ascent + descent).rounded(.up)
            )
            labelLine = line
            labelOrigin = baseline
            labelRect = lRect
            contentRect = contentRect.union(lRect)
        }

        let pillPadX = min(max(4.0, (margin * 0.45).rounded()), max(5.0, (size * 0.54).rounded()))
        let pillPadY = min(max(3.0, (margin * 0.35).rounded()), max(4.0, (size * 0.38).rounded()))
        let minOuter = max(3.0, min(6.0, (margin * 0.45).rounded()))
        let safeBounds = rect.insetBy(dx: minOuter, dy: minOuter)
        let rawPill = contentRect.insetBy(dx: -pillPadX, dy: -pillPadY)
        let intersected = rawPill.intersection(safeBounds)
        let clampedPill = (safeBounds.isNull || safeBounds.isEmpty || intersected.isNull) ? rawPill : intersected
        let pillRect = CGRect(
            x: clampedPill.minX.rounded(),
            y: clampedPill.minY.rounded(),
            width: clampedPill.width.rounded(),
            height: clampedPill.height.rounded()
        )

        return ScaleBarLayoutGeometry(
            spec: spec,
            barRect: bar,
            labelLine: labelLine,
            labelOrigin: labelOrigin,
            labelRect: labelRect,
            pillRect: pillRect,
            metrics: m
        )
    }

    static func measureScaleBarRect(
        _ spec: ScaleBarSpec,
        in rect: CGRect,
        corner: ExportScaleBarCorner,
        showLabel: Bool,
        labelSize: ExportLabelSize = .standard
    ) -> CGRect {
        layoutScaleBar(
            spec: spec,
            in: rect,
            corner: corner,
            showLabel: showLabel,
            labelSize: labelSize
        ).pillRect
    }

    static func isPureInvertedGray(bundle: ChannelBundle, singleChannel: LoadedChannel? = nil) -> Bool {
        guard !bundle.isLabelMask && !bundle.isStandardRGB else { return false }
        let active: [LoadedChannel]
        if let single = singleChannel {
            active = [single]
        } else {
            active = bundle.channels.filter(\.display.isVisible)
        }
        guard !active.isEmpty else { return false }
        return active.allSatisfy { ch in
            FijiLUTLibrary.lookup(name: ch.display.customLUTName, path: ch.display.customLUTPath) == nil
                && ch.display.lut == .invertedGray
        }
    }

    @discardableResult
    static func drawScaleBar(
        ctx: CGContext,
        spec rawSpec: ScaleBarSpec,
        in rect: CGRect,
        scalePxPerImagePx: Double? = nil,
        physicalSizeXUm: Double? = nil,
        corner: ExportScaleBarCorner = .bottomRight,
        showLabel: Bool = true,
        labelSize: ExportLabelSize = .standard,
        invertedLightBackground: Bool = false
    ) -> CGRect {
        let geom = layoutScaleBar(
            spec: rawSpec,
            in: rect,
            scalePxPerImagePx: scalePxPerImagePx,
            physicalSizeXUm: physicalSizeXUm,
            corner: corner,
            showLabel: showLabel,
            labelSize: labelSize
        )
        let m = geom.metrics
        let bar = geom.barRect
        let pill = geom.pillRect
        let fgColor = invertedLightBackground ? CGColor(gray: 0.04, alpha: 1) : CGColor(gray: 1, alpha: 1)
        let haloColor = invertedLightBackground ? CGColor(gray: 1, alpha: 0.88) : CGColor(gray: 0, alpha: 0.82)

        ctx.saveGState()

        // Publication-clean translucent backing pill for guaranteed legibility over bright fluorescence or ROI borders.
        if pill.width > 4, pill.height > 4 {
            let pillCornerR = min(min(pill.width, pill.height) * 0.45, max(5.0, m.scaleBarFont * 0.45))
            let pillPath = CGPath(roundedRect: pill, cornerWidth: pillCornerR, cornerHeight: pillCornerR, transform: nil)
            if invertedLightBackground {
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.72)
                ctx.addPath(pillPath)
                ctx.fillPath()
                ctx.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.12)
            } else {
                ctx.setFillColor(red: 8.0 / 255.0, green: 10.0 / 255.0, blue: 15.0 / 255.0, alpha: 0.56)
                ctx.addPath(pillPath)
                ctx.fillPath()
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.10)
            }
            ctx.setLineWidth(0.75)
            ctx.addPath(pillPath)
            ctx.strokePath()
        }

        let radius = min(bar.height / 2.0, 2.0)
        let barPath = CGPath(roundedRect: bar, cornerWidth: radius, cornerHeight: radius, transform: nil)
        ctx.setStrokeColor(haloColor)
        ctx.setLineWidth(max(1.2, m.strokeHalo * 0.85))
        ctx.addPath(barPath)
        ctx.strokePath()
        ctx.setFillColor(fgColor)
        ctx.addPath(barPath)
        ctx.fillPath()

        if let line = geom.labelLine {
            ctx.setLineJoin(.round)
            ctx.setLineWidth(max(1.2, m.strokeHalo * 0.85))
            ctx.setStrokeColor(haloColor)
            ctx.setFillColor(fgColor)
            ctx.setTextDrawingMode(.stroke)
            ctx.textPosition = geom.labelOrigin
            CTLineDraw(line, ctx)
            ctx.setTextDrawingMode(.fill)
            ctx.textPosition = geom.labelOrigin
            CTLineDraw(line, ctx)
        }

        ctx.restoreGState()
        return pill
    }

    static func drawScaleBar(
        _ spec: ScaleBarSpec,
        width: Int,
        height: Int,
        data: inout Data,
        corner: ExportScaleBarCorner = .bottomRight,
        showLabel: Bool = true,
        labelSize: ExportLabelSize = .standard,
        invertedLightBackground: Bool = false
    ) throws {
        try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not create the scale bar bitmap.") }
            drawScaleBar(
                ctx: context,
                spec: spec,
                in: CGRect(x: 0, y: 0, width: width, height: height),
                corner: corner,
                showLabel: showLabel,
                labelSize: labelSize,
                invertedLightBackground: invertedLightBackground
            )
        }
    }

    public static func exportPNG(
        bundle: ChannelBundle,
        to outputURL: URL,
        showRaw: Bool = false,
        showClipOverlay: Bool = false,
        showMasks: Bool = false,
        showScaleBar: Bool = false,
        showStitchSeams: Bool = false
    ) throws {
        let image = try renderCGImage(
            bundle: bundle, showRaw: showRaw, showClipOverlay: showClipOverlay,
            showMasks: showMasks, showScaleBar: showScaleBar, showStitchSeams: showStitchSeams
        )
        try writePNG(image: image, to: outputURL)
    }

    /// Publication-ready multi-panel Split-Channel Grid (each channel individually + final Composite tile).
    public static func renderSplitGridCGImage(
        bundle: ChannelBundle,
        showRaw: Bool = false,
        showClipOverlay: Bool = false,
        showMasks: Bool = false,
        showScaleBar: Bool = false
    ) throws -> CGImage {
        guard bundle.channels.count >= 2, !bundle.isLabelMask else {
            return try renderCGImage(bundle: bundle, showRaw: showRaw, showClipOverlay: showClipOverlay,
                                     showMasks: showMasks, showScaleBar: showScaleBar)
        }
        let tileCount = bundle.channels.count + 1
        let cols = tileCount <= 3 ? tileCount : (tileCount <= 4 ? 2 : (tileCount <= 6 ? 3 : 4))
        let rows = (tileCount + cols - 1) / cols
        let gap = max(4, bundle.width / 200)
        let tileW = bundle.width
        let tileH = bundle.height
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
            let tileImg = try renderCGImage(
                bundle: tileBundle, showRaw: showRaw, showClipOverlay: showClipOverlay,
                showMasks: isComposite && showMasks, showScaleBar: isComposite && showScaleBar
            )
            let col = tileIndex % cols
            let rowFromTop = tileIndex / cols
            let rowFromBottom = (rows - 1) - rowFromTop
            let rect = CGRect(x: col * (tileW + gap), y: rowFromBottom * (tileH + gap), width: tileW, height: tileH)
            ctx.draw(tileImg, in: rect)

            let title = isComposite ? "Composite" : bundle.channels[tileIndex].label
            let tint = isComposite ? ChannelTint.gray : bundle.channels[tileIndex].display.tint
            let disp: ChannelDisplaySettings? = isComposite ? nil : bundle.channels[tileIndex].display
            drawTileBadge(ctx, in: rect, title: title, tint: tint, isComposite: isComposite, display: disp)
        }
        guard let out = ctx.makeImage() else {
            throw FieldglassError.exportFailed("Could not finalize split-grid image.")
        }
        return out
    }

    public static func exportSplitGridPNG(
        bundle: ChannelBundle,
        to outputURL: URL,
        showRaw: Bool = false,
        showClipOverlay: Bool = false,
        showMasks: Bool = false,
        showScaleBar: Bool = false
    ) throws {
        let image = try renderSplitGridCGImage(
            bundle: bundle, showRaw: showRaw, showClipOverlay: showClipOverlay,
            showMasks: showMasks, showScaleBar: showScaleBar
        )
        try writePNG(image: image, to: outputURL)
    }

    /// Matches a visible primary channel to its partner channel index for difference/residual rendering.
    /// Shared by BOTH `HeadlessExporter` and the Metal GPU residual shader so on-screen residual and
    /// exported residual are bit-for-bit scientifically consistent.
    /// When `ch.wavelengthNm` is set, requires an exact wavelength match whenever the partner carries
    /// any wavelength metadata (never falls back by index to subtract mismatched fluorophores).
    public static func matchingDifferencePartnerChannelIndex(
        for ch: LoadedChannel,
        at index: Int,
        in partner: ChannelBundle
    ) -> Int? {
        if let nm = ch.wavelengthNm {
            if let exactIdx = partner.channels.firstIndex(where: { $0.wavelengthNm == nm }) {
                return exactIdx
            }
            if partner.channels.contains(where: { $0.wavelengthNm != nil }) {
                return nil
            }
            return partner.channels.indices.contains(index) ? index : nil
        }
        guard partner.channels.indices.contains(index) else { return nil }
        return index
    }

    private static func matchingDifferencePartnerChannel(
        for ch: LoadedChannel,
        at index: Int,
        in partner: ChannelBundle
    ) -> LoadedChannel? {
        guard let idx = matchingDifferencePartnerChannelIndex(for: ch, at: index, in: partner) else {
            return nil
        }
        return partner.channels[idx]
    }

    /// Computes the exact physical residual normalization parameters `(curScale, curOffset, parScale, parOffset, invRange)`
    /// shared by both `HeadlessExporter.DifferencePair` and the Metal GPU residual shader.
    public static func residualCalibrationParams(
        curPlane: TIFFPlane,
        curDisplay: ChannelDisplaySettings,
        parPlane: TIFFPlane,
        parDisplay: ChannelDisplaySettings
    ) -> (curScale: Double, curOffset: Double, parScale: Double, parOffset: Double, invRange: Double) {
        let cCal = curPlane.intensityCalibration
        let pCal = parPlane.intensityCalibration
        let calibrated = cCal != pCal
            || !cCal.isIdentity
            || !pCal.isIdentity
            || curPlane.metadata.isFloat32Source
            || parPlane.metadata.isFloat32Source
            || curPlane.metadata.isSignedInt16Source
            || parPlane.metadata.isSignedInt16Source
        if calibrated {
            let cSpan = abs(
                cCal.physicalValue(forUInt16: curDisplay.whitePoint)
                    - cCal.physicalValue(forUInt16: curDisplay.blackPoint)
            )
            let pSpan = abs(
                pCal.physicalValue(forUInt16: parDisplay.whitePoint)
                    - pCal.physicalValue(forUInt16: parDisplay.blackPoint)
            )
            let cFull = abs(
                cCal.physicalValue(forUInt16: 65535)
                    - cCal.physicalValue(forUInt16: 0)
            )
            let pFull = abs(
                pCal.physicalValue(forUInt16: 65535)
                    - pCal.physicalValue(forUInt16: 0)
            )
            let range: Double
            if cSpan > 1e-12 {
                range = cSpan
            } else if pSpan > 1e-12 {
                range = pSpan
            } else if cFull > 1e-12 {
                range = cFull
            } else if pFull > 1e-12 {
                range = pFull
            } else {
                let mag = max(abs(cCal.offset), abs(pCal.offset))
                range = mag > 1e-12 ? mag : 1.0
            }
            return (cCal.scale, cCal.offset, pCal.scale, pCal.offset, 1.0 / range)
        } else {
            let range = max(1.0, Double(curDisplay.whitePoint) - Double(curDisplay.blackPoint))
            return (1.0, 0.0, 1.0, 0.0, 1.0 / range)
        }
    }

    /// Signed residual QC image (`current - partner`) in diverging blue (−removed) / obsidian (0) / amber-red (+amplified).
    public static func renderStageDifferenceCGImage(
        current: ChannelBundle,
        partner: ChannelBundle,
        gain: Float = 3.0,
        showScaleBar: Bool = false
    ) throws -> CGImage {
        let width = current.width, height = current.height
        guard width == partner.width, height == partner.height, width > 0, height > 0 else {
            throw FieldglassError.dimensionMismatch(
                expectedWidth: width, expectedHeight: height,
                actualWidth: partner.width, actualHeight: partner.height, fileName: partner.title
            )
        }
        let count = width * height
        let pairs: [DifferencePair] = current.channels.enumerated().compactMap { i, ch in
            guard ch.display.isVisible else { return nil }
            let partnerCh = matchingDifferencePartnerChannel(for: ch, at: i, in: partner)
            guard let partnerCh, partnerCh.plane.pixels.count == count, ch.plane.pixels.count == count else { return nil }
            return DifferencePair(curPlane: ch.plane, curDisplay: ch.display, parPlane: partnerCh.plane, parDisplay: partnerCh.display)
        }
        guard !pairs.isEmpty else {
            throw FieldglassError.exportFailed("No matching visible channels to compare.")
        }

        var data = Data(count: count * 4)
        let effectiveGain: Float = (gain.isFinite && gain > 0) ? gain : 0.5
        data.withUnsafeMutableBytes { bytes in
            nonisolated(unsafe) let output = bytes.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            let chunk = 4096
            let blocks = (count + chunk - 1) / chunk
            let workers = min(ProcessInfo.processInfo.activeProcessorCount, blocks)
            let bg = obsidianBG
            let neg = SIMD3<Float>(0.12, 0.56, 1.00)
            let pos = SIMD3<Float>(1.00, 0.34, 0.14)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for block in (worker * blocks / workers)..<((worker + 1) * blocks / workers) {
                    let start = block * chunk
                    let end = min(start + chunk, count)
                    for idx in start..<end {
                        var best: Float = 0
                        for pair in pairs {
                            let d = Float(pair.directDelta(at: idx)) * effectiveGain
                            if abs(d) > abs(best) { best = d }
                        }
                        let mag = min(1, abs(best))
                        let rgb = bg * (1 - mag) + (best < 0 ? neg : pos) * mag
                        let clamped = simd_clamp(rgb, .zero, SIMD3(repeating: 1))
                        output[idx] = SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
                    }
                }
            }
        }
        if showScaleBar, let spec = computeAdaptiveScaleBar(
            viewportWidthPx: Double(width), scalePxPerImagePx: 1.0, physicalSizeXUm: current.physicalSizeXUm
        ) {
            try drawScaleBar(spec, width: width, height: height, data: &data)
        }
        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw FieldglassError.exportFailed("Could not create difference image.")
        }
        return image
    }

    public static func exportStageDifferencePNG(
        current: ChannelBundle,
        partner: ChannelBundle,
        to outputURL: URL,
        gain: Float = 3.0,
        showScaleBar: Bool = false
    ) throws {
        let image = try renderStageDifferenceCGImage(current: current, partner: partner, gain: gain, showScaleBar: showScaleBar)
        try writePNG(image: image, to: outputURL)
    }

    static func drawStitchSeams(
        ctx: CGContext,
        overlay: DIPSStitchOverlay,
        fullWidth: Int,
        fullHeight: Int,
        cropOrigin: CGPoint,
        pxScale: Double,
        canvasRect: CGRect,
        labelSize: ExportLabelSize = .standard
    ) {
        guard fullWidth > 0, fullHeight > 0 else { return }
        let s = CGFloat(pxScale)
        let fw = Double(fullWidth)
        let fh = Double(fullHeight)
        let m = ExportOverlayMetrics(width: canvasRect.width, height: canvasRect.height, labelSize: labelSize)
        let lineWidth = max(1.6, min(5.0, canvasRect.width / 620.0))
        let fontSize = min(24.0, max(9.5, (m.badgeFont * 0.78).rounded()))
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        let tileFont = CTFontCreateWithName("Menlo-Bold" as CFString, max(9.0, (fontSize * 0.85).rounded()), nil)

        func mapPoint(nx: Double, ny: Double) -> CGPoint {
            let ix = nx * fw - Double(cropOrigin.x)
            let iy = ny * fh - Double(cropOrigin.y)
            return CGPoint(
                x: canvasRect.minX + CGFloat(ix) * s,
                y: canvasRect.maxY - CGFloat(iy) * s
            )
        }

        func mapNormRect(nx: Double, ny: Double, nw: Double, nh: Double) -> CGRect {
            let x = canvasRect.minX + CGFloat(nx * fw - Double(cropOrigin.x)) * s
            let w = CGFloat(nw * fw) * s
            let h = CGFloat(nh * fh) * s
            let y = canvasRect.maxY - CGFloat((ny + nh) * fh - Double(cropOrigin.y)) * s
            return CGRect(x: x, y: y, width: w, height: h)
        }

        ctx.saveGState()
        ctx.clip(to: canvasRect)

        // 1. Subtle tile footprints & F0..Fn corner tags
        for tile in overlay.tiles {
            let rect = mapNormRect(nx: tile.normX, ny: tile.normY, nw: tile.normW, nh: tile.normH)
            guard rect.intersects(canvasRect) else { continue }
            ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.22)
            ctx.setLineWidth(max(1.0, lineWidth * 0.45))
            ctx.stroke(rect)

            let tag = "F\(tile.id)"
            let attr = NSAttributedString(string: tag, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): tileFont,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.92, alpha: 0.9)
            ])
            let ctLine = CTLineCreateWithAttributedString(attr)
            let tw = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            let pad: CGFloat = 5
            let badge = CGRect(x: rect.minX + 10, y: rect.maxY - fontSize * 1.25 - 10, width: tw + pad * 2, height: fontSize * 1.25)
            if badge.intersects(canvasRect) {
                ctx.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 0.72)
                ctx.addPath(CGPath(roundedRect: badge, cornerWidth: 4, cornerHeight: 4, transform: nil))
                ctx.fillPath()
                ctx.textPosition = CGPoint(x: badge.minX + pad, y: badge.minY + fontSize * 0.24)
                CTLineDraw(ctLine, ctx)
            }
        }

        // 2. Exact pixel overlap corridors (tileA ∩ tileB)
        for seam in overlay.seams where seam.hasOverlapRect {
            let ovRect = mapNormRect(nx: seam.overlapX, ny: seam.overlapY, nw: seam.overlapW, nh: seam.overlapH)
            guard ovRect.intersects(canvasRect) else { continue }
            let (r, g, b): (CGFloat, CGFloat, CGFloat) = switch seam.qualityBucket {
            case "excellent": (0.20, 0.86, 0.52)
            case "good":      (0.98, 0.78, 0.22)
            case "fair":      (1.00, 0.54, 0.16)
            default:          (1.00, 0.24, 0.16)
            }
            ctx.setFillColor(red: r, green: g, blue: b, alpha: 0.14)
            ctx.fill(ovRect)
            ctx.saveGState()
            ctx.setStrokeColor(red: r, green: g, blue: b, alpha: 0.55)
            ctx.setLineWidth(max(1.0, lineWidth * 0.55))
            ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.stroke(ovRect)
            ctx.restoreGState()
        }

        // 3. Blend centerlines & confidence/residual pills
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        for seam in overlay.seams {
            let p1 = mapPoint(nx: seam.x1, ny: seam.y1)
            let p2 = mapPoint(nx: seam.x2, ny: seam.y2)
            let segBounds = CGRect(
                x: min(p1.x, p2.x) - lineWidth,
                y: min(p1.y, p2.y) - lineWidth,
                width: abs(p2.x - p1.x) + lineWidth * 2,
                height: abs(p2.y - p1.y) + lineWidth * 2
            )
            guard segBounds.intersects(canvasRect) else { continue }
            let color: CGColor = switch seam.qualityBucket {
            case "excellent": CGColor(red: 0.20, green: 0.86, blue: 0.52, alpha: 0.92)
            case "good":      CGColor(red: 0.98, green: 0.78, blue: 0.22, alpha: 0.92)
            case "fair":      CGColor(red: 1.00, green: 0.54, blue: 0.16, alpha: 0.95)
            default:          CGColor(red: 1.00, green: 0.24, blue: 0.16, alpha: 0.98)
            }
            ctx.setStrokeColor(color)
            ctx.move(to: p1)
            ctx.addLine(to: p2)
            ctx.strokePath()

            // Anchor label pill on the visible portion of the seam inside canvasRect
            let clampedP1 = CGPoint(x: min(max(p1.x, canvasRect.minX), canvasRect.maxX), y: min(max(p1.y, canvasRect.minY), canvasRect.maxY))
            let clampedP2 = CGPoint(x: min(max(p2.x, canvasRect.minX), canvasRect.maxX), y: min(max(p2.y, canvasRect.minY), canvasRect.maxY))
            let mid = CGPoint(x: (clampedP1.x + clampedP2.x) * 0.5, y: (clampedP1.y + clampedP2.y) * 0.5)
            let label = String(format: "%.2f · Δ%.1fpx", seam.confidence, seam.residualPx)
            let attr = NSAttributedString(string: label, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
            ])
            let ctLine = CTLineCreateWithAttributedString(attr)
            let tw = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
            let pillW = tw + 12
            let pillH = fontSize * 1.4
            let pillX = max(canvasRect.minX + 4, min(mid.x - pillW * 0.5, canvasRect.maxX - pillW - 4))
            let pillY = max(canvasRect.minY + 4, min(mid.y - pillH * 0.5, canvasRect.maxY - pillH - 4))
            let pill = CGRect(x: pillX.rounded(), y: pillY.rounded(), width: pillW.rounded(), height: pillH.rounded())
            ctx.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 0.85)
            ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 5, cornerHeight: 5, transform: nil))
            ctx.fillPath()
            ctx.textPosition = CGPoint(x: pill.minX + 6, y: pill.minY + fontSize * 0.25)
            CTLineDraw(ctLine, ctx)
        }
        ctx.restoreGState()
    }

    static func drawStitchSeams(_ overlay: DIPSStitchOverlay, width: Int, height: Int, data: inout Data) {
        data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return }
            drawStitchSeams(
                ctx: ctx,
                overlay: overlay,
                fullWidth: width,
                fullHeight: height,
                cropOrigin: .zero,
                pxScale: 1.0,
                canvasRect: CGRect(x: 0, y: 0, width: width, height: height),
                labelSize: .standard
            )
        }
    }

    /// Draws a mini rounded gradient bar using sampled RGB stops (for scientific/Fiji LUTs in legends & badges).
    static func drawMiniGradientSwatch(
        _ ctx: CGContext,
        in rect: CGRect,
        stops: [(r: CGFloat, g: CGFloat, b: CGFloat)]
    ) {
        guard stops.count >= 2, let space = CGColorSpace(name: CGColorSpace.sRGB) else { return }
        let cgColors = stops.map { CGColor(red: $0.r, green: $0.g, blue: $0.b, alpha: 1.0) } as CFArray
        let locations: [CGFloat] = (0..<stops.count).map { CGFloat($0) / CGFloat(stops.count - 1) }
        guard let gradient = CGGradient(colorsSpace: space, colors: cgColors, locations: locations) else { return }
        ctx.saveGState()
        let r = min(rect.height * 0.35, 3.0)
        let path = CGPath(roundedRect: rect, cornerWidth: r, cornerHeight: r, transform: nil)
        ctx.addPath(path)
        ctx.clip()
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.minX, y: rect.midY),
            end: CGPoint(x: rect.maxX, y: rect.midY),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()
        ctx.saveGState()
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.32)
        ctx.setLineWidth(0.75)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
    }

    @discardableResult
    static func drawTileBadge(
        _ ctx: CGContext,
        in rect: CGRect,
        title: String,
        tint: ChannelTint,
        isComposite: Bool,
        display: ChannelDisplaySettings? = nil,
        labelSize: ExportLabelSize = .standard
    ) -> CGRect {
        let m = ExportOverlayMetrics(width: rect.width, height: rect.height, labelSize: labelSize)
        var fontSize = m.badgeFont
        let margin = m.margin
        let maxPillW = max(32.0, rect.width - margin * 2.0)

        let useGrad = (!isComposite && (display?.usesGradientLUT ?? false))
        let swatchW: CGFloat = isComposite ? 0 : (useGrad ? (fontSize * 1.45) : (fontSize * 0.62))
        let swatchGap: CGFloat = isComposite ? 0 : (fontSize * 0.36)
        let padX = max(5.0, (fontSize * 0.50).rounded())

        func makeLine(_ sz: CGFloat) -> (CTLine, CGFloat, CGFloat, CGFloat) {
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, sz, nil)
            let attr = NSAttributedString(string: title, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1)
            ])
            let line = CTLineCreateWithAttributedString(attr)
            var asc: CGFloat = 0, desc: CGFloat = 0
            let w = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
            return (line, w, asc, desc)
        }

        var (line, textW, asc, desc) = makeLine(fontSize)
        let maxTextW = max(12.0, maxPillW - padX * 2.0 - swatchW - swatchGap)
        if textW > maxTextW {
            let shrunk = max(8.0, fontSize * max(0.74, maxTextW / max(1, textW)))
            fontSize = shrunk
            (line, textW, asc, desc) = makeLine(fontSize)
            if textW > maxTextW {
                let truncFont = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
                let ellipsis = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): truncFont,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1)
                ]))
                if let truncated = CTLineCreateTruncatedLine(line, Double(maxTextW), .end, ellipsis) {
                    line = truncated
                    textW = CGFloat(CTLineGetTypographicBounds(line, &asc, &desc, nil))
                }
            }
        }

        let pillW = min(maxPillW, (textW + swatchW + swatchGap + padX * 2.0).rounded())
        let pillH = max((fontSize * 1.62).rounded(), (asc + desc + fontSize * 0.56).rounded())
        let pill = CGRect(
            x: (rect.minX + margin).rounded(),
            y: (rect.maxY - pillH - margin).rounded(),
            width: pillW,
            height: pillH
        )

        ctx.saveGState()
        let cornerR = min(pillH * 0.42, max(6.0, fontSize * 0.45))
        let pillPath = CGPath(roundedRect: pill, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)
        ctx.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 0.80)
        ctx.addPath(pillPath)
        ctx.fillPath()
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.16)
        ctx.setLineWidth(max(0.8, fontSize * 0.05))
        ctx.addPath(pillPath)
        ctx.strokePath()

        ctx.addPath(pillPath)
        ctx.clip()

        if !isComposite {
            if useGrad, let disp = display {
                let barH = max(4.0, (fontSize * 0.48).rounded())
                let barRect = CGRect(x: pill.minX + padX, y: pill.midY - barH * 0.5, width: swatchW, height: barH)
                drawMiniGradientSwatch(ctx, in: barRect, stops: disp.gradientStopsRGB(count: 8))
            } else {
                let rgb = display?.representativeRGB() ?? (CGFloat(tint.r), CGFloat(tint.g), CGFloat(tint.b))
                let dotR = swatchW * 0.48
                ctx.setFillColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
                ctx.fillEllipse(in: CGRect(x: pill.minX + padX, y: pill.midY - dotR, width: dotR * 2, height: dotR * 2))
            }
        }
        let baselineY = pill.midY - (asc - desc) * 0.5
        ctx.textPosition = CGPoint(x: pill.minX + padX + swatchW + swatchGap, y: baselineY.rounded())
        CTLineDraw(line, ctx)
        ctx.restoreGState()
        return pill
    }

    /// Renders a publication-grade external `#0B0E13` header strip strictly above a figure panel or grid tile
    /// (zero pixel occlusion, freeing `.topLeft` inside the image for Channel Legend or annotations).
    static func drawExternalTileHeader(
        _ ctx: CGContext,
        in headerRect: CGRect,
        title: String,
        tint: ChannelTint,
        isComposite: Bool,
        display: ChannelDisplaySettings? = nil,
        labelSize: ExportLabelSize = .standard,
        accentDotRGB: (r: CGFloat, g: CGFloat, b: CGFloat)? = nil
    ) {
        guard headerRect.width > 4, headerRect.height > 4 else { return }
        ctx.saveGState()
        ctx.setFillColor(red: 0.0431, green: 0.0549, blue: 0.0745, alpha: 1.0)
        ctx.fill(headerRect)

        // Subtle crisp separator hairline between header strip and image pixels
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.12)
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
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1)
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
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1)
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
            } else {
                let rgb = accentDotRGB ?? display?.representativeRGB() ?? (r: CGFloat(tint.r), g: CGFloat(tint.g), b: CGFloat(tint.b))
                let dotR = max(2.5, swatchW * 0.46)
                ctx.setFillColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
                ctx.fillEllipse(in: CGRect(x: headerRect.minX + padX, y: centerY - dotR, width: dotR * 2, height: dotR * 2))
            }
        }
        let baselineY = centerY - (asc - desc) * 0.5
        ctx.textPosition = CGPoint(x: (headerRect.minX + padX + swatchW + swatchGap).rounded(), y: baselineY.rounded())
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    /// Encodes a `CGImage` as lossless PNG using adaptive compression filtering (significantly smaller than
    /// unfiltered PNGs) with calibrated print DPI metadata (`pHYs`) embedded.
    public static func encodePNGData(_ image: CGImage, dpi: Double = 300.0) -> Data? {
        let safeDPI = (dpi.isFinite && dpi > 0) ? dpi : 300.0
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImagePropertyDPIWidth: safeDPI,
            kCGImagePropertyDPIHeight: safeDPI
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    private static func writePNG(image: CGImage, to outputURL: URL, dpi: Double = 300.0) throws {
        do {
            try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw FieldglassError.exportFailed(error.localizedDescription)
        }
        guard let pngData = encodePNGData(image, dpi: dpi) else {
            throw FieldglassError.exportFailed("Could not encode \(outputURL.lastPathComponent).")
        }
        do {
            try pngData.write(to: outputURL, options: .atomic)
        } catch {
            throw FieldglassError.exportFailed(error.localizedDescription)
        }
    }
}
