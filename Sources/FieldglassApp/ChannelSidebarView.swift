import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Modular Darkroom Sidebar
//
// 3-tier hierarchy:
//   1. Pinned non-scrolling Dataset Header (title, metadata, provenance, Load Siblings)
//   2. Collapsible Modular Cards (Tools & Pipeline, Time-Series Trajectory, Spotiflow, Spatial Partner Channels)
//   3. Sticky `CHANNELS` Header + Global Contrast Bar + Compact (`52 pt`) / Detailed (`168 pt`) Channel Cards
//      with ONE unified `ColorLUTChip` (Fluorophore Tints + Scientific LUTs + Searchable Fiji `.lut` library!)
//   4. Actionable Footer Bar (`Undo`, `Shortcuts ?`, `Settings ⌘,`)

struct ChannelSidebarView: View {
    let model: AppModel
    @ViewState private var channelFilter = ""
    @ViewState private var showFilterField = false

    var body: some View {
        VStack(spacing: 0) {
            if let bundle = model.bundle {
                // 1. Pinned non-scrolling dataset header
                DatasetHeaderStrip(model: model, bundle: bundle)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                // 2 & 3. Modular collapsible tools + pinned sticky Channels section
                ScrollView {
                    LazyVStack(spacing: 8, pinnedViews: [.sectionHeaders]) {
                        // Modular Collapsible Cards (clean separation of concerns!)
                        VStack(spacing: 7) {
                            if model.isEnrichingDIPS {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text(verbatim: model.dipsEnrichmentStage ?? "Loading DIPS context…")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Button("Skip") { model.skipDIPSEnrichment() }
                                        .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                                .padding(.horizontal, 8).padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.04)))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                            }

                            if !bundle.isLabelMask && !bundle.isStandardRGB {
                                ToolsAndPipelineModule(model: model, bundle: bundle)
                            }

                            if bundle.stackDimensions?.hasT == true || model.timeSeriesProfile != nil {
                                TimeSeriesSidebarModule(model: model, bundle: bundle)
                            }

                            if let spotDS = model.effectiveSpotiflow {
                                SpotiflowSidebarModule(model: model, dataset: spotDS)
                            }

                            if model.hasSpatialCompanionContext {
                                SpatialPartnerSidebarModule(model: model)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.top, 8)

                        // Channels Section (sticky header keeps Global Contrast + Compact/Detailed toggle always reachable!)
                        Section {
                            VStack(spacing: model.effectiveCompactChannelCards ? 5 : 7) {
                                if bundle.isLabelMask {
                                    LabelMaskCard(model: model, bundle: bundle)
                                } else {
                                    if showFilterField || bundle.channels.count > 6 {
                                        HStack(spacing: 6) {
                                            Image(systemName: "magnifyingglass")
                                                .font(.system(size: 10))
                                                .foregroundStyle(Darkroom.tertiary)
                                            TextField("Filter \(bundle.channels.count) channels…", text: $channelFilter)
                                                .textFieldStyle(.plain)
                                                .font(.system(size: 11))
                                                .foregroundStyle(Darkroom.text)
                                            if !channelFilter.isEmpty {
                                                Button { channelFilter = "" } label: {
                                                    Image(systemName: "xmark.circle.fill")
                                                        .font(.system(size: 10))
                                                        .foregroundStyle(Darkroom.tertiary)
                                                }
                                                .buttonStyle(.plain)
                                            }
                                        }
                                        .padding(.horizontal, 8).padding(.vertical, 4.5)
                                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
                                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                                    }

                                    let query = channelFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                    let isCompactMode = model.effectiveCompactChannelCards
                                    ForEach(Array(bundle.channels.enumerated()), id: \.element.id) { i, ch in
                                        if query.isEmpty || ch.label.lowercased().contains(query) || ch.plane.url.lastPathComponent.lowercased().contains(query) {
                                            if isCompactMode && !model.expandedChannelIDs.contains(ch.id) {
                                                CompactChannelRow(model: model, index: i, channel: ch) {
                                                    model.expandedChannelIDs.insert(ch.id)
                                                }
                                            } else {
                                                ChannelCard(
                                                    model: model,
                                                    index: i,
                                                    channel: ch,
                                                    onCollapseToCompact: isCompactMode ? { model.expandedChannelIDs.remove(ch.id) } : nil
                                                )
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.bottom, 12)
                        } header: {
                            if !bundle.isLabelMask {
                                ChannelsStickyHeader(
                                    model: model,
                                    bundle: bundle,
                                    showFilterField: $showFilterField
                                )
                            }
                        }
                    }
                }
                .scrollIndicators(.never)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                SidebarFooterBar(model: model)
            }
        }
        .background(Darkroom.sidebar)
    }
}

// MARK: - Reusable Collapsible Sidebar Module Container

struct SidebarModuleSection<Trailing: View, Content: View>: View {
    let model: AppModel
    let moduleID: String
    let icon: String
    let title: String
    let summary: String
    var accent: Color = Darkroom.secondary
    var isActiveAccent: Bool = false
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    private var isCollapsed: Bool {
        model.isSidebarModuleCollapsed(moduleID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        model.toggleSidebarModule(moduleID)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 10)
                        Image(systemName: icon)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(accent)
                        Text(verbatim: title)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .tracking(0.6)
                            .foregroundStyle(accent)
                            .lineLimit(1)
                        if !summary.isEmpty {
                            Text(verbatim: summary)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                trailing()
            }
            .padding(.horizontal, 8)
            .frame(height: 30)

            if !isCollapsed {
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                VStack(alignment: .leading, spacing: 6) {
                    content()
                }
                .padding(8)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.92)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isActiveAccent ? accent.opacity(0.36) : Darkroom.hairline))
    }
}

// MARK: - 1. Pinned Non-Scrolling Dataset Header

