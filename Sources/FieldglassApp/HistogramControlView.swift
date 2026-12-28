import AppKit
import SwiftUI

/// Fiji-inspired dual Linear + subtle Log-silhouette histogram with a live B→W (γ) transfer ramp
/// and two directly draggable black/white handles.
///
/// Default is a **data-adaptive axis**: the x-axis spans `[min(adaptiveMin, black), max(adaptiveMax, white)]`,
/// excluding detached stitch zero-padding margins so real camera peaks and fluorescence shoulders fill
/// the width cleanly. `useFullAxis` switches to the fixed 0–65535 axis.
struct HistogramControlView: View {
    let adaptiveBins: [Float]
    let adaptiveLinearBins: [Float]
    let adaptiveMin: UInt16
    let adaptiveMax: UInt16
    let fullBins: [Float]
    let fullLinearBins: [Float]
    var useFullAxis: Bool = false
    var hasDetachedZeroPadding: Bool = false
    let tint: Color
    var lutColors: [Color]? = nil
    let black: UInt16
    let white: UInt16
    var gamma: Float = 1.0
    let p01: UInt16
    let p99: UInt16
    var compact: Bool = false
    var onDragStart: (() -> Void)? = nil
    var onDragEnd: (() -> Void)? = nil
    let onChange: (UInt16, UInt16) -> Void

    private enum Handle { case black, white, pan }
    @ViewState private var active: Handle?
    @ViewState private var hoveredHandle: Handle?
    @ViewState private var isHovering = false
    /// Axis frozen for the duration of a drag (prevents the domain chasing the handle).
    @ViewState private var dragDomain: ClosedRange<Double>?
    @ViewState private var panStartBlack: Double = 0
    @ViewState private var panStartWhite: Double = 1
    @ViewState private var panStartDomainSpan: Double = 1
    @ViewState private var didNotifyDragStart = false

    private var controlHeight: CGFloat { compact ? 18 : 52 }
    /// Dragging past this fraction of the width keeps extending the adaptive axis toward 0 / 65535.
    private static let edgeFraction: CGFloat = 0.98
    private static let pillWidth: CGFloat = 14
    private static let pillHeight: CGFloat = 13

    /// Current display domain in uint16 units.
    private var domain: ClosedRange<Double> {
        if let dragDomain { return dragDomain }
        if useFullAxis { return 0...65535 }
        let lo = Double(min(adaptiveMin, black))
        var hi = Double(max(adaptiveMax, white))
        if hi <= lo { hi = min(lo + 1, 65535) }
        return lo == hi ? (lo - 1)...hi : lo...hi
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let h = geo.size.height
            let d = domain
            let xb = x(for: black, width: w, domain: d)
            let xw = x(for: white, width: w, domain: d)
            let pills = separatedPillPositions(xb: xb, xw: xw, width: w)

            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    drawHistogram(ctx: &ctx, size: size, domain: d, xb: xb, xw: xw)
                }

                handle(
                    at: xb,
                    pillX: pills.b,
                    totalWidth: w,
                    height: h,
                    label: "B",
                    highlighted: active == .black || active == .pan || hoveredHandle == .black
                )
                handle(
                    at: xw,
                    pillX: pills.w,
                    totalWidth: w,
                    height: h,
                    label: "W",
                    highlighted: active == .white || active == .pan || hoveredHandle == .white
                )

