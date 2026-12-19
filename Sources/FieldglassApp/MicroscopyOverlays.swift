import AppKit
import SwiftUI
import FieldglassCore

// Canvas overlays drawn in SwiftUI above the Metal canvas: split-grid labels, ruler + line profile,
// calibrated scale bar. All geometry comes from AppModel so it matches the shader to the pixel.

struct CanvasOverlays: View {
    let model: AppModel
    /// Cell inspector + seam QC belong to the full darkroom window; QuickView keeps only compare overlays.
    var showWorkbench = true

    var body: some View {
        ZStack(alignment: .topLeading) {
            if model.gridLayout != nil {
                SplitGridOverlay(model: model)
            }
            if model.activeCompare == .wipe {
                StageWipeOverlay(model: model)
            } else if model.activeCompare == .difference {
                DiffLegendOverlay(model: model)
            }
            if showWorkbench, model.showStitchSeams, let overlay = model.bundle?.stitchOverlay {
                StitchSeamOverlay(model: model, overlay: overlay)
            }
            if showWorkbench, model.showSpotiflowOverlay, let ds = model.effectiveSpotiflow {
                SpotiflowCanvasOverlay(model: model, dataset: ds)
            }
            if showWorkbench, let id = model.selectedCellID, let b = model.bundle {
                CellInspectorCard(model: model, bundle: b, id: id)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity,
                           alignment: model.lineProfile != nil ? .topLeading : .bottomLeading)
            }
            if model.ruler != nil {
                RulerOverlay(model: model)
            }
            if model.showScaleBar, let b = model.bundle, b.hasValidCalibration {
                ScaleBarOverlay(model: model, physicalSizeXUm: b.physicalSizeXUm)
            }
            if model.lineProfile != nil {
                LineProfilePanel(model: model)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: - Split grid labels & dividers

private struct SplitGridOverlay: View {
    let model: AppModel

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        ZStack(alignment: .topLeading) {
            ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                let r = CGRect(x: tile.rect.minX / s, y: tile.rect.minY / s,
                               width: tile.rect.width / s, height: tile.rect.height / s)
                Rectangle()
                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
                label(for: tile.channelIndex)
                    .offset(x: r.minX + 8, y: r.minY + 8)
            }
        }
        .allowsHitTesting(false)
    }

    private func label(for index: Int) -> some View {
        let tint = model.bundle?.channels.indices.contains(index) == true ? model.bundle?.channels[index].display.tint.color : nil
        return HStack(spacing: 5) {
            if let tint { Circle().fill(tint).frame(width: 6, height: 6) }
            Text(verbatim: model.tileLabel(index))
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(Capsule().fill(Color.black.opacity(0.55)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12)))
    }
}

// MARK: - Calibrated scale bar (bottom-right)

private struct ScaleBarOverlay: View {
    let model: AppModel
    let physicalSizeXUm: Double?

    var body: some View {
        let s = max(model.backingScale, 0.5)
        // Composite tile in split grid, else the whole canvas; ScaleBarMath works in points here.
        let tile = model.renderTiles.last?.rect ?? .zero
        let widthPts = tile.width / s
        if let spec = ScaleBarMath.compute(viewportWidthPx: widthPts, scalePxPerImagePx: model.scale / s,
                                           physicalSizeXUm: physicalSizeXUm) {
            VStack(alignment: .center, spacing: 4) {
                Text(verbatim: spec.label)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.9), radius: 1.5)
                    .shadow(color: .black.opacity(0.6), radius: 3)
                RoundedRectangle(cornerRadius: 1)
                    .fill(Color.white)
                    .frame(width: spec.lengthDisplayPixels, height: 4)
                    .overlay(RoundedRectangle(cornerRadius: 1).strokeBorder(Color.black.opacity(0.55), lineWidth: 0.5))
                    .shadow(color: .black.opacity(0.85), radius: 2)
            }
            .fixedSize()
            .padding(.trailing, 16)
            .padding(.bottom, 14)
            .frame(width: widthPts, height: tile.height / s, alignment: .bottomTrailing)
            .offset(x: tile.minX / s, y: tile.minY / s)
            .allowsHitTesting(false)
        }
    }
}

// MARK: - Ruler line + measurement badge

private struct RulerOverlay: View {
    let model: AppModel