private struct DatasetHeaderStrip: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(model.spatialBundle?.manifest.studyName ?? bundle.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.spatialBundle?.bundleURL.path ?? bundle.sourceDirectory.path)
                Spacer(minLength: 4)
                if let info = bundle.dipsInfo {
                    DIPSInfoButton(model: model, bundle: bundle, info: info)
                }
            }

            HStack(spacing: 6) {
                Text(verbatim: AppModel.metadataLine(for: bundle))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

            if bundle.isLabelMask {
                LabelMaskBadge(cells: bundle.maskCellCount)
            }

            if bundle.overviewDownsampleFactor > 1, let ow = bundle.originalWidth, let oh = bundle.originalHeight {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left").font(.system(size: 8.5, weight: .bold))
                    Text(verbatim: "\(bundle.overviewDownsampleFactor)× Overview of \(Fmt.grouped(ow))×\(Fmt.grouped(oh))")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(Darkroom.amber)
                .padding(.horizontal, 6).padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.amber.opacity(0.14)))
            }

            if model.canLoadSiblings {
                Button { model.loadSiblingStack() } label: {
                    Label("Load Siblings · \(model.siblingChannelURLs.count) ch  ⌘L", systemImage: "square.stack.3d.up.fill")
                }
                .buttonStyle(EmeraldPillStyle())
                .help(model.siblingChannelURLs.map(\.lastPathComponent).joined(separator: "\n"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 34) // clear transparent titlebar
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - 2A. Unified Modular Tools & Pipeline Card (Crystal-Clear Separation of Where What Happens!)

private struct ToolsAndPipelineModule: View {
    let model: AppModel
    let bundle: ChannelBundle

    private var summaryText: String {
        var parts: [String] = []
        if let stage = bundle.dipsStages.first(where: \.isCurrent) {
            parts.append(stage.displayName)
        }
        if !model.maskLayers.isEmpty {
            parts.append("\(model.maskLayers.count) mask\(model.maskLayers.count == 1 ? "" : "s")")
        } else if bundle.hasMaskOverlay {
            parts.append("\(bundle.maskCellCount) cells")
        }
        if !model.managedROIs.isEmpty {
            parts.append("\(model.managedROIs.count) ROI\(model.managedROIs.count == 1 ? "" : "s")")
        }
        if !model.allSpotiflowRuns.isEmpty {
            parts.append("\(model.allSpotiflowRuns.count) spot\(model.allSpotiflowRuns.count == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let hasActiveTool = model.showMasks || model.showStitchSeams || model.activeCompare != .off || model.thresholdEnabled || model.showSpotManager || model.showSpotiflowOverlay
        SidebarModuleSection(
            model: model,
            moduleID: "pipeline",
            icon: "wand.and.stars",
            title: bundle.dipsOverview != nil ? "DIPS & TOOLS" : "TOOLS & AI",
            summary: summaryText,
            accent: WorkbenchPalette.emerald,
            isActiveAccent: hasActiveTool
        ) {
            HStack(spacing: 4) {
                if bundle.hasMaskOverlay || !model.maskLayers.isEmpty {
                    Button { model.toggleMasks() } label: {
                        Image(systemName: "circle.hexagongrid")
                            .font(.system(size: 9.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMasks))
                    .help("Toggle Segmentation Masks (M)")
                }
                Button { model.toggleMaskManager() } label: {
                    Text("Masks")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMaskManager))
                .help("Open Masks & Cellpose Manager (⇧⌘M)")
            }
        } content: {
            if bundle.dipsStages.count > 1 {
                DIPSStageBar(model: model, stages: bundle.dipsStages)
            }
            if let overview = bundle.dipsOverview {
                DIPSPipelineStepper(model: model, overview: overview)
            }
            if let table = bundle.cellTable {
                CellPopulationStrip(model: model, table: table)
            }

            // Primary Floating Managers strip: ROIs · Masks · Spots
            HStack(spacing: 5) {
                Button {
                    model.toggleROIManager()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "selection.pin.in.out")
                            .font(.system(size: 9.5))
                        Text("ROIs")
                        if !model.managedROIs.isEmpty {
                            Text(verbatim: "\(model.managedROIs.count)")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4).padding(.vertical, 0.5)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showROIManager))
                .help("Open Multi-ROI Manager & Measurement Table (⇧⌘R)")

                Button {
                    model.toggleMaskManager()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "circle.hexagongrid")
                            .font(.system(size: 9.5))
                        Text("Masks")
                        if !model.maskLayers.isEmpty {
                            Text(verbatim: "\(model.maskLayers.count)")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4).padding(.vertical, 0.5)
                                .background(Capsule().fill(Color.white.opacity(0.14)))
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMaskManager))
                .help("Manage multi-layer masks & extract direct per-object stats without ROIs (⇧⌘M)")

                Button {
                    model.toggleSpotManager()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9.5))
                        Text("Spots")
                        if !model.allSpotiflowRuns.isEmpty {
                            Text(verbatim: "\(model.allSpotiflowRuns.count)")
                                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4).padding(.vertical, 0.5)
                                .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.22)))
                                .foregroundStyle(WorkbenchPalette.emerald)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
                .help("Open multi-layer Spots & RS-FISH Manager (⇧⌘O)")
            }

            // Clear 2-column action grid: AI & Quantification vs Image QC & 3D
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                Button {
                    model.openCellposeForActiveRegion(restrictToROI: model.activeRegionContext != nil)
                } label: {
                    Label("Cellpose / SAM", systemImage: "brain.head.profile")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Run CellposeSAM / Cellpose v3 on Full Image, Active ROI, or All ROIs on MPS/GPU (⌥⌘C)")

                Button {
                    model.openRunner(.spots)
                } label: {
                    Label("Spot Calling", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Run Spotiflow (MPS/GPU), Native Radial-Symmetry (50 ms), or Fiji RS-FISH on Full Image or ROIs")

                Button {
                    model.toggleAnalysisStudio()
                } label: {
                    Label("Threshold/Coloc", systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showAnalysisStudio || model.thresholdEnabled))
                .help("GPU Thresholding, Particle Counting & 2D Colocalization (⇧⌘T)")

                if model.canOpenZOrtho {
                    Button {
                        model.openZOrthoForSelectedCell()
                    } label: {
                        Label(model.zOrthoTargetLabel, systemImage: "cube")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.openWorkbenchWindows.contains(.zOrtho)))
                    .help("3D Orthogonal XY/XZ/YZ Z-View (⌥⌘Z)")
                }

                if bundle.stitchOverlay != nil {
                    Button { model.toggleSeams() } label: {
                        Label("Seams", systemImage: "square.grid.3x3").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showStitchSeams))
                    .help("Toggle stitching seam overlap corridors (S)")

                    Button { model.openStitchInspector() } label: {
                        Label("Stitch QC", systemImage: "point.3.connected.trianglepath.dotted").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showStitchInspector))
                    .help("Open Stitch Graph & Pre-Stitch Inspector (⌥⌘S)")
                }

                if model.canInspectProcessCorrection {
                    Button { model.openProcessInspector() } label: {
                        Label("Process QC", systemImage: "wand.and.rays").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showProcessInspector))
                    .help("Inspect Flat-Field & Chromatic Aberration corrections (⌥⌘P)")
                }

                if model.canOpenIMSTileGrid && bundle.dipsOverview == nil {
                    Button { model.openIMSTileGrid() } label: {
                        Label("IMS Grid (\(model.stitchableIMSTileURLs.count))", systemImage: "square.grid.3x3.topleft.filled")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showIMSTileGrid))
                }
            }

            // Stage Compare & Raw Blink row (when non-spatial compare is available)
            let showCompare = model.spatialBundle == nil && (model.canCompare || model.compareMode != .off)
            let showRawBlink = bundle.dipsStages.count <= 1 && bundle.hasAnyRawSibling
            if showCompare || showRawBlink {
                HStack(spacing: 4) {
                    if showCompare {
                        Button { model.toggleCompare(.wipe) } label: { Label("Wipe", systemImage: "rectangle.split.2x1") }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .wipe))
                            .disabled(model.splitGrid)
                        Button { model.toggleCompare(.difference) } label: { Label("Residual", systemImage: "plusminus") }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .difference))
                            .disabled(model.splitGrid)
                    }
                    if showRawBlink {
                        Button(model.showRaw ? "RAW" : "Raw Blink") { model.toggleRawBlink() }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showRaw))
                            .help("Blink corrected ↔ raw sibling (Space)")
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