                if !compact && hasDetachedZeroPadding && !useFullAxis {
                    Text("0-pad")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color(red: 0.45, green: 0.72, blue: 1.0))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.black.opacity(0.72)))
                        .padding(.leading, 3).padding(.bottom, 4)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    isHovering = true
                    let nearB = abs(loc.x - xb)
                    let nearW = abs(loc.x - xw)
                    let nextHandle: Handle
                    if !compact && loc.y <= 15 && loc.x >= pills.b && loc.x <= pills.b + Self.pillWidth {
                        nextHandle = .black
                    } else if !compact && loc.y <= 15 && loc.x >= pills.w && loc.x <= pills.w + Self.pillWidth {
                        nextHandle = .white
                    } else if abs(xb - xw) <= 2 {
                        nextHandle = loc.x <= xb ? .black : .white
                    } else if xw - xb >= 32, loc.x > xb + 10, loc.x < xw - 10 {
                        nextHandle = .pan
                    } else {
                        nextHandle = nearB <= nearW ? .black : .white
                    }
                    hoveredHandle = nextHandle
                    updateCursor(for: nextHandle)
                case .ended:
                    if isHovering {
                        isHovering = false
                        if active == nil {
                            NSCursor.arrow.set()
                        }
                    }
                    hoveredHandle = nil
                }
            }
            .onDisappear {
                if isHovering || active != nil {
                    isHovering = false
                    hoveredHandle = nil
                    active = nil
                    dragDomain = nil
                    didNotifyDragStart = false
                    NSCursor.arrow.set()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in dragChanged(g, width: w) }
                    .onEnded { _ in
                        active = nil
                        dragDomain = nil
                        didNotifyDragStart = false
                        if isHovering {
                            updateCursor(for: hoveredHandle)
                        } else {
                            NSCursor.arrow.set()
                        }
                        onDragEnd?()
                    }
            )
        }
        .frame(height: controlHeight)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.35)))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))
        .help(hasDetachedZeroPadding
              ? "Linear + log-ghost histogram (stitch 0-padding excluded from adaptive axis). Drag B / W to adjust window; Option-drag or mid-band drag to pan."
              : "Linear + log-ghost histogram with live γ ramp. Drag B / W to adjust; drag W past right edge to extend axis; Option-drag to pan.")
    }

    private func updateCursor(for hovered: Handle?) {
        if active == .pan {
            NSCursor.closedHand.set()
        } else if active == .black || active == .white {
            NSCursor.resizeLeftRight.set()
        } else if hovered == .pan || NSEvent.modifierFlags.contains(.option) {
            NSCursor.openHand.set()
        } else {
            NSCursor.resizeLeftRight.set()
        }
    }

    // MARK: Drag

    private func emitWindowChange(_ nb: UInt16, _ nw: UInt16) {
        guard nb != black || nw != white else { return }
        if !didNotifyDragStart {
            didNotifyDragStart = true
            onDragStart?()
        }
        onChange(nb, nw)
    }

    private func dragChanged(_ g: DragGesture.Value, width w: CGFloat) {
        var d = dragDomain ?? domain
        if dragDomain == nil { dragDomain = d }
        if active == nil {
            let xb = x(for: black, width: w, domain: d)
            let xw = x(for: white, width: w, domain: d)
            let sx = g.startLocation.x
            let sy = g.startLocation.y
            let isOptionPan = NSEvent.modifierFlags.contains(.option)
            let pills = separatedPillPositions(xb: xb, xw: xw, width: w)
            let hitBlackPill = !compact && sy <= 15 && sx >= pills.b && sx <= pills.b + Self.pillWidth
            let hitWhitePill = !compact && sy <= 15 && sx >= pills.w && sx <= pills.w + Self.pillWidth
            let isMidBandPan = !hitBlackPill && !hitWhitePill && (xw - xb >= 32) && (sx > xb + 10) && (sx < xw - 10)
            if isOptionPan || isMidBandPan {
                active = .pan
                panStartBlack = Double(black)
                panStartWhite = Double(white)
                panStartDomainSpan = max(1.0, d.upperBound - d.lowerBound)
                NSCursor.closedHand.set()
            } else if hitBlackPill {
                active = .black
                NSCursor.resizeLeftRight.set()
            } else if hitWhitePill {
                active = .white
                NSCursor.resizeLeftRight.set()
            } else if abs(xb - xw) <= 2.0 || abs(sx - xb) == abs(sx - xw) {
                if sx < xb - 1.0 {
                    active = .black
                } else if sx > xw + 1.0 {
                    active = .white
                } else if abs(g.location.x - sx) >= 1.0 {
                    active = g.location.x < sx ? .black : .white
                } else {
                    return
                }
                NSCursor.resizeLeftRight.set()
            } else {
                active = abs(sx - xb) < abs(sx - xw) ? .black : .white
                NSCursor.resizeLeftRight.set()
            }
        }

        if active == .pan {
            let span = max(1.0, panStartWhite - panStartBlack)
            var delta = Double((g.location.x - g.startLocation.x) / w) * panStartDomainSpan
            if panStartBlack + delta < 0 { delta = -panStartBlack }
            if panStartWhite + delta > 65535 { delta = 65535 - panStartWhite }
            let nb = UInt16(min(max((panStartBlack + delta).rounded(), 0), 65534))
            let nw = UInt16(min(max((Double(nb) + span).rounded(), Double(nb) + 1), 65535))
            if !useFullAxis {
                var nextLo = d.lowerBound
                var nextHi = d.upperBound
                if Double(nb) < nextLo { nextLo = Double(nb) }
                if Double(nw) > nextHi { nextHi = Double(nw) }
                if nextLo != d.lowerBound || nextHi != d.upperBound {
                    dragDomain = nextLo...nextHi
                }
            }
            emitWindowChange(nb, nw)
            return
        }

        if !useFullAxis {
            let span = d.upperBound - d.lowerBound
            if active == .white, g.location.x > w * Self.edgeFraction, d.upperBound < 65535 {
                d = d.lowerBound...min(65535, d.upperBound + max(span * 0.05, 1))
                dragDomain = d
            } else if active == .black, g.location.x < w * (1 - Self.edgeFraction), d.lowerBound > 0 {
                d = max(0, d.lowerBound - max(span * 0.05, 1))...d.upperBound
                dragDomain = d
            }
        }

        let v = value(for: g.location.x, width: w, domain: d)
        switch active {
        case .black: emitWindowChange(min(v, white > 0 ? white - 1 : 0), white)
        case .white: emitWindowChange(black, max(v, black < 65535 ? black + 1 : 65535))
        case .pan, nil: break
        }
    }

    // MARK: Mapping

    private func x(for v: UInt16, width: CGFloat, domain d: ClosedRange<Double>) -> CGFloat {
        let span = max(d.upperBound - d.lowerBound, 1)
        return CGFloat((Double(v) - d.lowerBound) / span) * width
    }

    private func exactValue(for x: CGFloat, width: CGFloat, domain d: ClosedRange<Double>) -> Double {
        let t = min(max(Double(x / width), 0), 1)
        return d.lowerBound + t * (d.upperBound - d.lowerBound)
    }

    private func value(for x: CGFloat, width: CGFloat, domain d: ClosedRange<Double>) -> UInt16 {
        let v = exactValue(for: x, width: width, domain: d)
        return UInt16(min(max(v.rounded(), 0), 65535))
    }

    private func separatedPillPositions(xb: CGFloat, xw: CGFloat, width w: CGFloat) -> (b: CGFloat, w: CGFloat) {
        let sep = Self.pillWidth + 1
        let half = Self.pillWidth * 0.5
        let maxW = max(w - sep, sep + 1)
        var pb = min(max(xb - half, 1), max(w - sep * 2, 1))
        var pw = min(max(xw - half, sep + 1), maxW)
        if pw - pb < sep {
            let mid = (pb + pw) * 0.5
            pb = min(max(mid - sep * 0.5, 1), max(w - sep * 2, 1))
            pw = min(maxW, pb + sep)
            if pw - pb < sep {
                pb = max(1, pw - sep)
            }
        }
        return (pb, pw)
    }

    // MARK: Drawing

    private func areaPath(bins: [Float], x0: CGFloat, x1: CGFloat, height h: CGFloat, top: CGFloat) -> Path {
        let bw = (x1 - x0) / CGFloat(bins.count)
        var area = Path()
        area.move(to: CGPoint(x: x0, y: h))
        for (i, b) in bins.enumerated() {
            let y = h - CGFloat(min(max(b, 0), 1)) * (h - top)
            area.addLine(to: CGPoint(x: x0 + CGFloat(i) * bw, y: y))
            area.addLine(to: CGPoint(x: x0 + CGFloat(i + 1) * bw, y: y))
        }
        area.addLine(to: CGPoint(x: x1, y: h))
        area.closeSubpath()
        return area
    }

    private func topStrokePath(bins: [Float], x0: CGFloat, x1: CGFloat, height h: CGFloat, top: CGFloat) -> Path {
        let bw = (x1 - x0) / CGFloat(bins.count)
        var line = Path()
        for (i, b) in bins.enumerated() {
            let y = h - CGFloat(min(max(b, 0), 1)) * (h - top)
            let px = x0 + (CGFloat(i) + 0.5) * bw
            if i == 0 { line.move(to: CGPoint(x: px, y: y)) }
            else { line.addLine(to: CGPoint(x: px, y: y)) }
        }
        return line
    }

    private func drawHistogram(ctx: inout GraphicsContext, size: CGSize, domain d: ClosedRange<Double>, xb: CGFloat, xw: CGFloat) {
        let w = size.width
        let h = size.height
        let top: CGFloat = compact ? 2 : 15
        let stripH: CGFloat = 2.5
        let plotH: CGFloat = max(top + 2, h - stripH)

        let lo = min(xb, xw)
        let hi = max(xb, xw)
        let clampedLo = min(max(lo, 0), w)
        let clampedHi = min(max(hi, clampedLo + 1), w)
        ctx.fill(Path(CGRect(x: lo, y: 0, width: max(hi - lo, 1), height: plotH)), with: .color(Color.white.opacity(0.05)))

        let logBins: [Float]
        let linBins: [Float]
        let binLo: Double
        let binHi: Double
        if useFullAxis || adaptiveBins.isEmpty || adaptiveMax <= adaptiveMin {
            logBins = fullBins
            linBins = fullLinearBins.isEmpty ? fullBins : fullLinearBins
            binLo = 0
            binHi = 65535
        } else {
            logBins = adaptiveBins
            linBins = adaptiveLinearBins.isEmpty ? adaptiveBins : adaptiveLinearBins
            binLo = Double(adaptiveMin)
            binHi = Double(adaptiveMax)
        }
        guard !logBins.isEmpty else { return }
        let span = max(d.upperBound - d.lowerBound, 1)
        let x0 = CGFloat((binLo - d.lowerBound) / span) * w
        let x1 = CGFloat((binHi - d.lowerBound) / span) * w

        // 1. Subtle log-scale silhouette behind (Fiji B&C style: reveals rare bright puncta tails).
        let logArea = areaPath(bins: logBins, x0: x0, x1: x1, height: plotH, top: top)
        var insideLog = ctx
        insideLog.clip(to: Path(CGRect(x: lo, y: 0, width: max(hi - lo, 1), height: plotH)))
        ctx.fill(logArea, with: .color(tint.opacity(0.09)))
        insideLog.fill(logArea, with: .color(tint.opacity(0.24)))

        // 2. Crisp linear-scale histogram on top (dimmed out-of-window tails, vivid active window).
        let linArea = areaPath(bins: linBins, x0: x0, x1: x1, height: plotH, top: top)
        let linTop = topStrokePath(bins: linBins, x0: x0, x1: x1, height: plotH, top: top)
        var insideLin = ctx
        insideLin.clip(to: Path(CGRect(x: lo, y: 0, width: max(hi - lo, 1), height: plotH)))
        ctx.fill(linArea, with: .color(tint.opacity(0.22)))
        insideLin.fill(linArea, with: .color(tint.opacity(0.82)))
        insideLin.stroke(linTop, with: .color(tint.opacity(0.95)), lineWidth: 1)

        // 3. p01 / p99 subtle reference ticks at bottom of plot area.
        for p in [p01, p99] {
            let px = x(for: p, width: w, domain: d)
            guard px >= 0, px <= w else { continue }
            ctx.fill(Path(CGRect(x: px - 0.5, y: plotH - 5, width: 1, height: 5)), with: .color(Color.white.opacity(0.42)))
        }

        // 4. Live B→W (γ) transfer ramp curve: dimmed out-of-window tails (0.22), vivid active ramp (0.72, amber if |γ−1| > 0.02).
        let rampBottom = plotH - 0.5
        let rampHeight = max(1, rampBottom - top)
        var tailPath = Path()
        if clampedLo > 0 {
            tailPath.move(to: CGPoint(x: 0, y: rampBottom))
            tailPath.addLine(to: CGPoint(x: clampedLo, y: rampBottom))
        }
        if clampedHi < w {
            tailPath.move(to: CGPoint(x: clampedHi, y: top))
            tailPath.addLine(to: CGPoint(x: w, y: top))
        }
        ctx.stroke(tailPath, with: .color(Color.white.opacity(0.22)), style: StrokeStyle(lineWidth: 1.0, lineCap: .round))

        var activeRamp = Path()
        activeRamp.move(to: CGPoint(x: clampedLo, y: rampBottom))
        let steps = 24
        let g = max(0.05, Double(gamma))
        for s in 1...steps {
            let t = Double(s) / Double(steps)
            let rx = clampedLo + CGFloat(t) * (clampedHi - clampedLo)
            let ry = rampBottom - CGFloat(pow(t, g)) * rampHeight
            activeRamp.addLine(to: CGPoint(x: rx, y: ry))
        }
        let isNonLinearGamma = abs(Double(gamma) - 1.0) > 0.02
        let rampColor = isNonLinearGamma ? Darkroom.amber.opacity(0.72) : Color.white.opacity(0.72)
        ctx.stroke(activeRamp, with: .color(rampColor), style: StrokeStyle(lineWidth: 1.25, lineCap: .round))

        // 5. 2.5-pt LUT gradient strip along the bottom edge from B to W (clamped flanks match the active LUT endpoints).
        let stripY = h - stripH
        let hasCustomStops = (lutColors?.count ?? 0) >= 2
        let resolvedStops: [Color] = hasCustomStops ? lutColors! : [Color.black, tint]
        let lowFlankColor: Color = hasCustomStops ? resolvedStops[0] : Color.black.opacity(0.9)
        let highFlankColor: Color = resolvedStops.last ?? tint
        if clampedLo > 0 {
            ctx.fill(Path(CGRect(x: 0, y: stripY, width: clampedLo, height: stripH)), with: .color(lowFlankColor))
        }
        let activeStripRect = CGRect(x: clampedLo, y: stripY, width: max(1, clampedHi - clampedLo), height: stripH)
        let grad = Gradient(colors: resolvedStops)
        ctx.fill(
            Path(activeStripRect),
            with: .linearGradient(grad, startPoint: CGPoint(x: clampedLo, y: stripY), endPoint: CGPoint(x: clampedHi, y: stripY))
        )
        if clampedHi < w {
            ctx.fill(Path(CGRect(x: clampedHi, y: stripY, width: w - clampedHi, height: stripH)), with: .color(highFlankColor))
        }
    }

    @ViewBuilder
    private func handle(at x: CGFloat, pillX: CGFloat, totalWidth w: CGFloat, height h: CGFloat, label: String, highlighted: Bool) -> some View {
        let clampedLineX = min(max(x, 0.75), max(w - 0.75, 0.75))
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.white.opacity(highlighted ? 1 : 0.85))
                .frame(width: highlighted ? 2 : 1.5, height: h)
                .offset(x: clampedLineX - (highlighted ? 1 : 0.75))
            if compact {
                Path { p in
                    let tx = min(max(clampedLineX, 3), max(w - 3, 3))
                    p.move(to: CGPoint(x: tx - 3, y: 0))
                    p.addLine(to: CGPoint(x: tx + 3, y: 0))
                    p.addLine(to: CGPoint(x: tx, y: 4.5))
                    p.closeSubpath()
                }
                .fill(Color.white.opacity(highlighted ? 1 : 0.88))
            } else {
                Text(label)
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .foregroundStyle(Color.black.opacity(0.85))
                    .frame(width: Self.pillWidth, height: Self.pillHeight)
                    .background(RoundedRectangle(cornerRadius: 2.5).fill(Color.white.opacity(highlighted ? 1 : 0.85)))
                    .offset(x: pillX, y: 1)
            }
        }
        .frame(width: w, height: h, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}
