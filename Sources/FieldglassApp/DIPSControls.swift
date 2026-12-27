import SwiftUI
import FieldglassCore

// Shared DIPS v0.15 controls used by both the full darkroom window and the QuickView HUD.

// MARK: - Label colour (mirrors MSL labelColor)

enum LabelPalette {
    static func hue(_ id: UInt16) -> Double {
        (Double(id) * 0.6180339887).truncatingRemainder(dividingBy: 1)
    }

    static func color(_ id: UInt16) -> Color {
        let f = Double(id)
        let h = hue(id)
        let s = 0.62 + 0.30 * (f * 0.3819660113).truncatingRemainder(dividingBy: 1)
        let v = 0.88 + 0.12 * (f * 0.7548776662).truncatingRemainder(dividingBy: 1)
        return Color(hue: h, saturation: s, brightness: v)
    }

    /// High-contrast (> 8:1 WCAG on darkroom cards) luminous pastel tint matching the label hue.
    static func pillTextColor(_ id: UInt16) -> Color {
        Color(hue: hue(id), saturation: 0.26, brightness: 0.99)
    }

    /// Subtle darkroom tonal fill matching the label hue.
    static func pillFillColor(_ id: UInt16) -> Color {
        Color(hue: hue(id), saturation: 0.72, brightness: 0.76).opacity(0.28)
    }

    /// Crisp hairline stroke matching the label hue.
    static func pillBorderColor(_ id: UInt16) -> Color {
        Color(hue: hue(id), saturation: 0.68, brightness: 0.92).opacity(0.48)
    }
}

/// `Cell #142` (high-contrast tonal label badge) or `bg` for label 0.
struct CellIDPill: View {
    let id: UInt16

    var body: some View {
        Text(verbatim: id == 0 ? "bg" : "Cell #\(id)")
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(id == 0 ? Darkroom.secondary : LabelPalette.pillTextColor(id))
            .background(Capsule().fill(id == 0 ? Color.white.opacity(0.08) : LabelPalette.pillFillColor(id)))
            .overlay(Capsule().strokeBorder(id == 0 ? Color.white.opacity(0.14) : LabelPalette.pillBorderColor(id), lineWidth: 0.8))
    }
}

// MARK: - Masks toggle / label-mask badge

struct MasksToggleButton: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        if bundle.hasMaskOverlay {
            DarkroomEyeToggle(
                isVisible: model.showMasks,
                label: "Masks (\(bundle.maskCellCount))",
                bordered: true,
                helpText: model.showMasks
                    ? "Cellpose segmentation outlines visible — click to hide (M)"
                    : "Cellpose segmentation outlines hidden — click to show (M)"
            ) {
                model.toggleMasks()
            }
        } else if !bundle.isLabelMask, bundle.maskURL != nil {
            Button { model.toggleMasks() } label: {
                HStack(spacing: 4) {
                    if model.isMaskLoading {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else {
                        Image(systemName: "circle.hexagongrid")
                    }
                    Text(model.isMaskLoading ? "Loading…" : "Masks (load)")
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.isMaskLoading)
            .help("Load large segmentation mask on demand from network share (M)")
        }
    }
}

struct LabelMaskBadge: View {
    let cells: Int

    var body: some View {
        Label("Label Mask · \(Fmt.grouped(cells)) cells", systemImage: "circle.hexagongrid.fill")
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .foregroundStyle(Color(red: 0.62, green: 0.80, blue: 1.0))
            .background(Capsule().fill(Color(red: 0.35, green: 0.55, blue: 1.0).opacity(0.16)))
            .overlay(Capsule().strokeBorder(Color(red: 0.45, green: 0.65, blue: 1.0).opacity(0.45)))
    }
}

// MARK: - DIPS stage switcher

struct DIPSStageBar: View {
    let model: AppModel
    let stages: [DIPSStageEntry]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(stages) { stage in
                Button { model.switchStage(to: stage) } label: {
                    Text(verbatim: stage.displayName)
                        .font(.system(size: 10.5, weight: stage.isCurrent ? .semibold : .regular))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 3)
                        .padding(.horizontal, 4)
                        .foregroundStyle(stage.isCurrent ? Color.black.opacity(0.85) : Darkroom.secondary)
                        .background(RoundedRectangle(cornerRadius: 5)
                            .fill(stage.isCurrent ? Color.white.opacity(0.86) : Color.clear))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(stage.isCurrent || model.isStageLoading)
                .help("Show the \(stage.displayName) stage with the exact same contrast and viewport (Space blinks)")
            }
            if model.isStageLoading {
                ProgressView().controlSize(.mini).padding(.horizontal, 4)
            }
        }
        .padding(2)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.25)))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
    }
}