// MARK: - 2B. Time-Series (T) & Photobleaching Decay Curve Module

private struct TimeSeriesSidebarModule: View {
    let model: AppModel
    let bundle: ChannelBundle
    @ViewState private var normalized = true

    var body: some View {
        let sizeT = bundle.stackDimensions?.sizeT ?? model.timeSeriesProfile?.frameCount ?? 1
        let summary = model.timeSeriesProfile.map { p in
            let maxBleach = p.curves.map(\.bleachingPercent).max() ?? 0
            return String(format: "%d frames · -%.0f%%", p.frameCount, maxBleach)
        } ?? "\(sizeT) frames"

        SidebarModuleSection(
            model: model,
            moduleID: "timeseries",
            icon: "chart.xyaxis.line",
            title: "TIME-SERIES (T)",
            summary: summary,
            accent: Color(red: 0.98, green: 0.68, blue: 0.24),
            isActiveAccent: model.isPlaying
        ) {
            Button {
                model.computeTimeSeriesProfile()
            } label: {
                if model.isComputingTimeSeries {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(model.timeSeriesProfile == nil ? "Plot T" : "Refresh")
                        .font(.system(size: 9.5, weight: .semibold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Compute multi-channel intensity / photobleaching trajectory across all T frames (Full Image or Active ROI)")
        } content: {
            if let prof = model.timeSeriesProfile {
                HStack(spacing: 5) {
                    Text(verbatim: prof.scopeLabel)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    Button(normalized ? "F / F₀" : "Raw uint16") { normalized.toggle() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: normalized))
                    Button { model.copyTimeSeriesTSV() } label: {
                        Label("TSV", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }

                // Interactive clickable T-trajectory plot with live playhead!
                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let h = max(1, geo.size.height)
                    let nT = max(2, prof.frameCount)
                    let curT = min(max(0, model.displayT), nT - 1)
                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, size in
                            let allVals: [Double] = prof.curves.flatMap { normalized ? $0.normalizedByT : $0.meanByT }
                            let lo = normalized ? 0.0 : (allVals.min() ?? 0.0)
                            let hi = max(lo + 1e-4, normalized ? max(1.05, allVals.max() ?? 1.0) : (allVals.max() ?? 1.0))

                            // Subtle horizontal guide lines
                            for frac in [0.25, 0.5, 0.75] {
                                let y = size.height * CGFloat(frac)
                                var g = Path()
                                g.move(to: CGPoint(x: 0, y: y))
                                g.addLine(to: CGPoint(x: size.width, y: y))
                                ctx.stroke(g, with: .color(Color.white.opacity(0.06)), lineWidth: 0.75)
                            }

                            for curve in prof.curves {
                                let vals = normalized ? curve.normalizedByT : curve.meanByT
                                guard vals.count >= 2 else { continue }
                                var path = Path()
                                for (t, v) in vals.enumerated() {
                                    let px = CGFloat(t) / CGFloat(vals.count - 1) * size.width
                                    let py = size.height - CGFloat((v - lo) / (hi - lo)) * (size.height - 6) - 3
                                    if t == 0 { path.move(to: CGPoint(x: px, y: py)) }
                                    else { path.addLine(to: CGPoint(x: px, y: py)) }
                                }
                                ctx.stroke(path, with: .color(curve.tint.color), lineWidth: 1.5)
                            }

                            // Current frame playhead
                            let playX = CGFloat(curT) / CGFloat(nT - 1) * size.width
                            var playLine = Path()
                            playLine.move(to: CGPoint(x: playX, y: 0))
                            playLine.addLine(to: CGPoint(x: playX, y: size.height))
                            ctx.stroke(playLine, with: .color(Color.white.opacity(0.75)), lineWidth: 1.2)
                        }
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.35)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { g in
                                    let frac = min(max(0, g.location.x / w), 1)
                                    let frame = Int((frac * Double(nT - 1)).rounded())
                                    if frame != model.displayT { model.setT(frame) }
                                }
                        )
                    }
                    .frame(width: w, height: h)
                }
                .frame(height: 68)

                // Per-channel bleaching retention badges
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 115), spacing: 4)], alignment: .leading, spacing: 3) {
                    ForEach(prof.curves) { c in
                        HStack(spacing: 4) {
                            Circle().fill(c.tint.color).frame(width: 6, height: 6)
                            Text(verbatim: "\(c.label): \(String(format: "%.0f%%", c.retentionFraction * 100))")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                Text("Click Plot T to compute live multi-channel intensity & photobleaching curves over all \(sizeT) frames (or active ROI).")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
    }
}

// MARK: - 2C. Collapsible Spotiflow Module (Flattened inside SidebarModuleSection; Ch-p in Popover)

private struct SpotiflowSidebarModule: View {
    let model: AppModel
    let dataset: SpotiflowDataset
    @ViewState private var showPerChannelPopover = false

    var body: some View {
        let runs = model.allSpotiflowRuns
        let filteredCount = model.filteredSpotiflowSpots().count
        let compactCount = filteredCount >= 10_000
            ? String(format: "%.1fk", Double(filteredCount) / 1000.0)
            : Fmt.grouped(filteredCount)
        let summary = String(format: "%@/%@ · p≥%.2f", compactCount, Fmt.grouped(dataset.totalCount), model.spotProbThreshold)
        let hasOverrides = model.hasCustomPerChannelSpotThresholds

        SidebarModuleSection(
            model: model,
            moduleID: "spotiflow",
            icon: "sparkles",
            title: "SPOTS",
            summary: summary,
            accent: WorkbenchPalette.emerald,
            isActiveAccent: model.showSpotiflowOverlay
        ) {
            Button(model.showSpotiflowOverlay ? "On" : "Off") {
                model.toggleSpots()
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowOverlay))
            .help("Toggle subpixel spot overlay (O)")
        } content: {
            HStack(spacing: 4) {
                Button { model.openSpotiflowInvestigator() } label: {
                    Label("Investigate", systemImage: "scope")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true, active: model.showSpotiflowInvestigator))
                .help("Open Spotiflow Investigator window (⌥⌘O)")

                Button { model.openSpotManager() } label: {
                    Label("Layers…", systemImage: "square.stack.3d.up")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
                .help("Open multi-layer Spots & RS-FISH Manager (⇧⌘O)")

                Button { model.openRunner(.spots) } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Run another Spotiflow model or multi-model batch inside DIPS")
            }

            if !runs.isEmpty {
                VStack(spacing: 3) {
                    ForEach(Array(runs.prefix(4))) { run in
                        let isActive = run.id == model.activeSpotiflowRun?.id
                        let isVisible = model.isSpotLayerVisible(run.id)
                        let argb = model.spotLayerColorARGB(run)
                        let col = Color(
                            red: Double((argb >> 16) & 0xFF) / 255.0,
                            green: Double((argb >> 8) & 0xFF) / 255.0,
                            blue: Double(argb & 0xFF) / 255.0
                        )
                        let name = model.spotLayerDisplayName(run)
                        let cntStr = run.dataset.totalCount >= 10_000
                            ? String(format: "%.1fk", Double(run.dataset.totalCount) / 1000.0)
                            : Fmt.grouped(run.dataset.totalCount)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(col)
                                .frame(width: 6.5, height: 6.5)
                                .opacity(isVisible ? 1 : 0.3)
                            Text(verbatim: name)
                                .font(.system(size: 9.5, weight: isActive ? .semibold : .regular))
                                .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: cntStr)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize()
                            Button {
                                model.toggleSpotLayerVisibility(run.id)
                            } label: {
                                Image(systemName: isVisible ? "eye" : "eye.slash")
                                    .font(.system(size: 9))
                                    .foregroundStyle(isVisible ? Darkroom.secondary : Darkroom.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help(isVisible ? "Hide \(name)" : "Show \(name)")
                            Button {
                                model.removeSpotLayer(run.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                                    .foregroundStyle(Darkroom.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove \(name) from session")
                        }
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(RoundedRectangle(cornerRadius: 5).fill(isActive ? Color.white.opacity(0.09) : Color.black.opacity(0.18)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isActive ? col.opacity(0.55) : Darkroom.hairline.opacity(0.7)))
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                        .onTapGesture {
                            model.selectSpotiflowRun(run.id)
                        }
                    }
                    if runs.count > 4 {
                        Button {
                            model.openSpotManager()
                        } label: {
                            Text(verbatim: "+\(runs.count - 4) more layer\(runs.count - 4 == 1 ? "" : "s") — open Spot Layers…")
                                .font(.system(size: 9, weight: .medium))
                                .foregroundStyle(WorkbenchPalette.emerald)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 4)
                    }
                }
            }

            HStack(spacing: 5) {
                Text(verbatim: hasOverrides ? "Global p" : String(format: "p ≥ %.2f", model.spotProbThreshold))
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(hasOverrides ? Darkroom.amber : WorkbenchPalette.emerald)
                    .frame(width: 58, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { model.spotProbThreshold },
                        set: { model.setSpotProbThreshold($0) }
                    ),
                    in: 0.0...0.99
                )
                .controlSize(.mini)
                if dataset.channels.count > 1 {
                    Button {
                        showPerChannelPopover.toggle()
                    } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 9))
                            Text("Ch p")
                                .font(.system(size: 9, weight: .semibold))
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showPerChannelPopover || hasOverrides))
                    .help("Adjust independent Spotiflow probability threshold per channel")
                    .popover(isPresented: $showPerChannelPopover, arrowEdge: .leading) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("PER-CHANNEL PROBABILITY")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .tracking(0.6)
                                    .foregroundStyle(Darkroom.secondary)
                                Spacer()
                                if hasOverrides {
                                    Button("Sync All") { model.resetSpotChannelThresholds() }
                                        .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                            }
                            ForEach(dataset.channels) { ch in
                                let chP = model.effectiveSpotThreshold(for: ch.label)
                                let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                                let short = ch.wavelengthNm.map { "\($0)" } ?? ch.label
                                HStack(spacing: 6) {
                                    Circle().fill(tint).frame(width: 6, height: 6)
                                    Text(verbatim: short)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Darkroom.text)
                                        .frame(width: 36, alignment: .leading)
                                    Slider(
                                        value: Binding(
                                            get: { model.effectiveSpotThreshold(for: ch.label) },
                                            set: { model.setSpotChannelThreshold($0, for: ch.label) }
                                        ),
                                        in: 0.0...0.99
                                    )
                                    .controlSize(.mini)
                                    .frame(width: 120)
                                    Text(verbatim: String(format: "%.2f", chP))
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(model.spotChannelThresholds[ch.label] != nil ? tint : Darkroom.secondary)
                                        .frame(width: 34, alignment: .trailing)
                                }
                            }
                        }
                        .padding(10)
                        .background(Darkroom.card)
                    }
                }
            }

            if model.showSpotiflowOverlay && dataset.channels.count > 1 {
                let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: dataset)
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        Button("All") { model.showAllSpotChannels() }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                            .help("Show spots from all channels")
                        ForEach(dataset.channels) { ch in
                            let hidden = hiddenLabels.contains(ch.label)
                            let solo = model.isSpotChannelSoloed(ch.id)
                            let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                            let short = ch.wavelengthNm.map { "\($0)" } ?? ch.label
                            HStack(spacing: 2) {
                                Button {
                                    model.toggleSpotChannel(ch.id)
                                } label: {
                                    HStack(spacing: 3) {
                                        Circle().fill(tint).frame(width: 6, height: 6).opacity(hidden ? 0.25 : 1)
                                        Text(verbatim: short).font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: !hidden))
                                .help("Toggle \(ch.label) spots")
                                Button("S") { model.soloSpotChannel(ch.id) }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: solo))
                                    .help("Solo \(ch.label) spots")
                            }
                        }
                        Button {
                            model.toggleSpotSyncWithImageChannels()
                        } label: {
                            Image(systemName: "link")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotSyncWithImageChannels))
                        .help("Sync visible spot channels with the image's visible/soloed channels")
                    }
                }
                .scrollIndicators(.never)
            }
        }
    }
}

