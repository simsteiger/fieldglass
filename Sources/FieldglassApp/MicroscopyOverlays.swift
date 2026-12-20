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
            if showWorkbench, let roi = model.spotROIRect, roi.width >= AppModel.minROISizePx, roi.height >= AppModel.minROISizePx {
                CanvasROIOverlay(model: model, roi: roi)
            }
            if showWorkbench, let id = model.selectedCellID, let b = model.bundle {
                let bottomPad: CGFloat = (model.showClipOverlay || model.activeCompare == .difference) ? 46 : 12
                CellInspectorCard(model: model, bundle: b, id: id)
                    .padding(.top, model.lineProfile != nil ? 76 : 12)
                    .padding(.horizontal, 12)
                    .padding(.bottom, bottomPad)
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
                LineProfilePanel(model: model, showWorkbench: showWorkbench)
                    .padding(.leading, 12)
                    .padding(.bottom, (model.showClipOverlay || model.activeCompare == .difference) ? 46 : 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
            }
            // Top-center floating tool bar (generously clears titlebar AND Split-Grid tile labels!)
            if showWorkbench {
                VStack(spacing: 10) {
                    if model.showStitchSeams, let overlay = model.bundle?.stitchOverlay {
                        StitchSeamTopRibbon(model: model, overlay: overlay)
                    }
                    if model.showSpotiflowOverlay, let ds = model.effectiveSpotiflow {
                        SpotiflowTopRibbon(model: model, dataset: ds)
                    }
                    if model.spotROIMode {
                        HStack(spacing: 6) {
                            Image(systemName: "crop")
                                .foregroundStyle(WorkbenchPalette.emerald)
                            Text("Drag a Crop / ROI box on the image (3D Z-View · Export · Spots) · Esc cancels")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            Button { model.toggleSpotROIMode(autoOpenInvestigator: false) } label: {
                                Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Darkroom.secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Capsule().fill(Color.black.opacity(0.80)))
                        .overlay(Capsule().strokeBorder(WorkbenchPalette.emerald.opacity(0.55)))
                        .fixedSize()
                    }
                }
                .padding(.top, model.activeCompare == .wipe ? 68 : (model.gridLayout != nil ? 44 : 36))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                // Separate bottom-center ROI action bar so ROI actions NEVER crowd the top Spotiflow control bar!
                if !model.spotROIMode,
                   let roi = model.spotROIRect,
                   roi.width >= AppModel.minROISizePx,
                   roi.height >= AppModel.minROISizePx {
                    CanvasROIActionRibbon(model: model, roi: roi)
                        .padding(.bottom, (model.showClipOverlay && model.activeCompare != .difference) ? 46 : 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }
            }
            if model.showClipOverlay, model.activeCompare != .difference {
                ClipLegendPill(model: model)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

// MARK: - Unified Canvas Crop / ROI Box Overlay & Floating Action Ribbon (X)

struct CanvasROIOverlay: View {
    let model: AppModel
    let roi: CGRect

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        Canvas { ctx, _ in
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            for tile in tiles where tile.channelIndex == -1 || tiles.count == 1 {
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                let vr = CGRect(
                    x: ox + CGFloat(roi.minX) * pxScale,
                    y: oy + CGFloat(roi.minY) * pxScale,
                    width: CGFloat(roi.width) * pxScale,
                    height: CGFloat(roi.height) * pxScale
                )
                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))
                    layerCtx.fill(Path(vr), with: .color(WorkbenchPalette.emerald.opacity(0.10)))
                    layerCtx.stroke(Path(vr), with: .color(Color.black.opacity(0.75)), lineWidth: 3.0)
                    layerCtx.stroke(Path(vr), with: .color(WorkbenchPalette.emerald.opacity(0.95)),
                                    style: StrokeStyle(lineWidth: 1.6, dash: [6, 4]))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

struct CanvasROIActionRibbon: View {
    let model: AppModel
    let roi: CGRect

    var body: some View {
        let umSuffix: String = {
            guard let um = model.bundle?.physicalSizeXUm, um > 0 else { return "" }
            return String(format: " (%.1f × %.1f µm)", roi.width * um, roi.height * um)
        }()
        HStack(spacing: 6) {
            Image(systemName: "crop")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text(verbatim: "ROI \(Int(roi.width))×\(Int(roi.height)) px\(umSuffix)")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
            if model.canOpenZOrtho {
                Button {
                    model.presentSheet(.zOrtho(.cell(cellID: nil, rect: roi, title: "Cropped ROI (\(Int(roi.width))×\(Int(roi.height)))")))
                } label: {
                    Label("3D Z-View", systemImage: "cube")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .help("Extract this exact cropped ROI across all Z planes from .ims / Z-stack")
            }
            Button {
                model.presentExportPanel(scope: .custom)
            } label: {
                Label("Crop & Export…", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Open Export Studio pre-cropped to this ROI (PNG, TIFF, Overview+Inset, Raw 16-bit TIFF)")
            if model.effectiveSpotiflow != nil {
                Button {
                    model.openSpotiflowInvestigator(scope: .region(minX: roi.minX, minY: roi.minY, maxX: roi.maxX, maxY: roi.maxY))
                } label: {
                    Label("Spots", systemImage: "sparkles")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Investigate Spotiflow detections strictly inside this ROI")
            }
            Button { model.clearSpotROI() } label: {
                Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .help("Clear ROI box (Esc)")
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill(Color.black.opacity(0.84)))
        .overlay(Capsule().strokeBorder(WorkbenchPalette.emerald.opacity(0.55)))
        .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
        .fixedSize()
    }
}

// MARK: - Clip (HiLo + 65535 saturation) legend pill

private struct ClipLegendPill: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            Text("CLIP")
                .font(.system(size: 9, weight: .heavy, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(Darkroom.secondary)
            swatch(Color(red: 0.10, green: 0.44, blue: 1.0), "≤ B crushed")
            swatch(Color(red: 1.0, green: 0.24, blue: 0.10), "≥ W clipped")
            swatch(Color(red: 1.0, green: 0.08, blue: 0.72), "65535 sat")
            Button { model.toggleClipOverlay() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .help("Hide clipping overlay (C)")
        }
        .font(.system(size: 10, weight: .semibold, design: .monospaced))
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(Capsule().fill(Color.black.opacity(0.76)))
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
        .shadow(color: .black.opacity(0.45), radius: 8, y: 3)
        .fixedSize()
    }

    private func swatch(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(verbatim: label).foregroundStyle(Darkroom.text)
        }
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
                // Clear macOS window traffic lights on the top-left tile (titlebar ~32 pt)
                let topClear: CGFloat = (r.minX < 90 && r.minY < 32) ? 36 : (r.minY + 8)
                label(for: tile.channelIndex)
                    .offset(x: r.minX + 8, y: topClear)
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

// MARK: - Ruler line + perpendicular width band + clamped badge (supports drag & click-2-points)

private struct RulerOverlay: View {
    let model: AppModel

    var body: some View {
        if let r = model.ruler {
            let s = max(model.backingScale, 0.5)
            let viewW = max(1, model.viewportPixelSize.width / s)
            let viewH = max(1, model.viewportPixelSize.height / s)
            let a = model.viewPoint(fromImage: r.start)
            let b = model.viewPoint(fromImage: r.end)
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = (dx * dx + dy * dy).squareRoot()
            let awaiting = model.rulerAwaitingSecondClick

            ZStack(alignment: .topLeading) {
                if len >= 1.0 {
                    let ux = dx / len, uy = dy / len
                    let nx = -uy, ny = ux
                    let tickN = CGPoint(x: nx * 6, y: ny * 6)
                    // Translucent perpendicular width corridor rails when width > 1 px
                    if model.rulerLineWidthPx > 1 {
                        let halfBandPt = CGFloat(Double(model.rulerLineWidthPx) * 0.5 * model.scale / s)
                        let bx = nx * halfBandPt, by = ny * halfBandPt
                        Path { p in
                            p.move(to: CGPoint(x: a.x - bx, y: a.y - by))
                            p.addLine(to: CGPoint(x: b.x - bx, y: b.y - by))
                            p.addLine(to: CGPoint(x: b.x + bx, y: b.y + by))
                            p.addLine(to: CGPoint(x: a.x + bx, y: a.y + by))
                            p.closeSubpath()
                        }
                        .fill(Darkroom.amber.opacity(0.12))
                        Path { p in
                            p.move(to: CGPoint(x: a.x - bx, y: a.y - by))
                            p.addLine(to: CGPoint(x: b.x - bx, y: b.y - by))
                            p.move(to: CGPoint(x: a.x + bx, y: a.y + by))
                            p.addLine(to: CGPoint(x: b.x + bx, y: b.y + by))
                        }
                        .stroke(Darkroom.amber.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    }

                    Path { p in
                        p.move(to: a); p.addLine(to: b)
                        p.move(to: CGPoint(x: a.x - tickN.x, y: a.y - tickN.y)); p.addLine(to: CGPoint(x: a.x + tickN.x, y: a.y + tickN.y))
                        p.move(to: CGPoint(x: b.x - tickN.x, y: b.y - tickN.y)); p.addLine(to: CGPoint(x: b.x + tickN.x, y: b.y + tickN.y))
                    }
                    .stroke(Color.black.opacity(0.7), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))

                    Path { p in
                        p.move(to: a); p.addLine(to: b)
                        p.move(to: CGPoint(x: a.x - tickN.x, y: a.y - tickN.y)); p.addLine(to: CGPoint(x: a.x + tickN.x, y: a.y + tickN.y))
                        p.move(to: CGPoint(x: b.x - tickN.x, y: b.y - tickN.y)); p.addLine(to: CGPoint(x: b.x + tickN.x, y: b.y + tickN.y))
                    }
                    .stroke(Darkroom.amber, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: awaiting ? [5, 3] : []))
                }

                // Crisp start pin when awaiting second click
                if awaiting {
                    Circle().fill(Darkroom.amber).frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.85), lineWidth: 1.2))
                        .offset(x: a.x - 3.5, y: a.y - 3.5)
                }

                if let i = model.profileHoverIndex, let profile = model.lineProfile, profile.points.indices.contains(i) {
                    let pt = profile.points[i]
                    let v = model.viewPoint(fromImage: CGPoint(x: Double(pt.x) + 0.5, y: Double(pt.y) + 0.5))
                    Circle().fill(Color.white).frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.8), lineWidth: 1))
                        .offset(x: v.x - 3.5, y: v.y - 3.5)
                }

                if let m = model.rulerMeasurement {
                    let badgeText = Self.badge(m, widthPx: model.rulerLineWidthPx)
                    let rawX = max(b.x, a.x) + 10
                    let clampedX = min(max(rawX, 12), max(12, viewW - 190))
                    let clampedY = min(max((a.y + b.y) / 2 - 10, 42), max(42, viewH - 36))
                    Text(verbatim: badgeText)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.black.opacity(0.76)))
                        .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.55)))
                        .fixedSize()
                        .offset(x: clampedX, y: clampedY)
                } else if awaiting {
                    let clampedX = min(max(a.x + 12, 12), max(12, viewW - 170))
                    let clampedY = min(max(a.y - 12, 42), max(42, viewH - 36))
                    Text("Click 2nd point · Esc")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(Capsule().fill(Color.black.opacity(0.78)))
                        .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.55)))
                        .fixedSize()
                        .offset(x: clampedX, y: clampedY)
                }
            }
            .allowsHitTesting(false)
        }
    }

    static func badge(_ m: (px: Double, um: Double?, angle: Double), widthPx: Int = 1) -> String {
        var parts: [String] = []
        if let um = m.um { parts.append(um >= 100 ? String(format: "%.1f µm", um) : String(format: "%.2f µm", um)) }
        parts.append(String(format: "%.1f px", m.px))
        if widthPx > 1 { parts.append("w=\(widthPx)") }
        parts.append(String(format: "%.1f°", m.angle))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Live multi-channel 1D + 2D Straightened Line Profile + Line Width + 3D Line-Z

private struct LineProfilePanel: View {
    let model: AppModel
    var showWorkbench = true

    var body: some View {
        if let profile = model.lineProfile, let b = model.bundle {
            let visible = b.channels.indices.filter { b.channels[$0].display.isVisible && $0 < profile.values.count }
            let bounds = valueBounds(profile: profile, channels: visible)
            let lo = bounds.lo
            let hi = bounds.hi
            let mode = model.rulerProfileMode

            VStack(alignment: .leading, spacing: 6) {
                // Header: Title, length, 3D Line-Z, Copy CSV, Close
                HStack(spacing: 5) {
                    Text("Line Profile")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: "\(profile.points.count) px")
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                    Spacer(minLength: 4)
                    if showWorkbench && model.canOpenZOrtho {
                        Button { model.openZOrthoForRuler() } label: {
                            Label("3D Z", systemImage: "cube")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Extract oblique 3D Line-Z cross-section across all Z slices of the original .ims or Z-stack")
                    }
                    Button { model.copyProfileCSV() } label: {
                        Label("CSV", systemImage: "tablecells")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Copy x, y and width-averaged raw uint16 values of every channel along the line")
                    Button { model.clearRuler() } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Darkroom.secondary)
                    .help("Clear ruler line (Esc)")
                }

                // Line width selector (`1 · 3 · 5 · 11 · 21 px`) + View mode (`1D / 2D / 1D+2D`)
                HStack(spacing: 4) {
                    Text("W")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                    ForEach([1, 3, 5, 11, 21], id: \.self) { w in
                        Button("\(w)") { model.rulerLineWidthPx = w }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.rulerLineWidthPx == w))
                            .help("Average intensity across \(w) px perpendicular to the ruler line")
                    }
                    Spacer(minLength: 4)
                    ForEach(LineProfileViewMode.allCases, id: \.self) { m in
                        Button(m.rawValue) { model.rulerProfileMode = m }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: mode == m))
                    }
                }

                // 2D Straightened Channel Strip View (when `strip2D` or `both`)
                if mode == .strip2D || mode == .both {
                    strip2DView(profile: profile, channels: visible, bundle: b)
                }

                // 1D Multi-Channel Curve Plot (when `curve1D` or `both`)
                if mode == .curve1D || mode == .both {
                    HStack(alignment: .top, spacing: 4) {
                        VStack(alignment: .trailing) {
                            Text(verbatim: Fmt.grouped(hi))
                            Spacer(minLength: 0)
                            Text(verbatim: Fmt.grouped(lo))
                        }
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 40)
                        plot(profile: profile, channels: visible, bundle: b, lo: lo, hi: hi)
                    }
                    .frame(height: 74)
                }

                hoverReadout(profile: profile, channels: visible, bundle: b)
            }
            .padding(9)
            .frame(width: 348)
            .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card.opacity(0.95)))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
            .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
        }
    }

    private func valueBounds(profile: LineProfile, channels: [Int]) -> (lo: UInt16, hi: UInt16) {
        var lo: UInt16 = .max
        var hi: UInt16 = 0
        for c in channels {
            for v in profile.values[c] {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
        }
        if lo == .max { return (0, 1) }
        return (lo, max(hi, lo &+ 1))
    }

    private func strip2DView(profile: LineProfile, channels: [Int], bundle b: ChannelBundle) -> some View {
        let count = profile.points.count
        let hover = model.profileHoverIndex
        let bandH: CGFloat = profile.widthPx > 1 ? min(26, max(12, CGFloat(profile.widthPx) * 1.4)) : 12

        return VStack(spacing: 3) {
            ForEach(channels, id: \.self) { c in
                let ch = b.channels[c]
                HStack(spacing: 4) {
                    Text(verbatim: ch.wavelengthNm.map { "\($0)" } ?? "C\(c + 1)")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ch.display.tint.color)
                        .frame(width: 40, alignment: .trailing)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            if let img = renderStripCGImage(profile: profile, channelIndex: c, display: ch.display) {
                                Image(nsImage: NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height)))
                                    .resizable()
                                    .interpolation(.none)
                            }
                            if let hover, hover < count {
                                let hx = count > 1 ? CGFloat(hover) / CGFloat(count - 1) * geo.size.width : geo.size.width * 0.5
                                Rectangle()
                                    .fill(Color.white.opacity(0.55))
                                    .frame(width: 1, height: geo.size.height)
                                    .offset(x: hx)
                                    .allowsHitTesting(false)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.white.opacity(0.10)))
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let loc):
                                guard count > 0, geo.size.width > 1 else { return }
                                let idx = Int((loc.x / geo.size.width * Double(max(count - 1, 0))).rounded())
                                model.profileHoverIndex = min(max(idx, 0), count - 1)
                            case .ended:
                                model.profileHoverIndex = nil
                            }
                        }
                    }
                    .frame(height: bandH)
                }
            }
        }
    }

    private func renderStripCGImage(profile: LineProfile, channelIndex c: Int, display d: ChannelDisplaySettings) -> CGImage? {
        let cols = profile.points.count
        let rows = profile.widthPx
        guard cols > 0, rows > 0, c < profile.stripValues.count else { return nil }
        let raw = profile.stripValues[c]
        guard raw.count >= rows * cols else { return nil }
        var rgba = [UInt8](repeating: 0, count: rows * cols * 4)
        let lo = Float(d.blackPoint)
        let invSpan = 1.0 / Float(max(1, Int(d.whitePoint) - Int(d.blackPoint)))
        let g = max(0.05, d.gamma)
        for i in 0..<(rows * cols) {
            let t = pow(min(max((Float(raw[i]) - lo) * invSpan, 0), 1), g)
            let rgb: SIMD3<Float> = switch d.lut {
            case .tint: SIMD3(d.tint.r * t, d.tint.g * t, d.tint.b * t)
            case .grayscale: SIMD3(t, t, t)
            case .invertedGray: SIMD3(1 - t, 1 - t, 1 - t)
            case .fire: ChannelLUT.evaluateFire(t)
            case .viridis: ChannelLUT.evaluateViridis(t)
            case .cyanHot: ChannelLUT.evaluateCyanHot(t)
            }
            let p = i * 4
            rgba[p] = UInt8(min(255, max(0, Int((rgb.x * 255).rounded()))))
            rgba[p + 1] = UInt8(min(255, max(0, Int((rgb.y * 255).rounded()))))
            rgba[p + 2] = UInt8(min(255, max(0, Int((rgb.z * 255).rounded()))))
            rgba[p + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: cols, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cols * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private func plot(profile: LineProfile, channels: [Int], bundle b: ChannelBundle, lo: UInt16, hi: UInt16) -> some View {
        let count = profile.points.count
        let hover = model.profileHoverIndex
        return GeometryReader { geo in
            Canvas { ctx, size in
                let span = Double(hi) - Double(lo)
                let step = max(1, count / max(1, Int(size.width * 2)))
                func x(_ i: Int) -> Double { count > 1 ? Double(i) / Double(count - 1) * size.width : size.width / 2 }
                func y(_ v: UInt16) -> Double { size.height - (Double(v) - Double(lo)) / span * size.height }
                for c in channels {
                    let vals = profile.values[c]
                    var path = Path()
                    var first = true
                    var i = 0
                    while i < count {
                        let p = CGPoint(x: x(i), y: y(vals[i]))
                        if first { path.move(to: p); first = false } else { path.addLine(to: p) }
                        i += step
                    }
                    if count > 1 && (count - 1) % step != 0 {
                        path.addLine(to: CGPoint(x: x(count - 1), y: y(vals[count - 1])))
                    }
                    ctx.stroke(path, with: .color(b.channels[c].display.tint.color), lineWidth: 1.25)
                }
                if let hover, hover < count {
                    var line = Path()
                    line.move(to: CGPoint(x: x(hover), y: 0))
                    line.addLine(to: CGPoint(x: x(hover), y: size.height))
                    ctx.stroke(line, with: .color(.white.opacity(0.4)), lineWidth: 0.75)
                }
            }
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    guard count > 0, geo.size.width > 1 else { return }
                    let idx = Int((loc.x / geo.size.width * Double(max(count - 1, 0))).rounded())
                    model.profileHoverIndex = min(max(idx, 0), count - 1)
                case .ended:
                    model.profileHoverIndex = nil
                }
            }
        }
    }

    @ViewBuilder
    private func hoverReadout(profile: LineProfile, channels: [Int], bundle b: ChannelBundle) -> some View {
        if let i = model.profileHoverIndex, profile.points.indices.contains(i) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "x \(profile.points[i].x)  y \(profile.points[i].y)" + (profile.widthPx > 1 ? "  (\(profile.widthPx)-px avg)" : ""))
                    .foregroundStyle(Darkroom.tertiary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 6)], alignment: .leading, spacing: 2) {
                    ForEach(channels, id: \.self) { c in
                        HStack(spacing: 3) {
                            Circle().fill(b.channels[c].display.tint.color).frame(width: 5, height: 5)
                            Text(verbatim: Fmt.grouped(profile.values[c][i])).foregroundStyle(Darkroom.text)
                        }
                    }
                }
            }
            .font(.system(size: 9.5, design: .monospaced))
        } else {
            Text("Hover strip or plot to inspect raw uint16 values · drag or click 2 points")
                .font(.system(size: 9.5))
                .foregroundStyle(Darkroom.tertiary)
        }
    }
}

