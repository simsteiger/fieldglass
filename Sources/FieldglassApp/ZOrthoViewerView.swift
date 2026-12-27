import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - 3D Orthogonal (XY / XZ / YZ) & Oblique Line-Z Viewer (Cutout-Local Smart Brightness + Channel Merge Modes)

enum ZOrthoRequest: Equatable, Identifiable {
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
    @ViewState private var errorMessage: String?
    @ViewState private var volume: CellZOrthoVolume?
    @ViewState private var lineSection: LineZCrossSection?
    @ViewState private var activeLineWidth: Int = 1

    // Interactive 3D crosshair state (in local crop coordinates)
    @ViewState private var crossX: Int = 0
    @ViewState private var crossY: Int = 0
    @ViewState private var crossZ: Int = 0
    @ViewState private var orthoMIP = false
    @ViewState private var showCellOutline = true
    @ViewState private var showSpotsOverlay = true
    @ViewState private var visibleChannelIDs: Set<Int> = []
    @ViewState private var soloChannelID: Int? = nil

    // 3D Brightness, Channel Merge & Cutout-Local Smart state
    @ViewState private var mergeMode: ZMergeMode = .additive
    @ViewState private var splitChannelsMode = false
    @ViewState private var globalGamma: Double = 1.0
    @ViewState private var channelOverrides: [Int: ZChannelDisplayOverride] = [:]
    @ViewState private var channelPresetMode: [Int: ZChannelPresetMode] = [:]
    @ViewState private var channelRangeBounds: [Int: (min: UInt16, max: UInt16)] = [:]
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

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if isLoading {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.regular)
                    Text(loadingSubtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                VStack(spacing: 12) {
                    Image(systemName: "cube.transparent")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No 3D Z-Stack Source Found")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text(errorMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    Button("Done") { model.closeSubwindow(.zOrtho) }
                        .buttonStyle(DarkroomButtonStyle(prominent: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let vol = volume {
                triPlanarBody(vol)
            } else if let sec = lineSection {
                lineZBody(sec)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            let initialReq = model.pendingZOrthoRequest ?? request
            activeRequest = initialReq
            if case .line(_, _, let w) = initialReq { activeLineWidth = max(1, w) }
            loadRequest()
        }
        .onChange(of: model.zOrthoRequestToken) { _, _ in
            guard let nextReq = model.pendingZOrthoRequest else { return }
            activeRequest = nextReq
            if case .line(_, _, let w) = nextReq { activeLineWidth = max(1, w) }
            loadRequest(preserveViewSettings: true)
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
    }

    private var loadingSubtitle: String {
        switch currentRequest {
        case .cell(_, _, let title): return "Extracting 3D Z-volume for \(title) from .ims / Z-stack…"
        case .line: return "Extracting oblique Line-Z cross-section across all Z planes…"
        }
    }

    // MARK: - Header

    private func stepCell(by delta: Int) {
        guard case .cell(let cid, _, _) = currentRequest, let cid, let b = model.bundle else { return }
        let ids = cachedAvailableCellIDs
        guard let idx = ids.firstIndex(of: cid), ids.count > 1 else { return }
        let nextID = ids[(idx + delta + ids.count) % ids.count]
        model.selectCell(id: nextID)
        let rect: CGRect
        if let mask = b.maskPlane, let r = ZOrthoExtractor.cellBoundingRect(in: mask, cellID: nextID, padPx: 40) {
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
        loadRequest(preserveViewSettings: true)
    }

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.zOrtho)
        return HStack(spacing: 10) {
            Image(systemName: volume != nil ? "cube" : "waveform.path.ecg")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(headerTitle)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    if case .cell(let cid, _, _) = currentRequest, let cid {
                        CellIDPill(id: cid)
                    } else if let v = volume {
                        Text(verbatim: "ROI X:\(v.cropX) Y:\(v.cropY) · \(v.width)×\(v.height) px")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                    }
                    if isAllCutoutSmart {
                        Text("CUTOUT SMART")
                            .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.gold)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(WorkbenchPalette.gold.opacity(0.16)))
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
                        .help("Inspect previous segmented cell in 3D")
                    Button { stepCell(by: 1) } label: { Image(systemName: "chevron.right") }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Inspect next segmented cell in 3D")
                }
            }
            if volume != nil || lineSection != nil {
                Button { copyOrthoPNGToClipboard() } label: {
                    Label("Copy PNG", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .help("Copy 3D orthogonal view PNG directly to clipboard (⇧⌘C)")

                Button { exportPNG() } label: {
                    Label("Export PNG…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            }
            Button {
                model.toggleSubwindowFloating(.zOrtho)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .help(isPinned ? "Pinned above canvas" : "Pin 3D Orthogonal Z-View above canvas")

            Button("Done") { model.closeSubwindow(.zOrtho) }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .keyboardShortcut(.cancelAction)
                .help("Close 3D Orthogonal Z-View (Esc)")
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Darkroom.sidebar)
    }

    private var headerTitle: String {
        if let v = volume { return "3D Orthogonal Z-View — \(v.title)" }
        if let s = lineSection { return s.title }
        switch currentRequest {
        case .cell(_, _, let t): return "3D Orthogonal Z-View — \(t)"
        case .line: return "3D Oblique Line-Z Cross-Section"
        }
    }

    private var headerSubtitle: String? {
        if let v = volume { return "\(v.sourceDescription) · \(v.subtitle)" }
        if let s = lineSection {
            let dz = s.spacingZUm.map { String(format: "%.3f µm Z-step", $0) } ?? "Z uncalibrated"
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

    private func representativeColor(for disp: ZChannelDisplayOverride) -> Color {
        if let custom = FijiLUTLibrary.lookup(name: disp.customLUTName, path: disp.customLUTPath) {
            let c = custom.sample(0.72)
            return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
        }
        switch disp.lut {
        case .tint:
            return disp.tint.color
        case .grayscale, .invertedGray:
            return Color(red: 0.92, green: 0.92, blue: 0.95)
        case .fire:
            return Color(red: 1.0, green: 0.64, blue: 0.18)
        case .viridis:
            return Color(red: 0.28, green: 0.88, blue: 0.56)
        case .cyanHot:
            return Color(red: 0.20, green: 0.90, blue: 1.0)
        }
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
    private func toggleSmartCutoutAll() {
        if isAllCutoutSmart {
            restoreOverallImageSettings()
            return
        }
        if let vol = volume {
            for ch in vol.channels {
                let smart = ZOrthoExtractor.smartCutoutWindow(for: ch.voxels)
                var cur = effectiveDisplay(for: ch)
                cur.blackPoint = smart.black
                cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                cur.gamma = smart.gamma
                channelOverrides[ch.id] = cur
                channelPresetMode[ch.id] = .cutoutSmart
            }
            rerenderOrtho(vol)
        } else if let sec = lineSection {
            for ch in sec.channels {
                let smart = ZOrthoExtractor.smartCutoutWindow(for: ch.pixels)
                var cur = effectiveDisplay(for: ch)
                cur.blackPoint = smart.black
                cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                cur.gamma = smart.gamma
                channelOverrides[ch.id] = cur
                channelPresetMode[ch.id] = .cutoutSmart
            }
            rerenderLineZ(sec)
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
                let p = ZOrthoExtractor.percentileCutoutWindow(for: ch.voxels)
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
                let p = ZOrthoExtractor.percentileCutoutWindow(for: ch.pixels)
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
            let smart = ZOrthoExtractor.smartCutoutWindow(for: ch.voxels)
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
        let zBand: CGFloat
        let xyW: CGFloat
        let xyH: CGFloat
    }

    private func computeMergedOrthoLayout(vol: CellZOrthoVolume, stageSize: CGSize) -> MergedOrthoLayout {
        let pad: CGFloat = 12
        let gap: CGFloat = 10
        let panelHeaderH: CGFloat = 28
        let panelPadH: CGFloat = 14
        let availW = max(200, stageSize.width - pad * 2)
        let availH = max(200, stageSize.height - pad * 2)
        let volW = max(1.0, Double(vol.width))
        let volH = max(1.0, Double(vol.height))
        let zPhysPx = max(1.0, Double(vol.sizeZ) * max(0.05, vol.zAspectRatio))
        let contentW = max(140.0, Double(availW - panelPadH * 2 - gap))
        let contentH = max(140.0, Double(availH - panelHeaderH * 2 - gap))
        let ptsPerXYPx = min(contentW / (volW + zPhysPx), contentH / (volH + zPhysPx))
        let rawZBand = zPhysPx * ptsPerXYPx
        let zBand: CGFloat = max(48.0, CGFloat(rawZBand))
        let xyScale: Double = rawZBand >= 48.0
            ? ptsPerXYPx
            : min(max(40.0, contentW - Double(zBand)) / volW, max(40.0, contentH - Double(zBand)) / volH)
        let xyW = CGFloat(volW * xyScale)
        let xyH = CGFloat(volH * xyScale)
        return MergedOrthoLayout(
            pad: pad, gap: gap, panelHeaderH: panelHeaderH, panelPadH: panelPadH,
            zBand: zBand, xyW: xyW, xyH: xyH
        )
    }

    private func triPlanarBody(_ vol: CellZOrthoVolume) -> some View {
        let maxZ = max(0, vol.sizeZ - 1)
        let clampedZ = min(max(0, crossZ), maxZ)
        return GeometryReader { totalGeo in
            let sidebarW: CGFloat = 324
            let stageSize = CGSize(width: max(200, totalGeo.size.width - sidebarW - 1), height: max(200, totalGeo.size.height))
            let layout = computeMergedOrthoLayout(vol: vol, stageSize: stageSize)
            let isSplit = splitChannelsMode && vol.channels.count > 1
            let showGeometryInSidebar = isSplit || layout.zBand < 150

            HStack(spacing: 0) {
                if isSplit {
                    splitChannelsOrthoStage(vol)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    mergedTriPlanarStage(vol, layout: layout, showCornerGeometry: !showGeometryInSidebar)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                Rectangle().fill(Darkroom.hairline).frame(width: 1)

                // Right scrollable control sidebar (324 pt — spacious & zero clipping)
                ScrollView {
                    VStack(alignment: .leading, spacing: 11) {
                        // 1. Z-Plane & Projection
                        Text("Z-PLANE & PROJECTION")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(0.8)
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

                    HStack(spacing: 5) {
                        Button {
                            orthoMIP.toggle(); rerenderOrtho(vol)
                        } label: {
                            Label(orthoMIP ? "MIP On" : "MIP", systemImage: "square.stack.3d.up")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: orthoMIP))
                        .help("Toggle Orthogonal Maximum Intensity Projection across all Z slices")

                        if vol.highlightCellID != nil && vol.maskCrop != nil {
                            Button {
                                showCellOutline.toggle()
                            } label: {
                                Label("Outline", systemImage: "circle.dotted")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: showCellOutline))
                        }

                        if !vol.localSpots.isEmpty {
                            Button {
                                showSpotsOverlay.toggle()
                            } label: {
                                Label("Spots (\(vol.localSpots.count))", systemImage: "sparkles")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: showSpotsOverlay))
                        }
                        Spacer(minLength: 0)
                    }

                    Divider().overlay(Darkroom.hairline)

                    // 2. 3D Cutout Brightness & Channel Merge
                    HStack {
                        Text("CUTOUT BRIGHTNESS & MERGE")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        Button {
                            restoreOverallImageSettings()
                        } label: {
                            Label("Image", systemImage: "arrow.counterclockwise")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isUsingOverallImageSettings))
                        .help("Restore overall image B/W, γ, tint & LUT settings")
                    }

                    HStack(spacing: 5) {
                        Button {
                            toggleSmartCutoutAll()
                        } label: {
                            Label(isAllCutoutSmart ? "Smart Cutout On" : "Smart (Cutout)", systemImage: "wand.and.stars")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isAllCutoutSmart))
                        .help("1st click: auto-brighten strictly to this 3D cutout's voxels (great for dim/empty regions). 2nd click: return to overall image settings.")

                        Button {
                            togglePercentileCutoutAll()
                        } label: {
                            Text("1–99% Cutout")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: isAllCutoutPercentile))
                        .help("1st click: stretch to this 3D cutout's 1–99% range. 2nd click: return to overall image settings.")
                        Spacer(minLength: 0)
                    }

                    // Channel Merge blend mode + Split per-channel view
                    if vol.channels.count > 1 {
                        HStack(spacing: 4) {
                            ForEach(ZMergeMode.allCases, id: \.self) { m in
                                Button(m.rawValue) {
                                    splitChannelsMode = false
                                    mergeMode = m
                                    rerenderOrtho(vol)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: !splitChannelsMode && mergeMode == m))
                                .help(mergeHelp(for: m))
                            }
                            Button {
                                splitChannelsMode.toggle()
                                rerenderOrtho(vol)
                            } label: {
                                Label("Split", systemImage: "square.grid.2x2")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: splitChannelsMode))
                            .help("Show each channel's 3D XY / XZ / YZ side-by-side to compare axial alignment without overlap")
                            Spacer(minLength: 0)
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
                        Text("CHANNELS (\(vol.channels.count))")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                            .tracking(0.8)
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        Button("All") {
                            soloChannelID = nil
                            visibleChannelIDs = Set(vol.channels.map(\.id))
                            rerenderOrtho(vol)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: visibleChannelIDs.count == vol.channels.count))
                    }

                    VStack(spacing: 6) {
                        ForEach(vol.channels) { ch in
                            orthoChannelCard(ch, in: vol)
                        }
                    }

                    if showGeometryInSidebar {
                        Divider().overlay(Darkroom.hairline)
                        orthoGeometryCard(vol: vol, compactCorner: false)
                    }
                }
                .padding(12)
            }
            .scrollIndicators(.never)
            .frame(width: sidebarW)
            .background(Darkroom.sidebar)
            }
        }
    }

    private func mergeHelp(for mode: ZMergeMode) -> String {
        switch mode {
        case .additive: return "Additive RGB fluorescence merge (classic composite)"
        case .screen: return "Screen merge: soft highlight-preserving blend that keeps overlapping spots legible"
        case .maxBlend: return "Maximum per-RGB blend: preserves pure fluorophore hues where structures overlap"
        }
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
                                        Text(preset.name).font(.system(size: 9)).foregroundStyle(Darkroom.secondary)
                                    }
                                    .frame(width: 58, height: 38)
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

                Button {
                    soloChannelID = nil
                    if on { visibleChannelIDs.remove(ch.id) } else { visibleChannelIDs.insert(ch.id) }
                    rerenderOrtho(vol)
                } label: {
                    Image(systemName: on ? "eye" : "eye.slash").frame(width: 13)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help(on ? "Hide \(ch.label)" : "Show \(ch.label)")

                if vol.channels.count > 1 {
                    Button("S") {
                        if solo {
                            soloChannelID = nil
                            visibleChannelIDs = Set(vol.channels.map(\.id))
                        } else {
                            soloChannelID = ch.id
                            visibleChannelIDs = [ch.id]
                        }
                        rerenderOrtho(vol)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: solo))
                    .help("Solo \(ch.label)")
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

            HStack(spacing: 6) {
                Text(verbatim: "\(Fmt.grouped(disp.blackPoint))–\(Fmt.grouped(disp.whitePoint))")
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
                Text(verbatim: Fmt.grouped(Int(voxVal)))
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.tertiary)
                    .fixedSize()
                    .help("Raw voxel intensity at crosshair (X:\(crossX), Y:\(crossY), Z:\(crossZ + 1))")
                Button("Smart") {
                    toggleSmartCutout(channel: ch, in: vol)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isSmart))
                .fixedSize()
                .help("1st click: Smart Brightness for \(ch.label) cutout. 2nd click: return \(ch.label) to overall image settings.")
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(on ? swatchColor.opacity(0.35) : Darkroom.hairline))
        .opacity(on ? 1 : 0.6)
    }

    // MARK: - Merged Tri-Planar Stage (Pixel-Aligned XY / XZ / YZ)

    private func orthoGeometryCard(vol: CellZOrthoVolume, compactCorner: Bool) -> some View {
        let clampedZ = min(max(0, crossZ), max(0, vol.sizeZ - 1))
        return VStack(alignment: .leading, spacing: 5) {
            Text("ORTHO GEOMETRY")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .tracking(0.8)
                .foregroundStyle(Darkroom.tertiary)
            metricRow("XYZ", "\(crossX), \(crossY), z\(clampedZ + 1)/\(vol.sizeZ)")
            if let dz = vol.spacingZUm {
                metricRow("Depth", String(format: "%.2f / %.2f µm", Double(clampedZ) * dz, Double(max(0, vol.sizeZ - 1)) * dz))
            }
            if let dx = vol.physicalSizeXUm {
                metricRow("Field", String(format: "%.1f × %.1f µm", Double(vol.width) * dx, Double(vol.height) * (vol.physicalSizeYUm ?? dx)))
            }
            metricRow("Z/XY", String(format: "%.2f×", vol.zAspectRatio))
            metricRow("Blend", mergeMode.rawValue)
            if compactCorner {
                Spacer(minLength: 0)
                Text("Drag any plane to slice.")
                    .font(.system(size: 9))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .padding(9)
        .frame(maxWidth: compactCorner ? nil : .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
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
        return matchedCh.map { effectiveDisplay(for: $0).tint.color }
            ?? model.spotChannelColor(wavelengthNm: sp.nm, label: sp.channelLabel)
    }

    private func mergedTriPlanarStage(_ vol: CellZOrthoVolume, layout: MergedOrthoLayout, showCornerGeometry: Bool) -> some View {
        let pad = layout.pad
        let gap = layout.gap
        let panelHeaderH = layout.panelHeaderH
        let panelPadH = layout.panelPadH
        let zBand = layout.zBand
        let xyW = layout.xyW
        let xyH = layout.xyH
        let maxZ = max(0, vol.sizeZ - 1)
        let clampedZ = min(max(0, crossZ), maxZ)

        return VStack(alignment: .leading, spacing: gap) {
            HStack(alignment: .top, spacing: gap) {
                // XY Plane
                orthoPanel(title: orthoMIP ? "XY · MIP (\(vol.sizeZ) Z)" : "XY · Z \(clampedZ + 1)/\(vol.sizeZ)", accent: WorkbenchPalette.gold) {
                    ZStack {
                        if let xyImage {
                            Image(nsImage: xyImage)
                                .resizable()
                                .interpolation(.none)
                        }
                        Canvas { ctx, size in
                            let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                            let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                            var hLine = Path(); hLine.move(to: CGPoint(x: 0, y: fy)); hLine.addLine(to: CGPoint(x: size.width, y: fy))
                            var vLine = Path(); vLine.move(to: CGPoint(x: fx, y: 0)); vLine.addLine(to: CGPoint(x: fx, y: size.height))
                            ctx.stroke(hLine, with: .color(WorkbenchPalette.gold.opacity(0.65)), lineWidth: 1)
                            ctx.stroke(vLine, with: .color(WorkbenchPalette.gold.opacity(0.65)), lineWidth: 1)

                            drawOrthoOutline(into: ctx, size: size, vol: vol)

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

                // YZ Plane (exact same height `xyH` as XY!)
                orthoPanel(title: orthoMIP ? "YZ · MIP" : "YZ · X=\(crossX)", accent: Color(red: 0.14, green: 0.88, blue: 0.98)) {
                    ZStack {
                        if let yzImage {
                            Image(nsImage: yzImage)
                                .resizable()
                                .interpolation(.none)
                        }
                        Canvas { ctx, size in
                            let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.width
                            let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                            var vLine = Path(); vLine.move(to: CGPoint(x: fz, y: 0)); vLine.addLine(to: CGPoint(x: fz, y: size.height))
                            var hLine = Path(); hLine.move(to: CGPoint(x: 0, y: fy)); hLine.addLine(to: CGPoint(x: size.width, y: fy))
                            ctx.stroke(vLine, with: .color(Color(red: 0.14, green: 0.88, blue: 0.98).opacity(0.75)), lineWidth: 1)
                            ctx.stroke(hLine, with: .color(WorkbenchPalette.gold.opacity(0.65)), lineWidth: 1)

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
                        }
                        .allowsHitTesting(false)
                    }
                    .frame(width: zBand, height: xyH)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                        let nz = min(max(val.location.x / max(1, zBand), 0), 0.9999)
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

            // XZ Plane (exact same width `xyW` as XY!)
            HStack(alignment: .top, spacing: gap) {
                orthoPanel(title: orthoMIP ? "XZ · MIP" : "XZ · Y=\(crossY)", accent: Color(red: 0.14, green: 0.88, blue: 0.98)) {
                    ZStack {
                        if let xzImage {
                            Image(nsImage: xzImage)
                                .resizable()
                                .interpolation(.none)
                        }
                        Canvas { ctx, size in
                            let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                            let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.height
                            var vLine = Path(); vLine.move(to: CGPoint(x: fx, y: 0)); vLine.addLine(to: CGPoint(x: fx, y: size.height))
                            var hLine = Path(); hLine.move(to: CGPoint(x: 0, y: fz)); hLine.addLine(to: CGPoint(x: size.width, y: fz))
                            ctx.stroke(vLine, with: .color(WorkbenchPalette.gold.opacity(0.65)), lineWidth: 1)
                            ctx.stroke(hLine, with: .color(Color(red: 0.14, green: 0.88, blue: 0.98).opacity(0.75)), lineWidth: 1)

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
                        }
                        .allowsHitTesting(false)
                    }
                    .frame(width: xyW, height: zBand)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                        let nx = min(max(val.location.x / max(1, xyW), 0), 0.9999)
                        let nz = min(max(val.location.y / max(1, zBand), 0), 0.9999)
                        let nextX = Int(nx * Double(vol.width))
                        let nextZ = min(max(0, Int(nz * Double(vol.sizeZ))), maxZ)
                        if nextX != crossX || nextZ != crossZ || orthoMIP {
                            orthoMIP = false
                            crossX = nextX; crossZ = nextZ
                            rerenderOrtho(vol)
                        }
                    })
                }

                // Bottom-right calibration summary tile (only on canvas when zBand >= 150; otherwise in right sidebar!)
                if showCornerGeometry {
                    orthoGeometryCard(vol: vol, compactCorner: true)
                        .frame(width: zBand + panelPadH, height: zBand + panelHeaderH, alignment: .topLeading)
                        .clipped()
                } else {
                    Color.clear
                        .frame(width: zBand + panelPadH, height: zBand + panelHeaderH)
                }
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
        let maxSide: CGFloat = 210
        let xyW: CGFloat = aspect >= 1 ? maxSide : max(96, maxSide * aspect)
        let xyH: CGFloat = aspect >= 1 ? max(96, maxSide / aspect) : maxSide
        let zBand: CGFloat = 68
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
                Spacer()
            }
            HStack(spacing: 5) {
                ZStack {
                    if let xy { Image(nsImage: xy).resizable().interpolation(.none) }
                    Canvas { ctx, size in
                        let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                        let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                        var hL = Path(); hL.move(to: CGPoint(x: 0, y: fy)); hL.addLine(to: CGPoint(x: size.width, y: fy))
                        var vL = Path(); vL.move(to: CGPoint(x: fx, y: 0)); vL.addLine(to: CGPoint(x: fx, y: size.height))
                        ctx.stroke(hL, with: .color(WorkbenchPalette.gold.opacity(0.55)), lineWidth: 0.9)
                        ctx.stroke(vL, with: .color(WorkbenchPalette.gold.opacity(0.55)), lineWidth: 0.9)

                        drawOrthoOutline(into: ctx, size: size, vol: vol)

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
                .background(Color(hex: 0x05070B))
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
                        let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.width
                        let fy = (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * size.height
                        var vL = Path(); vL.move(to: CGPoint(x: fz, y: 0)); vL.addLine(to: CGPoint(x: fz, y: size.height))
                        var hL = Path(); hL.move(to: CGPoint(x: 0, y: fy)); hL.addLine(to: CGPoint(x: size.width, y: fy))
                        ctx.stroke(vL, with: .color(Color(red: 0.14, green: 0.88, blue: 0.98).opacity(0.7)), lineWidth: 0.9)
                        ctx.stroke(hL, with: .color(WorkbenchPalette.gold.opacity(0.55)), lineWidth: 0.9)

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
                .frame(width: zBand, height: xyH)
                .background(Color(hex: 0x05070B))
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                    let nz = min(max(val.location.x / max(1, zBand), 0), 0.9999)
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
                    let fx = (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * size.width
                    let fz = (CGFloat(clampedZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * size.height
                    var vL = Path(); vL.move(to: CGPoint(x: fx, y: 0)); vL.addLine(to: CGPoint(x: fx, y: size.height))
                    var hL = Path(); hL.move(to: CGPoint(x: 0, y: fz)); hL.addLine(to: CGPoint(x: size.width, y: fz))
                    ctx.stroke(vL, with: .color(WorkbenchPalette.gold.opacity(0.55)), lineWidth: 0.9)
                    ctx.stroke(hL, with: .color(Color(red: 0.14, green: 0.88, blue: 0.98).opacity(0.7)), lineWidth: 0.9)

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
            .frame(width: xyW, height: zBand)
            .background(Color(hex: 0x05070B))
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { val in
                let nx = min(max(val.location.x / max(1, xyW), 0), 0.9999)
                let nz = min(max(val.location.y / max(1, zBand), 0), 0.9999)
                let nextX = Int(nx * Double(vol.width))
                let nextZ = min(max(0, Int(nz * Double(vol.sizeZ))), maxZ)
                if nextX != crossX || nextZ != crossZ || orthoMIP {
                    orthoMIP = false
                    crossX = nextX; crossZ = nextZ
                    rerenderOrtho(vol)
                }
            })
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(accent.opacity(0.32)))
    }

    // MARK: - Oblique Line-Z Body (with Cutout-Local Smart, Merge Modes & Gamma!)

    private func lineZBody(_ sec: LineZCrossSection) -> some View {
        let compH = min(260.0, max(120.0, Double(sec.sizeZ) * sec.zAspectRatio * 3.0))
        let chH = min(110.0, max(62.0, Double(sec.sizeZ) * sec.zAspectRatio * 1.4))
        return VStack(spacing: 0) {
            // Controls strip row 1: Line Width + Channels
            HStack(spacing: 8) {
                Text("Width:")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                ForEach([1, 3, 5, 11, 21], id: \.self) { w in
                    Button("\(w) px") {
                        guard activeLineWidth != w else { return }
                        activeLineWidth = w
                        loadRequest(preserveViewSettings: true)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: activeLineWidth == w))
                }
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
                    let distStr = sec.physicalStepUm.map { String(format: "%.1f µm", Double(h.step) * $0) } ?? "\(h.step) px"
                    let zStr = sec.spacingZUm.map { String(format: "Z%d (%.2f µm)", h.z + 1, Double(h.z) * $0) } ?? "Z\(h.z + 1)"
                    Text(verbatim: "\(distStr) · \(zStr)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.gold)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Darkroom.card.opacity(0.6))

            // Controls strip row 2: Cutout-Local Smart (2nd click → overall image), Merge Mode & Brightness γ
            HStack(spacing: 8) {
                Button {
                    toggleSmartCutoutAll()
                } label: {
                    Label(isAllCutoutSmart ? "Smart Cutout On" : "Smart (Cutout)", systemImage: "wand.and.stars")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isAllCutoutSmart))
                .help("1st click: auto-brighten strictly to this Line-Z cutout. 2nd click: return to overall image settings.")

                Button("1–99% Cutout") {
                    togglePercentileCutoutAll()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isAllCutoutPercentile))

                Button {
                    restoreOverallImageSettings()
                } label: {
                    Label("Image", systemImage: "arrow.counterclockwise")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isUsingOverallImageSettings))

                Divider().frame(height: 14).overlay(Darkroom.hairline)

                ForEach(ZMergeMode.allCases, id: \.self) { m in
                    Button(m.rawValue) {
                        mergeMode = m
                        rerenderLineZ(sec)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: mergeMode == m))
                }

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
            }
            .padding(.horizontal, 14).padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.75))

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    orthoPanel(title: "Composite Oblique Line-Z (\(mergeMode.rawValue)) · Z 1 (top) → \(sec.sizeZ) (bottom)", accent: WorkbenchPalette.emerald) {
                        lineZStripImage(image: lineCompositeImage, sec: sec)
                            .frame(height: compH)
                    }

                    Text("PER-CHANNEL Z CROSS-SECTIONS")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.8)
                        .foregroundStyle(Darkroom.secondary)

                    ForEach(sec.channels.filter { visibleChannelIDs.contains($0.id) }) { ch in
                        orthoPanel(title: ch.label, accent: representativeColor(for: effectiveDisplay(for: ch))) {
                            lineZStripImage(image: lineChannelImages[ch.id], sec: sec)
                                .frame(height: chH)
                        }
                    }
                }
                .padding(14)
            }
        }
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
                        var v = Path(); v.move(to: CGPoint(x: fx, y: 0)); v.addLine(to: CGPoint(x: fx, y: size.height))
                        var hl = Path(); hl.move(to: CGPoint(x: 0, y: fz)); hl.addLine(to: CGPoint(x: size.width, y: fz))
                        ctx.stroke(v, with: .color(WorkbenchPalette.gold.opacity(0.7)), lineWidth: 1)
                        ctx.stroke(hl, with: .color(Color.white.opacity(0.45)), lineWidth: 1)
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

    private func orthoPanel<Content: View>(title: String, accent: Color, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Circle().fill(accent).frame(width: 6, height: 6)
                Text(verbatim: title)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                Spacer(minLength: 0)
            }
            content()
                .background(Color(hex: 0x05070B))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
        }
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card.opacity(0.72)))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(verbatim: label).font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
            Spacer(minLength: 4)
            Text(verbatim: value).font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(Darkroom.text)
        }
    }

    private func sampleVoxel(ch: CellZOrthoVolume.ChannelVolume, x: Int, y: Int, z: Int, width: Int, height: Int) -> UInt16 {
        let idx = z * (width * height) + y * width + x
        guard idx >= 0 && idx < ch.voxels.count else { return 0 }
        return ch.voxels[idx]
    }

    // MARK: - Async Extraction & Rendering

    private func loadRequest(preserveViewSettings: Bool = false) {
        guard let bundle = model.bundle else {
            isLoading = false
            errorMessage = "No image is loaded."
            return
        }
        struct SavedColorOverride: Sendable {
            let tint: ChannelTint
            let lut: ChannelLUT
            let customLUTName: String?
            let customLUTPath: String?
        }
        loadToken += 1
        let myToken = loadToken
        isLoading = true
        errorMessage = nil
        let savedVisibleIDs = preserveViewSettings ? visibleChannelIDs : []
        let savedSoloID = preserveViewSettings ? soloChannelID : nil
        let savedPresetModes = preserveViewSettings ? channelPresetMode : [:]
        let savedColorOverrides: [Int: SavedColorOverride] = {
            guard preserveViewSettings else { return [:] }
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
        if !preserveViewSettings {
            soloChannelID = nil
            globalGamma = 1.0
        }
        channelOverrides.removeAll()
        channelPresetMode.removeAll()
        let req = currentRequest
        let lw = activeLineWidth
        let spots: [SpotiflowSpot] = {
            let layers = model.visibleSpotLayers
            if layers.count > 1 {
                return layers.flatMap { model.filteredSpots(in: $0.dataset, ignoringImageSync: true, applyColocFilter: false) }
            }
            return model.filteredSpotiflowSpots(ignoringImageSync: true)
        }()

        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Result<(CellZOrthoVolume?, LineZCrossSection?, [UInt16]), Error> in
                Result {
                    let availableIDs: [UInt16] = {
                        if let ids = bundle.cellTable?.orderedCellIDs, !ids.isEmpty { return ids }
                        guard let mask = bundle.maskPlane else { return [] }
                        var seen = Set<UInt16>()
                        for v in mask.pixels where v > 0 { seen.insert(v) }
                        return seen.sorted()
                    }()
                    switch req {
                    case .cell(let cid, let rect, let title):
                        let center = CGPoint(x: rect.midX, y: rect.midY)
                        guard let src = ZOrthoExtractor.resolveZSource(for: bundle, targetImagePoint: center, targetRect: rect) else {
                            throw FieldglassError.exportFailed("No multi-Z .ims file or _TIF_Stack was found for this experiment. Open an .ims / Z-stack or a DIPS file whose experiment folder contains the original .ims tiles.")
                        }
                        let vol = try ZOrthoExtractor.extractCellVolume(
                            bundle: bundle, source: src, rectInBundle: rect,
                            title: title, highlightCellID: cid, spots: spots
                        )
                        return (vol, nil, availableIDs)

                    case .line(let start, let end, _):
                        let mid = CGPoint(x: (start.x + end.x) * 0.5, y: (start.y + end.y) * 0.5)
                        guard let src = ZOrthoExtractor.resolveZSource(for: bundle, targetImagePoint: mid) else {
                            throw FieldglassError.exportFailed("No multi-Z .ims file or _TIF_Stack was found for this experiment. Open an .ims / Z-stack or a DIPS file whose experiment folder contains the original .ims tiles.")
                        }
                        let sec = try ZOrthoExtractor.extractLineZ(
                            bundle: bundle, source: src,
                            startInBundle: start, endInBundle: end,
                            lineWidthPx: lw
                        )
                        return (nil, sec, availableIDs)
                    }
                }
            }.value

            await MainActor.run {
                guard myToken == loadToken else { return }
                isLoading = false
                switch result {
                case .success(let (vol, sec, availableIDs)):
                    cachedAvailableCellIDs = availableIDs
                    if let vol {
                        volume = vol
                        lineSection = nil
                        // Center crosshairs directly on the selected cell's mask centroid + sharpest Z plane!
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
                                // Find sharpest focal Z plane across the cell's mask pixels on the primary nuclear/first visible channel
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
                        crossX = initX
                        crossY = initY
                        crossZ = min(max(0, initZ), max(0, vol.sizeZ - 1))
                        var bounds: [Int: (UInt16, UInt16)] = [:]
                        for ch in vol.channels {
                            var lo = ch.blackPoint, hi = ch.whitePoint
                            for v in ch.voxels {
                                if v < lo { lo = v }
                                if v > hi { hi = v }
                            }
                            bounds[ch.id] = (lo, max(hi, UInt16(min(65535, Int(lo) + 64))))
                        }
                        channelRangeBounds = bounds
                        let validIDs = Set(vol.channels.map(\.id))
                        if preserveViewSettings && !savedVisibleIDs.isEmpty {
                            let kept = savedVisibleIDs.intersection(validIDs)
                            visibleChannelIDs = kept.isEmpty ? Set(vol.channels.filter(\.isVisible).map(\.id)) : kept
                            soloChannelID = savedSoloID.flatMap { validIDs.contains($0) ? $0 : nil }
                        } else {
                            visibleChannelIDs = Set(vol.channels.filter(\.isVisible).map(\.id))
                            soloChannelID = nil
                        }
                        if visibleChannelIDs.isEmpty { visibleChannelIDs = validIDs }
                        if !preserveViewSettings && initialSplitChannels { splitChannelsMode = true }
                        if preserveViewSettings {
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
                                    let smart = ZOrthoExtractor.smartCutoutWindow(for: ch.voxels)
                                    cur.blackPoint = smart.black
                                    cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                                    cur.gamma = smart.gamma
                                    channelPresetMode[ch.id] = .cutoutSmart
                                    modified = true
                                case .cutoutPercentile:
                                    let p = ZOrthoExtractor.percentileCutoutWindow(for: ch.voxels)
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
                            rerenderOrtho(vol)
                        } else if initialCutoutSmart {
                            toggleSmartCutoutAll()
                        } else {
                            rerenderOrtho(vol)
                        }
                    } else if let sec {
                        lineSection = sec
                        volume = nil
                        let validIDs = Set(sec.channels.map(\.id))
                        if preserveViewSettings && !savedVisibleIDs.isEmpty {
                            let kept = savedVisibleIDs.intersection(validIDs)
                            visibleChannelIDs = kept.isEmpty ? Set(sec.channels.filter(\.isVisible).map(\.id)) : kept
                            soloChannelID = savedSoloID.flatMap { validIDs.contains($0) ? $0 : nil }
                        } else {
                            visibleChannelIDs = Set(sec.channels.filter(\.isVisible).map(\.id))
                            soloChannelID = nil
                        }
                        if visibleChannelIDs.isEmpty { visibleChannelIDs = validIDs }
                        if preserveViewSettings {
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
                                    let smart = ZOrthoExtractor.smartCutoutWindow(for: ch.pixels)
                                    cur.blackPoint = smart.black
                                    cur.whitePoint = max(smart.white, min(65534, smart.black) + 1)
                                    cur.gamma = smart.gamma
                                    channelPresetMode[ch.id] = .cutoutSmart
                                    modified = true
                                case .cutoutPercentile:
                                    let p = ZOrthoExtractor.percentileCutoutWindow(for: ch.pixels)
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
                            rerenderLineZ(sec)
                        } else if initialCutoutSmart {
                            toggleSmartCutoutAll()
                        } else {
                            rerenderLineZ(sec)
                        }
                    }
                case .failure(let err):
                    errorMessage = err.localizedDescription
                }
            }
        }
    }