// MARK: - 2D. Collapsible Spatial Partner Channels Module (Upgraded with ColorLUTChip!)

private struct SpatialPartnerSidebarModule: View {
    let model: AppModel
    @ViewState private var expandedPartnerChannel: Int? = nil

    var body: some View {
        let pCount = model.partnerChannelStates.count
        let summary = pCount > 0 ? "\(pCount) partner ch" : "Registered"
        SidebarModuleSection(
            model: model,
            moduleID: "spatial",
            icon: "point.3.filled.connected.trianglepath.dotted",
            title: "SPATIAL PARTNER",
            summary: summary,
            accent: Color(red: 0.14, green: 0.92, blue: 1.00),
            isActiveAccent: model.activeCompare != .off || model.showSpatialPoints || model.showDualMaskOverlay
        ) {
            Button("Workbench…") { model.openSpatialWorkbench() }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpatialWorkbench))
                .help("Open Spatial Companion Workbench (⌥⌘X)")
        } content: {
            if model.partnerChannelStates.isEmpty {
                // Minimal compare pills if partner image has no channel states yet
                HStack(spacing: 4) {
                    if model.canCompare {
                        Button("Wipe") { model.toggleCompare(.wipe) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .wipe))
                        Button("Anaglyph") { model.toggleCompare(.anaglyph) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .anaglyph))
                        Button("Blink") { model.togglePartnerBlink() }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showPartnerBlink))
                    }
                    Spacer(minLength: 0)
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    if model.partnerChannelStates.count > 1 || (model.bundle?.channels.count ?? 0) > 1 {
                        HStack(spacing: 4) {
                            Button("Smart Colors") { model.assignSmartCrossModalityColors() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            if model.partnerChannelStates.count > 1 {
                                Button("DAPI + Markers") { model.applyDAPIPlusConfocalMarkersPreset() }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                            Button("All On") { model.showAllCrossModalityChannels() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            if !model.partnerNudge.isIdentity {
                                Button("0 Nudge") { model.resetPartnerNudge() }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                            }
                            Spacer(minLength: 0)
                        }
                    }

                    ForEach(Array(model.partnerChannelStates.enumerated()), id: \.element.id) { idx, pch in
                        let isExpanded = expandedPartnerChannel == idx
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 4) {
                                ColorLUTChip(
                                    channelTitle: pch.label,
                                    tint: pch.tint,
                                    lut: pch.lut,
                                    customLUTName: pch.customLUTName,
                                    customLUTPath: pch.customLUTPath,
                                    installedFijiLUTs: model.installedFijiLUTs,
                                    compact: true,
                                    onPickTint: { model.setPartnerChannelTint(idx, $0) },
                                    onPickLUT: { model.setPartnerChannelLUT(idx, $0) },
                                    onPickFijiLUT: { model.setPartnerCustomLUT(idx, lut: $0) },
                                    onImportLUT: { model.presentImportPartnerLUTPanel(channelIndex: idx) },
                                    onReloadLUTs: { model.refreshInstalledFijiLUTs() }
                                )
                                Button {
                                    expandedPartnerChannel = isExpanded ? nil : idx
                                } label: {
                                    HStack(spacing: 3) {
                                        Text(verbatim: pch.label)
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(pch.isVisible ? Darkroom.text : Darkroom.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 7, weight: .bold))
                                            .foregroundStyle(Darkroom.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Spacer(minLength: 2)
                                Button("Smart") { model.smartContrastPartnerChannel(idx) }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                if model.partnerChannelStates.count > 1 {
                                    Button("S") { model.soloPartnerChannel(idx) }
                                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPartnerChannelSoloed(idx)))
                                }
                                Button { model.setPartnerChannelVisible(idx, !pch.isVisible) } label: {
                                    Image(systemName: pch.isVisible ? "eye" : "eye.slash").frame(width: 13)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }

                            if isExpanded {
                                let chMax: Double = {
                                    if let cb = model.compareBundle, cb.channels.indices.contains(idx) {
                                        return max(256.0, Double(cb.channels[idx].stats.maxValue))
                                    }
                                    return 65535.0
                                }()
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text("B").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.tertiary).frame(width: 10)
                                        Slider(
                                            value: Binding(
                                                get: { Double(pch.blackPoint) },
                                                set: { model.setPartnerChannelWindow(idx, black: UInt16(clamping: Int($0)), white: max(pch.whitePoint, UInt16(clamping: Int($0)) &+ 1)) }
                                            ), in: 0...max(1, chMax * 0.8)
                                        ).controlSize(.mini)
                                        Text(Fmt.grouped(pch.blackPoint)).font(.system(size: 9, design: .monospaced)).monospacedDigit().foregroundStyle(Darkroom.secondary).frame(width: 44, alignment: .trailing)
                                    }
                                    HStack(spacing: 6) {
                                        Text("W").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.tertiary).frame(width: 10)
                                        Slider(
                                            value: Binding(
                                                get: { Double(pch.whitePoint) },
                                                set: { model.setPartnerChannelWindow(idx, black: min(pch.blackPoint, UInt16(clamping: Int($0))), white: max(UInt16(clamping: Int($0)), pch.blackPoint &+ 1)) }
                                            ), in: 1...chMax
                                        ).controlSize(.mini)
                                        Text(Fmt.grouped(pch.whitePoint)).font(.system(size: 9, design: .monospaced)).monospacedDigit().foregroundStyle(Darkroom.secondary).frame(width: 44, alignment: .trailing)
                                    }
                                    HStack(spacing: 6) {
                                        Text("α").font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(Darkroom.tertiary).frame(width: 10)
                                        Slider(
                                            value: Binding(
                                                get: { Double(pch.opacity) },
                                                set: { model.setPartnerChannelOpacity(idx, Float($0)) }
                                            ), in: 0.05...1.0
                                        ).controlSize(.mini)
                                        Text(verbatim: "\(Int((pch.opacity * 100).rounded()))%").font(.system(size: 9, design: .monospaced)).monospacedDigit().foregroundStyle(Darkroom.secondary).frame(width: 44, alignment: .trailing)
                                    }
                                }
                                .padding(.horizontal, 6).padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.035)))
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 3. Sticky CHANNELS Header + Global Contrast Bar

