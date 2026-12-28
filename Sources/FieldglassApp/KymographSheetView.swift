import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Interactive Line × T Kymograph & Velocity Studio

@MainActor
@Observable
private final class KymographProgressRelay {
    var fraction: Double = 0
    var activeToken: Int = 0
    nonisolated init() {}
}

struct KymographSheetView: View {
    let model: AppModel

    @Environment(\.dismiss) private var dismiss

    @ViewState private var progressRelay = KymographProgressRelay()

    @ViewState private var isComputing = true
    @ViewState private var errorMessage: String? = nil
    @ViewState private var result: KymographResult? = nil
    @ViewState private var renderedCGImage: CGImage? = nil
    @ViewState private var renderedNSImage: NSImage? = nil
    @ViewState private var visibleChannelIDs: Set<Int> = []
    @ViewState private var selectedCSVChannelID: Int = 0
    @ViewState private var computeToken: Int = 0
    @ViewState private var computeTask: Task<Void, Never>? = nil

    // Snapshot metadata of the ruler & stack used to build the displayed kymograph
    @ViewState private var snapshotLineWidthPx: Int = 1
    @ViewState private var snapshotZLabel: String = ""

    // Interactive 2-click / drag velocity track in kymograph coordinates:
    // x in [0, lineSteps - 1], y in [0, timeFrames - 1]
    @ViewState private var trackStart: CGPoint? = nil
    @ViewState private var trackEnd: CGPoint? = nil
    @ViewState private var awaitingSecondClick: Bool = false
    @ViewState private var hoverKymoPoint: CGPoint? = nil
    @ViewState private var keyMonitor: Any? = nil