/// Top-centre pill shown briefly after a stage blink.
struct StageHUDPill: View {
    let text: String

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 12, weight: .heavy, design: .rounded))
            .tracking(1.6)
            .padding(.horizontal, 14).padding(.vertical, 6)
            .foregroundStyle(Darkroom.text)
            .background(Capsule().fill(Color.black.opacity(0.72)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18)))
            .shadow(color: .black.opacity(0.5), radius: 10, y: 3)
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}

// MARK: - Image Info popover

struct DIPSInfoButton: View {
    let model: AppModel
    let bundle: ChannelBundle
    let info: DIPSMetadataSummary?

    private var qcLevel: String? {
        guard let sev = info?.denoiseQCSeverity?.lowercased(), !sev.isEmpty else { return nil }
        if sev.contains("fail") || sev.contains("error") || sev.contains("red") { return "fail" }
        if sev.contains("warn") || sev.contains("amber") || sev.contains("yellow") { return "warn" }
        return nil
    }

    var body: some View {
        let isPresented = Binding(get: { model.showProvenancePopover }, set: { model.showProvenancePopover = $0 })
        HStack(spacing: 4) {
            Button { model.showProvenancePopover.toggle() } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Image Info (I)")
            .popover(isPresented: isPresented, arrowEdge: .bottom) {
                DIPSInfoPopoverView(model: model, bundle: bundle, info: info)
            }
            if let level = qcLevel {
                Button { model.showProvenancePopover.toggle() } label: {
                    Text(verbatim: level == "fail" ? "QC FAIL" : "QC WARN")
                        .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .foregroundStyle(level == "fail" ? Darkroom.clipRed : Darkroom.amber)
                        .background(Capsule().fill((level == "fail" ? Darkroom.clipRed : Darkroom.amber).opacity(0.16)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(info?.denoiseQCDetail ?? "Denoise QC: \(info?.denoiseQCSeverity ?? "") — click for details")
            }
        }
    }
}

struct DIPSInfoPopoverView: View {
    let model: AppModel
    let bundle: ChannelBundle
    let info: DIPSMetadataSummary?

    private var primaryURL: URL {
        if let spatialURL = model.spatialBundle?.bundleURL { return spatialURL }
        if bundle.sourceURLs.count == 1, let only = bundle.sourceURLs.first { return only }
        return bundle.sourceDirectory
    }

    private var revealURLs: [URL] {
        if let spatialURL = model.spatialBundle?.bundleURL { return [spatialURL] }
        let existing = bundle.sourceURLs.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty { return existing }
        if FileManager.default.fileExists(atPath: bundle.sourceDirectory.path) { return [bundle.sourceDirectory] }
        return []
    }

    private var rows: [(String, String)] {
        var out: [(String, String)] = []
        func add(_ k: String, _ v: String?) { if let v, !v.isEmpty { out.append((k, v)) } }
        add("Dimensions", "\(bundle.width) × \(bundle.height) px · \(bundle.channels.count) ch")
        if bundle.sourceURLs.count > 1 {
            add("Files", "\(bundle.sourceURLs.count) files in \(bundle.sourceDirectory.lastPathComponent)")
        }
        var cal: [String] = []
        if let x = info?.resolutionXUm ?? bundle.physicalSizeXUm { cal.append(String(format: "XY %.3f µm/px", x)) }
        if let z = info?.resolutionZUm ?? bundle.stackDimensions?.spacingZUm { cal.append(String(format: "Z %.3f µm", z)) }
        add("Calibration", cal.joined(separator: " · "))
        if let d = bundle.stackDimensions, d.hasZ || d.hasT {
            add("Hyperstack", "Z \(d.sizeZ) · T \(d.sizeT) · C \(d.sizeC)")
        }
        if let info {
            add("Stage", bundle.dipsStages.first(where: \.isCurrent)?.displayName ?? info.stageName)
            add("Projection", info.projectionMethod)
            add("Format", info.tiffFormat)
            add("Objective", info.objective)
            add("Camera", [info.camera, info.binning.map { "bin \($0)" }].compactMap { $0 }.joined(separator: " · "))
            add("Stitch", [info.stitchGrid, info.stitchStrategy, info.stitchQuality].compactMap { $0 }.joined(separator: " · "))
            add("Denoise QC", [info.denoiseQCSeverity, info.denoiseQCDetail].compactMap { $0 }.joined(separator: " — "))
        }
        if !model.maskLayers.isEmpty {
            let totalObjects = model.maskLayers.reduce(0) { $0 + $1.activeObjectCount }
            if model.maskLayers.count > 1 {
                add("Masks", "\(model.maskLayers.count) layers · \(Fmt.grouped(totalObjects)) objects")
            } else if let only = model.maskLayers.first {
                let fileSuffix = only.url.map { " · \($0.lastPathComponent)" } ?? ""
                add("Masks", "\(Fmt.grouped(totalObjects)) objects\(fileSuffix)")
            }
        } else if let mA = model.spatialMaskA {
            add("Masks", "\(Fmt.grouped(mA.uniqueCellCount)) objects · \(mA.url.lastPathComponent)")
        } else if bundle.hasMaskOverlay || bundle.isLabelMask {
            add("Masks", "\(Fmt.grouped(bundle.maskCellCount)) objects\(bundle.maskURL.map { " · \($0.lastPathComponent)" } ?? "")")
        }
        return out
    }

    var body: some View {
        let canReveal = !revealURLs.isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Image Info")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(primaryURL.path, forType: .string)
                    model.flashStatus("Path copied")
                } label: {
                    Label("Copy Path", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))

                Button {
                    NSWorkspace.shared.activateFileViewerSelecting(revealURLs)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(!canReveal)
            }

            // Full path readout
            VStack(alignment: .leading, spacing: 2) {
                Text(model.isUnsavedCropWorkspace ? "Source Location (Unsaved Crop)" : "Path")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Darkroom.tertiary)
                Text(verbatim: primaryURL.path)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 5) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        Text(verbatim: row.0)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Darkroom.tertiary)
                        Text(verbatim: row.1)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.text)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 400, alignment: .leading)
        .background(Darkroom.card)
    }
}