private struct ChannelsStickyHeader: View {
    let model: AppModel
    let bundle: ChannelBundle
    @Binding var showFilterField: Bool
    @ViewState private var showPalettePopover = false

    private struct PalettePresetOption: Identifiable {
        let id: String
        let title: String
        let detail: String
        let swatches: [ChannelTint]
    }

    private static let paletteOptions: [PalettePresetOption] = [
        PalettePresetOption(
            id: "confocal",
            title: "Confocal Standard",
            detail: "Blue · Green · Orange · Magenta",
            swatches: ColorHarmonyPalette.classicConfocal.previewTints
        ),
        PalettePresetOption(
            id: "okabeIto",
            title: "Okabe-Ito (Colorblind-Safe)",
            detail: "Cyan · Yellow · Magenta · Orange",
            swatches: ColorHarmonyPalette.okabeItoColorblind.previewTints
        ),
        PalettePresetOption(
            id: "cymg",
            title: "Publication (C·Y·M·G)",
            detail: "Cyan · Yellow · Magenta · Gray",
            swatches: ColorHarmonyPalette.publicationCYMG.previewTints
        ),
        PalettePresetOption(
            id: "highContrast",
            title: "High-Contrast Multiplex",
            detail: "Blue · Lime · Rose · Cyan",
            swatches: ColorHarmonyPalette.highContrastMultiplex.previewTints
        ),
    ]