    var body: some View {
        if let r = model.ruler, let m = model.rulerMeasurement {
            let a = model.viewPoint(fromImage: r.start)
            let b = model.viewPoint(fromImage: r.end)
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = max((dx * dx + dy * dy).squareRoot(), 0.001)
            let n = CGPoint(x: -dy / len * 6, y: dx / len * 6)
            ZStack(alignment: .topLeading) {
                Path { p in
                    p.move(to: a); p.addLine(to: b)
                    p.move(to: CGPoint(x: a.x - n.x, y: a.y - n.y)); p.addLine(to: CGPoint(x: a.x + n.x, y: a.y + n.y))
                    p.move(to: CGPoint(x: b.x - n.x, y: b.y - n.y)); p.addLine(to: CGPoint(x: b.x + n.x, y: b.y + n.y))
                }
                .stroke(Color.black.opacity(0.7), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                Path { p in
                    p.move(to: a); p.addLine(to: b)
                    p.move(to: CGPoint(x: a.x - n.x, y: a.y - n.y)); p.addLine(to: CGPoint(x: a.x + n.x, y: a.y + n.y))
                    p.move(to: CGPoint(x: b.x - n.x, y: b.y - n.y)); p.addLine(to: CGPoint(x: b.x + n.x, y: b.y + n.y))
                }
                .stroke(Darkroom.amber, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                if let i = model.profileHoverIndex, let profile = model.lineProfile, profile.points.indices.contains(i) {
                    let pt = profile.points[i]
                    let v = model.viewPoint(fromImage: CGPoint(x: Double(pt.x) + 0.5, y: Double(pt.y) + 0.5))
                    Circle().fill(Color.white).frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.8), lineWidth: 1))
                        .offset(x: v.x - 3.5, y: v.y - 3.5)
                }

                Text(verbatim: Self.badge(m))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.72)))
                    .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.5)))
                    .fixedSize()
                    .offset(x: max(b.x, a.x) + 10, y: (a.y + b.y) / 2 - 10)
            }
            .allowsHitTesting(false)
        }
    }

    static func badge(_ m: (px: Double, um: Double?, angle: Double)) -> String {
        var parts: [String] = []
        if let um = m.um { parts.append(um >= 100 ? String(format: "%.1f µm", um) : String(format: "%.2f µm", um)) }
        parts.append(String(format: "%.1f px", m.px))
        parts.append(String(format: "%.1f°", m.angle))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Live multi-channel line profile

private struct LineProfilePanel: View {
    let model: AppModel

    var body: some View {
        if let profile = model.lineProfile, let b = model.bundle {
            let visible = b.channels.indices.filter { b.channels[$0].display.isVisible && $0 < profile.values.count }
            let all = visible.flatMap { profile.values[$0] }
            let lo = all.min() ?? 0
            let hi = max(all.max() ?? 1, lo &+ 1)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Line Profile")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: "\(profile.points.count) px")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                    Spacer(minLength: 4)
                    Button { model.copyProfileCSV() } label: {
                        Label("Copy CSV", systemImage: "tablecells")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Copy x, y and raw uint16 values of every channel along the line")
                }
                HStack(alignment: .top, spacing: 4) {
                    VStack(alignment: .trailing) {
                        Text(verbatim: Fmt.grouped(hi))
                        Spacer(minLength: 0)
                        Text(verbatim: Fmt.grouped(lo))
                    }
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 38)
                    plot(profile: profile, channels: visible, bundle: b, lo: lo, hi: hi)
                }
                .frame(height: 70)
                hoverReadout(profile: profile, channels: visible, bundle: b)
            }
            .padding(8)
            .frame(width: 270)
            .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card.opacity(0.94)))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
        }
    }

    private func plot(profile: LineProfile, channels: [Int], bundle b: ChannelBundle, lo: UInt16, hi: UInt16) -> some View {
        let count = profile.points.count
        let hover = model.profileHoverIndex
        return Canvas { ctx, size in
            let span = Double(hi) - Double(lo)
            func x(_ i: Int) -> Double { count > 1 ? Double(i) / Double(count - 1) * size.width : size.width / 2 }
            func y(_ v: UInt16) -> Double { size.height - (Double(v) - Double(lo)) / span * size.height }
            for c in channels {
                var path = Path()
                for (i, v) in profile.values[c].enumerated() {
                    let p = CGPoint(x: x(i), y: y(v))
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                ctx.stroke(path, with: .color(b.channels[c].display.tint.color), lineWidth: 1.2)
            }
            if let hover, hover < count {
                var line = Path()
                line.move(to: CGPoint(x: x(hover), y: 0))
                line.addLine(to: CGPoint(x: x(hover), y: size.height))
                ctx.stroke(line, with: .color(.white.opacity(0.35)), lineWidth: 0.75)
            }
        }
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
        .onContinuousHover { phase in
            switch phase {
            case .active(let loc):
                guard count > 0 else { return }
                // Plot width: panel 270 − padding 16 − axis 38 − spacing 4.
                let width = 270.0 - 16 - 38 - 4
                let idx = Int((loc.x / width * Double(max(count - 1, 0))).rounded())
                model.profileHoverIndex = min(max(idx, 0), count - 1)
            case .ended:
                model.profileHoverIndex = nil
            }
        }
    }

    @ViewBuilder
    private func hoverReadout(profile: LineProfile, channels: [Int], bundle b: ChannelBundle) -> some View {
        if let i = model.profileHoverIndex, profile.points.indices.contains(i) {
            HStack(spacing: 8) {
                Text(verbatim: "x \(profile.points[i].x) y \(profile.points[i].y)")
                    .foregroundStyle(Darkroom.tertiary)
                ForEach(channels, id: \.self) { c in
                    HStack(spacing: 3) {
                        Circle().fill(b.channels[c].display.tint.color).frame(width: 5, height: 5)
                        Text(verbatim: Fmt.grouped(profile.values[c][i])).foregroundStyle(Darkroom.text)
                    }
                }
            }
            .font(.system(size: 9.5, design: .monospaced))
            .lineLimit(1)
        } else {
            Text("Hover the plot to read raw uint16 values")
                .font(.system(size: 9.5))
                .foregroundStyle(Darkroom.tertiary)
        }
    }
}