    private func rerenderOrtho(_ vol: CellZOrthoVolume) {
        let vis = visibleChannelIDs
        let x = crossX, y = crossY, z = crossZ, mip = orthoMIP
        let ov = resolvedOverrides(for: vol)
        let mode = mergeMode
        let g = Float(globalGamma)
        if let cg = ZOrthoExtractor.renderXY(volume: vol, zIndex: z, mip: mip, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g) {
            xyImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        if let cg = ZOrthoExtractor.renderXZ(volume: vol, yIndex: y, mip: mip, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g) {
            xzImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        if let cg = ZOrthoExtractor.renderYZ(volume: vol, xIndex: x, mip: mip, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g) {
            yzImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        if splitChannelsMode {
            var perCh: [Int: (xy: NSImage, xz: NSImage, yz: NSImage)] = [:]
            let active = vol.channels.filter { vis.contains($0.id) }
            let splitTargets = active.isEmpty ? vol.channels : active
            for ch in splitTargets {
                let s: Set<Int> = [ch.id]
                if let cXY = ZOrthoExtractor.renderXY(volume: vol, zIndex: z, mip: mip, visibleChannelIDs: s, displayOverrides: ov, mergeMode: .additive, globalGamma: g),
                   let cXZ = ZOrthoExtractor.renderXZ(volume: vol, yIndex: y, mip: mip, visibleChannelIDs: s, displayOverrides: ov, mergeMode: .additive, globalGamma: g),
                   let cYZ = ZOrthoExtractor.renderYZ(volume: vol, xIndex: x, mip: mip, visibleChannelIDs: s, displayOverrides: ov, mergeMode: .additive, globalGamma: g) {
                    perCh[ch.id] = (
                        NSImage(cgImage: cXY, size: NSSize(width: cXY.width, height: cXY.height)),
                        NSImage(cgImage: cXZ, size: NSSize(width: cXZ.width, height: cXZ.height)),
                        NSImage(cgImage: cYZ, size: NSSize(width: cYZ.width, height: cYZ.height))
                    )
                }
            }
            splitOrthoImages = perCh
        }
    }

    private func rerenderLineZ(_ sec: LineZCrossSection) {
        let vis = visibleChannelIDs
        let ov = resolvedOverrides(for: sec)
        let mode = mergeMode
        let g = Float(globalGamma)
        if let cg = ZOrthoExtractor.renderLineZ(section: sec, visibleChannelIDs: vis, displayOverrides: ov, mergeMode: mode, globalGamma: g) {
            lineCompositeImage = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        var perCh: [Int: NSImage] = [:]
        for ch in sec.channels {
            if let cg = ZOrthoExtractor.renderLineZ(section: sec, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g) {
                perCh[ch.id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
        lineChannelImages = perCh
    }

    private func spotSRGB(for sp: (x: Double, y: Double, z: Double?, nm: Int?, channelLabel: String, prob: Double), matchedCh: CellZOrthoVolume.ChannelVolume?) -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        if let matchedCh {
            let t = effectiveDisplay(for: matchedCh).tint
            return (CGFloat(t.r), CGFloat(t.g), CGFloat(t.b))
        }
        let color = model.spotChannelColor(wavelengthNm: sp.nm, label: sp.channelLabel)
        if let srgb = NSColor(color).usingColorSpace(.sRGB) {
            return (srgb.redComponent, srgb.greenComponent, srgb.blueComponent)
        }
        return (0.20, 0.86, 0.56)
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
        zBand: CGFloat,
        gap: CGFloat,
        onlyChannelID: Int?
    ) {
        let xyRect = CGRect(x: originX, y: originY + zBand + gap, width: xyW, height: xyH)
        let yzRect = CGRect(x: originX + xyW + gap, y: originY + zBand + gap, width: zBand, height: xyH)
        let xzRect = CGRect(x: originX, y: originY, width: xyW, height: zBand)
        ctx.draw(xyCG, in: xyRect)
        ctx.draw(yzCG, in: yzRect)
        ctx.draw(xzCG, in: xzRect)

        let fx = xyRect.minX + (CGFloat(crossX) + 0.5) / CGFloat(max(1, vol.width)) * xyRect.width
        let fy = xyRect.maxY - (CGFloat(crossY) + 0.5) / CGFloat(max(1, vol.height)) * xyRect.height
        let fzX = yzRect.minX + (CGFloat(crossZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * yzRect.width
        let fzY = xzRect.maxY - (CGFloat(crossZ) + 0.5) / CGFloat(max(1, vol.sizeZ)) * xzRect.height
        ctx.setLineWidth(onlyChannelID == nil ? 1.5 : 1.0)
        ctx.setStrokeColor(red: 1.0, green: 0.82, blue: 0.24, alpha: 0.75)
        ctx.move(to: CGPoint(x: xyRect.minX, y: fy)); ctx.addLine(to: CGPoint(x: yzRect.maxX, y: fy))
        ctx.move(to: CGPoint(x: fx, y: xzRect.minY)); ctx.addLine(to: CGPoint(x: fx, y: xyRect.maxY))
        ctx.strokePath()
        ctx.setStrokeColor(red: 0.14, green: 0.88, blue: 0.98, alpha: 0.80)
        ctx.move(to: CGPoint(x: fzX, y: yzRect.minY)); ctx.addLine(to: CGPoint(x: fzX, y: yzRect.maxY))
        ctx.move(to: CGPoint(x: xzRect.minX, y: fzY)); ctx.addLine(to: CGPoint(x: xzRect.maxX, y: fzY))
        ctx.strokePath()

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
    }

    /// Composes the TRUE full tri-planar 3D Ortho figure (XY + aligned XZ + aligned YZ + crosshairs + outline + spots)
    /// — honoring Split Per-Channel Grid mode when active — OR physical-aspect-scaled Oblique Line-Z strips.
    private func renderExportCGImage() -> CGImage? {
        let outCG: CGImage?
        if let vol = volume,
           let xyCG = xyImage?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let xzCG = xzImage?.cgImage(forProposedRect: nil, context: nil, hints: nil),
           let yzCG = yzImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            if splitChannelsMode && vol.channels.count > 1 {
                let activeChannels = vol.channels.filter { visibleChannelIDs.contains($0.id) }
                let items = activeChannels.isEmpty ? vol.channels : activeChannels
                let ov = resolvedOverrides(for: vol)
                let g = Float(globalGamma)
                var tiles: [(channelID: Int?, accent: ChannelTint, xy: CGImage, xz: CGImage, yz: CGImage)] = []
                for ch in items {
                    let cached = splitOrthoImages[ch.id]
                    let cXY = cached?.xy.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        ?? ZOrthoExtractor.renderXY(volume: vol, zIndex: crossZ, mip: orthoMIP, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g)
                    let cXZ = cached?.xz.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        ?? ZOrthoExtractor.renderXZ(volume: vol, yIndex: crossY, mip: orthoMIP, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g)
                    let cYZ = cached?.yz.cgImage(forProposedRect: nil, context: nil, hints: nil)
                        ?? ZOrthoExtractor.renderYZ(volume: vol, xIndex: crossX, mip: orthoMIP, visibleChannelIDs: [ch.id], displayOverrides: ov, mergeMode: .additive, globalGamma: g)
                    if let cXY, let cXZ, let cYZ {
                        tiles.append((ch.id, effectiveDisplay(for: ch).tint, cXY, cXZ, cYZ))
                    }
                }
                tiles.append((nil, .green, xyCG, xzCG, yzCG))

                let scale = max(1, min(3, 360 / max(1, max(vol.width, vol.height))))
                let xyW = vol.width * scale
                let xyH = vol.height * scale
                let zBand = max(64, Int((Double(vol.sizeZ) * vol.zAspectRatio * Double(scale)).rounded()))
                let innerGap = 6
                let cardPad = 10
                let cardW = xyW + innerGap + zBand + cardPad * 2
                let cardH = xyH + innerGap + zBand + cardPad * 2
                let cols = tiles.count >= 2 ? 2 : 1
                let rows = (tiles.count + cols - 1) / cols
                let gridGap = 12
                let outerPad = 14
                let totalW = outerPad * 2 + cols * cardW + (cols - 1) * gridGap
                let totalH = outerPad * 2 + rows * cardH + (rows - 1) * gridGap
                if let space = CGColorSpace(name: CGColorSpace.sRGB),
                   let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: totalW * 4,
                                       space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                    ctx.setFillColor(red: 0.043, green: 0.055, blue: 0.075, alpha: 1)
                    ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
                    ctx.interpolationQuality = .none
                    for (idx, tile) in tiles.enumerated() {
                        let col = idx % cols
                        let row = idx / cols
                        let cx = outerPad + col * (cardW + gridGap)
                        let cy = totalH - outerPad - (row + 1) * cardH - row * gridGap
                        let cardRect = CGRect(x: cx, y: cy, width: cardW, height: cardH)
                        ctx.setFillColor(red: 0.094, green: 0.114, blue: 0.161, alpha: 1)
                        ctx.fill(cardRect)
                        ctx.setStrokeColor(red: CGFloat(tile.accent.r), green: CGFloat(tile.accent.g), blue: CGFloat(tile.accent.b), alpha: 0.45)
                        ctx.setLineWidth(1.5)
                        ctx.stroke(cardRect.insetBy(dx: 0.75, dy: 0.75))
                        drawOrthoTriPlanar(
                            into: ctx, vol: vol,
                            xyCG: tile.xy, xzCG: tile.xz, yzCG: tile.yz,
                            originX: CGFloat(cx + cardPad),
                            originY: CGFloat(cy + cardPad),
                            xyW: CGFloat(xyW), xyH: CGFloat(xyH),
                            zBand: CGFloat(zBand), gap: CGFloat(innerGap),
                            onlyChannelID: tile.channelID
                        )
                    }
                    outCG = ctx.makeImage()
                } else { outCG = xyCG }
            } else {
                let scale = max(1, min(4, 600 / max(1, max(vol.width, vol.height))))
                let xyW = vol.width * scale
                let xyH = vol.height * scale
                let zBand = max(80, Int((Double(vol.sizeZ) * vol.zAspectRatio * Double(scale)).rounded()))
                let gap = 8
                let pad = 12
                let totalW = pad * 2 + xyW + gap + zBand
                let totalH = pad * 2 + xyH + gap + zBand
                if let space = CGColorSpace(name: CGColorSpace.sRGB),
                   let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: totalW * 4,
                                       space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                    ctx.setFillColor(red: 0.043, green: 0.055, blue: 0.075, alpha: 1)
                    ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
                    ctx.interpolationQuality = .none
                    drawOrthoTriPlanar(
                        into: ctx, vol: vol,
                        xyCG: xyCG, xzCG: xzCG, yzCG: yzCG,
                        originX: CGFloat(pad), originY: CGFloat(pad),
                        xyW: CGFloat(xyW), xyH: CGFloat(xyH),
                        zBand: CGFloat(zBand), gap: CGFloat(gap),
                        onlyChannelID: nil
                    )
                    outCG = ctx.makeImage()
                } else { outCG = xyCG }
            }
        } else if let sec = lineSection,
                  let compCG = lineCompositeImage?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let stripW = max(sec.lengthPx, 480)
            let stripH = min(1024, max(80, Int((Double(sec.sizeZ) * sec.zAspectRatio * Double(stripW) / Double(max(1, sec.lengthPx))).rounded())))
            let visChs = sec.channels.filter { visibleChannelIDs.contains($0.id) }
            let subH = max(56, stripH * 2 / 3)
            let gap = 10, pad = 12
            let totalW = stripW + pad * 2
            let totalH = pad * 2 + stripH + visChs.count * (subH + gap)
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: nil, width: totalW, height: totalH, bitsPerComponent: 8, bytesPerRow: totalW * 4,
                                   space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                ctx.setFillColor(red: 0.043, green: 0.055, blue: 0.075, alpha: 1)
                ctx.fill(CGRect(x: 0, y: 0, width: totalW, height: totalH))
                ctx.interpolationQuality = .none
                var curY = totalH - pad - stripH
                ctx.draw(compCG, in: CGRect(x: pad, y: curY, width: stripW, height: stripH))
                for ch in visChs {
                    curY -= (subH + gap)
                    if let cg = lineChannelImages[ch.id]?.cgImage(forProposedRect: nil, context: nil, hints: nil) {
                        ctx.draw(cg, in: CGRect(x: pad, y: curY, width: stripW, height: subH))
                    }
                }
                outCG = ctx.makeImage()
            } else { outCG = compCG }
        } else {
            outCG = nil
        }

        return outCG
    }

    private func copyOrthoPNGToClipboard() {
        guard let cg = renderExportCGImage() else { return }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, cg, nil)
        guard CGImageDestinationFinalize(dest) else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data as Data, forType: .png)
        model.flashStatus("Copied 3D Z-View (\(cg.width)×\(cg.height) PNG) to clipboard")
    }

    private func exportPNG() {
        guard let cg = renderExportCGImage() else { return }
        let panel = NSSavePanel()
        panel.title = volume != nil ? "Export 3D Tri-Planar Ortho PNG" : "Export Oblique Line-Z PNG"
        panel.allowedContentTypes = [.png]
        panel.directoryURL = model.bundle?.sourceDirectory
        panel.nameFieldStringValue = volume != nil ? "fieldglass_3d_ortho.png" : "fieldglass_line_z.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            model.flashStatus("Failed to export \(url.lastPathComponent)")
            return
        }
        CGImageDestinationAddImage(dest, cg, nil)
        if CGImageDestinationFinalize(dest) {
            model.flashStatus("Exported \(url.lastPathComponent)")
        } else {
            model.flashStatus("Failed to write \(url.lastPathComponent)")
        }
    }
}