    var body: some View {
        let visCount = bundle.channels.filter(\.display.isVisible).count
        let isCompact = model.effectiveCompactChannelCards
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: "CHANNELS (\(visCount)/\(bundle.channels.count))")
                    .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if !bundle.isStandardRGB && bundle.channels.count >= 1 {
                    Button {
                        showPalettePopover.toggle()
                    } label: {
                        Image(systemName: "paintpalette").font(.system(size: 9.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showPalettePopover))
                    .help("Apply 1-click stack-level fluorescence color palette")
                    .popover(isPresented: $showPalettePopover, arrowEdge: .leading) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("SMART COLOR PALETTES")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .tracking(0.7)
                                .foregroundStyle(Darkroom.tertiary)
                            ForEach(Self.paletteOptions) { preset in
                                Button {
                                    model.applyColorPalettePreset(preset.id)
                                    showPalettePopover = false
                                } label: {
                                    HStack(spacing: 8) {
                                        HStack(spacing: 3) {
                                            ForEach(preset.swatches, id: \.self) { tint in
                                                Circle()
                                                    .fill(tint.color)
                                                    .frame(width: 8, height: 8)
                                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.5))
                                            }
                                        }
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(verbatim: preset.title)
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(Darkroom.text)
                                            Text(verbatim: preset.detail)
                                                .font(.system(size: 9, design: .monospaced))
                                                .foregroundStyle(Darkroom.tertiary)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 7).padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            if model.compareBundle != nil {
                                Divider().overlay(Darkroom.hairline)
                                Button {
                                    model.assignSmartCrossModalityColors()
                                    showPalettePopover = false
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 10.5, weight: .semibold))
                                            .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text("Auto Distinct (Cross-Modality)")
                                                .font(.system(size: 11, weight: .semibold))
                                                .foregroundStyle(Darkroom.text)
                                            Text("Maximize separation across Primary + Partner")
                                                .font(.system(size: 9))
                                                .foregroundStyle(Darkroom.tertiary)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 7).padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(red: 0.14, green: 0.92, blue: 1.0).opacity(0.10)))
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(red: 0.14, green: 0.92, blue: 1.0).opacity(0.32)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(10)
                        .frame(width: 248)
                        .background(Darkroom.card)
                    }
                }
                if bundle.channels.count > 3 {
                    Button {
                        showFilterField.toggle()
                    } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: 9.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showFilterField))
                    .help("Filter channels by name")
                }
                HStack(spacing: 2) {
                    Button { model.setCompactChannelCards(false) } label: {
                        Image(systemName: "rectangle.grid.1x2").font(.system(size: 9.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: !isCompact))
                    .help("Detailed channel cards (histograms + γ + presets)")
                    Button { model.setCompactChannelCards(true) } label: {
                        Image(systemName: "list.bullet").font(.system(size: 9.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: isCompact))
                    .help("Compact channel rows (fits 8–12 channels at once; click any row chevron to expand)")
                }
            }

            HStack(spacing: 4) {
                if bundle.isStandardRGB {
                    Button("Linear 0–65535") { model.resetLinearAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                } else {
                    Button("1–99%") { model.autoWindowAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isAutoWindowAll))
                        .help("Auto 1–99% across all channels (A)")
                    Button("Smart") { model.smartBrightnessAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.smartAutoLevelAll > 0))
                        .help("Toggle Smart Brightness on/off (⇧A)")
                    Button("Full") { model.toggleFullWindowAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isFullWindowAll))
                        .help("Toggle Full data range on/off (⇧F)")
                    Button { model.toggleContrastLock() } label: {
                        Image(systemName: model.isContrastLocked ? "lock.fill" : "lock.open")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isContrastLocked))
                    .help(model.isContrastLocked ? "Contrast locked across FOVs (⌘K)" : "Lock B/W, γ & LUT across FOVs (⌘K)")
                }
                Spacer(minLength: 2)
                Button { model.toggleClipOverlay() } label: {
                    Label("Clip", systemImage: "exclamationmark.square")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showClipOverlay))
                .help("HiLo clipping & 65535 saturation overlay (C)")
                Button { model.resetDisplayAll() } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Reset all channels to visible, 1–99%, γ 1.00, Tint LUT")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Darkroom.sidebar.opacity(0.97))
        .overlay(alignment: .top) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
        .overlay(alignment: .bottom) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
    }
}

// MARK: - Label mask card