// MARK: - Inspector toggles (scale bar · ruler · split grid)

struct OverlayToggleButtons: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 4) {
            Button { model.toggleScaleBar() } label: {
                Text("µm").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showScaleBar && model.canShowScaleBar))
            .disabled(!model.canShowScaleBar)
            .help(model.canShowScaleBar ? "Calibrated scale bar (B)" : "Scale bar needs µm/px calibration in the file")
            Button { model.toggleRulerMode() } label: {
                Image(systemName: "ruler")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.rulerMode))
            .disabled(model.bundle == nil || model.splitGrid)
            .help("Ruler & line profile: drag to measure, ⌥-drag pans, Esc clears (R)")
            Button { model.toggleSplitGrid() } label: {
                Image(systemName: "square.grid.2x2")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.splitGrid))
            .disabled(!model.canSplitGrid)
            .help("Split channel grid: every channel + composite, synchronized (G)")
        }
    }
}

// MARK: - LUT helpers

/// Tiny gradient preview of a LUT.
struct LUTSwatch: View {
    let lut: ChannelLUT

    var body: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(LinearGradient(colors: Self.colors(lut), startPoint: .leading, endPoint: .trailing))
            .overlay(RoundedRectangle(cornerRadius: 1.5).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
    }

    static func colors(_ lut: ChannelLUT) -> [Color] {
        let ts: [Float] = [0, 0.25, 0.5, 0.75, 1]
        func c(_ v: SIMD3<Float>) -> Color { Color(red: Double(v.x), green: Double(v.y), blue: Double(v.z)) }
        switch lut {
        case .tint: return [ChannelTint.green.color, ChannelTint.magenta.color, ChannelTint.cyan.color]
        case .grayscale: return [.black, .white]
        case .invertedGray: return [.white, .black]
        case .fire: return ts.map { c(ChannelLUT.evaluateFire($0)) }
        case .viridis: return ts.map { c(ChannelLUT.evaluateViridis($0)) }
        case .cyanHot: return ts.map { c(ChannelLUT.evaluateCyanHot($0)) }
        }
    }

    static func help(for lut: ChannelLUT) -> String {
        switch lut {
        case .tint: return "Additive wavelength tint"
        case .grayscale: return "Grayscale luminance"
        case .fire: return "Inferno/Fire heatmap: faint signal and background gradients"
        case .viridis: return "Viridis: perceptually uniform, colour-blind safe"
        case .cyanHot: return "Cyan Hot: teal → cyan → white peaks"
        case .invertedGray: return "Inverted gray: black ink on white (solo for publication checks)"
        }
    }
}

/// Compact LUT picker for the QuickView HUD (all 6 LUTs without cramping the top bar).
struct LUTMenu: View {
    let selection: ChannelLUT?
    let onPick: (ChannelLUT) -> Void

    var body: some View {
        Menu {
            ForEach(ChannelLUT.allCases, id: \.self) { lut in
                Button {
                    onPick(lut)
                } label: {
                    if lut == selection {
                        Label(LUTSwatch.help(for: lut), systemImage: "checkmark")
                    } else {
                        Text(verbatim: LUTSwatch.help(for: lut))
                    }
                }
            }
        } label: {
            HStack(spacing: 5) {
                LUTSwatch(lut: selection ?? .tint).frame(width: 16, height: 6)
                Text(verbatim: "LUT \(selection?.shortLabel ?? "Mixed")")
                    .font(.system(size: 11, weight: .medium))
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
    }
}