    private var effectiveTrackEnd: CGPoint? {
        if let end = trackEnd { return end }
        if awaitingSecondClick, let hover = hoverKymoPoint { return hover }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if let res = result {
                controlsStrip(res)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                if let err = errorMessage, !isComputing {
                    inlineErrorBanner(err)
                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                }
                ZStack(alignment: .top) {
                    kymographWorkspace(res)
                    if isComputing {
                        recomputingOverlay
                            .padding(.top, 10)
                            .padding(.horizontal, 14)
                    }
                }
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                velocityReadoutBar(res)
            } else if isComputing {
                loadingBody
            } else {
                emptyOrErrorBody
            }
        }
        .frame(minWidth: 720, idealWidth: 920, minHeight: 520, idealHeight: 650)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            startComputation()
            model.registerSubwindowEscapeHandler(for: .kymograph) {
                if awaitingSecondClick || trackStart != nil {
                    clearTrack()
                    return true
                }
                return false
            }
            installKeyMonitor()
        }
        .onChange(of: model.kymographRequestToken) { _, _ in
            startComputation()
        }
        .onDisappear {
            model.unregisterSubwindowEscapeHandler(for: .kymograph)
            removeKeyMonitor()
            computeTask?.cancel()
            computeTask = nil
        }
        .onExitCommand {
            if awaitingSecondClick || trackStart != nil {
                clearTrack()
            } else {
                closeKymograph()
            }
        }
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("Kymograph")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .fixedSize()

            ViewThatFits(in: .horizontal) {
                // Full layout (>= ~860 px)
                HStack(spacing: 8) {
                    if let res = result {
                        dimensionSummaryPill(res)
                    }
                    Spacer(minLength: 6)
                    headerActions(compact: false)
                }

                // Compact layout (720 px min width): icon-only Refresh + concise Copy/CSV labels so dimension pill stays crisp
                HStack(spacing: 6) {
                    if let res = result {
                        dimensionSummaryPill(res)
                    }
                    Spacer(minLength: 4)
                    headerActions(compact: true)
                }

                // Ultra-narrow fallback: concise px × T badge so dimensions remain visible at 720 px min width
                HStack(spacing: 6) {
                    if let res = result {
                        Text(verbatim: "\(res.lineSteps) px × \(res.timeFrames) T")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                            .lineLimit(1)
                            .fixedSize()
                            .help(headerDimensionSummary(res))
                    }
                    Spacer(minLength: 2)
                    headerActions(compact: true)
                }
            }

            Divider().frame(height: 16).overlay(Darkroom.hairline)

            WorkbenchWindowTrailingControls(model: model, kind: .kymograph, showPin: true, onClose: closeKymograph)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func dimensionSummaryPill(_ res: KymographResult) -> some View {
        let summary = headerDimensionSummary(res)
        return Text(verbatim: summary)
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Darkroom.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.white.opacity(0.06)))
            .lineLimit(1)
            .truncationMode(.tail)
            .help(summary)
    }

    @ViewBuilder
    private func headerActions(compact: Bool) -> some View {
        Button {
            startComputation()
        } label: {
            if compact {
                Image(systemName: "arrow.clockwise")
            } else {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
        .fixedSize()
        .disabled(isComputing || model.bundle == nil || model.ruler == nil)
        .help("Recompute Line × T kymograph from the active ruler line")

        Button {
            copyPNGToClipboard()
        } label: {
            if compact {
                Label("Copy", systemImage: "doc.on.doc")
            } else {
                Label("Copy PNG", systemImage: "doc.on.doc")
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
        .fixedSize()
        .disabled(renderedCGImage == nil)
        .help("Copy 300 DPI kymograph composite PNG to clipboard")

        Button {
            exportPNG()
        } label: {
            Label("Export PNG…", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
        .fixedSize()
        .disabled(renderedCGImage == nil)
        .help("Save kymograph composite as a 300 DPI PNG image")

        Button {
            exportCSV()
        } label: {
            if compact {
                Label("CSV…", systemImage: "tablecells")
            } else {
                Label("Export CSV…", systemImage: "tablecells")
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
        .fixedSize()
        .disabled(result == nil)
        .help("Export the selected channel's Space × Time intensity matrix as CSV")
    }

    private func headerDimensionSummary(_ res: KymographResult) -> String {
        var parts: [String] = []
        if let dx = res.pixelStepUm, dx.isFinite, dx > 0 {
            let totalUm = Double(max(1, res.lineSteps - 1)) * dx
            parts.append(String(format: "%.1f µm (%d px)", totalUm, res.lineSteps))
        } else {
            parts.append("\(res.lineSteps) px")
        }
        if let dt = res.frameIntervalSec, dt.isFinite, dt > 0 {
            let totalSec = Double(max(1, res.timeFrames - 1)) * dt
            parts.append(String(format: "%d T (%.1f s)", res.timeFrames, totalSec))
        } else {
            parts.append("\(res.timeFrames) T")
        }
        if snapshotLineWidthPx > 1 {
            parts.append("w=\(snapshotLineWidthPx)")
        }
        if !snapshotZLabel.isEmpty {
            parts.append(snapshotZLabel)
        }
        return parts.joined(separator: " × ")
    }

    // MARK: - Channel Toggles & CSV Channel Picker Strip

    private func controlsStrip(_ res: KymographResult) -> some View {
        HStack(spacing: 8) {
            Text("Channels")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(res.channels) { ch in
                        let isOn = visibleChannelIDs.contains(ch.id)
                        let tint = channelColor(ch)
                        Button {
                            toggleChannel(ch.id, in: res)
                        } label: {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(tint)
                                    .frame(width: 7, height: 7)
                                    .opacity(isOn ? 1.0 : 0.30)
                                Text(verbatim: shortChannelLabel(ch))
                                    .font(.system(size: 11, weight: isOn ? .semibold : .medium))
                                    .foregroundStyle(isOn ? Darkroom.text : Darkroom.tertiary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                    .fill(isOn ? tint.opacity(0.18) : Color.white.opacity(0.04))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                    .strokeBorder(isOn ? tint.opacity(0.55) : Darkroom.hairline, lineWidth: 0.7)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(isOn ? "Hide \(ch.label) in kymograph composite" : "Show \(ch.label) in kymograph composite")
                    }

                    if visibleChannelIDs.count < res.channels.count {
                        Button("Show All") {
                            visibleChannelIDs = Set(res.channels.map(\.id))
                            rerenderComposite(for: res)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .fixedSize()
                    }
                }
            }

            Spacer(minLength: 4)

            if res.channels.count > 1 {
                DarkroomPopUp(
                    options: res.channels.map { (value: $0.id, title: shortChannelLabel($0)) },
                    selection: $selectedCSVChannelID,
                    prefix: "CSV",
                    compact: true,
                    helpText: "Channel exported by Export CSV…"
                )
                .fixedSize()
            }

            if trackStart != nil {
                Button {
                    clearTrack()
                } label: {
                    Label("Clear Track", systemImage: "xmark.circle")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Clear velocity measurement track")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.62))
    }

    // MARK: - Main Interactive Kymograph Plot & Axes

    private func kymographWorkspace(_ res: KymographResult) -> some View {
        let spaceUnit = (res.pixelStepUm != nil) ? "Space (µm)" : "Space (px)"
        let timeUnit = (res.frameIntervalSec != nil) ? "Time (s)" : "Time (frames)"

        return VStack(spacing: 6) {
            // Top Space Axis Title + Ticks
            HStack(spacing: 8) {
                Text(verbatim: timeUnit)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(width: 64, alignment: .trailing)

                VStack(spacing: 2) {
                    Text(verbatim: spaceUnit)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(maxWidth: .infinity, alignment: .center)

                    GeometryReader { axisGeo in
                        let w = max(1, axisGeo.size.width)
                        ZStack(alignment: .leading) {
                            Text(verbatim: formatSpaceTick(res, fraction: 0.0))
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: formatSpaceTick(res, fraction: 0.25))
                                .position(x: w * 0.25, y: 7)
                            Text(verbatim: formatSpaceTick(res, fraction: 0.50))
                                .position(x: w * 0.50, y: 7)
                            Text(verbatim: formatSpaceTick(res, fraction: 0.75))
                                .position(x: w * 0.75, y: 7)
                            Text(verbatim: formatSpaceTick(res, fraction: 1.0))
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                    }
                    .frame(height: 14)
                }
            }

            // Main Row: Y Time Axis Ticks + Recessed Darkroom.well Plot Canvas
            HStack(spacing: 8) {
                // Y-Axis Ticks (Top = T0, Bottom = T_end)
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(0..<5, id: \.self) { idx in
                        let frac = Double(idx) / 4.0
                        Text(verbatim: formatTimeTick(res, fraction: frac))
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                        if idx < 4 {
                            Spacer(minLength: 0)
                        }
                    }
                }
                .frame(width: 64)
                .padding(.vertical, 2)

                GeometryReader { geo in
                    let plotSize = geo.size
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Darkroom.well)

                        if let nsImg = renderedNSImage {
                            Image(nsImage: nsImg)
                                .resizable()
                                .interpolation(.none)
                                .frame(width: plotSize.width, height: plotSize.height)
                        } else {
                            VStack(spacing: 6) {
                                Image(systemName: "eye.slash")
                                    .font(.system(size: 20, weight: .light))
                                    .foregroundStyle(Darkroom.tertiary)
                                Text("Enable at least one channel above to view the kymograph")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Darkroom.tertiary)
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }

                        // Subtle grid ticks + interactive velocity slope overlay
                        Canvas { ctx, size in
                            // Crisp subtle tick marks along borders (25% / 50% / 75%)
                            var ticks = Path()
                            for frac in [0.25, 0.5, 0.75] {
                                let gx = size.width * frac
                                let gy = size.height * frac
                                ticks.move(to: CGPoint(x: gx, y: 0))
                                ticks.addLine(to: CGPoint(x: gx, y: 5))
                                ticks.move(to: CGPoint(x: gx, y: size.height - 5))
                                ticks.addLine(to: CGPoint(x: gx, y: size.height))
                                ticks.move(to: CGPoint(x: 0, y: gy))
                                ticks.addLine(to: CGPoint(x: 5, y: gy))
                                ticks.move(to: CGPoint(x: size.width - 5, y: gy))
                                ticks.addLine(to: CGPoint(x: size.width, y: gy))
                            }
                            ctx.stroke(ticks, with: .color(Color.white.opacity(0.22)), lineWidth: 0.75)

                            // Subtle live hover crosshair
                            if let hp = hoverKymoPoint {
                                let vp = viewPoint(for: hp, in: res, size: size)
                                var cross = Path()
                                cross.move(to: CGPoint(x: vp.x, y: 0))
                                cross.addLine(to: CGPoint(x: vp.x, y: size.height))
                                cross.move(to: CGPoint(x: 0, y: vp.y))
                                cross.addLine(to: CGPoint(x: size.width, y: vp.y))
                                ctx.stroke(cross, with: .color(Color.white.opacity(0.18)), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                            }

                            // Velocity track slope line + right-triangle guides + endpoint dots
                            if let p0 = trackStart {
                                let v0 = viewPoint(for: p0, in: res, size: size)
                                if let p1 = effectiveTrackEnd {
                                    let v1 = viewPoint(for: p1, in: res, size: size)

                                    // Subtle right-triangle Δx / Δt drop legs
                                    var legs = Path()
                                    legs.move(to: v0)
                                    legs.addLine(to: CGPoint(x: v1.x, y: v0.y))
                                    legs.addLine(to: v1)
                                    ctx.stroke(legs, with: .color(Color.white.opacity(0.30)), style: StrokeStyle(lineWidth: 0.9, dash: [3, 3]))

                                    // Dark halo behind slope line
                                    var slope = Path()
                                    slope.move(to: v0)
                                    slope.addLine(to: v1)
                                    ctx.stroke(slope, with: .color(Color.black.opacity(0.80)), style: StrokeStyle(lineWidth: 3.6, lineCap: .round))
                                    ctx.stroke(
                                        slope,
                                        with: .color(awaitingSecondClick ? Color.white.opacity(0.88) : Darkroom.amber),
                                        style: StrokeStyle(lineWidth: 1.8, lineCap: .round, dash: [6, 4])
                                    )

                                    for ep in [v0, v1] {
                                        let dot = CGRect(x: ep.x - 4.0, y: ep.y - 4.0, width: 8.0, height: 8.0)
                                        ctx.stroke(Path(ellipseIn: dot), with: .color(Color.black.opacity(0.85)), lineWidth: 3.0)
                                        ctx.fill(Path(ellipseIn: dot), with: .color(.white))
                                        ctx.stroke(Path(ellipseIn: dot), with: .color(Darkroom.amber), lineWidth: 1.6)
                                    }
                                } else {
                                    let dot = CGRect(x: v0.x - 4.0, y: v0.y - 4.0, width: 8.0, height: 8.0)
                                    ctx.stroke(Path(ellipseIn: dot), with: .color(Color.black.opacity(0.85)), lineWidth: 3.0)
                                    ctx.fill(Path(ellipseIn: dot), with: .color(Darkroom.amber))
                                }
                            }
                        }
                        .allowsHitTesting(false)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Darkroom.hairlineStrong, lineWidth: 0.8)
                    )
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let loc):
                            hoverKymoPoint = kymoPoint(from: loc, in: res, size: plotSize)
                        case .ended:
                            hoverKymoPoint = nil
                        }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let dist = hypot(
                                    value.location.x - value.startLocation.x,
                                    value.location.y - value.startLocation.y
                                )
                                if dist >= 3.0 {
                                    awaitingSecondClick = false
                                    trackStart = kymoPoint(from: value.startLocation, in: res, size: plotSize)
                                    trackEnd = kymoPoint(from: value.location, in: res, size: plotSize)
                                }
                            }
                            .onEnded { value in
                                let dist = hypot(
                                    value.location.x - value.startLocation.x,
                                    value.location.y - value.startLocation.y
                                )
                                let pt = kymoPoint(from: value.location, in: res, size: plotSize)
                                if dist < 3.0 {
                                    if awaitingSecondClick, trackStart != nil {
                                        trackEnd = pt
                                        awaitingSecondClick = false
                                    } else {
                                        trackStart = pt
                                        trackEnd = nil
                                        awaitingSecondClick = true
                                    }
                                } else {
                                    trackStart = kymoPoint(from: value.startLocation, in: res, size: plotSize)
                                    trackEnd = pt
                                    awaitingSecondClick = false
                                }
                            }
                    )
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Live Velocity Readout Card

    private func velocityReadoutBar(_ res: KymographResult) -> some View {
        HStack(spacing: 12) {
            if let p0 = trackStart, let p1 = effectiveTrackEnd {
                let vel = res.velocity(from: p0, to: p1)
                let dxText: String = {
                    if let um = vel.dxUm {
                        return String(format: "%+.2f µm (%+.1f px)", um, vel.dxPx)
                    }
                    return String(format: "%+.1f px", vel.dxPx)
                }()
                let dtText: String = {
                    if let sec = vel.dtSec {
                        return String(format: "%+.1f frames (%+.2f s)", vel.dtFrames, sec)
                    }
                    return String(format: "%+.1f frames", vel.dtFrames)
                }()
                let speedText: String = {
                    if let umS = vel.umPerSec, let pxF = vel.pxPerFrame {
                        return String(format: "%.3f µm/s · %.2f px/frame", abs(umS), abs(pxF))
                    }
                    if let pxF = vel.pxPerFrame {
                        return String(format: "%.2f px/frame", abs(pxF))
                    }
                    return "Horizontal (Δt = 0)"
                }()

                HStack(spacing: 12) {
                    metricChip(title: "Δx", value: dxText, tint: Darkroom.text)
                    Divider().frame(height: 18).overlay(Darkroom.hairline)
                    metricChip(title: "Δt", value: dtText, tint: Darkroom.text)
                    Divider().frame(height: 18).overlay(Darkroom.hairline)
                    metricChip(
                        title: "Velocity",
                        value: speedText,
                        tint: vel.pxPerFrame != nil ? WorkbenchPalette.emerald : Darkroom.amber
                    )
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))

                Spacer(minLength: 4)

                Button {
                    copyVelocitySummary(dxText: dxText, dtText: dtText, speedText: speedText)
                } label: {
                    Label("Copy Track", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()

                Button("Clear Track") {
                    clearTrack()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "line.diagonal")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Darkroom.amber)
                    Text(awaitingSecondClick
                         ? "Click a second point along the particle trajectory to finish measuring velocity"
                         : "Drag or click 2 points across any moving track to measure Δx, Δt, and velocity")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                if let hp = hoverKymoPoint {
                    Text(verbatim: formatHoverCoord(hp, in: res))
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .fixedSize()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar.opacity(0.75))
    }

    private func metricChip(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)
            Text(verbatim: value)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
        }
    }

    // MARK: - Loading, Recomputing Overlay & Error States

    private var recomputingOverlay: some View {
        let clamped = min(max(progressRelay.fraction, 0.0), 1.0)
        return HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.75)
            Text("Updating kymograph…")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .fixedSize()
            ProgressView(value: clamped)
                .progressViewStyle(.linear)
                .tint(WorkbenchPalette.emerald)
                .frame(width: 150)
            Text(verbatim: String(format: "%.0f%%", clamped * 100.0))
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .frame(width: 34, alignment: .trailing)
            Button("Cancel") {
                computeTask?.cancel()
                computeTask = nil
                isComputing = false
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard, style: .continuous)
                .fill(Darkroom.card.opacity(0.95))
        )
        .overlay(
            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard, style: .continuous)
                .strokeBorder(Darkroom.hairlineStrong, lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
    }

    private func inlineErrorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.amber)
            Text(verbatim: message)
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.text)
                .lineLimit(2)
            Spacer(minLength: 6)
            if model.isDepthColorProjectionActive {
                Button("Max Intensity (MIP)") {
                    model.setZProjectionMode(.max)
                    startComputation()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .help("Switch Z-projection out of Depth Color and recompute")
            }
            Button {
                errorMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss error")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Darkroom.amber.opacity(0.12))
    }

    private var loadingBody: some View {
        VStack(spacing: 12) {
            ProgressView()
                .controlSize(.regular)
            Text("Computing Line × T Kymograph…")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            ProgressView(value: min(max(progressRelay.fraction, 0.0), 1.0))
                .progressViewStyle(.linear)
                .tint(WorkbenchPalette.emerald)
                .frame(width: 260)
            Text(verbatim: String(format: "%.0f%%", min(max(progressRelay.fraction, 0.0), 1.0) * 100.0))
                .font(.system(size: 11, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
            Button("Cancel") {
                computeTask?.cancel()
                computeTask = nil
                isComputing = false
                if result == nil {
                    closeKymograph()
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyOrErrorBody: some View {
        VStack(spacing: 12) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("Kymograph Unavailable")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text(verbatim: errorMessage ?? "Draw a Ruler line (R) on a multi-frame Time-Series stack (T ≥ 2) to generate a kymograph.")
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            HStack(spacing: 8) {
                if model.isDepthColorProjectionActive {
                    Button("Max Intensity (MIP)") {
                        model.setZProjectionMode(.max)
                        startComputation()
                    }
                    .buttonStyle(DarkroomButtonStyle(prominent: true))
                    .help("Switch Z-projection out of Depth Color and recompute kymograph")
                } else if model.bundle != nil && model.ruler != nil {
                    Button("Retry") { startComputation() }
                        .buttonStyle(DarkroomButtonStyle())
                }
                Button("Done") { closeKymograph() }
                    .buttonStyle(DarkroomButtonStyle(prominent: !model.isDepthColorProjectionActive))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Async Kymograph Computation & Instant Composite Rerender

    private func startComputation() {
        computeTask?.cancel()
        computeTask = nil
        errorMessage = nil

        guard let bundle = model.bundle else {
            isComputing = false
            errorMessage = "Open a multi-frame Time-Series stack before generating a kymograph."
            return
        }
        guard !model.isDepthColorProjectionActive else {
            isComputing = false
            errorMessage = "Depth-Color Z-projection is visual-only — disable Depth Color projection (switch to Max, Mean, or Single-Z) before computing quantitative kymographs."
            return
        }
        guard let ruler = model.ruler else {
            isComputing = false
            errorMessage = "Draw a Ruler line (R) across the image first."
            return
        }
        guard let dims = bundle.stackDimensions, dims.sizeT >= 2 else {
            isComputing = false
            errorMessage = "Kymograph requires a Time-Series stack with at least 2 frames (T ≥ 2)."
            return
        }

        let startPx = ruler.start
        let endPx = ruler.end
        let lineWidth = max(1, model.rulerLineWidthPx)
        let zIdx = model.displayZ
        let isMIP = model.isMIP
        let projKind = model.zProjectionMode
        let zRange = model.zProjectionRange
        let initialVisible = Set(bundle.channels.filter(\.display.isVisible).map(\.index))

        snapshotLineWidthPx = lineWidth
        if dims.hasZ && dims.sizeZ > 1 {
            snapshotZLabel = isMIP ? projKind.shortLabel : "Z \(zIdx + 1)/\(dims.sizeZ)"
        } else {
            snapshotZLabel = ""
        }

        computeToken &+= 1
        let token = computeToken
        let relay = progressRelay
        relay.activeToken = token
        relay.fraction = 0.0
        isComputing = true
        clearTrack()

        computeTask = Task {
            do {
                let workTask = Task.detached(priority: .userInitiated) {
                    try await TimeSeriesAnalyzer.computeKymograph(
                        bundle: bundle,
                        startPx: startPx,
                        endPx: endPx,
                        lineWidthPx: lineWidth,
                        zIndex: zIdx,
                        isMIP: isMIP,
                        projectionKind: projKind,
                        zRange: zRange,
                        onProgress: { frac in
                            Task { @MainActor in
                                if relay.activeToken == token {
                                    relay.fraction = frac
                                }
                            }
                        }
                    )
                }
                let res = try await withTaskCancellationHandler {
                    try await workTask.value
                } onCancel: {
                    workTask.cancel()
                }

                guard !Task.isCancelled, token == computeToken else { return }
                let allIDs = Set(res.channels.map(\.id))
                let vis = initialVisible.intersection(allIDs)
                let resolvedVisible = vis.isEmpty ? allIDs : vis

                result = res
                visibleChannelIDs = resolvedVisible
                if !res.channels.contains(where: { $0.id == selectedCSVChannelID }) {
                    selectedCSVChannelID = res.channels.first(where: { resolvedVisible.contains($0.id) })?.id
                        ?? res.channels.first?.id
                        ?? 0
                }
                rerenderComposite(for: res)
                isComputing = false
                relay.fraction = 1.0
                computeTask = nil
            } catch is CancellationError {
                guard token == computeToken else { return }
                isComputing = false
                computeTask = nil
            } catch {
                guard token == computeToken else { return }
                isComputing = false
                errorMessage = error.localizedDescription
                computeTask = nil
            }
        }
    }

    private func toggleChannel(_ id: Int, in res: KymographResult) {
        if visibleChannelIDs.contains(id) {
            visibleChannelIDs.remove(id)
        } else {
            visibleChannelIDs.insert(id)
        }
        rerenderComposite(for: res)
    }

    private func rerenderComposite(for res: KymographResult) {
        if visibleChannelIDs.isEmpty {
            renderedCGImage = nil
            renderedNSImage = nil
            return
        }
        if let cg = res.renderCompositeCGImage(visibleChannelIndices: visibleChannelIDs) {
            renderedCGImage = cg
            renderedNSImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        } else {
            renderedCGImage = nil
            renderedNSImage = nil
        }
    }

    private func clearTrack() {
        trackStart = nil
        trackEnd = nil
        awaitingSecondClick = false
    }

    private func installKeyMonitor() {
        removeKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let consumed: Bool = MainActor.assumeIsolated {
                guard keyCode == 53, modifiers.isEmpty else { return false }
                guard let kymoWin = self.model.windowManager?.window(for: .kymograph),
                      NSApp.keyWindow === kymoWin else {
                    return false
                }
                let isEditingText = (kymoWin.firstResponder as? NSText)?.isEditable == true
                    || (kymoWin.firstResponder as? NSTextField)?.isEditable == true
                guard !isEditingText else { return false }
                guard self.awaitingSecondClick || self.trackStart != nil else { return false }
                self.clearTrack()
                return true
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    // MARK: - Coordinate & Formatting Helpers

    private func kymoPoint(from location: CGPoint, in res: KymographResult, size: CGSize) -> CGPoint {
        let nx = min(max(Double(location.x) / max(1.0, Double(size.width)), 0.0), 1.0)
        let ny = min(max(Double(location.y) / max(1.0, Double(size.height)), 0.0), 1.0)
        let maxX = Double(max(0, res.lineSteps - 1))
        let maxY = Double(max(0, res.timeFrames - 1))
        return CGPoint(
            x: min(max(nx * Double(max(1, res.lineSteps)) - 0.5, 0.0), maxX),
            y: min(max(ny * Double(max(1, res.timeFrames)) - 0.5, 0.0), maxY)
        )
    }

    private func viewPoint(for kymoPt: CGPoint, in res: KymographResult, size: CGSize) -> CGPoint {
        let nx = CGFloat((Double(kymoPt.x) + 0.5) / Double(max(1, res.lineSteps)))
        let ny = CGFloat((Double(kymoPt.y) + 0.5) / Double(max(1, res.timeFrames)))
        return CGPoint(x: nx * size.width, y: ny * size.height)
    }

    private func formatSpaceTick(_ res: KymographResult, fraction: Double) -> String {
        let steps = Double(max(1, res.lineSteps - 1)) * fraction
        if let umStep = res.pixelStepUm, umStep.isFinite, umStep > 0 {
            let um = steps * umStep
            if fraction == 0 { return "0" }
            return um >= 100 ? String(format: "%.0f µm", um) : String(format: "%.1f µm", um)
        }
        return fraction == 0 ? "0" : String(format: "%.0f px", steps)
    }

    private func formatTimeTick(_ res: KymographResult, fraction: Double) -> String {
        let frame = Double(max(1, res.timeFrames - 1)) * fraction
        if let dt = res.frameIntervalSec, dt.isFinite, dt > 0 {
            let sec = frame * dt
            return sec >= 100 ? String(format: "%.0f s", sec) : String(format: "%.1f s", sec)
        }
        return "T\(Int(frame.rounded()) + 1)"
    }

    private func formatHoverCoord(_ pt: CGPoint, in res: KymographResult) -> String {
        let xStr: String = {
            if let umStep = res.pixelStepUm, umStep.isFinite, umStep > 0 {
                return String(format: "x %.1f µm (%.0f px)", Double(pt.x) * umStep, Double(pt.x))
            }
            return String(format: "x %.0f px", Double(pt.x))
        }()
        let tStr: String = {
            if let dt = res.frameIntervalSec, dt.isFinite, dt > 0 {
                return String(format: "t %.2f s (T%d)", Double(pt.y) * dt, Int(Double(pt.y).rounded()) + 1)
            }
            return "T\(Int(Double(pt.y).rounded()) + 1)"
        }()
        return "\(xStr) · \(tStr)"
    }

    private func channelColor(_ ch: KymographChannel) -> Color {
        let rgb = ChannelDisplaySettings(
            blackPoint: ch.blackPoint,
            whitePoint: ch.whitePoint,
            gamma: Float(ch.gamma),
            tint: ChannelTint(name: ch.label, r: Float(ch.tintRGB.0), g: Float(ch.tintRGB.1), b: Float(ch.tintRGB.2)),
            lut: ch.lut,
            customLUTName: ch.customLUTName,
            customLUTPath: ch.customLUTPath
        ).representativeRGB()
        return Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
    }

    private func shortChannelLabel(_ ch: KymographChannel) -> String {
        if let nm = ch.wavelengthNm {
            return "\(nm) nm"
        }
        return ch.label.isEmpty ? "Ch \(ch.id + 1)" : ch.label
    }

    // MARK: - Window Controls & Exports

    private func closeKymograph() {
        computeTask?.cancel()
        computeTask = nil
        model.showKymographSheet = false
        model.closeSubwindow(.kymograph)
        dismiss()
    }

    private func renderExportCGImage() -> CGImage? {
        guard let base = renderedCGImage else { return nil }
        guard let res = result else { return base }

        // Upscale crisp nearest-neighbor if the raw kymograph is very small so pasted figures stay legible
        let minDim = min(base.width, base.height)
        let scale = minDim < 240 ? max(1, min(6, 480 / max(1, minDim))) : 1
        let plotW = max(320, base.width * scale)
        let plotH = max(180, base.height * scale)

        let activeTrack: (p0: CGPoint, p1: CGPoint)? = {
            guard let p0 = trackStart, let p1 = effectiveTrackEnd else { return nil }
            return (p0, p1)
        }()

        let leftMargin = 86
        let rightMargin = 22
        let topMargin = 48
        let bottomMargin = activeTrack != nil ? 40 : 20
        let outW = leftMargin + plotW + rightMargin
        let outH = bottomMargin + plotH + topMargin

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              ) else {
            return base
        }

        // Neutral darkroom graphite background (#0D0D0E)
        ctx.setFillColor(red: 0.051, green: 0.051, blue: 0.055, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: outW, height: outH))

        let plotRect = CGRect(x: leftMargin, y: bottomMargin, width: plotW, height: plotH)
        ctx.setFillColor(red: 0.063, green: 0.063, blue: 0.067, alpha: 1.0)
        ctx.fill(plotRect)

        ctx.interpolationQuality = .none
        ctx.draw(base, in: plotRect)

        // Crisp plot border & axis ticks
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.24)
        ctx.setLineWidth(1.0)
        ctx.stroke(plotRect.insetBy(dx: -0.5, dy: -0.5))

        let tickFractions: [Double] = [0.0, 0.25, 0.50, 0.75, 1.0]
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.42)
        ctx.setLineWidth(1.0)
        for frac in tickFractions {
            let x = plotRect.minX + CGFloat(frac) * plotRect.width
            ctx.move(to: CGPoint(x: x, y: plotRect.maxY))
            ctx.addLine(to: CGPoint(x: x, y: plotRect.maxY + 5.0))
            let y = plotRect.maxY - CGFloat(frac) * plotRect.height
            ctx.move(to: CGPoint(x: plotRect.minX - 5.0, y: y))
            ctx.addLine(to: CGPoint(x: plotRect.minX, y: y))
        }
        ctx.strokePath()

        // Active velocity slope track (when user measured a track)
        if let track = activeTrack {
            func cgPoint(for kymoPt: CGPoint) -> CGPoint {
                let nx = CGFloat((Double(kymoPt.x) + 0.5) / Double(max(1, res.lineSteps)))
                let ny = CGFloat((Double(kymoPt.y) + 0.5) / Double(max(1, res.timeFrames)))
                return CGPoint(
                    x: plotRect.minX + nx * plotRect.width,
                    y: plotRect.maxY - ny * plotRect.height
                )
            }
            let v0 = cgPoint(for: track.p0)
            let v1 = cgPoint(for: track.p1)

            ctx.saveGState()
            ctx.clip(to: plotRect)

            // Right-triangle Δx / Δt drop legs
            ctx.setLineWidth(1.0)
            ctx.setLineDash(phase: 0, lengths: [3.0, 3.0])
            ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.35)
            ctx.move(to: v0)
            ctx.addLine(to: CGPoint(x: v1.x, y: v0.y))
            ctx.addLine(to: v1)
            ctx.strokePath()

            // Dark halo behind slope line
            ctx.setLineDash(phase: 0, lengths: [])
            ctx.setLineCap(.round)
            ctx.setLineWidth(3.8)
            ctx.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.82)
            ctx.move(to: v0)
            ctx.addLine(to: v1)
            ctx.strokePath()

            // Amber dashed velocity slope line
            ctx.setLineWidth(1.8)
            ctx.setLineDash(phase: 0, lengths: [6.0, 4.0])
            ctx.setStrokeColor(red: 1.0, green: 0.71, blue: 0.20, alpha: 0.96)
            ctx.move(to: v0)
            ctx.addLine(to: v1)
            ctx.strokePath()

            ctx.setLineDash(phase: 0, lengths: [])
            for ep in [v0, v1] {
                let dot = CGRect(x: ep.x - 4.0, y: ep.y - 4.0, width: 8.0, height: 8.0)
                ctx.setLineWidth(2.6)
                ctx.setStrokeColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.85)
                ctx.strokeEllipse(in: dot)
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.98)
                ctx.fillEllipse(in: dot)
                ctx.setLineWidth(1.5)
                ctx.setStrokeColor(red: 1.0, green: 0.71, blue: 0.20, alpha: 0.96)
                ctx.strokeEllipse(in: dot)
            }
            ctx.restoreGState()
        }

        // Draw crisp Space / Time axis labels, ticks & velocity readout
        let prevGfx = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = prevGfx }

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor(white: 0.78, alpha: 1.0),
        ]
        let tickAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor(white: 0.72, alpha: 1.0),
        ]

        let spaceTitle = ((res.pixelStepUm != nil) ? "Space (µm)" : "Space (px)") as NSString
        let spaceTitleSz = spaceTitle.size(withAttributes: titleAttrs)
        spaceTitle.draw(
            at: NSPoint(x: plotRect.midX - spaceTitleSz.width * 0.5, y: CGFloat(outH) - spaceTitleSz.height - 6.0),
            withAttributes: titleAttrs
        )

        let timeTitle = ((res.frameIntervalSec != nil) ? "Time (s)" : "Time (fr)") as NSString
        let timeTitleSz = timeTitle.size(withAttributes: titleAttrs)
        timeTitle.draw(
            at: NSPoint(x: plotRect.minX - 8.0 - timeTitleSz.width, y: plotRect.maxY + 8.0),
            withAttributes: titleAttrs
        )

        for (idx, frac) in tickFractions.enumerated() {
            // Top Space ticks
            let xLbl = formatSpaceTick(res, fraction: frac) as NSString
            let xSz = xLbl.size(withAttributes: tickAttrs)
            let rawX = plotRect.minX + CGFloat(frac) * plotRect.width
            let drawX: CGFloat = {
                if idx == 0 { return plotRect.minX }
                if idx == tickFractions.count - 1 { return plotRect.maxX - xSz.width }
                return min(max(plotRect.minX, rawX - xSz.width * 0.5), plotRect.maxX - xSz.width)
            }()
            xLbl.draw(at: NSPoint(x: drawX, y: plotRect.maxY + 8.0), withAttributes: tickAttrs)

            // Left Time ticks (top = T0, bottom = T_end)
            let yLbl = formatTimeTick(res, fraction: frac) as NSString
            let ySz = yLbl.size(withAttributes: tickAttrs)
            let tickY = plotRect.maxY - CGFloat(frac) * plotRect.height
            let drawY: CGFloat = {
                if idx == 0 { return plotRect.maxY - ySz.height }
                if idx == tickFractions.count - 1 { return plotRect.minY }
                return tickY - ySz.height * 0.5
            }()
            yLbl.draw(at: NSPoint(x: plotRect.minX - 8.0 - ySz.width, y: drawY), withAttributes: tickAttrs)
        }

        if let track = activeTrack {
            let vel = res.velocity(from: track.p0, to: track.p1)
            let dxStr = vel.dxUm.map { String(format: "%+.2f µm (%+.1f px)", $0, vel.dxPx) }
                ?? String(format: "%+.1f px", vel.dxPx)
            let dtStr = vel.dtSec.map { String(format: "%+.1f fr (%+.2f s)", vel.dtFrames, $0) }
                ?? String(format: "%+.1f fr", vel.dtFrames)
            let speedStr: String = {
                if let umS = vel.umPerSec, let pxF = vel.pxPerFrame {
                    return String(format: "%.3f µm/s (%.2f px/fr)", abs(umS), abs(pxF))
                }
                if let pxF = vel.pxPerFrame {
                    return String(format: "%.2f px/fr", abs(pxF))
                }
                return "Horizontal (Δt = 0)"
            }()
            let summary = "Track: Δx \(dxStr)  ·  Δt \(dtStr)  ·  v = \(speedStr)" as NSString
            let summaryAttrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
                .foregroundColor: NSColor(red: 1.0, green: 0.71, blue: 0.20, alpha: 0.96),
            ]
            let sSz = summary.size(withAttributes: summaryAttrs)
            summary.draw(
                at: NSPoint(x: plotRect.minX, y: max(6.0, (CGFloat(bottomMargin) - sSz.height) * 0.5)),
                withAttributes: summaryAttrs
            )
        }

        return ctx.makeImage() ?? base
    }

    private func copyPNGToClipboard() {
        guard let cg = renderExportCGImage(),
              let pngData = HeadlessExporter.encodePNGData(cg, dpi: 300) else { return }
        ClipboardAndSaveHelper.copyData(
            pngData,
            type: .png,
            status: "Copied Kymograph (\(cg.width)×\(cg.height) @ 300 DPI PNG) to clipboard",
            model: model
        )
    }

    private func exportPNG() {
        guard let cg = renderExportCGImage(),
              let pngData = HeadlessExporter.encodePNGData(cg, dpi: 300) else { return }
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
        let panel = NSSavePanel()
        panel.title = "Export Line × T Kymograph (PNG)"
        panel.allowedContentTypes = [.png]
        panel.directoryURL = model.bundle?.sourceDirectory
        panel.nameFieldStringValue = "\(stem)_kymograph.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try pngData.write(to: url, options: .atomic)
            model.flashStatus("Exported \(url.lastPathComponent) (300 DPI)")
        } catch {
            model.flashStatus("Export failed: \(error.localizedDescription)")
        }
    }

    private func exportCSV() {
        guard let res = result else { return }
        let ch = res.channels.first(where: { $0.id == selectedCSVChannelID }) ?? res.channels.first
        guard let ch else { return }
        let csv = res.formatCSV(channelIndex: ch.id)
        guard !csv.isEmpty else { return }
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
        let chSlug = FilenameSlugifier.slug(from: ch.label, fallback: "ch\(ch.id + 1)")
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Export Kymograph Matrix (CSV)",
            defaultFilename: "\(stem)_kymograph_\(chSlug).csv",
            allowedContentTypes: [.commaSeparatedText],
            content: csv,
            successStatus: { url in
                "Exported kymograph CSV (\(ch.label)) to \(url.lastPathComponent)"
            },
            model: model
        )
    }

    private func copyVelocitySummary(dxText: String, dtText: String, speedText: String) {
        let text = "Δx\tΔt\tVelocity\n\(dxText)\t\(dtText)\t\(speedText)\n"
        ClipboardAndSaveHelper.copyText(text, status: "Copied kymograph track velocity (TSV)", model: model)
    }
}