private struct LabelMaskCard: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Segmentation Label Mask")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text(verbatim: "\(Fmt.grouped(bundle.maskCellCount)) labelled objects · background = 0")
                .font(Darkroom.mono)
                .foregroundStyle(Darkroom.secondary)
            Text("Each object gets a stable vivid colour with a bright 1-px border. Hover to read #ID; open Masks Manager (⇧⌘M) to extract stats.")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button { model.toggleMaskManager() } label: {
                    Label("Masks Manager", systemImage: "circle.hexagongrid")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true, active: model.showMaskManager))
                .help("Open Multi-Layer Masks & Bulk Object Stats Manager (⇧⌘M)")

                Button { model.toggleROIManager() } label: {
                    Label("ROI Manager", systemImage: "selection.pin.in.out")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showROIManager))
                .help("Open ImageJ-compatible ROI Manager (⇧⌘R)")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }
}

// MARK: - Compact Channel Row (~52 pt — fits 8–12 channels at once!)

private struct CompactChannelRow: View {
    let model: AppModel
    let index: Int
    let channel: LoadedChannel
    let onExpand: () -> Void

    private var d: ChannelDisplaySettings { channel.display }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Keycap(text: "\(index + 1)")
                Text(channel.label)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(channel.plane.url.lastPathComponent)
                if channel.stats.hasClipWarning && model.bundle?.isStandardRGB != true {
                    Circle().fill(Darkroom.amber).frame(width: 6, height: 6)
                        .help("\(Fmt.grouped(channel.stats.clippedHighCount)) saturated pixels at 65535")
                }
                Spacer(minLength: 2)
                ColorLUTChip(
                    channelTitle: channel.label,
                    tint: d.tint,
                    lut: d.lut,
                    customLUTName: d.customLUTName,
                    customLUTPath: d.customLUTPath,
                    installedFijiLUTs: model.installedFijiLUTs,
                    compact: true,
                    onPickTint: { model.setTint(index, $0) },
                    onPickLUT: { model.setLUT(index, $0) },
                    onPickFijiLUT: { model.setCustomLUT(index, lut: $0) },
                    onImportLUT: { model.presentImportLUTPanel(channelIndex: index) },
                    onApplyAllLUT: { model.applyChannelLUTToAll(fromIndex: index) },
                    onReloadLUTs: { model.refreshInstalledFijiLUTs() }
                )
                Button { model.toggleVisibility(index) } label: {
                    Image(systemName: d.isVisible ? "eye" : "eye.slash").frame(width: 14)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                if (model.bundle?.channels.count ?? 0) > 1 {
                    Button("S") { model.solo(index) }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSoloed(index)))
                }
                Button(action: onExpand) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 14, height: 18)
                }
                .buttonStyle(.plain)
                .help("Expand full histogram & γ controls for \(channel.label)")
            }

            HStack(spacing: 6) {
                HistogramControlView(
                    adaptiveBins: channel.stats.adaptiveBins,
                    adaptiveLinearBins: channel.stats.adaptiveLinearBins,
                    adaptiveMin: channel.stats.adaptiveDomainMin,
                    adaptiveMax: channel.stats.adaptiveDomainMax,
                    fullBins: channel.stats.displayBins,
                    fullLinearBins: channel.stats.displayLinearBins,
                    useFullAxis: model.usesFullAxis(channel),
                    hasDetachedZeroPadding: channel.stats.hasDetachedZeroPadding,
                    tint: d.tint.color,
                    black: d.blackPoint,
                    white: d.whitePoint,
                    gamma: d.gamma,
                    p01: channel.stats.p01,
                    p99: channel.stats.p99,
                    compact: true
                ) { black, white in
                    model.setWindow(index, black: black, white: white)
                }
                Text(verbatim: "\(Fmt.grouped(d.blackPoint))–\(Fmt.grouped(d.whitePoint))")
                    .font(.system(size: 9, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()
                Button {
                    model.smartBrightness(channel: index)
                } label: {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 8.5))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.smartAutoLevel(channel: index) > 0))
                .help("Toggle Smart Brightness on \(channel.label)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.card))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(d.isVisible ? d.tint.color : Color.clear)
                .frame(width: 3)
                .padding(.vertical, 4)
        }
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
        .opacity(d.isVisible ? 1 : 0.52)
    }
}

// MARK: - Detailed Channel Card (~168 pt — down 45% from 309 pt!)

private struct ChannelCard: View {
    let model: AppModel
    let index: Int
    let channel: LoadedChannel
    var onCollapseToCompact: (() -> Void)? = nil

