import SwiftUI

/// Log histogram sparkline with a shaded window and two directly draggable black/white handles.
///
/// Default is a **data-adaptive axis**: the x-axis spans `[min(adaptiveMin, black), max(adaptiveMax, white)]`,
/// so low-range camera data (e.g. p01 593 – p99 1,607 of 65,535) fills the whole width instead of
/// jamming both handles into the first few pixels. `useFullAxis` switches to the fixed 0–65535 axis.
/// Every drag tick calls `onChange`, which redraws Metal immediately.
struct HistogramControlView: View {
    let adaptiveBins: [Float]
    let adaptiveMin: UInt16
    let adaptiveMax: UInt16
    let fullBins: [Float]
    var useFullAxis: Bool = false
    let tint: Color
    let black: UInt16
    let white: UInt16
    let p01: UInt16
    let p99: UInt16
    let onChange: (UInt16, UInt16) -> Void

    private enum Handle { case black, white }
    @ViewState private var active: Handle?
    /// Axis frozen for the duration of a drag (prevents the domain chasing the handle).
    @ViewState private var dragDomain: ClosedRange<Double>?

    private static let height: CGFloat = 62
    /// Dragging past this fraction of the width keeps extending the adaptive axis toward 0 / 65535.
    private static let edgeFraction: CGFloat = 0.98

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

            ZStack(alignment: .topLeading) {
                Canvas { ctx, size in
                    drawHistogram(ctx: &ctx, size: size, domain: d, xb: xb, xw: xw)
                }

                handle(at: xb, totalWidth: w, height: h, label: "B", highlighted: active == .black)
                handle(at: xw, totalWidth: w, height: h, label: "W", highlighted: active == .white)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in dragChanged(g, width: w) }
                    .onEnded { _ in
                        active = nil
                        dragDomain = nil
                    }
            )
        }
        .frame(height: Self.height)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.35)))
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))
        .help("Drag B / W to set black and white points. Hold W at the right edge to extend the axis.")
    }

    // MARK: Drag

    private func dragChanged(_ g: DragGesture.Value, width w: CGFloat) {
        var d = dragDomain ?? domain
        if dragDomain == nil { dragDomain = d }
        if active == nil {
            let xb = x(for: black, width: w, domain: d)
            let xw = x(for: white, width: w, domain: d)
            let sx = g.startLocation.x
            // Pick the nearest handle; on a tie (handles overlap) use drag direction.
            if abs(sx - xb) == abs(sx - xw) {
                active = g.location.x < sx ? .black : .white
            } else {
                active = abs(sx - xb) < abs(sx - xw) ? .black : .white
            }
        }

        // Holding a handle at the edge of the adaptive axis steps the axis outward (5% per tick).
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
        case .black: onChange(min(v, white > 0 ? white - 1 : 0), white)
        case .white: onChange(black, max(v, black < 65535 ? black + 1 : 65535))
        case nil: break
        }
    }

    // MARK: Mapping

    private func x(for v: UInt16, width: CGFloat, domain d: ClosedRange<Double>) -> CGFloat {
        let span = max(d.upperBound - d.lowerBound, 1)
        return CGFloat((Double(v) - d.lowerBound) / span) * width
    }

    private func value(for x: CGFloat, width: CGFloat, domain d: ClosedRange<Double>) -> UInt16 {
        let t = min(max(Double(x / width), 0), 1)
        let v = d.lowerBound + t * (d.upperBound - d.lowerBound)
        return UInt16(min(max(v.rounded(), 0), 65535))
    }

    // MARK: Drawing

    private func drawHistogram(ctx: inout GraphicsContext, size: CGSize, domain d: ClosedRange<Double>, xb: CGFloat, xw: CGFloat) {
        let w = size.width
        let h = size.height
        let top: CGFloat = 4

        let lo = min(xb, xw)
        let hi = max(xb, xw)
        ctx.fill(Path(CGRect(x: lo, y: 0, width: max(hi - lo, 1), height: h)), with: .color(Color.white.opacity(0.06)))

        // p01 / p99 reference ticks.
        for p in [p01, p99] {
            let px = x(for: p, width: w, domain: d)
            guard px >= 0, px <= w else { continue }
            ctx.fill(Path(CGRect(x: px - 0.5, y: h - 6, width: 1, height: 6)), with: .color(Color.white.opacity(0.4)))
        }

        // Bins and the uint16 range they cover.
        let bins: [Float]
        let binLo: Double
        let binHi: Double
        if useFullAxis || adaptiveBins.isEmpty || adaptiveMax <= adaptiveMin {
            bins = fullBins
            binLo = 0
            binHi = 65535
        } else {
            bins = adaptiveBins
            binLo = Double(adaptiveMin)
            binHi = Double(adaptiveMax)
        }
        guard !bins.isEmpty else { return }
        let span = max(d.upperBound - d.lowerBound, 1)
        let x0 = CGFloat((binLo - d.lowerBound) / span) * w
        let x1 = CGFloat((binHi - d.lowerBound) / span) * w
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

        // Inside-window part in full tint, outside dimmed.
        var inside = ctx
        inside.clip(to: Path(CGRect(x: lo, y: 0, width: max(hi - lo, 1), height: h)))
        ctx.fill(area, with: .color(tint.opacity(0.28)))
        inside.fill(area, with: .color(tint.opacity(0.75)))
    }

    @ViewBuilder
    private func handle(at x: CGFloat, totalWidth w: CGFloat, height h: CGFloat, label: String, highlighted: Bool) -> some View {
        let clampedLineX = min(max(x, 0.75), max(w - 0.75, 0.75))
        let clampedPillX = min(max(x - 6, 1), max(w - 13, 1))
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(Color.white.opacity(highlighted ? 1 : 0.8))
                .frame(width: highlighted ? 2 : 1.5, height: h)
                .offset(x: clampedLineX - (highlighted ? 1 : 0.75))
            Text(label)
                .font(.system(size: 8, weight: .bold, design: .rounded))
                .foregroundStyle(Color.black.opacity(0.85))
                .frame(width: 12, height: 11)
                .background(RoundedRectangle(cornerRadius: 2.5).fill(Color.white.opacity(highlighted ? 1 : 0.85)))
                .offset(x: clampedPillX, y: 1)
        }
        .frame(width: w, height: h, alignment: .topLeading)
        .allowsHitTesting(false)
    }
}