// MARK: - Hyperstack bar (Z / T scrubber + MIP)

struct HyperstackBar: View {
    let model: AppModel
    @ViewState private var showZProjPopover = false

    var body: some View {
        if let d = model.bundle?.stackDimensions, d.hasZ || d.hasT {
            GeometryReader { geo in
                let isBoth = d.hasZ && d.hasT
                let isTight = isBoth || geo.size.width < 760
                HStack(spacing: 8) {
                    CineControls(model: model)
                    if d.hasZ { zControls(d, isTight: isTight, isBoth: isBoth) }
                    if isBoth { Divider().frame(height: 14).overlay(Darkroom.hairline) }
                    if d.hasT { tControls(d, isBoth: isBoth) }
                    if model.isSliceLoading && !model.isMIPComputing {
                        ProgressView().controlSize(.mini)
                    }
                }
                .padding(.horizontal, 10)
                .frame(width: geo.size.width, height: 32, alignment: .leading)
            }
            .frame(height: 32)
            .background(Darkroom.sidebar)
            .overlay(alignment: .top) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
        }
    }

    @ViewBuilder
    private func zControls(_ d: StackDimensions, isTight: Bool, isBoth: Bool) -> some View {
        HStack(spacing: isBoth ? 4 : 6) {
            Text("Z").font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.secondary)
            Button { model.stepZ(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(model.isMIPComputing || (!model.isMIP && model.displayZ <= 0))
                .help(model.isMIP ? "Exit projection to previous Z slice ([)" : "Previous Z slice ([)")
            Slider(
                value: Binding(get: { Double(model.displayZ + 1) }, set: { model.setZ(Int($0.rounded()) - 1) }),
                in: 1...Double(max(d.sizeZ, 2)),
                step: 1
            )
            .controlSize(.mini)
            .frame(minWidth: isBoth ? 56 : 90, maxWidth: 240)
            .disabled(model.isMIPComputing)
            Button { model.stepZ(1) } label: { Image(systemName: "chevron.right") }
                .disabled(model.isMIPComputing || (!model.isMIP && model.displayZ >= d.sizeZ - 1))
                .help(model.isMIP ? "Exit projection to next Z slice (])" : "Next Z slice (])")
            Text(verbatim: zReadout(d, omitMicrons: isTight))
                .font(Darkroom.mono)
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .fixedSize()
            HStack(spacing: 2) {
                DarkroomTogglePill(
                    model.isMIP ? model.zProjectionMode.shortLabel : "MIP",
                    isOn: model.isMIP,
                    isLoading: model.isMIPComputing,
                    helpText: model.supportsZProjectionModes
                        ? "\(model.zProjectionMode.rawValue) Z-Projection across all \(d.sizeZ) Z slices (P)"
                        : "Z-Projections are unavailable for this format or single-plane stack"
                ) {
                    model.toggleMIP()
                }
                .disabled(model.isMIPComputing || !model.supportsZProjectionModes)

                Button {
                    showZProjPopover.toggle()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showZProjPopover))
                .disabled(model.isMIPComputing || !model.supportsZProjectionModes)
                .help(model.supportsZProjectionModes
                      ? "Choose Z-Projection mode: Max (MIP), Mean, Sum, StdDev, or Depth Color"
                      : "Z-Projections are unavailable for this format or single-plane stack")
                .popover(isPresented: $showZProjPopover, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Z-PROJECTION MODE")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .tracking(0.6)
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.bottom, 2)
                        ForEach(ZProjectionKind.allCases) { kind in
                            let selected = model.isMIP && model.zProjectionMode == kind
                            Button {
                                model.setZProjectionMode(kind)
                                showZProjPopover = false
                            } label: {
                                HStack {
                                    Text(verbatim: kind.rawValue)
                                        .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                    Spacer(minLength: 8)
                                    if selected {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 9.5, weight: .bold))
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: selected))
                        }
                    }
                    .padding(8)
                    .frame(width: 170)
                    .background(Darkroom.sidebar)
                }
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
    }

    @ViewBuilder
    private func tControls(_ d: StackDimensions, isBoth: Bool) -> some View {
        HStack(spacing: isBoth ? 4 : 6) {
            Text("T").font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.secondary)
            Button { model.stepT(-1) } label: { Image(systemName: "chevron.left") }
                .disabled(model.displayT <= 0)
                .help("Previous time frame ({)")
            Slider(
                value: Binding(get: { Double(model.displayT + 1) }, set: { model.setT(Int($0.rounded()) - 1) }),
                in: 1...Double(max(d.sizeT, 2)),
                step: 1
            )
            .controlSize(.mini)
            .frame(minWidth: isBoth ? 56 : 90, maxWidth: 200)
            Button { model.stepT(1) } label: { Image(systemName: "chevron.right") }
                .disabled(model.displayT >= d.sizeT - 1)
                .help("Next time frame (})")
            Text(verbatim: "\(model.displayT + 1) / \(d.sizeT)")
                .font(Darkroom.mono)
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .fixedSize()
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
    }

    private func zReadout(_ d: StackDimensions, omitMicrons: Bool) -> String {
        if model.isMIP { return "\(model.zProjectionMode.shortLabel) of \(d.sizeZ)" }
        var s = "\(model.displayZ + 1) / \(d.sizeZ)"
        if !omitMicrons, let dz = d.spacingZUm, dz > 0 { s += String(format: "  (%.2f µm)", Double(model.displayZ) * dz) }
        return s
    }
}