// MARK: - Inspector toggles (scale bar · split grid · ruler · crop/ROI)

struct OverlayToggleButtons: View {
    let model: AppModel
    var allowWorkbenchTools = true

    var body: some View {
        HStack(spacing: 4) {
            Button { model.toggleScaleBar() } label: {
                Text("µm").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showScaleBar && model.canShowScaleBar))
            .disabled(!model.canShowScaleBar)
            .help(model.canShowScaleBar ? "Calibrated scale bar (B)" : "Scale bar needs µm/px calibration in the file")
            Button { model.toggleSplitGrid() } label: {
                Image(systemName: "square.grid.2x2")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.splitGrid))
            .disabled(!model.canSplitGrid)
            .help("Split channel grid: every channel + composite, synchronized (G)")
            Button { model.toggleRulerMode() } label: {
                Image(systemName: "ruler")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.rulerMode || model.ruler != nil))
            .disabled(model.bundle == nil || model.splitGrid)
            .help("Ruler & 1D/2D line profile: drag or click 2 points · click again or Esc to clear (R)")
            if allowWorkbenchTools {
                Button { model.toggleSpotROIMode(autoOpenInvestigator: false) } label: {
                    Image(systemName: "crop")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotROIMode || model.spotROIRect != nil))
                .disabled(model.bundle == nil || model.splitGrid)
                .help("Crop / ROI box (X): drag region for 3D Z-View, Crop & Export, or Spotiflow · click again or Esc to clear")
            }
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
