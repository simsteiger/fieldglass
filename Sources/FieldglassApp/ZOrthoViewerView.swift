import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - 3D Orthogonal (XY / XZ / YZ) & Oblique Line-Z Viewer (Cutout-Local Smart Brightness + Channel Merge Modes)

enum ZOrthoRequest: Equatable, Identifiable, Sendable {
    case cell(cellID: UInt16?, rect: CGRect, title: String)
    case line(start: CGPoint, end: CGPoint, widthPx: Int)

    var id: String {
        switch self {
        case .cell(let cid, let r, _):
            return "cell-\(cid ?? 0)-\(Int(r.origin.x))-\(Int(r.origin.y))-\(Int(r.width))-\(Int(r.height))"
        case .line(let a, let b, let w):
            return "line-\(Int(a.x))-\(Int(a.y))-\(Int(b.x))-\(Int(b.y))-\(w)"
        }
    }
}

private final class ZOrthoCancellationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}

private struct LineClippedGeometry: Sendable, Equatable {
    let clippedStart: CGPoint
    let clippedEnd: CGPoint
    let coordinateScaleX: Double
    let coordinateScaleY: Double
}

private struct ZOrthoExtractionPayload: Sendable {
    let volume: CellZOrthoVolume?
    let lineSection: LineZCrossSection?
    let lineClippedGeometry: LineClippedGeometry?
    let availableCellIDs: [UInt16]
    let channelRangeBounds: [Int: (min: UInt16, max: UInt16)]
    let smartWindows: [Int: (black: UInt16, white: UInt16, gamma: Float)]
    let percentileWindows: [Int: (black: UInt16, white: UInt16, gamma: Float)]
    let initialCrosshair: (x: Int, y: Int, z: Int)?
}

private struct ZOrthoRenderOutput: Sendable {
    let xy: CGImage?
    let xz: CGImage?
    let yz: CGImage?
    let split: [(id: Int, xy: CGImage, xz: CGImage, yz: CGImage)]?
}

private struct ZLineRenderOutput: Sendable {
    let composite: CGImage?
    let channels: [(id: Int, image: CGImage)]
}

enum ZChannelPresetMode: Equatable {
    case overallImage
    case cutoutSmart
    case cutoutPercentile
    case custom
}

struct ZOrthoViewerView: View {
    let model: AppModel
    let request: ZOrthoRequest
    var initialCutoutSmart: Bool = false
    var initialSplitChannels: Bool = false

    @ViewState private var activeRequest: ZOrthoRequest? = nil
    @ViewState private var loadToken = 0
    @ViewState private var isLoading = true
    @ViewState private var loadingDetail: String = ""
    @ViewState private var errorMessage: String?
    @ViewState private var volume: CellZOrthoVolume?
    @ViewState private var lineSection: LineZCrossSection?
    @ViewState private var lineClippedGeometry: LineClippedGeometry? = nil
    @ViewState private var activeLineWidth: Int = 1
    @ViewState private var lastLoadedLineWidth: Int? = nil
    @ViewState private var activeCancellationBox: ZOrthoCancellationBox? = nil
    @ViewState private var activeLoadTask: Task<Void, Never>? = nil
    @ViewState private var renderToken = 0
    @ViewState private var renderTask: Task<Void, Never>? = nil

    // Interactive 3D crosshair state (in local crop coordinates)
    @ViewState private var crossX: Int = 0
    @ViewState private var crossY: Int = 0
    @ViewState private var crossZ: Int = 0
    @ViewState private var orthoMIP = false
    @ViewState private var showCellOutline = true
    @ViewState private var showSpotsOverlay = true
    @ViewState private var showCrosshairs = true
    /// 0 = Auto (keeps thin Z-stacks readable >= 110 pt), 1 = 1× Phys, 2 = 2×, 3 = 3×
    @ViewState private var zStretchMode: Int = 0
    @ViewState private var visibleChannelIDs: Set<Int> = []
    @ViewState private var soloChannelID: Int? = nil

    // 3D Brightness, Channel Merge & Cutout-Local Smart state
    @ViewState private var mergeMode: ZMergeMode = .additive
    @ViewState private var splitChannelsMode = false
    @ViewState private var globalGamma: Double = 1.0
    @ViewState private var channelOverrides: [Int: ZChannelDisplayOverride] = [:]
    @ViewState private var channelPresetMode: [Int: ZChannelPresetMode] = [:]
    @ViewState private var channelRangeBounds: [Int: (min: UInt16, max: UInt16)] = [:]
    @ViewState private var cachedSmartWindows: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
    @ViewState private var cachedPercentileWindows: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
    @ViewState private var lastOrthoStageSize: CGSize = CGSize(width: 720, height: 640)
    @ViewState private var tintPickerChannelID: Int? = nil
    @ViewState private var cachedAvailableCellIDs: [UInt16] = []

    private var currentRequest: ZOrthoRequest { activeRequest ?? request }

    // Rendered orthogonal images
    @ViewState private var xyImage: NSImage?
    @ViewState private var xzImage: NSImage?
    @ViewState private var yzImage: NSImage?
    @ViewState private var splitOrthoImages: [Int: (xy: NSImage, xz: NSImage, yz: NSImage)] = [:]
    @ViewState private var lineCompositeImage: NSImage?
    @ViewState private var lineChannelImages: [Int: NSImage] = [:]
    @ViewState private var lineHover: (step: Int, z: Int)? = nil

    private var isAllCutoutSmart: Bool {
        let ids = currentChannelIDs
        return !ids.isEmpty && ids.allSatisfy { channelPresetMode[$0] == .cutoutSmart }
    }

    private var isAllCutoutPercentile: Bool {
        let ids = currentChannelIDs
        return !ids.isEmpty && ids.allSatisfy { channelPresetMode[$0] == .cutoutPercentile }
    }

    private var isUsingOverallImageSettings: Bool {
        let ids = currentChannelIDs
        guard abs(globalGamma - 1.0) < 0.01 else { return false }
        return ids.allSatisfy { (channelPresetMode[$0] ?? .overallImage) == .overallImage && channelOverrides[$0] == nil }
    }

    private var currentChannelIDs: [Int] {
        if let v = volume { return v.channels.map(\.id) }
        if let s = lineSection { return s.channels.map(\.id) }
        return []
    }

    private enum CutoutBrightnessSegment: Hashable {
        case smart
        case percentile
        case image
        case custom
    }

    private enum OrthoDisplayMode: Hashable {
        case merge(ZMergeMode)
        case split
    }

    private var activeCutoutBrightnessSegment: CutoutBrightnessSegment {
        if isAllCutoutSmart { return .smart }
        if isAllCutoutPercentile { return .percentile }
        if isUsingOverallImageSettings { return .image }
        return .custom
    }

    /// Cutout-local Smart auto-stretch that preserves sparse bright puncta (e.g., RNA foci)
    /// without blowing out sub-diffraction spots into saturated pillars when diffuse haze dominates p98.5.
    private nonisolated static func smartCutoutWindow(for voxels: [UInt16]) -> (black: UInt16, white: UInt16, gamma: Float) {
        guard !voxels.isEmpty else { return (0, 65535, 1.0) }
        let base = ZOrthoExtractor.smartCutoutWindow(for: voxels)
        var counts = [Int](repeating: 0, count: 65536)
        var maxVal = 0
        for v in voxels {
            let iv = Int(v)
            counts[iv] &+= 1
            if iv > maxVal { maxVal = iv }
        }
        let total = voxels.count
        let black = Int(base.black)
        guard maxVal > black + 64 else { return base }

        func quantile(_ pct: Double) -> Int {
            let rank = max(1, min(total, Int(ceil(pct * 0.01 * Double(total)))))
            var acc = 0
            for level in 0...maxVal {
                acc += counts[level]
                if acc >= rank { return level }
            }
            return maxVal
        }

        // Robust upper peak ignoring isolated 1..k-1 cosmic-ray / single-voxel hot pixels,
        // while preserving genuine diffraction-limited 3D puncta (>= 6 voxels).
        let minPeakSupport = max(6, min(24, total / 30_000))
        var peakAcc = 0
        var robustPeak = maxVal
        for level in stride(from: maxVal, through: black, by: -1) {
            peakAcc += counts[level]
            if peakAcc >= minPeakSupport {
                robustPeak = level
                break
            }
        }

        let p50 = quantile(50.0)
        let p99 = quantile(99.0)
        let p995 = quantile(99.5)
        let p9995 = quantile(99.95)

        let baseSpan = max(1, Int(base.white) - black)
        let p99Span = max(1, p99 - p50)
        let p9995Span = max(0, p9995 - black)
        let peakSpan = max(0, robustPeak - black)

        let isSparsePunctate =
            robustPeak > black + 64 && (
                Double(peakSpan) >= 4.0 * Double(baseSpan)
                || (Double(p9995Span) >= 3.0 * Double(baseSpan)
                    && Double(p99Span) <= 0.15 * Double(max(1, robustPeak - p50)))
            )

        guard isSparsePunctate else { return base }

        let p9995White = Int((Double(p9995) * 0.92).rounded())
        let peakWhite = black + Int((Double(peakSpan) * 0.80).rounded())
        let raisedWhite = min(65535, max(Int(base.white), p995, p9995White, peakWhite, black + 16))
        let hdrRatio = Double(raisedWhite - black) / Double(baseSpan)
        let gamma: Float = hdrRatio > 10.0 ? 0.72 : min(base.gamma, 0.78)
        return (base.black, UInt16(raisedWhite), gamma)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.regular)
                    Text(loadingSubtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                    if !loadingDetail.isEmpty {
                        Text(verbatim: loadingDetail)
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Button("Cancel") {
                        cancelActiveExtraction(closeIfEmpty: true)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .padding(.top, 4)
                    .help("Cancel 3D Z extraction")
                }
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text(errorHeading(for: errorMessage))
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text(errorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    HStack(spacing: 8) {
                        if model.bundle != nil {
                            Button("Retry") {
                                loadRequest(for: currentRequest, lineWidth: activeLineWidth)
                            }
                            .buttonStyle(DarkroomButtonStyle())
                        }
                        Button("Done") { model.closeSubwindow(.zOrtho) }
                            .buttonStyle(DarkroomButtonStyle(prominent: true))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let vol = volume {
                triPlanarBody(vol)
            } else if let sec = lineSection {
                lineZBody(sec)
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("3D Z-View Unavailable")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Button("Done") { model.closeSubwindow(.zOrtho) }
                        .buttonStyle(DarkroomButtonStyle(prominent: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            let initialReq = model.pendingZOrthoRequest ?? request
            activeRequest = initialReq
            let initialLW: Int?
            if case .line(_, _, let w) = initialReq {
                let clamped = max(1, w)
                activeLineWidth = clamped
                initialLW = clamped
            } else {
                initialLW = nil
            }
            loadRequest(for: initialReq, lineWidth: initialLW)
        }
        .onDisappear {
            cancelActiveExtraction(closeIfEmpty: false)
        }
        .onChange(of: model.zOrthoRequestToken) { _, _ in
            guard let nextReq = model.pendingZOrthoRequest else { return }
            let sameKind = Self.isSameRequestKind(currentRequest, nextReq)
            activeRequest = nextReq
            let nextLW: Int?
            if case .line(_, _, let w) = nextReq {
                let clamped = max(1, w)
                activeLineWidth = clamped
                nextLW = clamped
            } else {
                nextLW = nil
            }
            loadRequest(for: nextReq, lineWidth: nextLW, preserveViewSettings: sameKind)
        }
        .onChange(of: model.zOrthoStepSignal) { _, _ in
            guard let vol = volume, vol.sizeZ > 1 else { return }
            let nextZ = min(max(0, crossZ + model.zOrthoStepDelta), vol.sizeZ - 1)
            if nextZ != crossZ || orthoMIP {
                crossZ = nextZ
                orthoMIP = false
                rerenderOrtho(vol)
            }
        }
        .onChange(of: model.zOrthoStepCellSignal) { _, _ in
            guard case .cell(let cid, _, _) = currentRequest,
                  cid != nil,
                  cachedAvailableCellIDs.count > 1,
                  model.zOrthoStepCellDelta != 0 else { return }
            stepCell(by: model.zOrthoStepCellDelta)
        }
        .onChange(of: model.bundle?.physicalSizeXUm) { _, _ in
            refreshAfterCalibrationChange()
        }
        .onChange(of: model.bundle?.physicalSizeYUm) { _, _ in
            refreshAfterCalibrationChange()
        }
        .onChange(of: model.bundle?.stackDimensions?.spacingZUm) { _, _ in
            refreshAfterCalibrationChange()
        }
        .onChange(of: model.hasManualCalibrationOverride) { _, _ in
            refreshAfterCalibrationChange()
        }
        .onChange(of: model.showRaw) { _, _ in
            guard volume != nil || lineSection != nil else { return }
            loadRequest(preserveViewSettings: true)
        }
    }

    private func refreshAfterCalibrationChange() {
        if let vol = volume {
            rerenderOrtho(vol)
        } else if let sec = lineSection {
            rerenderLineZ(sec)
        }
    }

    private func effectivePhysicalSizeXUm(for vol: CellZOrthoVolume) -> Double? {
        if model.hasManualCalibrationOverride, let b = model.bundle {
            guard let bx = b.physicalSizeXUm, bx.isFinite, bx > 0 else { return nil }
            let ds = Double(max(1, b.overviewDownsampleFactor))
            return ds > 1.0 ? (bx / ds) : bx
        }
        return vol.physicalSizeXUm
    }

    private func effectivePhysicalSizeYUm(for vol: CellZOrthoVolume) -> Double? {
        if model.hasManualCalibrationOverride, let b = model.bundle {
            guard let by = b.effectivePhysicalSizeYUm, by.isFinite, by > 0 else { return nil }
            let ds = Double(max(1, b.overviewDownsampleFactor))
            return ds > 1.0 ? (by / ds) : by
        }
        return vol.physicalSizeYUm ?? vol.physicalSizeXUm
    }

    private func effectiveSpacingZUm(for vol: CellZOrthoVolume) -> Double? {
        if model.hasManualCalibrationOverride {
            return model.effectivePhysicalSizeZUm ?? vol.spacingZUm
        }
        return vol.spacingZUm
    }

    private struct ZAspectInfo {
        let ratio: Double
        let rawRatio: Double?
        let isClamped: Bool
        let clampRange: ClosedRange<Double>
    }

    private nonisolated static func clipLineLiangBarsky(
        x0: Double, y0: Double,
        x1: Double, y1: Double,
        minX: Double, minY: Double,
        maxX: Double, maxY: Double
    ) -> (start: CGPoint, end: CGPoint)? {
        guard x0.isFinite, y0.isFinite, x1.isFinite, y1.isFinite,
              minX <= maxX, minY <= maxY else { return nil }
        let dx = x1 - x0
        let dy = y1 - y0
        var t0 = 0.0
        var t1 = 1.0
        let edges: [(p: Double, q: Double)] = [
            (-dx, x0 - minX),
            ( dx, maxX - x0),
            (-dy, y0 - minY),
            ( dy, maxY - y0)
        ]
        for (p, q) in edges {
            if p == 0 {
                if q < 0 { return nil }
            } else {
                let r = q / p
                if p < 0 {
                    if r > t1 { return nil }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return nil }
                    if r < t1 { t1 = r }
                }
            }
        }
        guard t0 <= t1 else { return nil }
        let sx = min(max(x0 + t0 * dx, minX), maxX)
        let sy = min(max(y0 + t0 * dy, minY), maxY)
        let ex = min(max(x0 + t1 * dx, minX), maxX)
        let ey = min(max(y0 + t1 * dy, minY), maxY)
        return (CGPoint(x: sx, y: sy), CGPoint(x: ex, y: ey))
    }

    private func effectiveXZAspectInfo(for vol: CellZOrthoVolume) -> ZAspectInfo {
        let range: ClosedRange<Double> = model.hasManualCalibrationOverride ? (0.25...12.0) : (0.5...8.0)
        if let dx = effectivePhysicalSizeXUm(for: vol), dx.isFinite, dx > 0,
           let dz = effectiveSpacingZUm(for: vol), dz.isFinite, dz > 0 {
            let raw = dz / dx
            let clamped = min(range.upperBound, max(range.lowerBound, raw))
            return ZAspectInfo(ratio: clamped, rawRatio: raw, isClamped: abs(clamped - raw) > 1e-6, clampRange: range)
        }
        return ZAspectInfo(ratio: vol.zAspectRatio, rawRatio: nil, isClamped: false, clampRange: range)
    }

    private func effectiveYZAspectInfo(for vol: CellZOrthoVolume) -> ZAspectInfo {
        let range: ClosedRange<Double> = model.hasManualCalibrationOverride ? (0.25...12.0) : (0.5...8.0)
        if let dy = effectivePhysicalSizeYUm(for: vol), dy.isFinite, dy > 0,
           let dz = effectiveSpacingZUm(for: vol), dz.isFinite, dz > 0 {
            let raw = dz / dy
            let clamped = min(range.upperBound, max(range.lowerBound, raw))
            return ZAspectInfo(ratio: clamped, rawRatio: raw, isClamped: abs(clamped - raw) > 1e-6, clampRange: range)
        }
        let xz = effectiveXZAspectInfo(for: vol)
        return ZAspectInfo(ratio: xz.ratio, rawRatio: nil, isClamped: false, clampRange: range)
    }

    private func effectiveXZAspectRatio(for vol: CellZOrthoVolume) -> Double {
        effectiveXZAspectInfo(for: vol).ratio
    }

    private func effectiveYZAspectRatio(for vol: CellZOrthoVolume) -> Double {
        effectiveYZAspectInfo(for: vol).ratio
    }

    private func effectiveSpacingZUm(for sec: LineZCrossSection) -> Double? {
        if model.hasManualCalibrationOverride {
            return model.effectivePhysicalSizeZUm ?? sec.spacingZUm
        }
        return sec.spacingZUm
    }

    private func effectivePhysicalStepUm(for sec: LineZCrossSection) -> Double? {
        if model.hasManualCalibrationOverride, let b = model.bundle {
            guard let bx = b.physicalSizeXUm, bx.isFinite, bx > 0 else { return nil }
            let by = b.effectivePhysicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? bx
            if let geom = lineClippedGeometry {
                let nativeX = geom.coordinateScaleX > 0 ? (bx / geom.coordinateScaleX) : bx
                let nativeY = geom.coordinateScaleY > 0 ? (by / geom.coordinateScaleY) : by
                let dx = Double(geom.clippedEnd.x - geom.clippedStart.x)
                let dy = Double(geom.clippedEnd.y - geom.clippedStart.y)
                let totalUm = hypot(dx * nativeX, dy * nativeY)
                if totalUm.isFinite, totalUm > 0 {
                    return totalUm / Double(max(1, sec.lengthPx - 1))
                }
            } else if case .line(let start, let end, _) = currentRequest {
                let clipped = Self.clipLineLiangBarsky(
                    x0: Double(start.x), y0: Double(start.y),
                    x1: Double(end.x), y1: Double(end.y),
                    minX: 0.0, minY: 0.0,
                    maxX: Double(max(0, b.width - 1)),
                    maxY: Double(max(0, b.height - 1))
                )
                let clippedStart = clipped?.start ?? start
                let clippedEnd = clipped?.end ?? end
                let dx = Double(clippedEnd.x - clippedStart.x)
                let dy = Double(clippedEnd.y - clippedStart.y)
                let totalUm = hypot(dx * bx, dy * by)
                if totalUm.isFinite, totalUm > 0 {
                    return totalUm / Double(max(1, sec.lengthPx - 1))
                }
            }
            let ds = Double(max(1, b.overviewDownsampleFactor))
            return ds > 1.0 ? (bx / ds) : bx
        }
        return sec.physicalStepUm
    }

    private func effectiveZAspectInfo(for sec: LineZCrossSection) -> ZAspectInfo {
        let range: ClosedRange<Double> = model.hasManualCalibrationOverride ? (0.25...12.0) : (0.5...8.0)
        if let dz = effectiveSpacingZUm(for: sec), dz.isFinite, dz > 0,
           let s = effectivePhysicalStepUm(for: sec), s.isFinite, s > 0 {
            let raw = dz / s
            let clamped = min(range.upperBound, max(range.lowerBound, raw))
            return ZAspectInfo(ratio: clamped, rawRatio: raw, isClamped: abs(clamped - raw) > 1e-6, clampRange: range)
        }
        return ZAspectInfo(ratio: sec.zAspectRatio, rawRatio: nil, isClamped: false, clampRange: range)
    }

    private func effectiveZAspectRatio(for sec: LineZCrossSection) -> Double {
        effectiveZAspectInfo(for: sec).ratio
    }

    private func clampedZAspectBadge(helpText: String) -> some View {
        Text("Z aspect clamped")
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(Darkroom.tertiary)
            .padding(.horizontal, 6).padding(.vertical, 2.5)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.white.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6))
            .fixedSize()
            .help(helpText)
    }

    private var loadingSubtitle: String {
        switch currentRequest {
        case .cell(_, _, let title): return "Extracting 3D Z-volume for \(title) from .ims / Z-stack…"
        case .line: return "Extracting oblique Line-Z cross-section across all Z planes…"
        }
    }

    private func errorHeading(for message: String) -> String {
        if message.localizedCaseInsensitiveContains("no multi-z") {
            return "No 3D Z-Stack Source Found"
        }
        if message.localizedCaseInsensitiveContains("cancelled") {
            return "3D Z Extraction Cancelled"
        }
        return "3D Z Extraction Unavailable"
    }

    // MARK: - Header

    private static func isSameRequestKind(_ lhs: ZOrthoRequest, _ rhs: ZOrthoRequest) -> Bool {
        switch (lhs, rhs) {
        case (.cell, .cell), (.line, .line):
            return true
        default:
            return false
        }
    }

    private func stepCell(by delta: Int) {
        guard case .cell(let cid, _, _) = currentRequest, let cid, let b = model.bundle else { return }
        let ids = cachedAvailableCellIDs
        guard let idx = ids.firstIndex(of: cid), ids.count > 1 else { return }
        let nextID = ids[(idx + delta + ids.count) % ids.count]
        model.selectCell(id: nextID)
        let rect: CGRect
        if let mask32 = model.activeMask32Plane(for: b),
           let r = mask32.boundingRect(of: UInt32(nextID), padPx: 40) {
            rect = r
        } else if let mask = model.activeMaskLayer?.effectivePlane()
            ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane),
            let r = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: nextID, padPx: 40) {
            rect = r
        } else if let s = b.cellTable?.cellsByID[nextID], let cx = s.centroidX, let cy = s.centroidY {
            rect = CGRect(x: max(0, cx - 110), y: max(0, cy - 110), width: 220, height: 220)
        } else {
            return
        }
        let nextTitle = "Cell #\(nextID)"
        let nextReq: ZOrthoRequest = .cell(cellID: nextID, rect: rect, title: nextTitle)
        activeRequest = nextReq
        model.pendingZOrthoRequest = nextReq
        let dataset = b.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let winTitle = (!dataset.isEmpty && dataset != nextTitle)
            ? "3D Orthogonal Z-View — \(nextTitle) (\(dataset))"
            : "3D Orthogonal Z-View — \(nextTitle)"
        model.windowManager?.window(for: .zOrtho)?.title = winTitle
        model.focus(onImage: CGPoint(x: rect.midX, y: rect.midY), atScale: max(model.scale, 1.0))
        loadRequest(for: nextReq, preserveViewSettings: true)
    }