// MARK: - Cine playback (▶ / ⏸ + fps popover)

struct CineControls: View {
    let model: AppModel
    @ViewState private var showFPSPopover = false

    var body: some View {
        HStack(spacing: 3) {
            Button { model.toggleCine() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 14)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPlaying))
            .disabled(!model.canPlayCine)
            .help(model.isPlaying ? "Pause playback (\\)" : "Play \(model.bundle?.stackDimensions?.hasT == true ? "T" : "Z") at \(model.cineFPS) fps (\\)")
            Button {
                showFPSPopover.toggle()
            } label: {
                Text(verbatim: "\(model.cineFPS) fps")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Playback speed")
            .popover(isPresented: $showFPSPopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("PLAYBACK FPS")
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.bottom, 2)
                    ForEach([4, 8, 15], id: \.self) { fps in
                        Button {
                            model.setCineFPS(fps)
                            showFPSPopover = false
                        } label: {
                            HStack {
                                Text(verbatim: "\(fps) fps")
                                Spacer(minLength: 8)
                                if fps == model.cineFPS {
                                    Image(systemName: "checkmark").font(.system(size: 9, weight: .bold))
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: fps == model.cineFPS))
                    }
                }
                .padding(8)
                .frame(width: 110)
                .background(Darkroom.sidebar)
            }
        }
    }
}