    private var d: ChannelDisplaySettings { channel.display }
    private var useFullAxis: Bool { model.usesFullAxis(channel) }
    @ViewState private var isEditingWindow = false
    @ViewState private var blackText = ""
    @ViewState private var whiteText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Keycap(text: "\(index + 1)")
                Text(channel.label)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(channel.plane.url.lastPathComponent)
                Spacer(minLength: 2)
                if channel.stats.hasClipWarning && model.bundle?.isStandardRGB != true {
                    ClipPill(count: channel.stats.clippedHighCount)
                }
                ColorLUTChip(
                    channelTitle: channel.label,
                    tint: d.tint,
                    lut: d.lut,
                    customLUTName: d.customLUTName,
                    customLUTPath: d.customLUTPath,
                    installedFijiLUTs: model.installedFijiLUTs,
                    compact: false,
                    onPickTint: { model.setTint(index, $0) },
                    onPickLUT: { model.setLUT(index, $0) },
                    onPickFijiLUT: { model.setCustomLUT(index, lut: $0) },
                    onImportLUT: { model.presentImportLUTPanel(channelIndex: index) },
                    onApplyAllLUT: { model.applyChannelLUTToAll(fromIndex: index) },
                    onReloadLUTs: { model.refreshInstalledFijiLUTs() }
                )
                Button { model.toggleVisibility(index) } label: {
                    Image(systemName: d.isVisible ? "eye" : "eye.slash").frame(width: 14)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Toggle channel (\(index + 1))")
                if (model.bundle?.channels.count ?? 0) > 1 {
                    Button("S") { model.solo(index) }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSoloed(index)))
                        .help("Solo channel (⌥\(index + 1))")
                }
                if let onCollapseToCompact {
                    Button(action: onCollapseToCompact) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 14, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Collapse back to compact row")
                }
            }

            HistogramControlView(
                adaptiveBins: channel.stats.adaptiveBins,
                adaptiveLinearBins: channel.stats.adaptiveLinearBins,
                adaptiveMin: channel.stats.adaptiveDomainMin,
                adaptiveMax: channel.stats.adaptiveDomainMax,
                fullBins: channel.stats.displayBins,
                fullLinearBins: channel.stats.displayLinearBins,
                useFullAxis: useFullAxis,
                hasDetachedZeroPadding: channel.stats.hasDetachedZeroPadding,
                tint: d.tint.color,
                black: d.blackPoint,
                white: d.whitePoint,
                gamma: d.gamma,
                p01: channel.stats.p01,
                p99: channel.stats.p99
            ) { black, white in
                model.setWindow(index, black: black, white: white)
            }

            HStack(spacing: 6) {
                if isEditingWindow {
                    windowEditor
                } else {
                    Text("\(Fmt.grouped(d.blackPoint)) — \(Fmt.grouped(d.whitePoint))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { beginEditing() }
                        .help("Double-click to type exact uint16 black / white values · p01–p99: \(Fmt.grouped(channel.stats.p01))–\(Fmt.grouped(channel.stats.p99))")
                }
                Spacer(minLength: 4)
                Text(verbatim: "med \(Fmt.grouped(channel.stats.median)) · max \(Fmt.grouped(channel.stats.maxValue))")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
            }
            .monospacedDigit()

            HStack(spacing: 6) {
                Text("γ")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Slider(
                    value: Binding(get: { Double(d.gamma) }, set: { model.setGamma(index, Float($0)) }),
                    in: 0.25...3.0
                )
                .controlSize(.mini)
                Text(String(format: "%.2f", d.gamma))
                    .font(.system(size: 10, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 28, alignment: .trailing)
                    .onTapGesture(count: 2) { model.setGamma(index, 1.0) }
                    .help("Double-click to reset γ to 1.00")
                Button("Log") { model.applyPreset(.log, channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPresetActive(.log, channel: index)))
                    .help("Toggle log-like γ 0.45 ↔ 1.00")
            }

            HStack(spacing: 4) {
                Button("1–99%") { model.applyPreset(.p1to99, channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPresetActive(.p1to99, channel: index)))
                Button("Smart") { model.smartBrightness(channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.smartAutoLevel(channel: index) > 0))
                Button("Full") { model.applyPreset(.full, channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPresetActive(.full, channel: index)))
                if model.bundle?.isStandardRGB == true {
                    Button("Linear") { model.resetLinear(index) }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                Spacer(minLength: 4)
                Button {
                    model.toggleFullAxis(channel)
                } label: {
                    Text(useFullAxis ? "16-bit" : "Data")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: useFullAxis))
                .help(useFullAxis
                      ? "Histogram axis: full 0–65,535. Click for data-adaptive axis."
                      : "Histogram axis: data-adaptive (\(Fmt.grouped(channel.stats.adaptiveDomainMin))–\(Fmt.grouped(channel.stats.adaptiveDomainMax))). Click for full 16-bit axis.")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(d.isVisible ? d.tint.color : Color.clear)
                .frame(width: 3)
                .padding(.vertical, 5)
        }
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
        .opacity(d.isVisible ? 1 : 0.55)
        .onChange(of: d.blackPoint) { _, _ in if isEditingWindow { isEditingWindow = false } }
        .onChange(of: d.whitePoint) { _, _ in if isEditingWindow { isEditingWindow = false } }
    }

    private func beginEditing() {
        blackText = String(d.blackPoint)
        whiteText = String(d.whitePoint)
        isEditingWindow = true
    }

    private func commitEditing() {
        let digits = { (s: String) in s.filter(\.isNumber) }
        if let lo = Int(digits(blackText)), let hi = Int(digits(whiteText)) {
            let black = UInt16(clamping: lo)
            let white = UInt16(clamping: hi)
            model.setWindow(index, black: min(black, white), white: max(black, white))
        }
        isEditingWindow = false
    }

    private var windowEditor: some View {
        HStack(spacing: 4) {
            field($blackText, prompt: "black")
            Text("—").foregroundStyle(Darkroom.tertiary)
            field($whiteText, prompt: "white")
            Button { commitEditing() } label: { Image(systemName: "checkmark") }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Apply (Return)")
        }
        .onExitCommand { isEditingWindow = false }
    }

    private func field(_ text: Binding<String>, prompt: String) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain)
            .font(Darkroom.mono)
            .multilineTextAlignment(.trailing)
            .frame(width: 54)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.22)))
            .onSubmit { commitEditing() }
    }
}

private struct Keycap: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(Darkroom.text)
            .frame(width: 18, height: 18)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.16)))
    }
}

private struct ClipPill: View {
    let count: Int

    var body: some View {
        Text("CLIP")
            .font(.system(size: 8, weight: .bold, design: .monospaced))
            .padding(.horizontal, 4.5).padding(.vertical, 1.5)
            .foregroundStyle(Darkroom.amber)
            .background(Capsule().fill(Darkroom.amber.opacity(0.16)))
            .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.4)))
            .help(count > 0 ? "\(Fmt.grouped(count)) pixels are saturated at 65535" : "White point is at the 65535 ceiling")
    }
}

// MARK: - 4. Actionable Sidebar Footer Bar (Shortcuts ? · Settings ⌘, · Undo)

private struct SidebarFooterBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Button {
                model.openShortcuts()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "keyboard").font(.system(size: 10))
                    Text("Shortcuts").font(.system(size: 10, weight: .medium))
                    Text("?").font(.system(size: 9, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 4).padding(.vertical, 0.5)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.10)))
                }
                .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(.plain)
            .help("Open Keyboard Shortcuts & Gestures viewer (? or ⌘/)")

            Spacer(minLength: 4)

            if model.canUndo {
                Button { model.performUndo() } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 10))
                        .foregroundStyle(Darkroom.secondary)
                }
                .buttonStyle(.plain)
                .help("Undo \(model.undoActionName ?? "") (⌘Z)")
            }

            Button {
                model.presentSaveProjectPanel()
            } label: {
                Image(systemName: "tray.and.arrow.down").font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(.plain)
            .help("Save Multimodal Workspace (.fgproject with ROIs, Masks & optional 16-bit data) (⌃⌘S)")

            Button {
                model.openPreferences()
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "gearshape").font(.system(size: 10))
                    Text("Settings").font(.system(size: 10, weight: .medium))
                }
                .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(.plain)
            .help("Open Fieldglass Settings (⌘,)")
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Darkroom.sidebar)
    }
}
