import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers
import simd

public enum HeadlessExporter {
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

    static func labelPixel(_ pixels: [UInt16], at i: Int, width: Int, over base: SIMD3<Float>? = nil) -> SIMD4<UInt8> {
        let id = pixels[i]
        let color: SIMD3<Float>
        if id == 0 {
            color = base ?? .zero
        } else {
            let x = i % width
            let edge = (x > 0 && pixels[i - 1] != id) || (x + 1 < width && pixels[i + 1] != id)
                || (i >= width && pixels[i - width] != id) || (i + width < pixels.count && pixels[i + width] != id)
            let label = palette[Int(id)]
            if let base {
                let alpha: Float = edge ? 0.9 : 0.18
                color = base * (1 - alpha) + label * alpha
            } else {
                color = label * (edge ? 0.56 : 1)
            }
        }
        return SIMD4(SIMD3<UInt8>(color * 255 + 0.5), 255)
    }

    private struct Layer: Sendable {
        let pixels: [UInt16]
        let lut: [SIMD4<Float>]
        let hasBlackFloor: Bool

        init(plane: TIFFPlane, settings: ChannelDisplaySettings, overlay: Bool) {
            pixels = plane.pixels
            hasBlackFloor = settings.blackPoint > 0
            let black = Float(settings.blackPoint)
            let range = max(1, Float(settings.whitePoint) - black)
            let tint = SIMD3<Float>(settings.tint.r, settings.tint.g, settings.tint.b)
            let linear = abs(settings.gamma - 1) < 0.0001
            lut = (0...65535).map { value in
                let t = min(1, max(0, (Float(value) - black) / range))
                let g = linear ? t : pow(t, settings.gamma)
                let rgb: SIMD3<Float>
                switch settings.lut {
                case .tint: rgb = tint * g
                case .grayscale: rgb = SIMD3(repeating: g)
                case .fire: rgb = ChannelLUT.evaluateFire(g)
                case .viridis: rgb = ChannelLUT.evaluateViridis(g)
                case .cyanHot: rgb = ChannelLUT.evaluateCyanHot(g)
                case .invertedGray: rgb = SIMD3(repeating: 1 - g)
                }
                // Encode clip flags in the unused fourth lane:
                // >= 100 = hardware 65535 saturation, >= 1 = display white-clipped (>= W),
                // <= -1 = display black-crushed (<= B when B > 0).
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
    }

    public static func renderCGImage(
        bundle: ChannelBundle,
        showRaw: Bool = false,
        showClipOverlay: Bool = false,
        showMasks: Bool = false,
        showScaleBar: Bool = false,
        showStitchSeams: Bool = false
    ) throws -> CGImage {
        let width = bundle.width
        let height = bundle.height
        guard width > 0, height > 0, width <= Int.max / 4 / height else {
            throw FieldglassError.exportFailed("Invalid image dimensions.")
        }
        let count = width * height
        let labels = bundle.isLabelMask ? bundle.channels.first?.plane : (showMasks ? bundle.maskPlane : nil)
        if let labels {
            guard labels.width == width, labels.height == height, labels.pixels.count == count else {
                throw FieldglassError.exportFailed("Invalid mask dimensions.")
            }
        } else if bundle.isLabelMask {
            throw FieldglassError.exportFailed("Missing label plane.")
        }
        let layers = try (bundle.isLabelMask ? [] : bundle.channels).filter(\.display.isVisible).map { channel in
            let plane = showRaw ? (channel.rawPlane ?? channel.plane) : channel.plane
            guard plane.width == width, plane.height == height, plane.pixels.count == count else {
                throw FieldglassError.exportFailed("Invalid plane for \(channel.label).")
            }
            return Layer(plane: plane, settings: channel.display, overlay: showClipOverlay)
        }

        var data = Data(count: count * 4)
        data.withUnsafeMutableBytes { bytes in
            // Each synchronous worker owns a disjoint range, and all finish before Data leaves this scope.
            nonisolated(unsafe) let output = bytes.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            let chunk = 4096
            let blocks = (count + chunk - 1) / chunk
            let workers = min(ProcessInfo.processInfo.activeProcessorCount, blocks)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                var sums = [SIMD4<Float>](repeating: .zero, count: chunk)
                for block in (worker * blocks / workers)..<((worker + 1) * blocks / workers) {
                    let start = block * chunk
                    let length = min(chunk, count - start)
                    if bundle.isLabelMask, let labels {
                        for i in start..<(start + length) {
                            output[i] = labelPixel(labels.pixels, at: i, width: width)
                        }
                        continue
                    }
                    for i in 0..<length { sums[i] = .zero }
                    for layer in layers {
                        for i in 0..<length {
                            sums[i] += layer.lut[Int(layer.pixels[start + i])]
                        }
                    }
                    let crushableCount = layers.reduce(0) { $0 + ($1.hasBlackFloor ? 1 : 0) }
                    for i in 0..<length {
                        let sum = sums[i]
                        if showClipOverlay && sum.w >= 500 {
                            output[start + i] = SIMD4(255, 20, 184, 255)   // true 65535 sensor saturation
                        } else if showClipOverlay && sum.w >= 5 {
                            output[start + i] = SIMD4(255, 61, 26, 255)    // display white-clipped (>= W)
                        } else if showClipOverlay && crushableCount > 0 && sum.w <= Float(-crushableCount) + 0.5 {
                            output[start + i] = SIMD4(26, 112, 255, 255)   // display black-crushed (<= B)
                        } else {
                            let rgb = simd_clamp(sum, .zero, SIMD4(repeating: 1))
                            if let labels {
                                output[start + i] = labelPixel(labels.pixels, at: start + i, width: width, over: SIMD3(rgb.x, rgb.y, rgb.z))
                                continue
                            }
                            var rgba = SIMD4<UInt8>(rgb * 255 + 0.5)
                            rgba.w = 255
                            output[start + i] = rgba
                        }
                    }
                }
            }
        }
        if showStitchSeams, let overlay = bundle.stitchOverlay, !overlay.seams.isEmpty {
            drawStitchSeams(overlay, width: width, height: height, data: &data)
        }
        if showScaleBar, let spec = ScaleBarMath.compute(viewportWidthPx: Double(width), scalePxPerImagePx: 1.0,
                                                          physicalSizeXUm: bundle.physicalSizeXUm) {
            try drawScaleBar(spec, width: width, height: height, data: &data)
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

    static func drawScaleBar(
        _ spec: ScaleBarSpec,
        width: Int,
        height: Int,
        data: inout Data,
        corner: ExportScaleBarCorner = .bottomRight,
        showLabel: Bool = true
    ) throws {
        try data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { throw FieldglassError.exportFailed("Could not create the scale bar bitmap.") }
            let size = min(40, max(10, (CGFloat(width) / 64).rounded()))
            let margin = min(size, max(4, CGFloat(height) / 14)).rounded()
            let thickness = max(3, (size / 3).rounded())
            let length = min(CGFloat(width) * 0.45, spec.lengthDisplayPixels.rounded())
            let barX: CGFloat = (corner == .bottomLeft || corner == .topLeft) ? margin : (CGFloat(width) - margin - length)
            // CGContext origin is bottom-left!
            let barY: CGFloat
            if corner == .topLeft || corner == .topRight {
                barY = CGFloat(height) - margin - thickness - (showLabel ? (size * 1.45).rounded() : 0)
            } else {
                barY = margin
            }
            let bar = CGRect(x: barX, y: max(2, barY), width: length, height: thickness)
            let white = CGColor(gray: 1, alpha: 1), dark = CGColor(gray: 0, alpha: 0.86)
            let radius = thickness / 2
            let path = CGPath(roundedRect: bar, cornerWidth: radius, cornerHeight: radius, transform: nil)
            context.setStrokeColor(dark)
            context.setLineWidth(3)
            context.addPath(path)
            context.strokePath()
            context.setFillColor(white)
            context.addPath(path)
            context.fillPath()
            if showLabel {
                let font = CTFontCreateWithName("Menlo-Bold" as CFString, size, nil)
                let label = NSAttributedString(string: spec.label, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
                ])
                let line = CTLineCreateWithAttributedString(label)
                let labelWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                let x = max(margin, min(bar.midX - labelWidth / 2, CGFloat(width) - labelWidth - margin))
                let baseline = CGPoint(x: x.rounded(), y: bar.maxY + (size * 0.45).rounded())
                context.setLineJoin(.round)
                context.setTextDrawingMode(.stroke)
                context.textPosition = baseline
                CTLineDraw(line, context)
                context.setTextDrawingMode(.fill)
                context.textPosition = baseline
                CTLineDraw(line, context)
            }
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
            drawTileBadge(ctx, in: rect, title: title, tint: tint, isComposite: isComposite)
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
        struct Pair: Sendable {
            let cur: [UInt16]
            let par: [UInt16]
            let invRange: Float
        }
        let pairs: [Pair] = current.channels.enumerated().compactMap { i, ch in
            guard ch.display.isVisible else { return nil }
            let partnerCh = partner.channels.first { ch.wavelengthNm != nil && $0.wavelengthNm == ch.wavelengthNm }
                ?? (partner.channels.indices.contains(i) ? partner.channels[i] : nil)
            guard let partnerCh, partnerCh.plane.pixels.count == count, ch.plane.pixels.count == count else { return nil }
            let range = max(1, Float(ch.display.whitePoint) - Float(ch.display.blackPoint))
            return Pair(cur: ch.plane.pixels, par: partnerCh.plane.pixels, invRange: 1.0 / range)
        }
        guard !pairs.isEmpty else {
            throw FieldglassError.exportFailed("No matching visible channels to compare.")
        }

        var data = Data(count: count * 4)
        let effectiveGain = max(0.5, gain)
        data.withUnsafeMutableBytes { bytes in
            nonisolated(unsafe) let output = bytes.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            let chunk = 4096
            let blocks = (count + chunk - 1) / chunk
            let workers = min(ProcessInfo.processInfo.activeProcessorCount, blocks)
            let bg = SIMD3<Float>(0.0431, 0.0549, 0.0745)
            let neg = SIMD3<Float>(0.12, 0.56, 1.00)
            let pos = SIMD3<Float>(1.00, 0.34, 0.14)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for block in (worker * blocks / workers)..<((worker + 1) * blocks / workers) {
                    let start = block * chunk
                    let end = min(start + chunk, count)
                    for idx in start..<end {
                        var best: Float = 0
                        for pair in pairs {
                            let d = (Float(pair.cur[idx]) - Float(pair.par[idx])) * pair.invRange * effectiveGain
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
        if showScaleBar, let spec = ScaleBarMath.compute(viewportWidthPx: Double(width), scalePxPerImagePx: 1.0,
                                                          physicalSizeXUm: current.physicalSizeXUm) {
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

    static func drawStitchSeams(_ overlay: DIPSStitchOverlay, width: Int, height: Int, data: inout Data) {
        data.withUnsafeMutableBytes { bytes in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let ctx = CGContext(data: bytes.baseAddress, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return }
            let lineWidth = max(2.0, CGFloat(width) / 700.0)
            let fontSize = min(28, max(12, CGFloat(width) / 110.0))
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
            let tileFont = CTFontCreateWithName("Menlo-Bold" as CFString, max(11, fontSize * 0.85), nil)

            // 1. Subtle tile footprints & F0..Fn corner tags
            for tile in overlay.tiles {
                let rect = CGRect(
                    x: tile.normX * Double(width),
                    y: (1.0 - tile.normY - tile.normH) * Double(height),
                    width: tile.normW * Double(width),
                    height: tile.normH * Double(height)
                )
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
                ctx.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 0.72)
                ctx.addPath(CGPath(roundedRect: badge, cornerWidth: 4, cornerHeight: 4, transform: nil))
                ctx.fillPath()
                ctx.textPosition = CGPoint(x: badge.minX + pad, y: badge.minY + fontSize * 0.24)
                CTLineDraw(ctLine, ctx)
            }

            // 2. Exact pixel overlap corridors (tileA ∩ tileB)
            for seam in overlay.seams where seam.hasOverlapRect {
                let (r, g, b): (CGFloat, CGFloat, CGFloat) = switch seam.qualityBucket {
                case "excellent": (0.20, 0.86, 0.52)
                case "good":      (0.98, 0.78, 0.22)
                case "fair":      (1.00, 0.54, 0.16)
                default:          (1.00, 0.24, 0.16)
                }
                let ovRect = CGRect(
                    x: seam.overlapX * Double(width),
                    y: (1.0 - seam.overlapY - seam.overlapH) * Double(height),
                    width: seam.overlapW * Double(width),
                    height: seam.overlapH * Double(height)
                )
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
                let color: CGColor = switch seam.qualityBucket {
                case "excellent": CGColor(red: 0.20, green: 0.86, blue: 0.52, alpha: 0.92)
                case "good":      CGColor(red: 0.98, green: 0.78, blue: 0.22, alpha: 0.92)
                case "fair":      CGColor(red: 1.00, green: 0.54, blue: 0.16, alpha: 0.95)
                default:          CGColor(red: 1.00, green: 0.24, blue: 0.16, alpha: 0.98)
                }
                let p1 = CGPoint(x: seam.x1 * Double(width), y: (1.0 - seam.y1) * Double(height))
                let p2 = CGPoint(x: seam.x2 * Double(width), y: (1.0 - seam.y2) * Double(height))
                ctx.setStrokeColor(color)
                ctx.move(to: p1)
                ctx.addLine(to: p2)
                ctx.strokePath()

                let mid = CGPoint(x: (p1.x + p2.x) * 0.5, y: (p1.y + p2.y) * 0.5)
                let label = String(format: "%.2f · Δ%.1fpx", seam.confidence, seam.residualPx)
                let attr = NSAttributedString(string: label, attributes: [
                    NSAttributedString.Key(kCTFontAttributeName as String): font,
                    NSAttributedString.Key(kCTForegroundColorAttributeName as String): color
                ])
                let ctLine = CTLineCreateWithAttributedString(attr)
                let tw = CGFloat(CTLineGetTypographicBounds(ctLine, nil, nil, nil))
                let pill = CGRect(x: mid.x - tw * 0.5 - 6, y: mid.y - fontSize * 0.65, width: tw + 12, height: fontSize * 1.4)
                ctx.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 0.85)
                ctx.addPath(CGPath(roundedRect: pill, cornerWidth: 5, cornerHeight: 5, transform: nil))
                ctx.fillPath()
                ctx.textPosition = CGPoint(x: pill.minX + 6, y: pill.minY + fontSize * 0.25)
                CTLineDraw(ctLine, ctx)
            }
        }
    }

    static func drawTileBadge(_ ctx: CGContext, in rect: CGRect, title: String, tint: ChannelTint, isComposite: Bool) {
        let fontSize = min(32, max(12, rect.width / 46.0))
        let pad = fontSize * 0.55
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, fontSize, nil)
        let attr = NSAttributedString(string: title, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0.96, alpha: 1)
        ])
        let line = CTLineCreateWithAttributedString(attr)
        let textW = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let dotSpace = isComposite ? 0 : fontSize * 0.95
        let pillW = textW + dotSpace + pad * 2
        let pillH = fontSize * 1.65
        let pill = CGRect(x: rect.minX + pad, y: rect.maxY - pillH - pad, width: pillW, height: pillH)
        ctx.setFillColor(red: 0.04, green: 0.06, blue: 0.09, alpha: 0.78)
        ctx.addPath(CGPath(roundedRect: pill, cornerWidth: pillH * 0.45, cornerHeight: pillH * 0.45, transform: nil))
        ctx.fillPath()
        if !isComposite {
            let dotR = fontSize * 0.30
            ctx.setFillColor(red: CGFloat(tint.r), green: CGFloat(tint.g), blue: CGFloat(tint.b), alpha: 1)
            ctx.fillEllipse(in: CGRect(x: pill.minX + pad, y: pill.midY - dotR, width: dotR * 2, height: dotR * 2))
        }
        ctx.textPosition = CGPoint(x: pill.minX + pad + dotSpace, y: pill.minY + fontSize * 0.38)
        CTLineDraw(line, ctx)
    }

    private static func writePNG(image: CGImage, to outputURL: URL) throws {
        do {
            try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            throw FieldglassError.exportFailed(error.localizedDescription)
        }
        guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw FieldglassError.exportFailed("Could not create \(outputURL.lastPathComponent).")
        }
        let options = [kCGImagePropertyPNGDictionary: [kCGImagePropertyPNGCompressionFilter: IMAGEIO_PNG_FILTER_NONE]]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw FieldglassError.exportFailed("Could not write \(outputURL.lastPathComponent).")
        }
    }
}