    private var headerBar: some View {
        let isCellIcon: Bool = {
            if isLoading {
                if case .cell = currentRequest { return true }
                return false
            }
            return volume != nil
        }()
        return HStack(spacing: 10) {
            Image(systemName: isCellIcon ? "cube" : "waveform.path.ecg")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    if case .cell(let cid, _, _) = currentRequest, let cid {
                        CellIDPill(id: cid)
                    } else if !isLoading, let v = volume {
                        Text(verbatim: "ROI X:\(v.cropX) Y:\(v.cropY) · \(v.width)×\(v.height) px")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.white.opacity(0.08)))
                    }
                    if !isLoading && isAllCutoutSmart {
                        Text("Cutout Smart")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.white.opacity(0.08)))
                    }
                }
                if let sub = headerSubtitle {
                    Text(verbatim: sub)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(minWidth: 0, alignment: .leading)
            Spacer(minLength: 8)
            if case .cell(let cid, _, _) = currentRequest, cid != nil, cachedAvailableCellIDs.count > 1 {
                HStack(spacing: 3) {
                    Button { stepCell(by: -1) } label: { Image(systemName: "chevron.left") }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Inspect previous segmented cell in 3D (←)")
                    Button { stepCell(by: 1) } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Inspect next segmented cell in 3D (→)")
                }
            }
            if volume != nil || lineSection != nil {
                Button { copyOrthoPNGToClipboard() } label: {
                    Label("Copy PNG", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(isLoading)
                .help("Copy 3D orthogonal view PNG directly to clipboard (⇧⌘C)")

                Button { exportPNG() } label: {
                    Label("Export PNG…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .disabled(isLoading)
            }
            WorkbenchWindowTrailingControls(model: model, kind: .zOrtho, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private var headerTitle: String {
        if isLoading {
            switch currentRequest {
            case .cell(_, _, let t): return "3D Orthogonal Z-View — \(t)"
            case .line: return "3D Oblique Line-Z Cross-Section"
            }
        }
        if let v = volume { return "3D Orthogonal Z-View — \(v.title)" }
        if let s = lineSection { return s.title }
        switch currentRequest {
        case .cell(_, _, let t): return "3D Orthogonal Z-View — \(t)"
        case .line: return "3D Oblique Line-Z Cross-Section"
        }
    }

    private var headerSubtitle: String? {
        guard !isLoading else { return nil }
        if let v = volume {
            let dz = effectiveSpacingZUm(for: v).map { String(format: "%.3f µm Z-step", $0) } ?? "Z uncalibrated"
            return "\(v.sourceDescription) · \(v.width)×\(v.height)×\(v.sizeZ) · \(dz)"
        }
        if let s = lineSection {
            let dz = effectiveSpacingZUm(for: s).map { String(format: "%.3f µm Z-step", $0) } ?? "Z uncalibrated"
            return "\(s.sourceDescription) · \(s.lengthPx) px × \(s.sizeZ) Z · \(dz)"
        }
        return nil
    }

    // MARK: - Cutout-Local Smart & Overall Image Brightness Toggles (Deterministic 2nd-Click Revert!)

    private func matchingBundleChannel(forChannelID id: Int, wavelengthNm: Int?, label: String) -> LoadedChannel? {
        guard let channels = model.bundle?.channels else { return nil }
        if let nm = wavelengthNm, let byNm = channels.first(where: { $0.wavelengthNm == nm }) {
            return byNm
        }
        if let byIdx = channels.first(where: { $0.index == id }),
           wavelengthNm == nil || byIdx.wavelengthNm == nil || byIdx.wavelengthNm == wavelengthNm {
            return byIdx
        }
        if let byLabel = channels.first(where: { $0.label == label }),
           wavelengthNm == nil || byLabel.wavelengthNm == nil || byLabel.wavelengthNm == wavelengthNm {
            return byLabel
        }
        return nil
    }

    private func bundleCustomLUTPath(forChannelID id: Int, wavelengthNm: Int?, label: String) -> String? {
        matchingBundleChannel(forChannelID: id, wavelengthNm: wavelengthNm, label: label)?.display.customLUTPath
    }

    private func bundleCustomLUTName(forChannelID id: Int, wavelengthNm: Int?, label: String) -> String? {
        matchingBundleChannel(forChannelID: id, wavelengthNm: wavelengthNm, label: label)?.display.customLUTName
    }

    private func displayCustomLUTName(for disp: ZChannelDisplayOverride) -> String? {
        if let name = disp.customLUTName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let path = disp.customLUTPath, !path.isEmpty {
            return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }
        return nil
    }

    private func representativeSRGB(for disp: ZChannelDisplayOverride) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        ChannelDisplaySettings(
            blackPoint: disp.blackPoint,
            whitePoint: disp.whitePoint,
            gamma: disp.gamma,
            tint: disp.tint,
            lut: disp.lut,
            customLUTName: disp.customLUTName,
            customLUTPath: disp.customLUTPath
        ).representativeRGB()
    }

    private func representativeColor(for disp: ZChannelDisplayOverride) -> Color {
        let rgb = representativeSRGB(for: disp)
        return Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
    }

    private func baselineDisplay(for ch: CellZOrthoVolume.ChannelVolume) -> ZChannelDisplayOverride {
        let base = ch.overallDisplay
        return ZChannelDisplayOverride(
            blackPoint: base.blackPoint,
            whitePoint: base.whitePoint,
            gamma: base.gamma,
            tint: base.tint,
            lut: base.lut,
            customLUTName: base.customLUTName ?? bundleCustomLUTName(forChannelID: ch.id, wavelengthNm: ch.wavelengthNm, label: ch.label),
            customLUTPath: base.customLUTPath ?? bundleCustomLUTPath(forChannelID: ch.id, wavelengthNm: ch.wavelengthNm, label: ch.label)
        )
    }

    private func baselineDisplay(for ch: LineZCrossSection.ChannelSlice) -> ZChannelDisplayOverride {
        let base = ch.overallDisplay
        return ZChannelDisplayOverride(
            blackPoint: base.blackPoint,
            whitePoint: base.whitePoint,
            gamma: base.gamma,
            tint: base.tint,
            lut: base.lut,
            customLUTName: base.customLUTName ?? bundleCustomLUTName(forChannelID: ch.id, wavelengthNm: ch.wavelengthNm, label: ch.label),
            customLUTPath: base.customLUTPath ?? bundleCustomLUTPath(forChannelID: ch.id, wavelengthNm: ch.wavelengthNm, label: ch.label)
        )
    }

    private func effectiveDisplay(for ch: CellZOrthoVolume.ChannelVolume) -> ZChannelDisplayOverride {
        channelOverrides[ch.id] ?? baselineDisplay(for: ch)
    }

    private func effectiveDisplay(for ch: LineZCrossSection.ChannelSlice) -> ZChannelDisplayOverride {
        channelOverrides[ch.id] ?? baselineDisplay(for: ch)
    }

    private func resolvedOverrides(for vol: CellZOrthoVolume) -> [Int: ZChannelDisplayOverride] {
        var ov: [Int: ZChannelDisplayOverride] = [:]
        ov.reserveCapacity(vol.channels.count)
        for ch in vol.channels {
            ov[ch.id] = effectiveDisplay(for: ch)
        }
        return ov
    }

    private func resolvedOverrides(for sec: LineZCrossSection) -> [Int: ZChannelDisplayOverride] {
        var ov: [Int: ZChannelDisplayOverride] = [:]
        ov.reserveCapacity(sec.channels.count)
        for ch in sec.channels {
            ov[ch.id] = effectiveDisplay(for: ch)
        }
        return ov
    }

    /// 1st click: computes cutout-local Smart Brightness strictly on the 3D cutout's voxels (reveals dim/empty regions).
    /// 2nd click (when active): ALWAYS reverts every channel right back to the overall image settings!
    private func toggleSmartCutoutAll(validateInitialLoad: Bool = false) {
        if isAllCutoutSmart {
            restoreOverallImageSettings()
            return
        }
        if let vol = volume {
            for ch in vol.channels {
                let smart = cachedSmartWindows[ch.id] ?? Self.smartCutoutWindow(for: ch.voxels)
                var cur = effectiveDisplay(for: ch)
                cur.blackPoint = smart.black
                cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                cur.gamma = smart.gamma
                channelOverrides[ch.id] = cur
                channelPresetMode[ch.id] = .cutoutSmart
            }
            rerenderOrtho(vol, validateInitialLoad: validateInitialLoad)
        } else if let sec = lineSection {
            for ch in sec.channels {
                let smart = cachedSmartWindows[ch.id] ?? Self.smartCutoutWindow(for: ch.pixels)
                var cur = effectiveDisplay(for: ch)
                cur.blackPoint = smart.black
                cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                cur.gamma = smart.gamma
                channelOverrides[ch.id] = cur
                channelPresetMode[ch.id] = .cutoutSmart
            }
            rerenderLineZ(sec, validateInitialLoad: validateInitialLoad)
        }
    }

    /// 1st click: cutout-local 1–99% stretch across all channels. 2nd click: reverts to overall image settings!
    private func togglePercentileCutoutAll() {
        if isAllCutoutPercentile {
            restoreOverallImageSettings()
            return
        }
        if let vol = volume {
            for ch in vol.channels {
                let p = cachedPercentileWindows[ch.id] ?? ZOrthoExtractor.percentileCutoutWindow(for: ch.voxels)
                var cur = effectiveDisplay(for: ch)
                cur.blackPoint = p.black
                cur.whitePoint = max(p.white, min(65534, p.black) + 1)
                cur.gamma = 1.0
                channelOverrides[ch.id] = cur
                channelPresetMode[ch.id] = .cutoutPercentile
            }
            rerenderOrtho(vol)
        } else if let sec = lineSection {
            for ch in sec.channels {
                let p = cachedPercentileWindows[ch.id] ?? ZOrthoExtractor.percentileCutoutWindow(for: ch.pixels)
                var cur = effectiveDisplay(for: ch)
                cur.blackPoint = p.black
                cur.whitePoint = max(p.white, min(65534, p.black) + 1)
                cur.gamma = 1.0
                channelOverrides[ch.id] = cur
                channelPresetMode[ch.id] = .cutoutPercentile
            }
            rerenderLineZ(sec)
        }
    }

    /// Per-channel cutout-local Smart toggle: 1st click stretches THIS channel to its cutout voxels;
    /// 2nd click ALWAYS reverts THIS channel back to its overall image settings!
    private func toggleSmartCutout(channel ch: CellZOrthoVolume.ChannelVolume, in vol: CellZOrthoVolume) {
        if channelPresetMode[ch.id] == .cutoutSmart {
            var cur = effectiveDisplay(for: ch)
            cur.blackPoint = ch.blackPoint
            cur.whitePoint = ch.whitePoint
            cur.gamma = ch.gamma
            if cur == baselineDisplay(for: ch) {
                channelOverrides.removeValue(forKey: ch.id)
            } else {
                channelOverrides[ch.id] = cur
            }
            channelPresetMode[ch.id] = .overallImage
        } else {
            let smart = cachedSmartWindows[ch.id] ?? Self.smartCutoutWindow(for: ch.voxels)
            var cur = effectiveDisplay(for: ch)
            cur.blackPoint = smart.black
            cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
            cur.gamma = smart.gamma
            channelOverrides[ch.id] = cur
            channelPresetMode[ch.id] = .cutoutSmart
        }
        rerenderOrtho(vol)
    }

    /// Restores every channel's B/W, γ, tint, and LUT back to the exact overall image settings.
    private func restoreOverallImageSettings() {
        channelOverrides.removeAll()
        channelPresetMode.removeAll()
        globalGamma = 1.0
        if let vol = volume { rerenderOrtho(vol) }
        else if let sec = lineSection { rerenderLineZ(sec) }
    }

    private func updateChannel(_ id: Int, in vol: CellZOrthoVolume, mutate: (inout ZChannelDisplayOverride) -> Void, markCustom: Bool = true) {
        guard let ch = vol.channels.first(where: { $0.id == id }) else { return }
        var cur = effectiveDisplay(for: ch)
        mutate(&cur)
        cur.whitePoint = max(cur.whitePoint, min(65534, cur.blackPoint) + 1)
        channelOverrides[id] = cur
        if markCustom { channelPresetMode[id] = .custom }
        rerenderOrtho(vol)
    }

    // MARK: - Tri-Planar Orthogonal Body (Merged OR Split Per-Channel View + Rich Sidebar)

    private struct MergedOrthoLayout {
        let pad: CGFloat
        let gap: CGFloat
        let panelHeaderH: CGFloat
        let panelPadH: CGFloat
        let xzBand: CGFloat
        let yzBand: CGFloat
        let xyW: CGFloat
        let xyH: CGFloat
        let effectiveZStretch: Double
    }

    private func computeMergedOrthoLayout(vol: CellZOrthoVolume, stageSize: CGSize) -> MergedOrthoLayout {
        let pad: CGFloat = 12
        let gap: CGFloat = 10
        let panelHeaderH: CGFloat = 32
        let panelPadH: CGFloat = 14
        let availW = max(200, stageSize.width - pad * 2)
        let availH = max(200, stageSize.height - pad * 2)
        let volW = max(1.0, Double(vol.width))
        let volH = max(1.0, Double(vol.height))
        let baseXZPhysPx = max(1.0, Double(vol.sizeZ) * max(0.05, effectiveXZAspectRatio(for: vol)))
        let baseYZPhysPx = max(1.0, Double(vol.sizeZ) * max(0.05, effectiveYZAspectRatio(for: vol)))
        let contentW = max(140.0, Double(availW - panelPadH * 2 - gap))
        let contentH = max(140.0, Double(availH - panelHeaderH * 2 - gap))

        let xzBand: CGFloat
        let yzBand: CGFloat
        let xyScale: Double
        if zStretchMode == 0 {
            let physPtsPerXYPx = min(contentW / (volW + baseYZPhysPx), contentH / (volH + baseXZPhysPx))
            let physXZBand = baseXZPhysPx * physPtsPerXYPx
            let physYZBand = baseYZPhysPx * physPtsPerXYPx
            let autoMinZ = min(114.0, max(56.0, min(contentW, contentH) * 0.36))
            if min(physXZBand, physYZBand) >= autoMinZ {
                xzBand = CGFloat(physXZBand)
                yzBand = CGFloat(physYZBand)
                xyScale = physPtsPerXYPx
            } else {
                let targetXZ: Double
                let targetYZ: Double
                if baseXZPhysPx <= baseYZPhysPx {
                    targetXZ = autoMinZ
                    targetYZ = min(contentW * 0.5, autoMinZ * (baseYZPhysPx / max(1e-6, baseXZPhysPx)))
                } else {
                    targetYZ = autoMinZ
                    targetXZ = min(contentH * 0.5, autoMinZ * (baseXZPhysPx / max(1e-6, baseYZPhysPx)))
                }
                xzBand = CGFloat(targetXZ)
                yzBand = CGFloat(targetYZ)
                xyScale = min(max(40.0, contentW - targetYZ) / volW, max(40.0, contentH - targetXZ) / volH)
            }
        } else {
            let requestedMult = Double(max(1, min(3, zStretchMode)))
            let stretchedXZPhysPx = baseXZPhysPx * requestedMult
            let stretchedYZPhysPx = baseYZPhysPx * requestedMult
            let ptsPerXYPx = min(contentW / (volW + stretchedYZPhysPx), contentH / (volH + stretchedXZPhysPx))
            let rawXZBand = stretchedXZPhysPx * ptsPerXYPx
            let rawYZBand = stretchedYZPhysPx * ptsPerXYPx
            xzBand = max(36.0, CGFloat(rawXZBand))
            yzBand = max(36.0, CGFloat(rawYZBand))
            xyScale = (rawXZBand >= 36.0 && rawYZBand >= 36.0)
                ? ptsPerXYPx
                : min(max(40.0, contentW - Double(yzBand)) / volW, max(40.0, contentH - Double(xzBand)) / volH)
        }
        let xyW = max(40, CGFloat(volW * xyScale).rounded(.down))
        let xyH = max(40, CGFloat(volH * xyScale).rounded(.down))
        let roundedXZBand = max(36, xzBand.rounded(.down))
        let roundedYZBand = max(36, yzBand.rounded(.down))
        let effStretch = max(0.1, Double(roundedXZBand) / max(1e-6, baseXZPhysPx * xyScale))
        return MergedOrthoLayout(
            pad: pad, gap: gap, panelHeaderH: panelHeaderH, panelPadH: panelPadH,
            xzBand: roundedXZBand, yzBand: roundedYZBand, xyW: xyW, xyH: xyH, effectiveZStretch: effStretch
        )
    }

    private func niceScaleBarLengthUm(forFieldUm fieldUm: Double) -> Double {
        guard fieldUm > 0 else { return 1.0 }
        let target = fieldUm * 0.22
        let candidates: [Double] = [0.2, 0.5, 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000]
        return candidates.min(by: { abs($0 - target) < abs($1 - target) }) ?? 10.0
    }

    private func formatScaleBarLength(_ um: Double) -> String {
        if um < 1.0 { return String(format: "%.0f nm", um * 1000.0) }
        if abs(um - um.rounded()) < 0.01 { return String(format: "%.0f µm", um) }
        return String(format: "%.1f µm", um)
    }

    private func triPlanarBody(_ vol: CellZOrthoVolume) -> some View {
        let maxZ = max(0, vol.sizeZ - 1)
        let clampedZ = min(max(0, crossZ), maxZ)
        return GeometryReader { totalGeo in
            let sidebarW: CGFloat = 324
            let footerH: CGFloat = 34
            let stageSize = CGSize(
                width: max(200, totalGeo.size.width - sidebarW - 1),
                height: max(200, totalGeo.size.height - footerH - 1)
            )
            let layout = computeMergedOrthoLayout(vol: vol, stageSize: stageSize)
            let isSplit = splitChannelsMode && vol.channels.count > 1

            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if isSplit {
                        splitChannelsOrthoStage(vol)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        mergedTriPlanarStage(vol, layout: layout)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)

                    orthoStageFooterBar(vol: vol, layout: layout)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Rectangle().fill(Darkroom.hairline).frame(width: 1)

                // Right scrollable control sidebar (324 pt — compact enough that all channel cards fit at 760 pt height!)
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        // 1. Z-Plane & Projection
                        Text("Z-Plane & Projection")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)

                        HStack(spacing: 6) {
                            Button {
                                crossZ = max(0, clampedZ - 1); orthoMIP = false; rerenderOrtho(vol)
                            } label: { Image(systemName: "chevron.left") }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(vol.sizeZ <= 1 || clampedZ <= 0)

                            Slider(
                                value: Binding(
                                    get: { Double(min(max(0, crossZ), maxZ)) },
                                    set: {
                                        guard vol.sizeZ > 1 else { crossZ = 0; return }
                                        crossZ = min(max(0, Int($0.rounded())), maxZ)
                                        orthoMIP = false
                                        rerenderOrtho(vol)
                                    }
                                ),
                                in: 0...Double(max(1, maxZ)),
                                step: 1
                            )
                            .controlSize(.small)
                            .disabled(vol.sizeZ <= 1)

                            Button {
                                crossZ = min(maxZ, clampedZ + 1); orthoMIP = false; rerenderOrtho(vol)
                            } label: { Image(systemName: "chevron.right") }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(vol.sizeZ <= 1 || clampedZ >= maxZ)
                        }

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) {
                                DarkroomTogglePill(
                                    "MIP",
                                    systemImage: "square.stack.3d.up",
                                    isOn: orthoMIP,
                                    activeTint: WorkbenchPalette.emerald,
                                    compact: true,
                                    helpText: "Toggle Orthogonal Maximum Intensity Projection across all Z slices"
                                ) {
                                    orthoMIP.toggle()
                                    rerenderOrtho(vol)
                                }
                                .overlay(
                                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                        .strokeBorder(orthoMIP ? WorkbenchPalette.emerald.opacity(0.55) : Darkroom.hairlineStrong, lineWidth: 0.75)
                                        .allowsHitTesting(false)
                                )
                                .fixedSize()

                                Divider().frame(height: 14).overlay(Darkroom.hairline)

                                DarkroomEyeToggle(
                                    isVisible: showCrosshairs,
                                    label: "Crosshair",
                                    helpText: "Show or hide dark-cased XYZ orthogonal crosshairs"
                                ) {
                                    showCrosshairs.toggle()
                                }

                                if vol.highlightCellID != nil && vol.maskCrop != nil {
                                    DarkroomEyeToggle(
                                        isVisible: showCellOutline,
                                        label: "Outline",
                                        helpText: "Show or hide highlighted cell contour"
                                    ) {
                                        showCellOutline.toggle()
                                    }
                                }

                                if !vol.localSpots.isEmpty {
                                    DarkroomEyeToggle(
                                        isVisible: showSpotsOverlay,
                                        label: "Spots (\(vol.localSpots.count))",
                                        helpText: "Show or hide local spots overlay"
                                    ) {
                                        showSpotsOverlay.toggle()
                                    }
                                }
                                Spacer(minLength: 0)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 4) {
                                    DarkroomTogglePill(
                                        "MIP",
                                        systemImage: "square.stack.3d.up",
                                        isOn: orthoMIP,
                                        activeTint: WorkbenchPalette.emerald,
                                        compact: true,
                                        helpText: "Toggle Orthogonal Maximum Intensity Projection across all Z slices"
                                    ) {
                                        orthoMIP.toggle()
                                        rerenderOrtho(vol)
                                    }
                                    .overlay(
                                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                            .strokeBorder(orthoMIP ? WorkbenchPalette.emerald.opacity(0.55) : Darkroom.hairlineStrong, lineWidth: 0.75)
                                            .allowsHitTesting(false)
                                    )
                                    .fixedSize()

                                    Divider().frame(height: 14).overlay(Darkroom.hairline)

                                    DarkroomEyeToggle(
                                        isVisible: showCrosshairs,
                                        label: "Crosshair",
                                        helpText: "Show or hide dark-cased XYZ orthogonal crosshairs"
                                    ) {
                                        showCrosshairs.toggle()
                                    }

                                    if vol.highlightCellID != nil && vol.maskCrop != nil {
                                        DarkroomEyeToggle(
                                            isVisible: showCellOutline,
                                            label: "Outline",
                                            helpText: "Show or hide highlighted cell contour"
                                        ) {
                                            showCellOutline.toggle()
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }

                                if !vol.localSpots.isEmpty {
                                    HStack(spacing: 4) {
                                        DarkroomEyeToggle(
                                            isVisible: showSpotsOverlay,
                                            label: "Spots (\(vol.localSpots.count))",
                                            helpText: "Show or hide local spots overlay"
                                        ) {
                                            showSpotsOverlay.toggle()
                                        }
                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                        }

                        Divider().overlay(Darkroom.hairline)

                        // 2. 3D Cutout Brightness & Channel Merge (recessed DarkroomSegmentedSwitch tracks!)
                        Text("Cutout Brightness & Merge")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)

                        DarkroomSegmentedSwitch(
                            richOptions: [
                                (value: CutoutBrightnessSegment.smart, title: "Smart", systemImage: nil, dotColor: nil),
                                (value: CutoutBrightnessSegment.percentile, title: "1–99%", systemImage: nil, dotColor: nil),
                                (value: CutoutBrightnessSegment.image, title: "Canvas", systemImage: "slider.horizontal.below.rectangle", dotColor: nil),
                            ],
                            selection: activeCutoutBrightnessSegment,
                            compact: true,
                            fill: true,
                            helpText: "Switch between cutout-local Smart stretch, cutout 1–99%, or main Canvas display settings"
                        ) { choice in
                            switch choice {
                            case .smart: toggleSmartCutoutAll()
                            case .percentile: togglePercentileCutoutAll()
                            case .image: restoreOverallImageSettings()
                            case .custom: break
                            }
                        }

                        // Channel Merge blend mode + Split per-channel view
                        if vol.channels.count > 1 {
                            let modeOptions: [(value: OrthoDisplayMode, title: String, systemImage: String?, dotColor: Color?)] = {
                                var list: [(value: OrthoDisplayMode, title: String, systemImage: String?, dotColor: Color?)] =
                                    ZMergeMode.allCases.map { mode in
                                        (value: OrthoDisplayMode.merge(mode), title: mode.rawValue, systemImage: String?.none, dotColor: Color?.none)
                                    }
                                list.append((value: OrthoDisplayMode.split, title: "Split", systemImage: "square.grid.2x2", dotColor: nil))
                                return list
                            }()
                            DarkroomSegmentedSwitch(
                                richOptions: modeOptions,
                                selection: splitChannelsMode ? OrthoDisplayMode.split : OrthoDisplayMode.merge(mergeMode),
                                compact: true,
                                fill: true,
                                helpText: "Switch channel merge blend mode (Merge / Screen / Max) or Split per-channel 3D panels"
                            ) { next in
                                switch next {
                                case .merge(let m):
                                    splitChannelsMode = false
                                    mergeMode = m
                                case .split:
                                    splitChannelsMode = true
                                }
                                rerenderOrtho(vol)
                            }
                        }

                        // Global Brightness (Gamma) quick slider
                        HStack(spacing: 6) {
                            Text("Brightness γ")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                            Slider(
                                value: Binding(
                                    get: { globalGamma },
                                    set: { v in
                                        globalGamma = (v * 20).rounded() / 20
                                        rerenderOrtho(vol)
                                    }
                                ),
                                in: 0.25...2.2
                            )
                            .controlSize(.mini)
                            Text(verbatim: String(format: "%.2f", globalGamma))
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(abs(globalGamma - 1.0) > 0.01 ? WorkbenchPalette.gold : Darkroom.secondary)
                                .frame(width: 34, alignment: .trailing)
                                .onTapGesture(count: 2) {
                                    globalGamma = 1.0
                                    rerenderOrtho(vol)
                                }
                                .help("Lower γ brightens faint Z structures (double-click to reset to 1.00)")
                        }

                        Divider().overlay(Darkroom.hairline)

                        // 3. Per-Channel Cards with Swatch, Cutout Smart, LUT, Eye, Solo & B/W Sliders
                        HStack {
                            Text("Channels (\(vol.channels.count))")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                            Spacer()
                            Button("All") {
                                soloChannelID = nil
                                visibleChannelIDs = Set(vol.channels.map(\.id))
                                rerenderOrtho(vol)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: visibleChannelIDs.count == vol.channels.count))
                        }

                        VStack(spacing: 5) {
                            ForEach(vol.channels) { ch in
                                orthoChannelCard(ch, in: vol)
                            }
                        }
                    }
                    .padding(10)
                }
                .scrollIndicators(.never)
                .frame(width: sidebarW)
                .background(Darkroom.sidebar)
            }
            .onAppear {
                lastOrthoStageSize = stageSize
            }
            .onChange(of: stageSize) { _, nextSize in
                lastOrthoStageSize = nextSize
            }
        }
    }

    private func orthoStageFooterBar(vol: CellZOrthoVolume, layout: MergedOrthoLayout) -> some View {
        let clampedZ = min(max(0, crossZ), max(0, vol.sizeZ - 1))
        let dzUm = effectiveSpacingZUm(for: vol)
        let totalDepthUm = dzUm.map { Double(max(0, vol.sizeZ - 1)) * $0 }
        let curDepthUm = dzUm.map { Double(clampedZ) * $0 }

        var conciseParts: [String] = ["XYZ (\(crossX), \(crossY), z\(clampedZ + 1)/\(vol.sizeZ))"]
        if let curD = curDepthUm {
            conciseParts.append(String(format: "%.2f µm", curD))
        }
        let telemetry = conciseParts.joined(separator: " · ")

        var detailParts: [String] = ["XYZ (\(crossX), \(crossY), z\(clampedZ + 1)/\(vol.sizeZ))"]
        if let curD = curDepthUm, let totD = totalDepthUm {
            detailParts.append(String(format: "Depth %.2f / %.2f µm", curD, totD))
        }
        if let dx = effectivePhysicalSizeXUm(for: vol) {
            let dy = effectivePhysicalSizeYUm(for: vol) ?? dx
            let wUm = Double(vol.width) * dx
            let hUm = Double(vol.height) * dy
            if abs(wUm - hUm) < 0.05 {
                detailParts.append(String(format: "Cutout %.1f µm (%d×%d px)", wUm, vol.width, vol.height))
            } else {
                detailParts.append(String(format: "Cutout %.1f×%.1f µm (%d×%d px)", wUm, hUm, vol.width, vol.height))
            }
        } else {
            detailParts.append("Cutout \(vol.width)×\(vol.height) px")
        }
        let xzInfo = effectiveXZAspectInfo(for: vol)
        let yzInfo = effectiveYZAspectInfo(for: vol)
        if abs(xzInfo.ratio - yzInfo.ratio) > 0.01 {
            detailParts.append(String(format: "Z/X %.2f× · Z/Y %.2f×", xzInfo.ratio, yzInfo.ratio))
        } else {
            detailParts.append(String(format: "Z/XY %.2f×", xzInfo.ratio))
        }
        let telemetryHelp = detailParts.joined(separator: " · ")

        let isZAspectClamped = xzInfo.isClamped || yzInfo.isClamped
        let clampedHelpText: String = {
            var details: [String] = []
            if xzInfo.isClamped, let raw = xzInfo.rawRatio {
                details.append(String(format: "XZ %.2f× → %.2f×", raw, xzInfo.ratio))
            }
            if yzInfo.isClamped, let raw = yzInfo.rawRatio,
               !xzInfo.isClamped || abs(raw - (xzInfo.rawRatio ?? raw)) > 0.01 {
                details.append(String(format: "YZ %.2f× → %.2f×", raw, yzInfo.ratio))
            }
            let rangeText = String(format: "%.2f–%.1f×", xzInfo.clampRange.lowerBound, xzInfo.clampRange.upperBound)
            return "Displayed axial aspect is capped to \(rangeText) (\(details.joined(separator: ", ")))."
        }()

        let zBadgeText: String = {
            if let totD = totalDepthUm {
                return String(format: "Z %.1f× · %.2f µm depth", layout.effectiveZStretch, totD)
            }
            return String(format: "Z %.1f×", layout.effectiveZStretch)
        }()

        let zStretchControls = DarkroomSegmentedSwitch(
            options: [(value: 0, title: "Auto"), (value: 1, title: "1×"), (value: 2, title: "2×"), (value: 3, title: "3×")],
            selection: $zStretchMode,
            compact: true,
            helpText: "Auto expands thin Z-stacks for readability, or choose 1× / 2× / 3× physical axial aspect"
        )

        return HStack(spacing: 8) {
            Text(verbatim: telemetry)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(telemetryHelp)

            Spacer(minLength: 4)

            if isZAspectClamped {
                clampedZAspectBadge(helpText: clampedHelpText)
            }

            Text(verbatim: zBadgeText)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Color.white.opacity(0.08)))
                .fixedSize()

            zStretchControls
                .fixedSize()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .frame(height: 34)
        .background(Darkroom.sidebar)
    }

    private func orthoChannelCard(_ ch: CellZOrthoVolume.ChannelVolume, in vol: CellZOrthoVolume) -> some View {
        let on = visibleChannelIDs.contains(ch.id)
        let solo = soloChannelID == ch.id
        let disp = effectiveDisplay(for: ch)
        let swatchColor = representativeColor(for: disp)
        let activeCustomLUTName = displayCustomLUTName(for: disp)
        let hasNoCustomLUT = disp.customLUTPath == nil && disp.customLUTName == nil
        let isSmart = channelPresetMode[ch.id] == .cutoutSmart
        let bounds = channelRangeBounds[ch.id] ?? (min: 0, max: max(ch.whitePoint, 1024))
        let loBound = Double(min(bounds.min, min(ch.blackPoint, disp.blackPoint)))
        let hiBound = Double(max(Int(bounds.max), max(Int(ch.whitePoint), Int(disp.whitePoint), Int(loBound) + 64)))
        let voxVal = sampleVoxel(ch: ch, x: crossX, y: crossY, z: crossZ, width: vol.width, height: vol.height)

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button {
                    tintPickerChannelID = (tintPickerChannelID == ch.id) ? nil : ch.id
                } label: {
                    Circle()
                        .fill(swatchColor)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
                        .opacity(on ? 1 : 0.3)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Change 3D channel tint or LUT")
                .popover(
                    isPresented: Binding(
                        get: { tintPickerChannelID == ch.id },
                        set: { if !$0 && tintPickerChannelID == ch.id { tintPickerChannelID = nil } }
                    ),
                    arrowEdge: .leading
                ) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(ch.label) Tint & LUT")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        if let activeCustomLUTName {
                            HStack(spacing: 5) {
                                Circle().fill(swatchColor).frame(width: 7, height: 7)
                                Text(verbatim: "Fiji .lut: \(activeCustomLUTName)")
                                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Darkroom.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                        }
                        LazyVGrid(columns: Array(repeating: GridItem(.fixed(58), spacing: 5), count: 4), spacing: 5) {
                            ForEach(ChannelTint.presets, id: \.self) { preset in
                                let isSelectedTint = hasNoCustomLUT && disp.lut == .tint && preset == disp.tint
                                Button {
                                    updateChannel(ch.id, in: vol, mutate: {
                                        $0.tint = preset
                                        $0.lut = .tint
                                        $0.customLUTName = nil
                                        $0.customLUTPath = nil
                                    }, markCustom: false)
                                    tintPickerChannelID = nil
                                } label: {
                                    VStack(spacing: 3) {
                                        Circle().fill(preset.color).frame(width: 16, height: 16)
                                            .overlay(Circle().strokeBorder(isSelectedTint ? Color.white : Color.white.opacity(0.2), lineWidth: isSelectedTint ? 2 : 1))
                                        Text(preset.name).font(.system(size: 10)).foregroundStyle(Darkroom.secondary)
                                    }
                                    .frame(width: 58, height: 38)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        Divider().overlay(Darkroom.hairline)
                        HStack(spacing: 4) {
                            ForEach(ChannelLUT.allCases, id: \.self) { lut in
                                Button(lut.shortLabel) {
                                    updateChannel(ch.id, in: vol, mutate: {
                                        $0.lut = lut
                                        $0.customLUTName = nil
                                        $0.customLUTPath = nil
                                    }, markCustom: false)
                                    tintPickerChannelID = nil
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: hasNoCustomLUT && disp.lut == lut))
                            }
                        }
                    }
                    .padding(10)
                    .background(Darkroom.card)
                }

                Text(verbatim: ch.label)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(1)

                Spacer(minLength: 4)

                DarkroomEyeToggle(
                    isVisible: on,
                    helpText: on ? "Hide \(ch.label)" : "Show \(ch.label)"
                ) {
                    soloChannelID = nil
                    if on { visibleChannelIDs.remove(ch.id) } else { visibleChannelIDs.insert(ch.id) }
                    rerenderOrtho(vol)
                }

                if vol.channels.count > 1 {
                    DarkroomSoloButton(
                        isSoloed: solo,
                        helpText: "Solo \(ch.label)"
                    ) {
                        if solo {
                            soloChannelID = nil
                            visibleChannelIDs = Set(vol.channels.map(\.id))
                        } else {
                            soloChannelID = ch.id
                            visibleChannelIDs = [ch.id]
                        }
                        rerenderOrtho(vol)
                    }
                }
            }

            // Compact inline Black & White range sliders + LUT readout
            HStack(spacing: 5) {
                Text("B").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                Slider(
                    value: Binding(
                        get: { Double(disp.blackPoint) },
                        set: { val in
                            let b = UInt16(clamping: Int(val.rounded()))
                            updateChannel(ch.id, in: vol) {
                                $0.blackPoint = min(b, $0.whitePoint > 0 ? $0.whitePoint - 1 : 0)
                            }
                        }
                    ),
                    in: loBound...max(loBound + 1, hiBound - 1)
                )
                .controlSize(.mini)

                Text("W").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                Slider(
                    value: Binding(
                        get: { Double(disp.whitePoint) },
                        set: { val in
                            let w = UInt16(clamping: Int(val.rounded()))
                            updateChannel(ch.id, in: vol) {
                                $0.whitePoint = max(w, min(65534, $0.blackPoint) + 1)
                            }
                        }
                    ),
                    in: (loBound + 1)...max(loBound + 2, hiBound)
                )
                .controlSize(.mini)
            }

            HStack(spacing: 5) {
                Text(verbatim: "B–W \(Fmt.grouped(disp.blackPoint))–\(Fmt.grouped(disp.whitePoint))")
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                if abs(disp.gamma - 1.0) > 0.01 {
                    Text(verbatim: String(format: "γ%.2f", disp.gamma))
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(WorkbenchPalette.gold)
                        .fixedSize()
                }
                Spacer(minLength: 2)
                if let activeCustomLUTName {
                    Text(verbatim: activeCustomLUTName)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(swatchColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if disp.lut != .tint {
                    Text(verbatim: disp.lut.shortLabel)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .fixedSize()
                }
                let isSensorSaturated = voxVal == UInt16.max
                let isDisplayClipped = voxVal > disp.whitePoint
                HStack(spacing: 4) {
                    if isDisplayClipped || isSensorSaturated {
                        Circle()
                            .fill(isSensorSaturated ? WorkbenchPalette.red : WorkbenchPalette.amber)
                            .frame(width: 5.5, height: 5.5)
                    }
                    Text(verbatim: "@XYZ \(Fmt.grouped(Int(voxVal)))")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(
                            isSensorSaturated
                                ? WorkbenchPalette.red.opacity(0.95)
                                : (isDisplayClipped ? WorkbenchPalette.amber.opacity(0.92) : Darkroom.tertiary)
                        )
                }
                .fixedSize()
                .help(
                    isSensorSaturated
                        ? "Raw 16-bit voxel intensity (\(Fmt.grouped(Int(voxVal)))) at crosshair (X:\(crossX), Y:\(crossY), Z:\(crossZ + 1)) is sensor-saturated (65,535) and exceeds white clip W = \(Fmt.grouped(disp.whitePoint))"
                        : (isDisplayClipped
                            ? "Raw 16-bit voxel intensity (\(Fmt.grouped(Int(voxVal)))) at crosshair (X:\(crossX), Y:\(crossY), Z:\(crossZ + 1)) exceeds white clip W = \(Fmt.grouped(disp.whitePoint)) (display clipped)"
                            : "Raw 16-bit voxel intensity at crosshair (X:\(crossX), Y:\(crossY), Z:\(crossZ + 1))")
                )
                Button("Smart") {
                    toggleSmartCutout(channel: ch, in: vol)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isSmart))
                .fixedSize()
                .help("1st click: Smart Brightness for \(ch.label) cutout. 2nd click: return \(ch.label) to overall image settings.")
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(on ? swatchColor : Darkroom.tertiary.opacity(0.45))
                .frame(width: 2.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .opacity(on ? 1 : 0.6)
    }

    // MARK: - Merged Tri-Planar Stage (Pixel-Aligned XY / XZ / YZ)

    private func drawDarkCasedLine(
        into ctx: GraphicsContext,
        from a: CGPoint,
        to b: CGPoint,
        color: Color,
        lineWidth: CGFloat = 1.0
    ) {
        var path = Path()
        path.move(to: a)
        path.addLine(to: b)
        ctx.stroke(path, with: .color(Color.black.opacity(0.65)), lineWidth: lineWidth + 1.4)
        ctx.stroke(path, with: .color(color), lineWidth: lineWidth)
    }

    private func drawXYScaleBar(into ctx: GraphicsContext, size: CGSize, vol: CellZOrthoVolume) {
        guard let umPerPx = effectivePhysicalSizeXUm(for: vol), umPerPx > 0, size.width >= 110, size.height >= 70 else { return }
        let fieldUm = Double(vol.width) * umPerPx
        let barUm = niceScaleBarLengthUm(forFieldUm: fieldUm)
        let barW = CGFloat(barUm / fieldUm) * size.width
        guard barW >= 16, barW <= size.width * 0.55 else { return }
        let label = formatScaleBarLength(barUm)
        let resolved = ctx.resolve(
            Text(verbatim: label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(Color.white.opacity(0.95))
        )
        let ts = resolved.measure(in: size)
        let padX: CGFloat = 6
        let pillW = max(barW, ts.width) + padX * 2
        let pillH = ts.height + 11
        let pillRect = CGRect(
            x: size.width - pillW - 7,
            y: size.height - pillH - 7,
            width: pillW,
            height: pillH
        )
        let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
        ctx.fill(pillPath, with: .color(Color.black.opacity(0.68)))
        ctx.stroke(pillPath, with: .color(Color.white.opacity(0.16)), lineWidth: 0.6)
        ctx.draw(resolved, at: CGPoint(x: pillRect.midX, y: pillRect.minY + 3), anchor: .top)
        let barY = pillRect.maxY - 4.5
        let barX = pillRect.midX - barW * 0.5
        ctx.fill(Path(CGRect(x: barX - 0.5, y: barY - 1.5, width: barW + 1, height: 3.5)), with: .color(Color.black.opacity(0.8)))
        ctx.fill(Path(CGRect(x: barX, y: barY - 1.0, width: barW, height: 2.2)), with: .color(Color.white.opacity(0.96)))
    }

    private func depthSpanLabel(for vol: CellZOrthoVolume) -> String? {
        guard vol.sizeZ > 1 else { return nil }
        if let dz = effectiveSpacingZUm(for: vol) {
            let total = Double(vol.sizeZ - 1) * dz
            return String(format: "0→%.1f µm", total)
        }
        return "Z1→\(vol.sizeZ)"
    }

    private func drawYZDepthBracket(into ctx: GraphicsContext, size: CGSize, vol: CellZOrthoVolume) {
        guard vol.sizeZ > 1, size.width >= 36, size.height >= 40 else { return }
        // Slice-center span: Z1 center at 0.5/sizeZ to Z_N center at (sizeZ - 0.5)/sizeZ.
        // Pixel length = (sizeZ - 1) / sizeZ * size.width, matching `(sizeZ - 1) * dz` exactly.
        let n = CGFloat(vol.sizeZ)
        let xStart = (0.5 / n) * size.width
        let xEnd = ((n - 0.5) / n) * size.width
        guard xEnd > xStart + 4 else { return }
        let bracketY = size.height - 5
        var bPath = Path()
        bPath.move(to: CGPoint(x: xStart, y: bracketY - 3))
        bPath.addLine(to: CGPoint(x: xStart, y: bracketY))
        bPath.addLine(to: CGPoint(x: xEnd, y: bracketY))
        bPath.addLine(to: CGPoint(x: xEnd, y: bracketY - 3))
        ctx.stroke(bPath, with: .color(Color.black.opacity(0.65)), lineWidth: 2.4)
        ctx.stroke(bPath, with: .color(Color(hex: 0x56B4D3).opacity(0.82)), lineWidth: 1.0)
    }

    private func drawXZDepthBracket(into ctx: GraphicsContext, size: CGSize, vol: CellZOrthoVolume) {
        guard vol.sizeZ > 1, size.height >= 36, size.width >= 48 else { return }
        // Slice-center span: Z1 center at 0.5/sizeZ to Z_N center at (sizeZ - 0.5)/sizeZ.
        // Pixel length = (sizeZ - 1) / sizeZ * size.height, matching `(sizeZ - 1) * dz` exactly.
        let n = CGFloat(vol.sizeZ)
        let yStart = (0.5 / n) * size.height
        let yEnd = ((n - 0.5) / n) * size.height
        guard yEnd > yStart + 4 else { return }
        let bx = size.width - 5
        var bPath = Path()
        bPath.move(to: CGPoint(x: bx - 3, y: yStart))
        bPath.addLine(to: CGPoint(x: bx, y: yStart))
        bPath.addLine(to: CGPoint(x: bx, y: yEnd))
        bPath.addLine(to: CGPoint(x: bx - 3, y: yEnd))
        ctx.stroke(bPath, with: .color(Color.black.opacity(0.65)), lineWidth: 2.4)
        ctx.stroke(bPath, with: .color(Color(hex: 0x56B4D3).opacity(0.82)), lineWidth: 1.0)
    }

    private func drawOrthoOutline(into ctx: GraphicsContext, size: CGSize, vol: CellZOrthoVolume) {
        guard showCellOutline, let cid = vol.highlightCellID, let mask = vol.maskCrop, mask.count == vol.width * vol.height else { return }
        let cw = size.width / CGFloat(max(1, vol.width))
        let ch = size.height / CGFloat(max(1, vol.height))
        var contour = Path()
        for py in 0..<vol.height {
            let row = py * vol.width
            for px in 0..<vol.width where mask[row + px] == cid {
                let edge = (px == 0 || mask[row + px - 1] != cid)
                    || (px + 1 == vol.width || mask[row + px + 1] != cid)
                    || (py == 0 || mask[(py - 1) * vol.width + px] != cid)
                    || (py + 1 == vol.height || mask[(py + 1) * vol.width + px] != cid)
                if edge {
                    contour.addRect(CGRect(x: CGFloat(px) * cw, y: CGFloat(py) * ch, width: max(1.2, cw), height: max(1.2, ch)))
                }
            }
        }
        ctx.fill(contour, with: .color(WorkbenchPalette.gold.opacity(0.85)))
    }

    private func matchedOrthoSpotColor(
        _ sp: (x: Double, y: Double, z: Double?, nm: Int?, channelLabel: String, prob: Double),
        in vol: CellZOrthoVolume,
        onlyChannelID: Int?
    ) -> Color? {
        let activeChannels: [CellZOrthoVolume.ChannelVolume] = {
            if let cid = onlyChannelID {
                return vol.channels.filter { $0.id == cid }
            }
            return vol.channels.filter { visibleChannelIDs.contains($0.id) }
        }()
        let matchedCh = activeChannels.first { ch in
            if let cNm = ch.wavelengthNm, let sNm = sp.nm { return cNm == sNm }
            return ch.label.lowercased() == sp.channelLabel.lowercased()
        }
        let anyChMatch = vol.channels.contains { ch in
            if let cNm = ch.wavelengthNm, let sNm = sp.nm { return cNm == sNm }
            return ch.label.lowercased() == sp.channelLabel.lowercased()
        }
        if (onlyChannelID != nil || anyChMatch) && matchedCh == nil { return nil }
        return matchedCh.map { representativeColor(for: effectiveDisplay(for: $0)) }
            ?? model.spotChannelColor(wavelengthNm: sp.nm, label: sp.channelLabel)
    }

    private func mergedTriPlanarStage(_ vol: CellZOrthoVolume, layout: MergedOrthoLayout) -> some View {
        let pad = layout.pad
        let gap = layout.gap
        let panelHeaderH = layout.panelHeaderH
        let panelPadH = layout.panelPadH
        let xzBand = layout.xzBand
        let yzBand = layout.yzBand
        let xyW = layout.xyW
        let xyH = layout.xyH
        let maxZ = max(0, vol.sizeZ - 1)
        let clampedZ = min(max(0, crossZ), maxZ)
        let depthSpan = depthSpanLabel(for: vol)
        let yzBaseTitle = orthoMIP ? "YZ · MIP" : "YZ · X\(crossX)"
        let yzFullTitle = depthSpan.map { "\(yzBaseTitle) · \($0)" } ?? yzBaseTitle
        let yzCompactTitle = depthSpan.map { "YZ · \($0)" } ?? yzBaseTitle
        let xzBaseTitle = orthoMIP ? "XZ · MIP" : "XZ · Y\(crossY)"
        let xzFullTitle = depthSpan.map { "\(xzBaseTitle) · \($0)" } ?? xzBaseTitle

        return VStack(alignment: .leading, spacing: gap) {
            HStack(alignment: .top, spacing: gap) {
                // XY Plane (hugs exact xyW with zero dead strip!)
                orthoPanel(
                    title: orthoMIP ? "XY · MIP (\(vol.sizeZ)Z)" : "XY · Z\(clampedZ + 1)/\(vol.sizeZ)",
                    accent: WorkbenchPalette.gold,
                    contentWidth: xyW
                ) {
                    ZStack {
                        if let xyImage {
                            Image(nsImage: xyImage)
                                .resizable()
                                .interpolation(.none)
                        }
                        Canvas { ctx, size in
                            drawOrthoOutline(into: ctx, size: size, vol: vol)

                            if showCrosshairs {
                                let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                                let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                                drawDarkCasedLine(into: ctx, from: CGPoint(x: 0, y: fy), to: CGPoint(x: size.width, y: fy), color: WorkbenchPalette.gold.opacity(0.85))
                                drawDarkCasedLine(into: ctx, from: CGPoint(x: fx, y: 0), to: CGPoint(x: fx, y: size.height), color: WorkbenchPalette.gold.opacity(0.85))
                            }

                            if showSpotsOverlay && !vol.localSpots.isEmpty {
                                for sp in vol.localSpots {
                                    guard let spotColor = matchedOrthoSpotColor(sp, in: vol, onlyChannelID: nil) else { continue }
                                    let sx = CGFloat(sp.x + 0.5) / CGFloat(max(1, vol.width)) * size.width
                                    let sy = CGFloat(sp.y + 0.5) / CGFloat(max(1, vol.height)) * size.height
                                    let r: CGFloat = 4.2
                                    ctx.stroke(
                                        Path(ellipseIn: CGRect(x: sx - r, y: sy - r, width: r * 2, height: r * 2)),
                                        with: .color(spotColor.opacity(0.92)),
                                        lineWidth: 1.35
                                    )
                                }
                            }

                            drawXYScaleBar(into: ctx, size: size, vol: vol)
                        }
                        .allowsHitTesting(false)
                    }
                    .frame(width: xyW, height: xyH)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                        let nx = min(max(val.location.x / max(1, xyW), 0), 0.9999)
                        let ny = min(max(val.location.y / max(1, xyH), 0), 0.9999)
                        let nextX = Int(nx * Double(vol.width))
                        let nextY = Int(ny * Double(vol.height))
                        if nextX != crossX || nextY != crossY {
                            crossX = nextX; crossY = nextY
                            rerenderOrtho(vol)
                        }
                    })
                }

                // YZ Plane (hugs exact yzBand × xyH with ZERO ~60% dead space!)
                orthoPanel(
                    title: yzFullTitle,
                    compactTitle: yzCompactTitle,
                    headerHelp: depthSpan.map { "\(yzBaseTitle) · Slice-center depth span \($0)" },
                    accent: Color(hex: 0x56B4D3),
                    contentWidth: yzBand
                ) {
                    ZStack {
                        if let yzImage {
                            Image(nsImage: yzImage)
                                .resizable()
                                .interpolation(.none)
                        }
                        Canvas { ctx, size in
                            if showCrosshairs {
                                let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.width
                                let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                                drawDarkCasedLine(into: ctx, from: CGPoint(x: fz, y: 0), to: CGPoint(x: fz, y: size.height), color: Color(hex: 0x56B4D3).opacity(0.92))
                                drawDarkCasedLine(into: ctx, from: CGPoint(x: 0, y: fy), to: CGPoint(x: size.width, y: fy), color: WorkbenchPalette.gold.opacity(0.85))
                            }

                            if showSpotsOverlay && !vol.localSpots.isEmpty && vol.sizeZ > 0 {
                                for sp in vol.localSpots {
                                    guard let sz = sp.z else { continue }
                                    let dist = abs(sp.x - Double(crossX))
                                    guard orthoMIP || dist <= 2.5 else { continue }
                                    guard let spotColor = matchedOrthoSpotColor(sp, in: vol, onlyChannelID: nil) else { continue }
                                    let alpha = orthoMIP ? 0.88 : max(0.35, 0.92 - dist * 0.22)
                                    let sx = CGFloat(sz + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.width
                                    let sy = CGFloat(sp.y + 0.5) / CGFloat(max(1, vol.height)) * size.height
                                    let r: CGFloat = 4.0
                                    ctx.stroke(
                                        Path(ellipseIn: CGRect(x: sx - r, y: sy - r, width: r * 2, height: r * 2)),
                                        with: .color(spotColor.opacity(alpha)),
                                        lineWidth: 1.3
                                    )
                                }
                            }

                            drawYZDepthBracket(into: ctx, size: size, vol: vol)
                        }
                        .allowsHitTesting(false)
                    }
                    .frame(width: yzBand, height: xyH)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                        let nz = min(max(val.location.x / max(1, yzBand), 0), 0.9999)
                        let ny = min(max(val.location.y / max(1, xyH), 0), 0.9999)
                        let nextZ = min(max(0, Int(nz * Double(vol.sizeZ))), maxZ)
                        let nextY = Int(ny * Double(vol.height))
                        if nextZ != crossZ || nextY != crossY || orthoMIP {
                            orthoMIP = false
                            crossZ = nextZ; crossY = nextY
                            rerenderOrtho(vol)
                        }
                    })
                }
            }

            // XZ Plane (hugs exact xyW × xzBand with pixel-exact horizontal alignment under XY!)
            HStack(alignment: .top, spacing: gap) {
                orthoPanel(
                    title: xzFullTitle,
                    compactTitle: xzBaseTitle,
                    headerHelp: depthSpan.map { "\(xzBaseTitle) · Slice-center depth span \($0)" },
                    accent: Color(hex: 0x56B4D3),
                    contentWidth: xyW
                ) {
                    ZStack {
                        if let xzImage {
                            Image(nsImage: xzImage)
                                .resizable()
                                .interpolation(.none)
                        }
                        Canvas { ctx, size in
                            if showCrosshairs {
                                let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                                let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.height
                                drawDarkCasedLine(into: ctx, from: CGPoint(x: fx, y: 0), to: CGPoint(x: fx, y: size.height), color: WorkbenchPalette.gold.opacity(0.85))
                                drawDarkCasedLine(into: ctx, from: CGPoint(x: 0, y: fz), to: CGPoint(x: size.width, y: fz), color: Color(hex: 0x56B4D3).opacity(0.92))
                            }

                            if showSpotsOverlay && !vol.localSpots.isEmpty && vol.sizeZ > 0 {
                                for sp in vol.localSpots {
                                    guard let sz = sp.z else { continue }
                                    let dist = abs(sp.y - Double(crossY))
                                    guard orthoMIP || dist <= 2.5 else { continue }
                                    guard let spotColor = matchedOrthoSpotColor(sp, in: vol, onlyChannelID: nil) else { continue }
                                    let alpha = orthoMIP ? 0.88 : max(0.35, 0.92 - dist * 0.22)
                                    let sx = CGFloat(sp.x + 0.5) / CGFloat(max(1, vol.width)) * size.width
                                    let sy = CGFloat(sz + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.height
                                    let r: CGFloat = 4.0
                                    ctx.stroke(
                                        Path(ellipseIn: CGRect(x: sx - r, y: sy - r, width: r * 2, height: r * 2)),
                                        with: .color(spotColor.opacity(alpha)),
                                        lineWidth: 1.3
                                    )
                                }
                            }

                            drawXZDepthBracket(into: ctx, size: size, vol: vol)
                        }
                        .allowsHitTesting(false)
                    }
                    .frame(width: xyW, height: xzBand)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                        let nx = min(max(val.location.x / max(1, xyW), 0), 0.9999)
                        let nz = min(max(val.location.y / max(1, xzBand), 0), 0.9999)
                        let nextX = Int(nx * Double(vol.width))
                        let nextZ = min(max(0, Int(nz * Double(vol.sizeZ))), maxZ)
                        if nextX != crossX || nextZ != crossZ || orthoMIP {
                            orthoMIP = false
                            crossX = nextX; crossZ = nextZ
                            rerenderOrtho(vol)
                        }
                    })
                }

                // Bottom-right spacer aligned cleanly under YZ card
                Color.clear
                    .frame(width: yzBand + panelPadH, height: xzBand + panelHeaderH)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(pad)
    }

    // MARK: - Split Per-Channel 3D Ortho Stage (Compare Each Channel + Merged Composite Side-by-Side!)

    private func splitChannelsOrthoStage(_ vol: CellZOrthoVolume) -> some View {
        let activeChannels = vol.channels.filter { visibleChannelIDs.contains($0.id) }
        let items = activeChannels.isEmpty ? vol.channels : activeChannels
        let cols = items.count >= 2 ? 2 : 1
        let gridCols = Array(repeating: GridItem(.flexible(), spacing: 10), count: cols)
        let clampedZ = min(max(0, crossZ), max(0, vol.sizeZ - 1))

        return ScrollView {
            LazyVGrid(columns: gridCols, spacing: 10) {
                ForEach(items) { ch in
                    let disp = effectiveDisplay(for: ch)
                    let imgs = splitOrthoImages[ch.id]
                    miniOrthoCard(
                        title: "\(ch.label) · \(orthoMIP ? "MIP" : "Z \(clampedZ + 1)/\(vol.sizeZ)")",
                        accent: representativeColor(for: disp),
                        xy: imgs?.xy, xz: imgs?.xz, yz: imgs?.yz,
                        vol: vol,
                        onlyChannelID: ch.id
                    )
                }
                miniOrthoCard(
                    title: "Composite (\(mergeMode.rawValue))",
                    accent: WorkbenchPalette.emerald,
                    xy: xyImage, xz: xzImage, yz: yzImage,
                    vol: vol,
                    onlyChannelID: nil
                )
            }
            .padding(12)
        }
    }

    private func miniOrthoCard(
        title: String,
        accent: Color,
        xy: NSImage?,
        xz: NSImage?,
        yz: NSImage?,
        vol: CellZOrthoVolume,
        onlyChannelID: Int?
    ) -> some View {
        let aspect = CGFloat(vol.width) / CGFloat(max(1, vol.height))
        let maxSide: CGFloat = 200
        let xyW: CGFloat = (aspect >= 1 ? maxSide : max(96, maxSide * aspect)).rounded(.down)
        let xyH: CGFloat = (aspect >= 1 ? max(96, maxSide / aspect) : maxSide).rounded(.down)
        let xyScaleX = Double(xyW) / Double(max(1, vol.width))
        let xyScaleY = Double(xyH) / Double(max(1, vol.height))
        let baseXZBand = Double(vol.sizeZ) * max(0.05, effectiveXZAspectRatio(for: vol)) * xyScaleX
        let baseYZBand = Double(vol.sizeZ) * max(0.05, effectiveYZAspectRatio(for: vol)) * xyScaleY
        let xzBandRaw: Double
        let yzBandRaw: Double
        if zStretchMode == 0 {
            let minBase = max(1e-6, min(baseXZBand, baseYZBand))
            let autoMult = minBase < 54.0 ? (54.0 / minBase) : 1.0
            xzBandRaw = baseXZBand * autoMult
            yzBandRaw = baseYZBand * autoMult
        } else {
            let mult = Double(max(1, min(3, zStretchMode)))
            xzBandRaw = max(32.0, baseXZBand * mult)
            yzBandRaw = max(32.0, baseYZBand * mult)
        }
        let xzBand: CGFloat = min(maxSide * 0.65, CGFloat(xzBandRaw)).rounded(.down)
        let yzBand: CGFloat = min(maxSide * 0.65, CGFloat(yzBandRaw)).rounded(.down)
        let cardInnerW = xyW + 5 + yzBand
        let maxZ = max(0, vol.sizeZ - 1)
        let clampedZ = min(max(0, crossZ), maxZ)
        let ringR: CGFloat = onlyChannelID == nil ? 3.8 : 3.2
        let ringLineW: CGFloat = onlyChannelID == nil ? 1.25 : 1.1

        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Circle().fill(accent).frame(width: 7, height: 7)
                Text(verbatim: title)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .frame(width: cardInnerW, alignment: .leading)
            HStack(spacing: 5) {
                ZStack {
                    if let xy { Image(nsImage: xy).resizable().interpolation(.none) }
                    Canvas { ctx, size in
                        drawOrthoOutline(into: ctx, size: size, vol: vol)

                        if showCrosshairs {
                            let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                            let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                            drawDarkCasedLine(into: ctx, from: CGPoint(x: 0, y: fy), to: CGPoint(x: size.width, y: fy), color: WorkbenchPalette.gold.opacity(0.78), lineWidth: 0.9)
                            drawDarkCasedLine(into: ctx, from: CGPoint(x: fx, y: 0), to: CGPoint(x: fx, y: size.height), color: WorkbenchPalette.gold.opacity(0.78), lineWidth: 0.9)
                        }

                        if showSpotsOverlay && !vol.localSpots.isEmpty {
                            for sp in vol.localSpots {
                                guard let spotColor = matchedOrthoSpotColor(sp, in: vol, onlyChannelID: onlyChannelID) else { continue }
                                let sx = CGFloat(sp.x + 0.5) / CGFloat(max(1, vol.width)) * size.width
                                let sy = CGFloat(sp.y + 0.5) / CGFloat(max(1, vol.height)) * size.height
                                ctx.stroke(
                                    Path(ellipseIn: CGRect(x: sx - ringR, y: sy - ringR, width: ringR * 2, height: ringR * 2)),
                                    with: .color(spotColor.opacity(0.92)),
                                    lineWidth: ringLineW
                                )
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
                .frame(width: xyW, height: xyH)
                .background(Darkroom.canvas)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                    let nx = min(max(val.location.x / max(1, xyW), 0), 0.9999)
                    let ny = min(max(val.location.y / max(1, xyH), 0), 0.9999)
                    let nextX = Int(nx * Double(vol.width))
                    let nextY = Int(ny * Double(vol.height))
                    if nextX != crossX || nextY != crossY {
                        crossX = nextX; crossY = nextY
                        rerenderOrtho(vol)
                    }
                })

                ZStack {
                    if let yz { Image(nsImage: yz).resizable().interpolation(.none) }
                    Canvas { ctx, size in
                        if showCrosshairs {
                            let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.width
                            let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                            drawDarkCasedLine(into: ctx, from: CGPoint(x: fz, y: 0), to: CGPoint(x: fz, y: size.height), color: Color(hex: 0x56B4D3).opacity(0.86), lineWidth: 0.9)
                            drawDarkCasedLine(into: ctx, from: CGPoint(x: 0, y: fy), to: CGPoint(x: size.width, y: fy), color: WorkbenchPalette.gold.opacity(0.78), lineWidth: 0.9)
                        }

                        if showSpotsOverlay && !vol.localSpots.isEmpty && vol.sizeZ > 0 {
                            for sp in vol.localSpots {
                                guard let sz = sp.z else { continue }
                                let dist = abs(sp.x - Double(crossX))
                                guard orthoMIP || dist <= 2.5 else { continue }
                                guard let spotColor = matchedOrthoSpotColor(sp, in: vol, onlyChannelID: onlyChannelID) else { continue }
                                let alpha = orthoMIP ? 0.88 : max(0.35, 0.92 - dist * 0.22)
                                let sx = CGFloat(sz + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.width
                                let sy = CGFloat(sp.y + 0.5) / CGFloat(max(1, vol.height)) * size.height
                                ctx.stroke(
                                    Path(ellipseIn: CGRect(x: sx - ringR, y: sy - ringR, width: ringR * 2, height: ringR * 2)),
                                    with: .color(spotColor.opacity(alpha)),
                                    lineWidth: ringLineW
                                )
                            }
                        }
                    }
                    .allowsHitTesting(false)
                }
                .frame(width: yzBand, height: xyH)
                .background(Darkroom.canvas)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                    let nz = min(max(val.location.x / max(1, yzBand), 0), 0.9999)
                    let ny = min(max(val.location.y / max(1, xyH), 0), 0.9999)
                    let nextZ = min(max(0, Int(nz * Double(vol.sizeZ))), maxZ)
                    let nextY = Int(ny * Double(vol.height))
                    if nextZ != crossZ || nextY != crossY || orthoMIP {
                        orthoMIP = false
                        crossZ = nextZ; crossY = nextY
                        rerenderOrtho(vol)
                    }
                })
            }
            ZStack {
                if let xz { Image(nsImage: xz).resizable().interpolation(.none) }
                Canvas { ctx, size in
                    if showCrosshairs {
                        let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                        let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.height
                        drawDarkCasedLine(into: ctx, from: CGPoint(x: fx, y: 0), to: CGPoint(x: fx, y: size.height), color: WorkbenchPalette.gold.opacity(0.78), lineWidth: 0.9)
                        drawDarkCasedLine(into: ctx, from: CGPoint(x: 0, y: fz), to: CGPoint(x: size.width, y: fz), color: Color(hex: 0x56B4D3).opacity(0.86), lineWidth: 0.9)
                    }

                    if showSpotsOverlay && !vol.localSpots.isEmpty && vol.sizeZ > 0 {
                        for sp in vol.localSpots {
                            guard let sz = sp.z else { continue }
                            let dist = abs(sp.y - Double(crossY))
                            guard orthoMIP || dist <= 2.5 else { continue }
                            guard let spotColor = matchedOrthoSpotColor(sp, in: vol, onlyChannelID: onlyChannelID) else { continue }
                            let alpha = orthoMIP ? 0.88 : max(0.35, 0.92 - dist * 0.22)
                            let sx = CGFloat(sp.x + 0.5) / CGFloat(max(1, vol.width)) * size.width
                            let sy = CGFloat(sz + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.height
                            ctx.stroke(
                                Path(ellipseIn: CGRect(x: sx - ringR, y: sy - ringR, width: ringR * 2, height: ringR * 2)),
                                with: .color(spotColor.opacity(alpha)),
                                lineWidth: ringLineW
                            )
                        }
                    }
                }
                .allowsHitTesting(false)
            }
            .frame(width: xyW, height: xzBand)
            .background(Darkroom.canvas)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                let nx = min(max(val.location.x / max(1, xyW), 0), 0.9999)
                let nz = min(max(val.location.y / max(1, xzBand), 0), 0.9999)
                let nextX = Int(nx * Double(vol.width))
                let nextZ = min(max(0, Int(nz * Double(vol.sizeZ))), maxZ)
                if nextX != crossX || nextZ != crossZ || orthoMIP {
                    orthoMIP = false
                    crossX = nextX; crossZ = nextZ
                    rerenderOrtho(vol)
                }
            })
        }
        .frame(width: cardInnerW, alignment: .leading)
        .padding(.leading, 11)
        .padding(.trailing, 8)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(accent)
                .frame(width: 2.5)
        }
        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
    }

    // MARK: - Oblique Line-Z Body (with Cutout-Local Smart, Merge Modes & Gamma!)

    private func lineZBody(_ sec: LineZCrossSection) -> some View {
        let zAspectInfo = effectiveZAspectInfo(for: sec)
        let zAspect = zAspectInfo.ratio
        let compH = min(260.0, max(120.0, Double(sec.sizeZ) * zAspect * 3.0))
        let chH = min(110.0, max(62.0, Double(sec.sizeZ) * zAspect * 1.4))
        return VStack(spacing: 0) {
            // Controls strip row 1: Line Width + Channels
            HStack(spacing: 8) {
                Text("Width:")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                DarkroomSegmentedSwitch(
                    options: [1, 3, 5, 11, 21].map { (value: $0, title: "\($0) px") },
                    selection: activeLineWidth,
                    compact: true
                ) { w in
                    guard activeLineWidth != w else { return }
                    activeLineWidth = w
                    loadRequest(for: currentRequest, lineWidth: w, preserveViewSettings: true)
                }
                .fixedSize()
                Divider().frame(height: 16).overlay(Darkroom.hairline)
                Button("All") {
                    soloChannelID = nil
                    visibleChannelIDs = Set(sec.channels.map(\.id))
                    rerenderLineZ(sec)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: visibleChannelIDs.count == sec.channels.count))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(sec.channels) { ch in
                            let on = visibleChannelIDs.contains(ch.id)
                            let disp = effectiveDisplay(for: ch)
                            Button {
                                if on { visibleChannelIDs.remove(ch.id) } else { visibleChannelIDs.insert(ch.id) }
                                rerenderLineZ(sec)
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(representativeColor(for: disp)).frame(width: 7, height: 7).opacity(on ? 1 : 0.25)
                                    Text(verbatim: ch.label)
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: on))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let h = lineHover {
                    let effStep = effectivePhysicalStepUm(for: sec)
                    let distStr = effStep.map { String(format: "%.1f µm", Double(h.step) * $0) } ?? "\(h.step) px"
                    let zStr = effectiveSpacingZUm(for: sec).map { String(format: "Z%d (%.2f µm)", h.z + 1, Double(h.z) * $0) } ?? "Z\(h.z + 1)"
                    Text(verbatim: "\(distStr) · \(zStr)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Darkroom.card.opacity(0.6))

            // Controls strip row 2: Cutout-Local Smart, Merge Mode & Brightness γ
            HStack(spacing: 8) {
                DarkroomSegmentedSwitch(
                    richOptions: [
                        (value: CutoutBrightnessSegment.smart, title: "Smart", systemImage: nil, dotColor: nil),
                        (value: CutoutBrightnessSegment.percentile, title: "1–99%", systemImage: nil, dotColor: nil),
                        (value: CutoutBrightnessSegment.image, title: "Image", systemImage: "arrow.counterclockwise", dotColor: nil),
                    ],
                    selection: activeCutoutBrightnessSegment,
                    compact: true,
                    helpText: "Switch between cutout-local Smart stretch, cutout 1–99%, or overall image settings"
                ) { choice in
                    switch choice {
                    case .smart: toggleSmartCutoutAll()
                    case .percentile: togglePercentileCutoutAll()
                    case .image: restoreOverallImageSettings()
                    case .custom: break
                    }
                }
                .fixedSize()

                Divider().frame(height: 14).overlay(Darkroom.hairline)

                DarkroomSegmentedSwitch(
                    options: ZMergeMode.allCases.map { (value: $0, title: $0.rawValue) },
                    selection: mergeMode,
                    compact: true
                ) { m in
                    mergeMode = m
                    rerenderLineZ(sec)
                }
                .fixedSize()

                Divider().frame(height: 14).overlay(Darkroom.hairline)

                Text("γ")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Slider(
                    value: Binding(
                        get: { globalGamma },
                        set: { v in
                            globalGamma = (v * 20).rounded() / 20
                            rerenderLineZ(sec)
                        }
                    ),
                    in: 0.25...2.2
                )
                .controlSize(.mini)
                .frame(width: 110)
                Text(verbatim: String(format: "%.2f", globalGamma))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 32, alignment: .trailing)
                Spacer(minLength: 0)
                if zAspectInfo.isClamped {
                    let rawStr = zAspectInfo.rawRatio.map { String(format: "%.2f× → %.2f×", $0, zAspectInfo.ratio) } ?? String(format: "%.2f×", zAspectInfo.ratio)
                    let rangeStr = String(format: "%.2f–%.1f×", zAspectInfo.clampRange.lowerBound, zAspectInfo.clampRange.upperBound)
                    clampedZAspectBadge(helpText: "Displayed axial aspect is capped to \(rangeStr) (\(rawStr)).")
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.75))

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    orthoPanel(title: "Composite Oblique Line-Z (\(mergeMode.rawValue)) · Z 1 (top) → \(sec.sizeZ) (bottom)", accent: WorkbenchPalette.emerald) {
                        lineZStripWithTicks(image: lineCompositeImage, sec: sec, stripHeight: compH, showDistanceTicks: true)
                    }

                    Text("Per-Channel Z Cross-Sections")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)

                    ForEach(sec.channels.filter { visibleChannelIDs.contains($0.id) }) { ch in
                        orthoPanel(title: ch.label, accent: representativeColor(for: effectiveDisplay(for: ch))) {
                            lineZStripWithTicks(image: lineChannelImages[ch.id], sec: sec, stripHeight: chH, showDistanceTicks: true)
                        }
                    }
                }
                .padding(14)
            }
        }
    }

    private func lineZStripWithTicks(image: NSImage?, sec: LineZCrossSection, stripHeight: CGFloat, showDistanceTicks: Bool) -> some View {
        let effDZ = effectiveSpacingZUm(for: sec)
        let zTopLabel = effDZ != nil ? "0 µm" : "Z1"
        let zMidLabel: String = {
            if let dz = effDZ {
                return String(format: "%.1f µm", Double(max(0, sec.sizeZ - 1)) * dz * 0.5)
            }
            return "Z\(max(1, (sec.sizeZ + 1) / 2))"
        }()
        let zBotLabel: String = {
            if let dz = effDZ {
                return String(format: "%.1f µm", Double(max(0, sec.sizeZ - 1)) * dz)
            }
            return "Z\(sec.sizeZ)"
        }()
        let effStep = effectivePhysicalStepUm(for: sec)
        let distStart = effStep != nil ? "0 µm" : "0 px"
        let distMid: String = {
            if let step = effStep {
                return String(format: "%.1f µm", Double(max(0, sec.lengthPx - 1)) * step * 0.5)
            }
            return "\(sec.lengthPx / 2) px"
        }()
        let distEnd: String = {
            if let step = effStep {
                return String(format: "%.1f µm", Double(max(0, sec.lengthPx - 1)) * step)
            }
            return "\(sec.lengthPx) px"
        }()

        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .center, spacing: 6) {
                VStack(alignment: .trailing, spacing: 0) {
                    Text(verbatim: zTopLabel)
                    Spacer(minLength: 0)
                    if stripHeight >= 96 {
                        Text(verbatim: zMidLabel)
                        Spacer(minLength: 0)
                    }
                    Text(verbatim: zBotLabel)
                }
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.tertiary)
                .frame(width: 46, height: stripHeight, alignment: .trailing)

                lineZStripImage(image: image, sec: sec)
                    .frame(height: stripHeight)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7))
            }

            if showDistanceTicks {
                HStack(spacing: 0) {
                    Color.clear.frame(width: 52, height: 1)
                    Text(verbatim: distStart)
                    Spacer()
                    Text(verbatim: distMid)
                    Spacer()
                    Text(verbatim: distEnd)
                }
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.tertiary)
            }
        }
        .padding(.vertical, 3)
        .padding(.horizontal, 4)
    }

    private func lineZStripImage(image: NSImage?, sec: LineZCrossSection) -> some View {
        GeometryReader { geo in
            ZStack {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.none)
                }
                if let h = lineHover {
                    Canvas { ctx, size in
                        let fx = (CGFloat(h.step) + 0.5) / CGFloat(max(1, sec.lengthPx)) * size.width
                        let fz = (CGFloat(h.z) + 0.5) / CGFloat(max(1, sec.sizeZ)) * size.height
                        drawDarkCasedLine(into: ctx, from: CGPoint(x: fx, y: 0), to: CGPoint(x: fx, y: size.height), color: WorkbenchPalette.gold.opacity(0.85))
                        drawDarkCasedLine(into: ctx, from: CGPoint(x: 0, y: fz), to: CGPoint(x: size.width, y: fz), color: Color.white.opacity(0.7))
                    }
                    .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    let step = min(max(0, Int((pt.x / max(1, geo.size.width)) * Double(sec.lengthPx))), max(0, sec.lengthPx - 1))
                    let z = min(max(0, Int((pt.y / max(1, geo.size.height)) * Double(sec.sizeZ))), max(0, sec.sizeZ - 1))
                    lineHover = (step, z)
                case .ended:
                    lineHover = nil
                }
            }
        }
    }

    // MARK: - Helpers

    private func orthoPanel<Content: View>(
        title: String,
        compactTitle: String? = nil,
        headerHelp: String? = nil,
        accent: Color,
        contentWidth: CGFloat? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Circle().fill(accent).frame(width: 6, height: 6)
                if let compactTitle, compactTitle != title {
                    ViewThatFits(in: .horizontal) {
                        Text(verbatim: title)
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text(verbatim: compactTitle)
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text(verbatim: title)
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 0)
            }
            .frame(width: contentWidth, height: 14, alignment: .leading)
            .help(headerHelp ?? title)

            content()
                .background(Darkroom.canvas)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
        }
        .frame(width: contentWidth, alignment: .leading)
        .padding(7)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func sampleVoxel(ch: CellZOrthoVolume.ChannelVolume, x: Int, y: Int, z: Int, width: Int, height: Int) -> UInt16 {
        let idx = z * (width * height) + y * width + x
        guard idx >= 0 && idx < ch.voxels.count else { return 0 }
        return ch.voxels[idx]
    }

    // MARK: - Async Extraction & Rendering

    private func cancelActiveExtraction(closeIfEmpty: Bool) {
        activeCancellationBox?.cancel()
        activeCancellationBox = nil
        activeLoadTask?.cancel()
        activeLoadTask = nil
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1
        loadToken += 1
        isLoading = false
        loadingDetail = ""
        if let prevLW = lastLoadedLineWidth, lineSection != nil {
            activeLineWidth = prevLW
        }
        if closeIfEmpty {
            if volume == nil && lineSection == nil {
                errorMessage = "3D Z extraction was cancelled."
                model.closeSubwindow(.zOrtho)
            } else {
                errorMessage = nil
            }
        }
    }

    private func loadRequest(
        for explicitRequest: ZOrthoRequest? = nil,
        lineWidth explicitLineWidth: Int? = nil,
        preserveViewSettings: Bool = false
    ) {
        // Cancel any in-flight HDF5/TIFF extraction before starting a new one so reads never queue up.
        activeCancellationBox?.cancel()
        activeCancellationBox = nil
        activeLoadTask?.cancel()
        activeLoadTask = nil
        renderTask?.cancel()
        renderTask = nil
        renderToken += 1

        guard let bundle = model.bundle else {
            loadToken += 1
            isLoading = false
            loadingDetail = ""
            errorMessage = "No image is loaded."
            return
        }
        struct SavedColorOverride: Sendable {
            let tint: ChannelTint
            let lut: ChannelLUT
            let customLUTName: String?
            let customLUTPath: String?
        }
        let req = explicitRequest ?? currentRequest
        let kindMatchesLoaded: Bool = {
            switch req {
            case .cell: return volume != nil || lineSection == nil
            case .line: return lineSection != nil || volume == nil
            }
        }()
        let effectivePreserve = preserveViewSettings && kindMatchesLoaded
        loadToken += 1
        let myToken = loadToken
        isLoading = true
        loadingDetail = "Preparing 3D Z extraction…"
        errorMessage = nil
        let savedVisibleIDs = effectivePreserve ? visibleChannelIDs : []
        let savedSoloID = effectivePreserve ? soloChannelID : nil
        let savedPresetModes = effectivePreserve ? channelPresetMode : [:]
        let savedColorOverrides: [Int: SavedColorOverride] = {
            guard effectivePreserve else { return [:] }
            var map: [Int: SavedColorOverride] = [:]
            for (chID, ov) in channelOverrides {
                let prevBase: ZChannelDisplayOverride? = {
                    if let ch = volume?.channels.first(where: { $0.id == chID }) {
                        return ch.overallDisplay
                    }
                    if let ch = lineSection?.channels.first(where: { $0.id == chID }) {
                        return ch.overallDisplay
                    }
                    return nil
                }()
                let colorChanged = prevBase.map { base in
                    ov.tint != base.tint
                        || ov.lut != base.lut
                        || ov.customLUTName != base.customLUTName
                        || ov.customLUTPath != base.customLUTPath
                } ?? true
                if colorChanged {
                    map[chID] = SavedColorOverride(
                        tint: ov.tint,
                        lut: ov.lut,
                        customLUTName: ov.customLUTName,
                        customLUTPath: ov.customLUTPath
                    )
                }
            }
            return map
        }()
        if !effectivePreserve {
            soloChannelID = nil
            globalGamma = 1.0
        }
        channelOverrides.removeAll()
        channelPresetMode.removeAll()
        cachedSmartWindows.removeAll()
        cachedPercentileWindows.removeAll()
        let lw = max(1, explicitLineWidth ?? activeLineWidth)
        let spots: [SpotiflowSpot] = {
            let layers = model.visibleSpotLayers
            if layers.count > 1 {
                return layers.flatMap { model.filteredSpots(in: $0.dataset, ignoringImageSync: true, applyColocFilter: false) }
            }
            return model.filteredSpotiflowSpots(ignoringImageSync: true)
        }()
        let hasActiveMaskLayer = (model.activeMaskLayer != nil)
        let snapMask32 = model.activeMask32Plane(for: bundle)
        let snapMask16: TIFFPlane? = (snapMask32 == nil)
            ? (model.activeMaskLayer?.effectivePlane() ?? (bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane))
            : nil

        let cancelBox = ZOrthoCancellationBox()
        activeCancellationBox = cancelBox
        let (progressStream, progressContinuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(4))

        activeLoadTask = Task { @MainActor in
            let progressTask = Task { @MainActor in
                for await message in progressStream {
                    guard myToken == loadToken, !cancelBox.isCancelled else { break }
                    loadingDetail = message
                }
            }
            defer { progressTask.cancel() }

            // Dispatch blocking HDF5/TIFF C I/O on a GCD global queue (NEVER Swift Concurrency's
            // cooperative thread pool) so HDF5Bindings.queue.sync can never starve Swift tasks or UI.
            let result: Result<ZOrthoExtractionPayload, Error> = await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Result<ZOrthoExtractionPayload, Error>, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { progressContinuation.finish() }
                        let outcome: Result<ZOrthoExtractionPayload, Error> = Result {
                            if cancelBox.isCancelled { throw CancellationError() }
                            let isCancelledCheck: @Sendable () -> Bool = {
                                cancelBox.isCancelled
                            }
                            let reportProgress: @Sendable (String) -> Void = { message in
                                guard !cancelBox.isCancelled else { return }
                                progressContinuation.yield(message)
                            }

                            let availableIDs: [UInt16] = {
                                if !hasActiveMaskLayer, let ids = bundle.cellTable?.orderedCellIDs, !ids.isEmpty {
                                    return ids
                                }
                                if let mask32 = snapMask32 {
                                    var seen = Set<UInt16>()
                                    for v in mask32.labels where v > 0 && v <= UInt32(UInt16.max) {
                                        seen.insert(UInt16(v))
                                    }
                                    if !seen.isEmpty { return seen.sorted() }
                                }
                                if let mask16 = snapMask16 {
                                    var seen = Set<UInt16>()
                                    for v in mask16.pixels where v > 0 { seen.insert(v) }
                                    if !seen.isEmpty { return seen.sorted() }
                                }
                                if let ids = bundle.cellTable?.orderedCellIDs, !ids.isEmpty { return ids }
                                return []
                            }()
                            if cancelBox.isCancelled { throw CancellationError() }

                            switch req {
                            case .cell(let cid, let rect, let title):
                                reportProgress("Resolving 3D Z source…")
                                let center = CGPoint(x: rect.midX, y: rect.midY)
                                let src = ZOrthoExtractor.resolveZSource(
                                    for: bundle,
                                    targetImagePoint: center,
                                    targetRect: rect,
                                    isCancelled: isCancelledCheck
                                )
                                if cancelBox.isCancelled { throw CancellationError() }
                                guard let src else {
                                    throw FieldglassError.exportFailed("No multi-Z .ims file or _TIF_Stack was found for this experiment. Open an .ims / Z-stack or a DIPS file whose experiment folder contains the original .ims tiles.")
                                }
                                let vol = try ZOrthoExtractor.extractCellVolume(
                                    bundle: bundle, source: src, rectInBundle: rect,
                                    title: title, highlightCellID: cid, spots: spots,
                                    isCancelled: isCancelledCheck,
                                    onProgress: reportProgress
                                )
                                if cancelBox.isCancelled { throw CancellationError() }

                                // Compute channel bounds, smart/percentile windows, and sharpest cell centroid crosshair off @MainActor.
                                var bounds: [Int: (min: UInt16, max: UInt16)] = [:]
                                var smarts: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
                                var pcts: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
                                for ch in vol.channels {
                                    if cancelBox.isCancelled { throw CancellationError() }
                                    var lo = ch.blackPoint
                                    var hi = ch.whitePoint
                                    for v in ch.voxels {
                                        if v < lo { lo = v }
                                        if v > hi { hi = v }
                                    }
                                    bounds[ch.id] = (min: lo, max: max(hi, UInt16(min(65535, Int(lo) + 64))))
                                    smarts[ch.id] = Self.smartCutoutWindow(for: ch.voxels)
                                    pcts[ch.id] = ZOrthoExtractor.percentileCutoutWindow(for: ch.voxels)
                                }

                                var initX = vol.width / 2
                                var initY = vol.height / 2
                                var initZ = vol.sizeZ / 2
                                if let cid = vol.highlightCellID, let mc = vol.maskCrop, mc.count == vol.width * vol.height {
                                    var sx = 0, sy = 0, cnt = 0
                                    var cellPixels: [Int] = []
                                    for y in 0..<vol.height {
                                        let row = y * vol.width
                                        for x in 0..<vol.width where mc[row + x] == cid {
                                            sx += x; sy += y; cnt += 1
                                            cellPixels.append(row + x)
                                        }
                                    }
                                    if cnt > 0 {
                                        initX = min(max(0, sx / cnt), max(0, vol.width - 1))
                                        initY = min(max(0, sy / cnt), max(0, vol.height - 1))
                                        let focusCh = vol.channels.first(where: { $0.wavelengthNm == 405 || $0.label.localizedCaseInsensitiveContains("dapi") })
                                            ?? vol.channels.first(where: \.isVisible)
                                            ?? vol.channels.first
                                        if let fch = focusCh, vol.sizeZ > 1 {
                                            let planeSz = vol.width * vol.height
                                            var bestZ = initZ
                                            var bestScore: UInt64 = 0
                                            for z in 0..<vol.sizeZ {
                                                let base = z * planeSz
                                                var sum: UInt64 = 0
                                                for idx in cellPixels where base + idx < fch.voxels.count {
                                                    sum &+= UInt64(fch.voxels[base + idx])
                                                }
                                                if sum > bestScore { bestScore = sum; bestZ = z }
                                            }
                                            initZ = bestZ
                                        }
                                    }
                                }
                                let crosshair = (
                                    x: initX,
                                    y: initY,
                                    z: min(max(0, initZ), max(0, vol.sizeZ - 1))
                                )
                                return ZOrthoExtractionPayload(
                                    volume: vol,
                                    lineSection: nil,
                                    lineClippedGeometry: nil,
                                    availableCellIDs: availableIDs,
                                    channelRangeBounds: bounds,
                                    smartWindows: smarts,
                                    percentileWindows: pcts,
                                    initialCrosshair: crosshair
                                )

                            case .line(let start, let end, _):
                                reportProgress("Resolving 3D Z source…")
                                let mid = CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
                                let src = ZOrthoExtractor.resolveZSource(
                                    for: bundle,
                                    targetImagePoint: mid,
                                    isCancelled: isCancelledCheck
                                )
                                if cancelBox.isCancelled { throw CancellationError() }
                                guard let src else {
                                    throw FieldglassError.exportFailed("No multi-Z .ims file or _TIF_Stack was found for this experiment. Open an .ims / Z-stack or a DIPS file whose experiment folder contains the original .ims tiles.")
                                }
                                let sec = try ZOrthoExtractor.extractLineZ(
                                    bundle: bundle, source: src,
                                    startInBundle: start, endInBundle: end,
                                    lineWidthPx: lw,
                                    isCancelled: isCancelledCheck,
                                    onProgress: reportProgress
                                )
                                if cancelBox.isCancelled { throw CancellationError() }
                                let clippedGeom: LineClippedGeometry? = {
                                    let sX = src.coordinateScaleX
                                    let sY = src.coordinateScaleY
                                    let rawSX = Double(start.x) * sX - src.originOffsetX
                                    let rawSY = Double(start.y) * sY - src.originOffsetY
                                    let rawEX = Double(end.x) * sX - src.originOffsetX
                                    let rawEY = Double(end.y) * sY - src.originOffsetY
                                    guard let clipped = Self.clipLineLiangBarsky(
                                        x0: rawSX, y0: rawSY,
                                        x1: rawEX, y1: rawEY,
                                        minX: 0.0, minY: 0.0,
                                        maxX: Double(max(0, src.width - 1)),
                                        maxY: Double(max(0, src.height - 1))
                                    ) else { return nil }
                                    return LineClippedGeometry(
                                        clippedStart: clipped.start,
                                        clippedEnd: clipped.end,
                                        coordinateScaleX: sX,
                                        coordinateScaleY: sY
                                    )
                                }()
                                var smarts: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
                                var pcts: [Int: (black: UInt16, white: UInt16, gamma: Float)] = [:]
                                for ch in sec.channels {
                                    if cancelBox.isCancelled { throw CancellationError() }
                                    smarts[ch.id] = Self.smartCutoutWindow(for: ch.pixels)
                                    pcts[ch.id] = ZOrthoExtractor.percentileCutoutWindow(for: ch.pixels)
                                }
                                return ZOrthoExtractionPayload(
                                    volume: nil,
                                    lineSection: sec,
                                    lineClippedGeometry: clippedGeom,
                                    availableCellIDs: availableIDs,
                                    channelRangeBounds: [:],
                                    smartWindows: smarts,
                                    percentileWindows: pcts,
                                    initialCrosshair: nil
                                )
                            }
                        }
                        continuation.resume(returning: outcome)
                    }
                }
            } onCancel: {
                cancelBox.cancel()
                progressContinuation.finish()
            }

            guard myToken == loadToken else { return }
            activeLoadTask = nil
            if activeCancellationBox === cancelBox {
                activeCancellationBox = nil
            }
            loadingDetail = ""

            switch result {
            case .success(let payload):
                cachedAvailableCellIDs = payload.availableCellIDs
                cachedSmartWindows = payload.smartWindows
                cachedPercentileWindows = payload.percentileWindows
                if let vol = payload.volume {
                    guard !vol.channels.isEmpty else {
                        isLoading = false
                        volume = nil
                        lineSection = nil
                        xyImage = nil
                        xzImage = nil
                        yzImage = nil
                        errorMessage = "3D orthogonal extraction returned no image channels."
                        return
                    }
                    volume = vol
                    lineSection = nil
                    lineClippedGeometry = nil
                    if let chPos = payload.initialCrosshair {
                        crossX = chPos.x
                        crossY = chPos.y
                        crossZ = chPos.z
                    } else {
                        crossX = vol.width / 2
                        crossY = vol.height / 2
                        crossZ = vol.sizeZ / 2
                    }
                    channelRangeBounds = payload.channelRangeBounds
                    let validIDs = Set(vol.channels.map(\.id))
                    if effectivePreserve && !savedVisibleIDs.isEmpty {
                        let kept = savedVisibleIDs.intersection(validIDs)
                        visibleChannelIDs = kept.isEmpty ? Set(vol.channels.filter(\.isVisible).map(\.id)) : kept
                        soloChannelID = savedSoloID.flatMap { validIDs.contains($0) ? $0 : nil }
                    } else {
                        visibleChannelIDs = Set(vol.channels.filter(\.isVisible).map(\.id))
                        soloChannelID = nil
                    }
                    if visibleChannelIDs.isEmpty { visibleChannelIDs = validIDs }
                    if !effectivePreserve && initialSplitChannels { splitChannelsMode = true }
                    if effectivePreserve {
                        for ch in vol.channels {
                            var cur = baselineDisplay(for: ch)
                            var modified = false
                            if let savedColor = savedColorOverrides[ch.id] {
                                cur.tint = savedColor.tint
                                cur.lut = savedColor.lut
                                cur.customLUTName = savedColor.customLUTName
                                cur.customLUTPath = savedColor.customLUTPath
                                modified = true
                            }
                            switch savedPresetModes[ch.id] {
                            case .cutoutSmart:
                                let smart = payload.smartWindows[ch.id] ?? Self.smartCutoutWindow(for: ch.voxels)
                                cur.blackPoint = smart.black
                                cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                                cur.gamma = smart.gamma
                                channelPresetMode[ch.id] = .cutoutSmart
                                modified = true
                            case .cutoutPercentile:
                                let p = payload.percentileWindows[ch.id] ?? ZOrthoExtractor.percentileCutoutWindow(for: ch.voxels)
                                cur.blackPoint = p.black
                                cur.whitePoint = max(p.white, min(65534, p.black) + 1)
                                cur.gamma = 1.0
                                channelPresetMode[ch.id] = .cutoutPercentile
                                modified = true
                            default:
                                break
                            }
                            if modified {
                                channelOverrides[ch.id] = cur
                            }
                        }
                        rerenderOrtho(vol, validateInitialLoad: true)
                    } else if initialCutoutSmart {
                        toggleSmartCutoutAll(validateInitialLoad: true)
                    } else {
                        rerenderOrtho(vol, validateInitialLoad: true)
                    }
                } else if let sec = payload.lineSection {
                    guard !sec.channels.isEmpty else {
                        isLoading = false
                        lineSection = nil
                        volume = nil
                        lineCompositeImage = nil
                        lineChannelImages = [:]
                        errorMessage = "Oblique Line-Z extraction returned no image channels."
                        return
                    }
                    lineSection = sec
                    lineClippedGeometry = payload.lineClippedGeometry
                    volume = nil
                    lastLoadedLineWidth = lw
                    let validIDs = Set(sec.channels.map(\.id))
                    if effectivePreserve && !savedVisibleIDs.isEmpty {
                        let kept = savedVisibleIDs.intersection(validIDs)
                        visibleChannelIDs = kept.isEmpty ? Set(sec.channels.filter(\.isVisible).map(\.id)) : kept
                        soloChannelID = savedSoloID.flatMap { validIDs.contains($0) ? $0 : nil }
                    } else {
                        visibleChannelIDs = Set(sec.channels.filter(\.isVisible).map(\.id))
                        soloChannelID = nil
                    }
                    if visibleChannelIDs.isEmpty { visibleChannelIDs = validIDs }
                    if effectivePreserve {
                        for ch in sec.channels {
                            var cur = baselineDisplay(for: ch)
                            var modified = false
                            if let savedColor = savedColorOverrides[ch.id] {
                                cur.tint = savedColor.tint
                                cur.lut = savedColor.lut
                                cur.customLUTName = savedColor.customLUTName
                                cur.customLUTPath = savedColor.customLUTPath
                                modified = true
                            }
                            switch savedPresetModes[ch.id] {
                            case .cutoutSmart:
                                let smart = payload.smartWindows[ch.id] ?? Self.smartCutoutWindow(for: ch.pixels)
                                cur.blackPoint = smart.black
                                cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                                cur.gamma = smart.gamma
                                channelPresetMode[ch.id] = .cutoutSmart
                                modified = true
                            case .cutoutPercentile:
                                let p = payload.percentileWindows[ch.id] ?? ZOrthoExtractor.percentileCutoutWindow(for: ch.pixels)
                                cur.blackPoint = p.black
                                cur.whitePoint = max(p.white, min(65534, p.black) + 1)
                                cur.gamma = 1.0
                                channelPresetMode[ch.id] = .cutoutPercentile
                                modified = true
                            default:
                                break
                            }
                            if modified {
                                channelOverrides[ch.id] = cur
                            }
                        }
                        rerenderLineZ(sec, validateInitialLoad: true)
                    } else if initialCutoutSmart {
                        toggleSmartCutoutAll(validateInitialLoad: true)
                    } else {
                        rerenderLineZ(sec, validateInitialLoad: true)
                    }
                } else {
                    isLoading = false
                    volume = nil
                    lineSection = nil
                    lineClippedGeometry = nil
                    errorMessage = "3D Z extraction completed without producing volume or Line-Z data."
                }
            case .failure(let err):
                isLoading = false
                if err is CancellationError || cancelBox.isCancelled {
                    if let prevLW = lastLoadedLineWidth, lineSection != nil {
                        activeLineWidth = prevLW
                    }
                    if volume == nil && lineSection == nil {
                        errorMessage = "3D Z extraction was cancelled."
                    }
                } else {
                    errorMessage = err.localizedDescription
                }
            }
        }
    }

    private func rerenderOrtho(_ vol: CellZOrthoVolume, validateInitialLoad: Bool = false) {
        let vis = visibleChannelIDs
        let x = crossX, y = crossY, z = crossZ, mip = orthoMIP
        let ov = resolvedOverrides(for: vol)
        let mode = mergeMode
        let g = Float(globalGamma)
        let isSplit = splitChannelsMode
        renderToken += 1
        let myToken = renderToken
        renderTask?.cancel()
        renderTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> ZOrthoRenderOutput? in
                if Task.isCancelled { return nil }
                let xyCG = ZOrthoExtractor.renderXY(volume: vol, zIndex: z, mip: mip, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g)
                if Task.isCancelled { return nil }
                let xzCG = ZOrthoExtractor.renderXZ(volume: vol, yIndex: y, mip: mip, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g)
                if Task.isCancelled { return nil }
                let yzCG = ZOrthoExtractor.renderYZ(volume: vol, xIndex: x, mip: mip, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g)
                if Task.isCancelled { return nil }
                var splitList: [(id: Int, xy: CGImage, xz: CGImage, yz: CGImage)]? = nil
                if isSplit {
                    var list: [(id: Int, xy: CGImage, xz: CGImage, yz: CGImage)] = []
                    let active = vol.channels.filter { vis.contains($0.id) }
                    let splitTargets = active.isEmpty ? vol.channels : active
                    list.reserveCapacity(splitTargets.count)
                    for ch in splitTargets {
                        if Task.isCancelled { return nil }
                        let s: Set<Int> = [ch.id]
                        if let cXY = ZOrthoExtractor.renderXY(volume: vol, zIndex: z, mip: mip, visibleChannelIDs: s, displayOverrides: ov, mergeMode: .additive, globalGamma: g),
                           let cXZ = ZOrthoExtractor.renderXZ(volume: vol, yIndex: y, mip: mip, visibleChannelIDs: s, displayOverrides: ov, mergeMode: .additive, globalGamma: g),
                           let cYZ = ZOrthoExtractor.renderYZ(volume: vol, xIndex: x, mip: mip, visibleChannelIDs: s, displayOverrides: ov, mergeMode: .additive, globalGamma: g) {
                            list.append((id: ch.id, xy: cXY, xz: cXZ, yz: cYZ))
                        }
                    }
                    splitList = list
                }
                if Task.isCancelled { return nil }
                return ZOrthoRenderOutput(xy: xyCG, xz: xzCG, yz: yzCG, split: splitList)
            }
            let rendered = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, myToken == renderToken, let out = rendered else { return }
            xyImage = out.xy.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            xzImage = out.xz.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            yzImage = out.yz.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            if let splitList = out.split {
                var perCh: [Int: (xy: NSImage, xz: NSImage, yz: NSImage)] = [:]
                perCh.reserveCapacity(splitList.count)
                for item in splitList {
                    perCh[item.id] = (
                        NSImage(cgImage: item.xy, size: NSSize(width: item.xy.width, height: item.xy.height)),
                        NSImage(cgImage: item.xz, size: NSSize(width: item.xz.width, height: item.xz.height)),
                        NSImage(cgImage: item.yz, size: NSSize(width: item.yz.width, height: item.yz.height))
                    )
                }
                splitOrthoImages = perCh
            }
            if validateInitialLoad || (activeLoadTask == nil && isLoading) {
                isLoading = false
            }
            if validateInitialLoad && xyImage == nil && xzImage == nil && yzImage == nil {
                volume = nil
                errorMessage = "Could not render the 3D orthogonal Z-volume images (\(vol.width)×\(vol.height)×\(vol.sizeZ))."
            }
        }
    }

    private func rerenderLineZ(_ sec: LineZCrossSection, validateInitialLoad: Bool = false) {
        let vis = visibleChannelIDs
        let ov = resolvedOverrides(for: sec)
        let mode = mergeMode
        let g = Float(globalGamma)
        renderToken += 1
        let myToken = renderToken
        renderTask?.cancel()
        renderTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> ZLineRenderOutput? in
                if Task.isCancelled { return nil }
                let compCG = ZOrthoExtractor.renderLineZ(section: sec, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g)
                if Task.isCancelled { return nil }
                var perCh: [(id: Int, image: CGImage)] = []
                perCh.reserveCapacity(sec.channels.count)
                for ch in sec.channels {
                    if Task.isCancelled { return nil }
                    if let cg = ZOrthoExtractor.renderLineZ(section: sec, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g) {
                        perCh.append((id: ch.id, image: cg))
                    }
                }
                if Task.isCancelled { return nil }
                return ZLineRenderOutput(composite: compCG, channels: perCh)
            }
            let rendered = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, myToken == renderToken, let out = rendered else { return }
            lineCompositeImage = out.composite.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            var dict: [Int: NSImage] = [:]
            dict.reserveCapacity(out.channels.count)
            for item in out.channels {
                dict[item.id] = NSImage(cgImage: item.image, size: NSSize(width: item.image.width, height: item.image.height))
            }
            lineChannelImages = dict
            if validateInitialLoad || (activeLoadTask == nil && isLoading) {
                isLoading = false
            }
            if validateInitialLoad && lineCompositeImage == nil {
                lineSection = nil
                errorMessage = "Could not render the oblique Line-Z cross-section image (\(sec.lengthPx)×\(sec.sizeZ) px)."
            }
        }
    }

    private func spotSRGB(for sp: (x: Double, y: Double, z: Double?, nm: Int?, channelLabel: String, prob: Double), matchedCh: CellZOrthoVolume.ChannelVolume?) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        if let matchedCh {
            return representativeSRGB(for: effectiveDisplay(for: matchedCh))
        }
        let color = model.spotChannelColor(wavelengthNm: sp.nm, label: sp.channelLabel)
        if let srgb = NSColor(color).usingColorSpace(.sRGB) {
            return (srgb.redComponent, srgb.greenComponent, srgb.blueComponent)
        }
        return (r: CGFloat(0.184), g: CGFloat(0.659), b: CGFloat(0.471))
    }

    private func drawExportBadge(_ text: String, at topLeft: CGPoint, fontSize: CGFloat, accent: (r: CGFloat, g: CGFloat, b: CGFloat), into ctx: CGContext) {
        let prevGfx = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = prevGfx }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor(white: 0.95, alpha: 1),
        ]
        let ns = text as NSString
        let sz = ns.size(withAttributes: attrs)
        let padX: CGFloat = 6
        let padY: CGFloat = 3
        let dotD: CGFloat = max(5, fontSize * 0.45)
        let dotGap: CGFloat = 5
        let pillW = sz.width + padX * 2 + dotD + dotGap
        let pillH = sz.height + padY * 2
        let pill = CGRect(x: topLeft.x, y: topLeft.y - pillH, width: pillW, height: pillH)
        let p = CGPath(roundedRect: pill, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.setFillColor(red: 0.078, green: 0.078, blue: 0.086, alpha: 0.86)
        ctx.addPath(p); ctx.fillPath()
        ctx.setStrokeColor(red: 0.133, green: 0.133, blue: 0.145, alpha: 1.0)
        ctx.setLineWidth(1.0)
        ctx.addPath(p); ctx.strokePath()
        ctx.setFillColor(red: accent.r, green: accent.g, blue: accent.b, alpha: 0.95)
        ctx.fillEllipse(in: CGRect(x: pill.minX + padX, y: pill.midY - dotD * 0.5, width: dotD, height: dotD))
        ns.draw(at: NSPoint(x: pill.minX + padX + dotD + dotGap, y: pill.midY - sz.height * 0.5), withAttributes: attrs)
    }

    private func drawExportXYScaleBar(into ctx: CGContext, xyRect: CGRect, vol: CellZOrthoVolume) {
        guard let umPerPx = effectivePhysicalSizeXUm(for: vol), umPerPx > 0, xyRect.width >= 100 else { return }
        let fieldUm = Double(vol.width) * umPerPx
        let barUm = niceScaleBarLengthUm(forFieldUm: fieldUm)
        let barW = CGFloat(barUm / fieldUm) * xyRect.width
        guard barW >= 18, barW <= xyRect.width * 0.55 else { return }

        let prevGfx = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = prevGfx }

        let fontSize = max(10, min(14, (xyRect.width * 0.028).rounded()))
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: fontSize, weight: .bold),
            .foregroundColor: NSColor(white: 0.96, alpha: 1),
        ]
        let ns = formatScaleBarLength(barUm) as NSString
        let sz = ns.size(withAttributes: attrs)
        let padX: CGFloat = 7
        let pillW = max(barW, sz.width) + padX * 2
        let pillH = sz.height + 14
        let pill = CGRect(x: xyRect.maxX - pillW - 8, y: xyRect.minY + 8, width: pillW, height: pillH)
        let p = CGPath(roundedRect: pill, cornerWidth: 4, cornerHeight: 4, transform: nil)
        ctx.setFillColor(red: 0.078, green: 0.078, blue: 0.086, alpha: 0.86)
        ctx.addPath(p); ctx.fillPath()
        ctx.setStrokeColor(red: 0.133, green: 0.133, blue: 0.145, alpha: 1.0)
        ctx.setLineWidth(0.8)
        ctx.addPath(p); ctx.strokePath()

        let barX = pill.midX - barW * 0.5
        let barY = pill.minY + 5
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 0.85)
        ctx.fill(CGRect(x: barX - 1, y: barY - 1, width: barW + 2, height: 5))
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.96)
        ctx.fill(CGRect(x: barX, y: barY, width: barW, height: 3))
        ns.draw(at: NSPoint(x: pill.midX - sz.width * 0.5, y: barY + 5), withAttributes: attrs)
    }

    private func drawOrthoTriPlanar(
        into ctx: CGContext,
        vol: CellZOrthoVolume,
        xyCG: CGImage,
        xzCG: CGImage,
        yzCG: CGImage,
        originX: CGFloat,
        originY: CGFloat,
        xyW: CGFloat,
        xyH: CGFloat,
        xzBand: CGFloat,
        yzBand: CGFloat,
        gap: CGFloat,
        onlyChannelID: Int?
    ) {
        let xyRect = CGRect(x: originX, y: originY + xzBand + gap, width: xyW, height: xyH)
        let yzRect = CGRect(x: originX + xyW + gap, y: originY + xzBand + gap, width: yzBand, height: xyH)
        let xzRect = CGRect(x: originX, y: originY, width: xyW, height: xzBand)
        ctx.draw(xyCG, in: xyRect)
        ctx.draw(yzCG, in: yzRect)
        ctx.draw(xzCG, in: xzRect)

        if showCrosshairs {
            let fx = xyRect.minX + (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * xyRect.width
            let fy = xyRect.maxY - (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * xyRect.height
            let fzX = yzRect.minX + (CGFloat(crossZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * yzRect.width
            let fzY = xzRect.maxY - (CGFloat(crossZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * xzRect.height
            let lw: CGFloat = onlyChannelID == nil ? 1.5 : 1.0

            // Dark casing beneath gold & cyan crosshairs for legibility over bright nuclei
            ctx.setLineWidth(lw + 1.8)
            ctx.setStrokeColor(red: 0, green: 0, blue: 0, alpha: 0.65)
            ctx.move(to: CGPoint(x: xyRect.minX, y: fy)); ctx.addLine(to: CGPoint(x: yzRect.maxX, y: fy))
            ctx.move(to: CGPoint(x: fx, y: xzRect.minY)); ctx.addLine(to: CGPoint(x: fx, y: xyRect.maxY))
            ctx.move(to: CGPoint(x: fzX, y: yzRect.minY)); ctx.addLine(to: CGPoint(x: fzX, y: yzRect.maxY))
            ctx.move(to: CGPoint(x: xzRect.minX, y: fzY)); ctx.addLine(to: CGPoint(x: xzRect.maxX, y: fzY))
            ctx.strokePath()

            ctx.setLineWidth(lw)
            ctx.setStrokeColor(red: 1.0, green: 0.82, blue: 0.24, alpha: 0.88)
            ctx.move(to: CGPoint(x: xyRect.minX, y: fy)); ctx.addLine(to: CGPoint(x: yzRect.maxX, y: fy))
            ctx.move(to: CGPoint(x: fx, y: xzRect.minY)); ctx.addLine(to: CGPoint(x: fx, y: xyRect.maxY))
            ctx.strokePath()
            ctx.setStrokeColor(red: CGFloat(0x56) / 255.0, green: CGFloat(0xB4) / 255.0, blue: CGFloat(0xD3) / 255.0, alpha: 0.92)
            ctx.move(to: CGPoint(x: fzX, y: yzRect.minY)); ctx.addLine(to: CGPoint(x: fzX, y: yzRect.maxY))
            ctx.move(to: CGPoint(x: xzRect.minX, y: fzY)); ctx.addLine(to: CGPoint(x: xzRect.maxX, y: fzY))
            ctx.strokePath()
        }

        if showCellOutline, let cid = vol.highlightCellID, let mask = vol.maskCrop, mask.count == vol.width * vol.height {
            let cw = xyRect.width / CGFloat(max(1, vol.width))
            let ch = xyRect.height / CGFloat(max(1, vol.height))
            let rectW = max(1.2, cw)
            let rectH = max(1.2, ch)
            ctx.setFillColor(red: 1.0, green: 0.78, blue: 0.20, alpha: 0.85)
            for py in 0..<vol.height {
                let row = py * vol.width
                for px in 0..<vol.width where mask[row + px] == cid {
                    let edge = (px == 0 || mask[row + px - 1] != cid)
                        || (px + 1 == vol.width || mask[row + px + 1] != cid)
                        || (py == 0 || mask[(py - 1) * vol.width + px] != cid)
                        || (py + 1 == vol.height || mask[(py + 1) * vol.width + px] != cid)
                    if edge {
                        let rx = xyRect.minX + CGFloat(px) * cw
                        let ry = xyRect.maxY - CGFloat(py + 1) * ch
                        ctx.addRect(CGRect(x: rx, y: ry, width: rectW, height: rectH))
                    }
                }
            }
            ctx.fillPath()
        }

        if showSpotsOverlay && !vol.localSpots.isEmpty {
            let activeChannels: [CellZOrthoVolume.ChannelVolume] = {
                if let cid = onlyChannelID {
                    return vol.channels.filter { $0.id == cid }
                }
                return vol.channels.filter { visibleChannelIDs.contains($0.id) }
            }()
            let ringR: CGFloat = onlyChannelID == nil ? 4.2 : 3.2
            ctx.setLineWidth(onlyChannelID == nil ? 1.4 : 1.1)
            for sp in vol.localSpots {
                let matchedCh = activeChannels.first { ch in
                    if let cNm = ch.wavelengthNm, let sNm = sp.nm { return cNm == sNm }
                    return ch.label.lowercased() == sp.channelLabel.lowercased()
                }
                let anyChMatch = vol.channels.contains { ch in
                    if let cNm = ch.wavelengthNm, let sNm = sp.nm { return cNm == sNm }
                    return ch.label.lowercased() == sp.channelLabel.lowercased()
                }
                if (onlyChannelID != nil || anyChMatch) && matchedCh == nil { continue }
                let rgb = spotSRGB(for: sp, matchedCh: matchedCh)
                ctx.setStrokeColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 0.92)

                // XY ring
                let sx = xyRect.minX + CGFloat(sp.x + 0.5) / CGFloat(max(1, vol.width)) * xyRect.width
                let sy = xyRect.maxY - CGFloat(sp.y + 0.5) / CGFloat(max(1, vol.height)) * xyRect.height
                ctx.strokeEllipse(in: CGRect(x: sx - ringR, y: sy - ringR, width: ringR * 2, height: ringR * 2))

                // YZ & XZ rings when spot has Z coordinate
                if let sz = sp.z, vol.sizeZ > 0 {
                    if orthoMIP || abs(sp.x - Double(crossX)) <= 2.5 {
                        let yzX = yzRect.minX + CGFloat(sz + 0.5) / CGFloat(max(1, vol.sizeZ)) * yzRect.width
                        let yzY = yzRect.maxY - CGFloat(sp.y + 0.5) / CGFloat(max(1, vol.height)) * yzRect.height
                        ctx.strokeEllipse(in: CGRect(x: yzX - ringR, y: yzY - ringR, width: ringR * 2, height: ringR * 2))
                    }
                    if orthoMIP || abs(sp.y - Double(crossY)) <= 2.5 {
                        let xzX = xzRect.minX + CGFloat(sp.x + 0.5) / CGFloat(max(1, vol.width)) * xzRect.width
                        let xzY = xzRect.maxY - CGFloat(sz + 0.5) / CGFloat(max(1, vol.sizeZ)) * xzRect.height
                        ctx.strokeEllipse(in: CGRect(x: xzX - ringR, y: xzY - ringR, width: ringR * 2, height: ringR * 2))
                    }
                }
            }
        }

        // Crisp burned XY / XZ / YZ panel labels + calibrated XY scale bar
        let badgeFont: CGFloat = onlyChannelID == nil ? 12 : 10
        let clampedZ = min(max(0, crossZ), max(0, vol.sizeZ - 1))
        let xyTitle = orthoMIP ? "XY · MIP" : "XY · Z\(clampedZ + 1)/\(vol.sizeZ)"
        let yzTitle = orthoMIP ? "YZ" : "YZ · X\(crossX)"
        let xzTitle = orthoMIP ? "XZ" : "XZ · Y\(crossY)"
        drawExportBadge(xyTitle, at: CGPoint(x: xyRect.minX + 6, y: xyRect.maxY - 6), fontSize: badgeFont, accent: (r: CGFloat(1.0), g: CGFloat(0.82), b: CGFloat(0.24)), into: ctx)
        if yzRect.width >= 56 {
            drawExportBadge(yzTitle, at: CGPoint(x: yzRect.minX + 6, y: yzRect.maxY - 6), fontSize: badgeFont, accent: (r: CGFloat(0x56) / 255.0, g: CGFloat(0xB4) / 255.0, b: CGFloat(0xD3) / 255.0), into: ctx)
        }
        if xzRect.height >= 28 {
            drawExportBadge(xzTitle, at: CGPoint(x: xzRect.minX + 6, y: xzRect.maxY - 6), fontSize: badgeFont, accent: (r: CGFloat(0x56) / 255.0, g: CGFloat(0xB4) / 255.0, b: CGFloat(0xD3) / 255.0), into: ctx)
        }
        drawExportXYScaleBar(into: ctx, xyRect: xyRect, vol: vol)
    }

    private func drawExportLineZStripAxes(
        into ctx: CGContext,
        stripRect: CGRect,
        sec: LineZCrossSection,
        showDistanceTicks: Bool
    ) {
        ctx.setStrokeColor(red: 0.133, green: 0.133, blue: 0.145, alpha: 1.0)
        ctx.setLineWidth(1.0)
        ctx.stroke(stripRect.insetBy(dx: -0.5, dy: -0.5))

        let effDZ = effectiveSpacingZUm(for: sec)
        let zTopLabel = effDZ != nil ? "0 µm" : "Z1"
        let zMidLabel: String = {
            if let dz = effDZ {
                return String(format: "%.1f µm", Double(max(0, sec.sizeZ - 1)) * dz * 0.5)
            }
            return "Z\(max(1, (sec.sizeZ + 1) / 2))"
        }()
        let zBotLabel: String = {
            if let dz = effDZ {
                return String(format: "%.1f µm", Double(max(0, sec.sizeZ - 1)) * dz)
            }
            return "Z\(sec.sizeZ)"
        }()

        // Left Z-depth axis ticks
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.42)
        ctx.setLineWidth(1.0)
        let yTickFracs: [CGFloat] = stripRect.height >= 72 ? [0.0, 0.5, 1.0] : [0.0, 1.0]
        for frac in yTickFracs {
            let ty = stripRect.maxY - frac * stripRect.height
            ctx.move(to: CGPoint(x: stripRect.minX - 4.0, y: ty))
            ctx.addLine(to: CGPoint(x: stripRect.minX, y: ty))
        }
        if showDistanceTicks {
            let xTickFracs: [CGFloat] = [0.0, 0.25, 0.5, 0.75, 1.0]
            for frac in xTickFracs {
                let tx = stripRect.minX + frac * stripRect.width
                ctx.move(to: CGPoint(x: tx, y: stripRect.minY - 4.0))
                ctx.addLine(to: CGPoint(x: tx, y: stripRect.minY))
            }
        }
        ctx.strokePath()

        let prevGfx = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = prevGfx }

        let tickAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10, weight: .regular),
            .foregroundColor: NSColor(white: 0.72, alpha: 1.0),
        ]

        let topNS = zTopLabel as NSString
        let topSz = topNS.size(withAttributes: tickAttrs)
        topNS.draw(at: NSPoint(x: stripRect.minX - 7.0 - topSz.width, y: stripRect.maxY - topSz.height), withAttributes: tickAttrs)

        if stripRect.height >= 72 {
            let midNS = zMidLabel as NSString
            let midSz = midNS.size(withAttributes: tickAttrs)
            midNS.draw(at: NSPoint(x: stripRect.minX - 7.0 - midSz.width, y: stripRect.midY - midSz.height * 0.5), withAttributes: tickAttrs)
        }

        let botNS = zBotLabel as NSString
        let botSz = botNS.size(withAttributes: tickAttrs)
        botNS.draw(at: NSPoint(x: stripRect.minX - 7.0 - botSz.width, y: stripRect.minY), withAttributes: tickAttrs)

        if showDistanceTicks {
            let effStep = effectivePhysicalStepUm(for: sec)
            let distStart = effStep != nil ? "0 µm" : "0 px"
            let distMid: String = {
                if let step = effStep {
                    return String(format: "%.1f µm", Double(max(0, sec.lengthPx - 1)) * step * 0.5)
                }
                return "\(sec.lengthPx / 2) px"
            }()
            let distEnd: String = {
                if let step = effStep {
                    return String(format: "%.1f µm", Double(max(0, sec.lengthPx - 1)) * step)
                }
                return "\(sec.lengthPx) px"
            }()
            let startNS = distStart as NSString
            let midNS = distMid as NSString
            let endNS = distEnd as NSString
            let startSz = startNS.size(withAttributes: tickAttrs)
            let midSz = midNS.size(withAttributes: tickAttrs)
            let endSz = endNS.size(withAttributes: tickAttrs)
            let lblY = stripRect.minY - 6.0 - startSz.height
            startNS.draw(at: NSPoint(x: stripRect.minX, y: lblY), withAttributes: tickAttrs)
            midNS.draw(at: NSPoint(x: stripRect.midX - midSz.width * 0.5, y: lblY), withAttributes: tickAttrs)
            endNS.draw(at: NSPoint(x: stripRect.maxX - endSz.width, y: lblY), withAttributes: tickAttrs)
        }
    }

    /// Composes the TRUE full tri-planar 3D Ortho figure (XY + aligned XZ + aligned YZ + crosshairs + outline + spots + panel labels + scale bar)
    /// — honoring Split Per-Channel Grid mode and `layout.effectiveZStretch` — OR physical-aspect-scaled Oblique Line-Z strips with Z/distance axes.
    private func renderExportCGImage() -> CGImage? {
        let outCG: CGImage?
        if let vol = volume,
           let xyCG = xyImage?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let xzCG = xzImage?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let yzCG = yzImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let exportZStretch = computeMergedOrthoLayout(vol: vol, stageSize: lastOrthoStageSize).effectiveZStretch
            if splitChannelsMode && vol.channels.count > 1 {
                let activeChannels = vol.channels.filter { visibleChannelIDs.contains($0.id) }
                let items = activeChannels.isEmpty ? vol.channels : activeChannels
                let ov = resolvedOverrides(for: vol)
                let g = Float(globalGamma)
                var tiles: [(channelID: Int?, label: String, accent: (r: CGFloat, g: CGFloat, b: CGFloat), xy: CGImage, xz: CGImage, yz: CGImage)] = []
                for ch in items {
                    let cached = splitOrthoImages[ch.id]
                    let cXY = cached?.xy.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        ?? ZOrthoExtractor.renderXY(volume: vol, zIndex: crossZ, mip: orthoMIP, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g)
                    let cXZ = cached?.xz.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        ?? ZOrthoExtractor.renderXZ(volume: vol, yIndex: crossY, mip: orthoMIP, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g)
                    let cYZ = cached?.yz.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        ?? ZOrthoExtractor.renderYZ(volume: vol, xIndex: crossX, mip: orthoMIP, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g)
                    if let cXY, let cXZ, let cYZ {
                        tiles.append((ch.id, ch.label, representativeSRGB(for: effectiveDisplay(for: ch)), cXY, cXZ, cYZ))
                    }
                }
                tiles.append((nil, "Composite", (r: CGFloat(0.184), g: CGFloat(0.659), b: CGFloat(0.471)), xyCG, xzCG, yzCG))

                let scale = max(1, min(3, 360 / max(1, max(vol.width, vol.height))))
                let xyW = vol.width * scale
                let xyH = vol.height * scale
                let xzBand = max(64, Int((Double(vol.sizeZ) * effectiveXZAspectRatio(for: vol) * Double(scale) * exportZStretch).rounded()))
                let yzBand = max(64, Int((Double(vol.sizeZ) * effectiveYZAspectRatio(for: vol) * Double(scale) * exportZStretch).rounded()))
                let innerGap = 6
                let cardPad = 10
                let cardHeaderH = 28
                let cardW = xyW + innerGap + yzBand + cardPad * 2
                let cardH = xyH + innerGap + xzBand + cardPad * 2 + cardHeaderH
                let cols = tiles.count >= 2 ? 2 : 1
                let rows = (tiles.count + cols - 1) / cols
                let gridGap = 12
                let outerPad = 14
                let totalW = outerPad * 2 + cols * cardW + (cols - 1) * gridGap
                let totalH = outerPad * 2 + rows * cardH + (rows - 1) * gridGap
                if let space = CGColorSpace(name: CGColorSpace.sRGB),
                   let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: totalW * 4,
                                       space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                    // Neutral darkroom graphite canvas (#0D0D0E)
                    ctx.setFillColor(red: 0.051, green: 0.051, blue: 0.055, alpha: 1.0)
                    ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
                    ctx.interpolationQuality = .none
                    for (idx, tile) in tiles.enumerated() {
                        let col = idx % cols
                        let row = idx / cols
                        let cx = outerPad + col * (cardW + gridGap)
                        let cy = totalH - outerPad - (row + 1) * cardH - row * gridGap
                        let cardRect = CGRect(x: cx, y: cy, width: cardW, height: cardH)
                        // Neutral darkroom card (#141416) & hairline (#222225)
                        ctx.setFillColor(red: 0.078, green: 0.078, blue: 0.086, alpha: 1.0)
                        ctx.fill(cardRect)
                        ctx.setStrokeColor(red: 0.133, green: 0.133, blue: 0.145, alpha: 1.0)
                        ctx.setLineWidth(1.0)
                        ctx.stroke(cardRect.insetBy(dx: 0.5, dy: 0.5))
                        drawExportBadge(
                            tile.label,
                            at: CGPoint(x: CGFloat(cx + cardPad), y: CGFloat(cy + cardH - cardPad)),
                            fontSize: 12,
                            accent: tile.accent,
                            into: ctx
                        )
                        drawOrthoTriPlanar(
                            into: ctx, vol: vol,
                            xyCG: tile.xy, xzCG: tile.xz, yzCG: tile.yz,
                            originX: CGFloat(cx + cardPad),
                            originY: CGFloat(cy + cardPad),
                            xyW: CGFloat(xyW), xyH: CGFloat(xyH),
                            xzBand: CGFloat(xzBand), yzBand: CGFloat(yzBand), gap: CGFloat(innerGap),
                            onlyChannelID: tile.channelID
                        )
                    }
                    outCG = ctx.makeImage()
                } else { outCG = xyCG }
            } else {
                let scale = max(1, min(4, 600 / max(1, max(vol.width, vol.height))))
                let xyW = vol.width * scale
                let xyH = vol.height * scale
                let xzBand = max(48, Int((Double(vol.sizeZ) * effectiveXZAspectRatio(for: vol) * Double(scale) * exportZStretch).rounded()))
                let yzBand = max(48, Int((Double(vol.sizeZ) * effectiveYZAspectRatio(for: vol) * Double(scale) * exportZStretch).rounded()))
                let gap = 8
                let pad = 12
                let totalW = pad * 2 + xyW + gap + yzBand
                let totalH = pad * 2 + xyH + gap + xzBand
                if let space = CGColorSpace(name: CGColorSpace.sRGB),
                   let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: totalW * 4,
                                       space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                    // Neutral darkroom graphite canvas (#0D0D0E)
                    ctx.setFillColor(red: 0.051, green: 0.051, blue: 0.055, alpha: 1.0)
                    ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
                    ctx.interpolationQuality = .none
                    drawOrthoTriPlanar(
                        into: ctx, vol: vol,
                        xyCG: xyCG, xzCG: xzCG, yzCG: yzCG,
                        originX: CGFloat(pad), originY: CGFloat(pad),
                        xyW: CGFloat(xyW), xyH: CGFloat(xyH),
                        xzBand: CGFloat(xzBand), yzBand: CGFloat(yzBand), gap: CGFloat(gap),
                        onlyChannelID: nil
                    )
                    outCG = ctx.makeImage()
                } else { outCG = xyCG }
            }
        } else if let sec = lineSection,
                  let compCG = lineCompositeImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let stripW = max(sec.lengthPx, 480)
            let stripH = min(1024, max(80, Int((Double(sec.sizeZ) * effectiveZAspectRatio(for: sec) * Double(stripW) / Double(max(1, sec.lengthPx))).rounded())))
            let visChs = sec.channels.filter { visibleChannelIDs.contains($0.id) }
            let subH = max(56, stripH * 2 / 3)
            let labelH = 24
            let leftAxisW = 62
            let bottomAxisH = 22
            let gap = 14
            let pad = 14
            let totalW = pad * 2 + leftAxisW + stripW
            let totalH = pad * 2 + (labelH + stripH + bottomAxisH) + visChs.count * (labelH + subH + bottomAxisH + gap)
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: totalW * 4,
                                   space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                // Neutral darkroom graphite canvas (#0D0D0E)
                ctx.setFillColor(red: 0.051, green: 0.051, blue: 0.055, alpha: 1.0)
                ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
                ctx.interpolationQuality = .none
                let stripX = pad + leftAxisW
                var topY = totalH - pad
                drawExportBadge(
                    "Composite (\(mergeMode.rawValue))",
                    at: CGPoint(x: CGFloat(stripX), y: CGFloat(topY)),
                    fontSize: 11,
                    accent: (r: CGFloat(0.184), g: CGFloat(0.659), b: CGFloat(0.471)),
                    into: ctx
                )
                var curY = topY - labelH - stripH
                let compRect = CGRect(x: stripX, y: curY, width: stripW, height: stripH)
                ctx.draw(compCG, in: compRect)
                drawExportLineZStripAxes(into: ctx, stripRect: compRect, sec: sec, showDistanceTicks: true)
                curY -= bottomAxisH
                for ch in visChs {
                    topY = curY - gap
                    let accent = representativeSRGB(for: effectiveDisplay(for: ch))
                    drawExportBadge(
                        ch.label,
                        at: CGPoint(x: CGFloat(stripX), y: CGFloat(topY)),
                        fontSize: 11,
                        accent: accent,
                        into: ctx
                    )
                    curY = topY - labelH - subH
                    let chRect = CGRect(x: stripX, y: curY, width: stripW, height: subH)
                    if let cg = lineChannelImages[ch.id]?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                        ctx.draw(cg, in: chRect)
                    }
                    drawExportLineZStripAxes(into: ctx, stripRect: chRect, sec: sec, showDistanceTicks: true)
                    curY -= bottomAxisH
                }
                outCG = ctx.makeImage()
            } else { outCG = compCG }
        } else {
            outCG = nil
        }

        return outCG
    }

    private func copyOrthoPNGToClipboard() {
        guard !isLoading,
              let cg = renderExportCGImage(),
              let pngData = HeadlessExporter.encodePNGData(cg, dpi: 300) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(pngData, forType: .png)
        model.flashStatus("Copied 3D Z-View (\(cg.width)×\(cg.height) @ 300 DPI PNG) to clipboard")
    }

    private func exportPNG() {
        guard !isLoading,
              let cg = renderExportCGImage(),
              let pngData = HeadlessExporter.encodePNGData(cg, dpi: 300) else { return }
        let baseTitle = volume?.title ?? lineSection?.title ?? model.bundle?.title ?? "fieldglass"
        let stem = FilenameSlugifier.slug(from: baseTitle, fallback: "fieldglass")
        let panel = NSSavePanel()
        panel.title = volume != nil ? "Export 3D Tri-Planar Ortho PNG" : "Export Oblique Line-Z PNG"
        panel.allowedContentTypes = [.png]
        panel.directoryURL = model.bundle?.sourceDirectory
        panel.nameFieldStringValue = volume != nil ? "\(stem)_3d_ortho.png" : "\(stem)_line_z.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try pngData.write(to: url, options: .atomic)
            model.flashStatus("Exported \(url.lastPathComponent) (300 DPI)")
        } catch {
            model.flashStatus("Failed to export \(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}
