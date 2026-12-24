import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Analysis Studio (Unified Scope + Live 16-bit Histogram GPU Thresholding + Auto-Live 2D Colocalization)

enum AnalysisStudioTab: String, CaseIterable, Identifiable {
    case threshold = "Threshold & Particles"
    case colocalization = "2D Colocalization"
    var id: String { rawValue }
}

struct AnalysisToolsView: View {
    let model: AppModel
    @ViewState private var minParticleAreaPx: Int = 8
    @ViewState private var colocChannelA: Int = 0
    @ViewState private var colocChannelB: Int = 1
    @ViewState private var colocUsePartnerB = false
    @ViewState private var didInitColocDefaults = false
    @ViewState private var showROIScopePopover = false

    var body: some View {
        VStack(spacing: 0) {
            topTabBar
            Divider().overlay(Darkroom.hairline)
            if model.bundle == nil {
                VStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg.rectangle")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No image loaded")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Open a fluorescence stack or TIFF image to run GPU Thresholding, Particle Counting, or 2D Colocalization.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                unifiedScopeBar
                Divider().overlay(Darkroom.hairline)
                if model.analysisStudioTab == .threshold {
                    thresholdPane
                } else {
                    colocalizationPane
                }
            }
        }
        .frame(minWidth: 860, maxWidth: .infinity, minHeight: 580, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .onAppear {
            initializeSmartColocChannelsIfNeeded()
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            }
        }
        .onChange(of: model.analysisStudioTab) { _, tab in
            if tab == .colocalization {
                initializeSmartColocChannelsIfNeeded()
                recomputeColocalization()
            }
        }
        .onChange(of: model.analysisScope) { _, _ in
            invalidateThresholdCache()
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            }
        }
        .onChange(of: model.textureGeneration) { _, _ in
            invalidateThresholdCache()
            if colocUsePartnerB && (model.compareBundle?.channels.isEmpty ?? true) {
                colocUsePartnerB = false
            }
            if let b = model.bundle, !b.channels.isEmpty {
                if colocChannelA >= b.channels.count { colocChannelA = 0 }
                if !colocUsePartnerB && colocChannelB >= b.channels.count {
                    colocChannelB = min(1, b.channels.count - 1)
                }
            }
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            }
        }
        .onChange(of: model.showRaw) { _, _ in
            invalidateThresholdCache()
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            }
        }
        .onChange(of: model.compareGeneration) { _, _ in
            if colocUsePartnerB {
                let pCount = model.compareBundle?.channels.count ?? 0
                if pCount == 0 {
                    colocUsePartnerB = false
                    colocChannelB = min(1, max(0, (model.bundle?.channels.count ?? 1) - 1))
                } else if colocChannelB >= pCount {
                    colocChannelB = 0
                }
            }
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            }
        }
        .onChange(of: model.thresholdChannelIndex) { _, _ in
            invalidateThresholdCache()
        }
        .onChange(of: model.managedROIs.count) { _, _ in
            invalidateThresholdCache()
            if case .roi(let id) = model.analysisScope,
               !model.managedROIs.contains(where: { $0.id == id }) {
                model.setAnalysisScope(.fullImage)
            }
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            }
        }
        .onChange(of: model.spotROIRect) { _, _ in
            invalidateThresholdCache()
            if model.analysisScope == .quickCrop && model.spotROIRect == nil {
                model.setAnalysisScope(.fullImage)
            }
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            }
        }
    }

    private func invalidateThresholdCache() {
        model.lastParticleSummary = nil
        model.thresholdPrefixCache = nil
        model.activeAutoThresholdMethod = nil
    }

    private func initializeSmartColocChannelsIfNeeded() {
        guard !didInitColocDefaults, let b = model.bundle else { return }
        didInitColocDefaults = true
        colocChannelA = 0
        if b.channels.count >= 2 {
            colocUsePartnerB = false
            colocChannelB = 1
        } else if let p = model.compareBundle, !p.channels.isEmpty {
            // Single-channel primary + partner loaded -> default cleanly to Primary Ch 1 vs Partner Ch 1!
            colocUsePartnerB = true
            colocChannelB = 0
        } else {
            colocUsePartnerB = false
            colocChannelB = 0
        }
    }

    private func recomputeColocalization() {
        guard let b = model.bundle, !b.channels.isEmpty else { return }
        let hasPartner = !(model.compareBundle?.channels.isEmpty ?? true)
        guard b.channels.count >= 2 || hasPartner else {
            model.lastColocalization = nil
            return
        }
        let safeA = min(colocChannelA, b.channels.count - 1)
        let maxB = colocUsePartnerB ? max(0, (model.compareBundle?.channels.count ?? 1) - 1) : max(0, b.channels.count - 1)
        let safeB = min(colocChannelB, maxB)
        model.runColocalization(channelA: safeA, channelB: safeB, usePartnerB: colocUsePartnerB, roiID: nil)
    }

    // MARK: Header & Unified Analysis Scope Bar

    private var topTabBar: some View {
        let isPinned = model.isSubwindowFloating(.analysisStudio)
        return HStack(spacing: 7) {
            Image(systemName: "waveform.path.ecg.rectangle")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
            Text("Analysis Studio")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)

            HStack(spacing: 4) {
                ForEach(AnalysisStudioTab.allCases) { tab in
                    Button(tab.rawValue) { model.analysisStudioTab = tab }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.analysisStudioTab == tab))
                }
            }

            Spacer(minLength: 4)

            Button {
                model.openCellposeForActiveRegion(restrictToROI: model.analysisScope != .fullImage)
            } label: {
                Label("Cellpose…", systemImage: "brain.head.profile")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Run Cellpose neural segmentation on this image or active ROI (⌥⌘C)")

            Button {
                model.openMaskManager()
            } label: {
                Label("Masks…", systemImage: "circle.hexagongrid")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMaskManager))
            .help("Open Multi-Layer Masks & Bulk Object Stats Manager (⇧⌘M)")

            Button {
                model.togglePixelMatrix()
            } label: {
                Label("9×9 Matrix", systemImage: "grid")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showPixelMatrix))
            .help("Toggle floating 9×9 raw uint16 pixel matrix around cursor on canvas")

            Button {
                model.toggleSubwindowFloating(.analysisStudio)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .help(isPinned ? "Pinned above canvas (always visible while inspecting image)" : "Pin Analysis Studio above canvas")

            Button("Done") {
                model.closeSubwindow(.analysisStudio)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .keyboardShortcut(.cancelAction)
            .help("Close Analysis Studio (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private var unifiedScopeBar: some View {
        let hasCrop = (model.spotROIRect?.width ?? 0) >= AppModel.minROISizePx
        return HStack(spacing: 8) {
            Text("ANALYSIS SCOPE")
                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                .tracking(0.6)
                .foregroundStyle(Darkroom.tertiary)

            Button("Full Image") {
                model.setAnalysisScope(.fullImage)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.analysisScope == .fullImage))

            if hasCrop {
                Button("Active Crop") {
                    model.setAnalysisScope(.quickCrop)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.analysisScope == .quickCrop))
            }

            if !model.managedROIs.isEmpty {
                let isROIScope: Bool = {
                    if case .roi = model.analysisScope { return true }
                    return false
                }()
                Button {
                    showROIScopePopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "selection.pin.in.out").font(.system(size: 9.5))
                        Text(verbatim: isROIScope ? model.analysisScopeDisplayLabel : "Pick ROI (\(model.managedROIs.count))")
                            .font(.system(size: 10.5, weight: .semibold))
                        Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isROIScope || showROIScopePopover))
                .popover(isPresented: $showROIScopePopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("ANALYSIS ROI SCOPE")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .tracking(0.6)
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.bottom, 2)
                        ScrollView {
                            VStack(alignment: .leading, spacing: 3) {
                                ForEach(model.managedROIs) { roi in
                                    let isSelected: Bool = {
                                        if case .roi(let cur) = model.analysisScope { return cur == roi.id }
                                        return false
                                    }()
                                    Button {
                                        model.setAnalysisScope(.roi(roi.id))
                                        showROIScopePopover = false
                                    } label: {
                                        HStack(spacing: 6) {
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                .font(.system(size: 10))
                                                .foregroundStyle(isSelected ? WorkbenchPalette.emerald : Darkroom.tertiary)
                                            Text(verbatim: roi.name)
                                                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                                .foregroundStyle(Darkroom.text)
                                                .lineLimit(1)
                                            Spacer(minLength: 8)
                                            Text(verbatim: roi.type.displayName)
                                                .font(.system(size: 9.5, design: .monospaced))
                                                .foregroundStyle(Darkroom.tertiary)
                                        }
                                        .padding(.horizontal, 7).padding(.vertical, 4)
                                        .background(RoundedRectangle(cornerRadius: 5).fill(isSelected ? Color.white.opacity(0.10) : Color.clear))
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxHeight: 220)
                    }
                    .padding(10)
                    .frame(width: 240)
                    .background(Darkroom.card)
                }
            }

            Spacer()

            Text(verbatim: model.analysisScope == .fullImage
                 ? "GPU Threshold, Particles & Coloc run on entire image"
                 : "Scoped to \(model.analysisScopeDisplayLabel) (GPU overlay clipped to region)")
                .font(.system(size: 10))
                .foregroundStyle(model.analysisScope == .fullImage ? Darkroom.tertiary : WorkbenchPalette.emerald)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.45))
    }

    // MARK: Tab 1 — Live 16-bit Histogram GPU Interactive Thresholding & Connected-Component Particles

    private var thresholdPane: some View {
        let channels = model.bundle?.channels ?? []
        let safeIdx = channels.indices.contains(model.thresholdChannelIndex) ? model.thresholdChannelIndex : 0
        let activeCh = channels.indices.contains(safeIdx) ? channels[safeIdx] : nil
        let domainMin = Double(activeCh?.stats.adaptiveDomainMin ?? 0)
        let domainMax = Double(max(Int(activeCh?.stats.maxValue ?? 65535), Int(activeCh?.stats.adaptiveDomainMax ?? 1000) + 1))
        let cov = model.liveThresholdCoverage()

        return HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    // Live GPU Overlay toggle + channel selector
                    HStack(spacing: 8) {
                        Button {
                            model.toggleThresholdOverlay()
                        } label: {
                            Label(model.thresholdEnabled ? "GPU Overlay ON" : "Enable GPU Overlay",
                                  systemImage: model.thresholdEnabled ? "eye.fill" : "eye")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: !model.thresholdEnabled, active: model.thresholdEnabled))

                        Picker("Channel", selection: Binding(
                            get: { model.thresholdChannelIndex },
                            set: {
                                model.thresholdChannelIndex = $0
                                model.thresholdPrefixCache = nil
                                model.requestRedraw()
                            }
                        )) {
                            ForEach(channels) { ch in
                                Text(verbatim: "Ch \(ch.index + 1) · \(ch.label)").tag(ch.index)
                            }
                        }
                        .pickerStyle(.menu)
                        .frame(maxWidth: 205)
                    }

                    // Overlay visual style & opacity
                    HStack(spacing: 6) {
                        Text("Style").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Darkroom.secondary)
                        ForEach([(0, "Red Fill"), (1, "Over/Under"), (2, "Cyan Outline")], id: \.0) { code, title in
                            Button(title) {
                                model.thresholdOverlayMode = code
                                model.requestRedraw()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.thresholdOverlayMode == code))
                        }
                        Spacer()
                        Text(verbatim: "\(Int((model.thresholdOpacity * 100).rounded()))%")
                            .font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                    }

                    HStack(spacing: 8) {
                        Text("Opacity").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                        Slider(value: Binding(
                            get: { Double(model.thresholdOpacity) },
                            set: { model.thresholdOpacity = Float($0); model.requestRedraw() }
                        ), in: 0.1...0.95)
                        .controlSize(.mini)
                    }

                    // Live 16-bit Channel Histogram with Shaded Threshold Band + Auto-Threshold Method Pills
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("AUTO-THRESHOLD (16-BIT)")
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .foregroundStyle(Darkroom.secondary)
                            Spacer()
                            Text(verbatim: model.activeAutoThresholdMethod?.rawValue ?? "Manual")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .foregroundStyle(model.activeAutoThresholdMethod != nil ? WorkbenchPalette.emerald : Darkroom.amber)
                                .background(Capsule().fill((model.activeAutoThresholdMethod != nil ? WorkbenchPalette.emerald : Darkroom.amber).opacity(0.15)))
                        }

                        HStack(spacing: 4) {
                            ForEach(AutoThresholdMethod.allCases) { method in
                                Button(method.rawValue) {
                                    model.applyAutoThreshold(method)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeAutoThresholdMethod == method))
                                .help(method.summary)
                            }
                        }

                        if let stats = activeCh?.stats {
                            ThresholdHistogramView(
                                stats: stats,
                                lower: model.thresholdLower,
                                upper: model.thresholdUpper,
                                overlayMode: model.thresholdOverlayMode,
                                onDragRange: { lo, hi in model.setManualThreshold(lower: lo, upper: hi) }
                            )
                            .frame(height: 82)
                        }

                        // Instant O(1) live coverage readout as you drag!
                        HStack(spacing: 10) {
                            Text(verbatim: String(format: "Live Area: %.2f%%", cov.percent))
                                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                            Text(verbatim: "(\(Fmt.grouped(cov.foreground)) / \(Fmt.grouped(cov.total)) px)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                            Spacer()
                        }

                        // Fine lower/upper uint16 sliders
                        HStack {
                            Text("Lower").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                            Spacer()
                            Text(verbatim: Fmt.grouped(model.thresholdLower)).font(Darkroom.mono).foregroundStyle(Darkroom.text)
                        }
                        Slider(value: Binding(
                            get: { Double(model.thresholdLower) },
                            set: {
                                let lo = UInt16(clamping: Int($0.rounded()))
                                model.setManualThreshold(lower: lo, upper: max(lo, model.thresholdUpper))
                            }
                        ), in: domainMin...max(domainMin + 1, domainMax))
                        .controlSize(.mini)

                        HStack {
                            Text("Upper").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                            Spacer()
                            Text(verbatim: Fmt.grouped(model.thresholdUpper)).font(Darkroom.mono).foregroundStyle(Darkroom.text)
                        }
                        Slider(value: Binding(
                            get: { Double(model.thresholdUpper) },
                            set: {
                                let hi = UInt16(clamping: Int($0.rounded()))
                                model.setManualThreshold(lower: min(hi, model.thresholdLower), upper: hi)
                            }
                        ), in: domainMin...max(domainMax, 65535))
                        .controlSize(.mini)
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))

                    // Particle analysis controls
                    HStack(spacing: 8) {
                        Text("Min Size").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                        Stepper(value: $minParticleAreaPx, in: 1...5000, step: 2) {
                            Text(verbatim: "\(minParticleAreaPx) px").font(Darkroom.mono)
                        }
                        Spacer()
                        Button {
                            model.runParticleAnalysis(minAreaPx: minParticleAreaPx)
                        } label: {
                            Label("Count Particles", systemImage: "sparkle.magnifyingglass")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    }

                    if let s = model.lastParticleSummary, !s.particles.isEmpty {
                        HStack(spacing: 6) {
                            Button {
                                model.addDetectedParticlesToROIManager()
                            } label: {
                                Label("Add \(min(200, s.particles.count)) to ROIs", systemImage: "plus.rectangle.on.rectangle")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            Button {
                                model.convertThresholdToMaskOverlay(minAreaPx: minParticleAreaPx)
                            } label: {
                                Label("Make Cell Mask", systemImage: "hexagon.fill")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                            .help("Convert these connected threshold objects directly into a live interactive Segmentation Mask overlay on canvas (zero Python needed!)")
                        }
                    }
                }
                .padding(14)
            }
            .frame(width: 420)

            Divider().overlay(Darkroom.hairline)

            // Right side: Live Coverage + Particle summary & clickable object list
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("PARTICLE SUMMARY")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer()
                    if let s = model.lastParticleSummary, !s.particles.isEmpty {
                        HStack(spacing: 5) {
                            Button {
                                var lines = ["ID\tArea_px\tArea_um2\tMean_uint16\tCentroid_X\tCentroid_Y\tBBox_X\tBBox_Y\tBBox_W\tBBox_H"]
                                for p in s.particles {
                                    let um = p.areaUm2.map { String(format: "%.4f", $0) } ?? ""
                                    lines.append(String(format: "%d\t%d\t%@\t%.2f\t%.2f\t%.2f\t%.0f\t%.0f\t%.0f\t%.0f",
                                                        p.id, p.pixelCount, um, p.meanIntensity,
                                                        p.centroid.x, p.centroid.y,
                                                        p.bounds.minX, p.bounds.minY, p.bounds.width, p.bounds.height))
                                }
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(lines.joined(separator: "\n") + "\n", forType: .string)
                                model.flashStatus("Copied \(Fmt.grouped(s.particles.count)) particles (TSV) to clipboard")
                            } label: {
                                Label("Copy TSV", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Copy all detected particles as TSV (paste into Excel / Prism / R)")

                            Button {
                                exportParticlesCSV(s)
                            } label: {
                                Label("Export CSV…", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Save all detected particles to a CSV file")
                        }
                    }
                }

                HStack(spacing: 8) {
                    metricCard("Live % Area", value: String(format: "%.2f%%", cov.percent), accent: Color(red: 0.14, green: 0.92, blue: 1.0))
                    metricCard("Particles", value: model.lastParticleSummary.map { Fmt.grouped($0.particleCount) } ?? "—", accent: WorkbenchPalette.emerald)
                    let meanStr: String = {
                        guard let s = model.lastParticleSummary else { return "—" }
                        return s.meanParticleAreaUm2.map { String(format: "%.2f µm²", $0) } ?? String(format: "%.1f px", s.meanParticleAreaPx)
                    }()
                    metricCard("Mean Size", value: meanStr, accent: Darkroom.amber)
                }

                if let s = model.lastParticleSummary {
                    Text(verbatim: "Click any detected object to zoom its centroid on the canvas:")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(s.particles.prefix(150)) { p in
                                HStack(spacing: 8) {
                                    Text(verbatim: "#\(p.id)").font(Darkroom.mono).foregroundStyle(Darkroom.tertiary).frame(width: 40, alignment: .leading)
                                    Text(verbatim: p.areaUm2.map { String(format: "%.2f µm²", $0) } ?? "\(p.pixelCount) px")
                                        .font(Darkroom.mono).foregroundStyle(Darkroom.text).frame(width: 78, alignment: .trailing)
                                    Text(verbatim: String(format: "mean %.0f", p.meanIntensity))
                                        .font(Darkroom.mono).foregroundStyle(Darkroom.secondary).frame(width: 78, alignment: .trailing)
                                    Text(verbatim: String(format: "(%.0f, %.0f)", p.centroid.x, p.centroid.y))
                                        .font(Darkroom.mono).foregroundStyle(Darkroom.tertiary)
                                    Spacer()
                                }
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.card))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    model.focus(onImage: p.centroid, atScale: max(model.scale, 4.0))
                                }
                            }
                        }
                    }
                } else {
                    Text("Pick an Auto-Threshold method (Otsu, Triangle, Yen, Li, Moments) or drag the histogram range — then click Count Particles to segment & inspect individual objects.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.top, 16)
                    Spacer()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }

    // MARK: Tab 2 — Auto-Live 2D Colocalization & Cytofluorogram

    private var colocalizationPane: some View {
        let channels = model.bundle?.channels ?? []
        let partnerChannels = model.compareBundle?.channels ?? []

        return Group {
            if channels.count < 2 && partnerChannels.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "circle.lefthalf.filled.righthalf.striped.horizontal")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("2D Colocalization requires at least 2 channels")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text("This image has only 1 channel (comparing a channel against itself always produces r = 1.000). Open a multi-channel stack, load sibling wavelength channels (⌘L), or load a Partner Image (⌘D) for cross-modality colocalization.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)
                    HStack(spacing: 8) {
                        Button {
                            model.presentComparePartnerPanel()
                        } label: {
                            Label("Load Partner Image… (⌘D)", systemImage: "doc.badge.plus")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            Text("CHANNELS & SCOPE")
                                .font(.system(size: 9.5, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .foregroundStyle(Darkroom.tertiary)
                            Spacer()
                            Button {
                                recomputeColocalization()
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(channels.isEmpty)
                            .help("Recompute 2D colocalization for current Z/T slice, raw toggle, and scope")
                        }

                        HStack(spacing: 8) {
                            Text("X-Axis (A)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Darkroom.secondary).frame(width: 68, alignment: .leading)
                            Picker("", selection: $colocChannelA) {
                                ForEach(channels) { ch in
                                    Text(verbatim: "Ch \(ch.index + 1) · \(ch.label)").tag(ch.index)
                                }
                            }
                            .labelsHidden()
                            .onChange(of: colocChannelA) { _, _ in recomputeColocalization() }
                        }

                        HStack(spacing: 8) {
                            Text("Y-Axis (B)").font(.system(size: 10.5, weight: .semibold)).foregroundStyle(Darkroom.secondary).frame(width: 68, alignment: .leading)
                            Picker("", selection: $colocChannelB) {
                                if colocUsePartnerB && !partnerChannels.isEmpty {
                                    ForEach(partnerChannels) { ch in
                                        Text(verbatim: "Partner \(ch.index + 1) · \(ch.label)").tag(ch.index)
                                    }
                                } else {
                                    ForEach(channels) { ch in
                                        Text(verbatim: "Ch \(ch.index + 1) · \(ch.label)").tag(ch.index)
                                    }
                                }
                            }
                            .labelsHidden()
                            .onChange(of: colocChannelB) { _, _ in recomputeColocalization() }
                        }

                        if !partnerChannels.isEmpty {
                            Toggle("Use Partner / Confocal channel for Y-Axis (Cross-Modality)", isOn: $colocUsePartnerB)
                                .toggleStyle(.checkbox)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                                .onChange(of: colocUsePartnerB) { _, _ in
                                    colocChannelB = 0
                                    recomputeColocalization()
                                }
                        }

                        if let r = model.lastColocalization {
                            let interp = colocalizationInterpretation(r)
                            HStack(spacing: 6) {
                                Circle().fill(interp.color).frame(width: 7, height: 7)
                                Text(verbatim: interp.text)
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(interp.color)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                Spacer(minLength: 4)
                                Button("Copy TSV") {
                                    let tsv = "Scope\tChA\tChB\tPixels\tPearson_r\tPearson_thr\tManders_M1\tManders_M2\tLi_ICQ\tCostes_tA\tCostes_tB\n" +
                                        String(format: "%@\t%@\t%@\t%d\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%u\t%u\n",
                                               model.analysisScopeDisplayLabel, r.channelALabel, r.channelBLabel, r.pixelCount,
                                               r.pearsonR, r.pearsonAboveThreshold, r.mandersM1, r.mandersM2, r.liICQ, r.thresholdA, r.thresholdB)
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(tsv, forType: .string)
                                    model.flashStatus("Copied colocalization metrics (TSV)")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))

                                Button("CSV…") {
                                    exportColocalizationCSV(r)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Save colocalization metrics to a CSV file")
                            }
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 7).fill(interp.color.opacity(0.11)))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(interp.color.opacity(0.35)))

                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                                metricCard("Pearson r", value: String(format: "%.3f", r.pearsonR), accent: WorkbenchPalette.emerald)
                                metricCard("Pearson (>Costes)", value: String(format: "%.3f", r.pearsonAboveThreshold), accent: Color(red: 0.14, green: 0.92, blue: 1.0))
                                metricCard("Manders M1 (A in B)", value: String(format: "%.3f", r.mandersM1), accent: Darkroom.amber)
                                metricCard("Manders M2 (B in A)", value: String(format: "%.3f", r.mandersM2), accent: Color(red: 0.98, green: 0.42, blue: 0.78))
                                metricCard("Li's ICQ", value: String(format: "%+.3f", r.liICQ), accent: Color(red: 0.64, green: 0.56, blue: 1.0))
                                metricCard("Costes tA / tB", value: "\(r.thresholdA) / \(r.thresholdB)", accent: Darkroom.secondary)
                            }

                            Text(verbatim: "Sampled \(Fmt.grouped(r.pixelCount)) px · Scope: \(model.analysisScopeDisplayLabel)")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        Spacer()
                    }
                    .padding(14)
                    .frame(width: 410)

                    Divider().overlay(Darkroom.hairline)

                    // Right side: Live 2D Cytofluorogram Canvas (with regression line + Costes crosshairs)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("2D CYTOFLUOROGRAM")
                                .font(.system(size: 10, weight: .bold, design: .rounded))
                                .tracking(0.6)
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                            Spacer()
                            HStack(spacing: 8) {
                                Text("— Regression").foregroundStyle(Darkroom.amber)
                                Text("┄ Costes Thr").foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                            }
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        }

                        if let r = model.lastColocalization {
                            CytofluorogramCanvas(result: r)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.black.opacity(0.68)))
                                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Darkroom.hairline))
                            HStack {
                                Text(verbatim: "X: \(r.channelALabel) [\(r.axisAMin)–\(r.axisAMax)]")
                                Spacer()
                                Text(verbatim: "Y: \(r.channelBLabel) [\(r.axisBMin)–\(r.axisBMax)]")
                            }
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                        } else {
                            Text("Open a multi-channel image or partner modality to compute live 2D colocalization.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Darkroom.tertiary)
                            Spacer()
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func colocalizationInterpretation(_ r: ColocalizationResult) -> (text: String, color: Color) {
        if r.pearsonR >= 0.70 { return ("Strong positive colocalization", WorkbenchPalette.emerald) }
        if r.pearsonR >= 0.35 { return ("Moderate positive overlap", Color(red: 0.14, green: 0.92, blue: 1.0)) }
        if r.pearsonR >= -0.15 { return ("Weak / independent distribution", Darkroom.amber) }
        return ("Mutually exclusive / segregated", Color(red: 0.98, green: 0.42, blue: 0.62))
    }

    private func csvEscape(_ raw: String) -> String {
        if raw.contains(",") || raw.contains("\"") || raw.contains("\n") {
            return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return raw
    }

    private func exportParticlesCSV(_ summary: ParticleAnalysisSummary) {
        let panel = NSSavePanel()
        panel.title = "Export Threshold Particles CSV"
        panel.allowedContentTypes = [.commaSeparatedText]
        let stem = model.bundle?.title.replacingOccurrences(of: " ", with: "_") ?? "fieldglass"
        panel.nameFieldStringValue = "\(stem)_particles.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var lines = ["ID,Area_px,Area_um2,Mean_uint16,Centroid_X,Centroid_Y,BBox_X,BBox_Y,BBox_W,BBox_H"]
        lines.reserveCapacity(summary.particles.count + 1)
        for p in summary.particles {
            let um = p.areaUm2.map { String(format: "%.4f", $0) } ?? ""
            lines.append(String(
                format: "%d,%d,%@,%.2f,%.2f,%.2f,%.0f,%.0f,%.0f,%.0f",
                p.id, p.pixelCount, um, p.meanIntensity,
                p.centroid.x, p.centroid.y,
                p.bounds.minX, p.bounds.minY, p.bounds.width, p.bounds.height
            ))
        }
        let csv = lines.joined(separator: "\n") + "\n"
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            model.flashStatus("Exported \(Fmt.grouped(summary.particles.count)) particles to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Failed to export CSV: \(error.localizedDescription)"
        }
    }

    private func exportColocalizationCSV(_ r: ColocalizationResult) {
        let panel = NSSavePanel()
        panel.title = "Export 2D Colocalization CSV"
        panel.allowedContentTypes = [.commaSeparatedText]
        let stem = model.bundle?.title.replacingOccurrences(of: " ", with: "_") ?? "fieldglass"
        panel.nameFieldStringValue = "\(stem)_colocalization.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let header = "Scope,ChA,ChB,Pixels,Pearson_r,Pearson_thr,Manders_M1,Manders_M2,Li_ICQ,Costes_tA,Costes_tB"
        let row = [
            csvEscape(model.analysisScopeDisplayLabel),
            csvEscape(r.channelALabel),
            csvEscape(r.channelBLabel),
            "\(r.pixelCount)",
            String(format: "%.4f", r.pearsonR),
            String(format: "%.4f", r.pearsonAboveThreshold),
            String(format: "%.4f", r.mandersM1),
            String(format: "%.4f", r.mandersM2),
            String(format: "%.4f", r.liICQ),
            "\(r.thresholdA)",
            "\(r.thresholdB)",
        ].joined(separator: ",")
        let csv = header + "\n" + row + "\n"
        do {
            try csv.write(to: url, atomically: true, encoding: .utf8)
            model.flashStatus("Exported colocalization metrics to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Failed to export CSV: \(error.localizedDescription)"
        }
    }

    private func metricCard(_ title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
            Text(verbatim: value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }
}

// MARK: - Live Interactive 16-bit Threshold Histogram (Fiji-Style Direct Dragging)

private struct ThresholdHistogramView: View {
    let stats: ChannelStats
    let lower: UInt16
    let upper: UInt16
    let overlayMode: Int
    let onDragRange: (UInt16, UInt16) -> Void
    @ViewState private var draggingLower: Bool? = nil

    var body: some View {
        let domLo = Double(stats.adaptiveDomainMin)
        let domHi = Double(max(Int(stats.adaptiveDomainMax), Int(stats.adaptiveDomainMin) + 1))
        let bins = stats.adaptiveBins
        let linBins = stats.adaptiveLinearBins
        let accent: Color = overlayMode == 2
            ? Color(red: 0.10, green: 0.94, blue: 0.96)
            : Color(red: 1.0, green: 0.28, blue: 0.28)

        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let loFrac = min(1.0, max(0.0, (Double(lower) - domLo) / (domHi - domLo)))
            let hiFrac = min(1.0, max(0.0, (Double(upper) - domLo) / (domHi - domLo)))
            let xLo = CGFloat(loFrac) * w
            let xHi = CGFloat(hiFrac) * w

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.45))

                Canvas { ctx, size in
                    let n = bins.count
                    guard n > 0 else { return }
                    let bw = size.width / CGFloat(n)
                    for i in 0..<n {
                        let x = CGFloat(i) * bw
                        let logH = CGFloat(bins[i]) * (size.height - 6)
                        if logH > 0.5 {
                            ctx.fill(Path(CGRect(x: x, y: size.height - logH, width: ceil(bw), height: logH)),
                                     with: .color(Color.white.opacity(0.14)))
                        }
                        let linH = CGFloat(i < linBins.count ? linBins[i] : 0) * (size.height - 6)
                        if linH > 0.5 {
                            let inside = (x >= xLo && x <= xHi)
                            ctx.fill(Path(CGRect(x: x, y: size.height - linH, width: ceil(bw), height: linH)),
                                     with: .color(inside ? accent.opacity(0.75) : Color.white.opacity(0.32)))
                        }
                    }

                    // Shaded active threshold region
                    if xHi > xLo {
                        ctx.fill(Path(CGRect(x: xLo, y: 0, width: xHi - xLo, height: size.height)),
                                 with: .color(accent.opacity(0.14)))
                    }
                    // Lower & Upper vertical markers
                    var loLine = Path(); loLine.move(to: CGPoint(x: xLo, y: 0)); loLine.addLine(to: CGPoint(x: xLo, y: size.height))
                    ctx.stroke(loLine, with: .color(accent), lineWidth: 1.8)
                    var hiLine = Path(); hiLine.move(to: CGPoint(x: xHi, y: 0)); hiLine.addLine(to: CGPoint(x: xHi, y: size.height))
                    ctx.stroke(hiLine, with: .color(Color.white.opacity(0.65)), lineWidth: 1.2)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let x = min(max(0, val.location.x), w)
                        let rawVal = UInt16(clamping: Int((domLo + Double(x / w) * (domHi - domLo)).rounded()))
                        if draggingLower == nil {
                            draggingLower = abs(x - xLo) <= abs(x - xHi)
                        }
                        if draggingLower == true {
                            onDragRange(min(rawVal, upper), upper)
                        } else {
                            onDragRange(lower, max(rawVal, lower))
                        }
                    }
                    .onEnded { _ in draggingLower = nil }
            )
        }
    }
}

private struct CytofluorogramCanvas: View {
    let result: ColocalizationResult

    var body: some View {
        Canvas { ctx, size in
            let pad: CGFloat = 18
            let plotW = max(20, size.width - pad * 2)
            let plotH = max(20, size.height - pad * 2)
            let n = result.gridSize
            let cw = plotW / CGFloat(n)
            let ch = plotH / CGFloat(n)

            for gy in 0..<n {
                let row = gy * n
                let y = pad + plotH - CGFloat(gy + 1) * ch
                for gx in 0..<n {
                    let v = result.cytofluorogram[row + gx]
                    if v <= 0.001 { continue }
                    let rgb = ChannelLUT.evaluateFire(v)
                    let rect = CGRect(x: pad + CGFloat(gx) * cw, y: y, width: ceil(cw + 0.5), height: ceil(ch + 0.5))
                    ctx.fill(Path(rect), with: .color(Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))))
                }
            }

            let spanA = max(1.0, Double(Int(result.axisAMax) - Int(result.axisAMin)))
            let spanB = max(1.0, Double(Int(result.axisBMax) - Int(result.axisBMin)))

            // Linear regression line (amber)
            if result.regressionSlope.isFinite && result.regressionIntercept.isFinite {
                let yAtMinA = result.regressionSlope * Double(result.axisAMin) + result.regressionIntercept
                let yAtMaxA = result.regressionSlope * Double(result.axisAMax) + result.regressionIntercept
                let f0 = min(1, max(0, (yAtMinA - Double(result.axisBMin)) / spanB))
                let f1 = min(1, max(0, (yAtMaxA - Double(result.axisBMin)) / spanB))
                var regPath = Path()
                regPath.move(to: CGPoint(x: pad, y: pad + plotH - CGFloat(f0) * plotH))
                regPath.addLine(to: CGPoint(x: pad + plotW, y: pad + plotH - CGFloat(f1) * plotH))
                ctx.stroke(regPath, with: .color(Darkroom.amber.opacity(0.85)), lineWidth: 1.5)
            }

            // Costes threshold crosshairs (cyan dashed)
            let tx = pad + CGFloat(min(1, max(0, Double(Int(result.thresholdA) - Int(result.axisAMin)) / spanA))) * plotW
            let ty = pad + plotH - CGFloat(min(1, max(0, Double(Int(result.thresholdB) - Int(result.axisBMin)) / spanB))) * plotH

            var cross = Path()
            cross.move(to: CGPoint(x: tx, y: pad))
            cross.addLine(to: CGPoint(x: tx, y: pad + plotH))
            cross.move(to: CGPoint(x: pad, y: ty))
            cross.addLine(to: CGPoint(x: pad + plotW, y: ty))
            ctx.stroke(cross, with: .color(Color(red: 0.14, green: 0.92, blue: 1.0).opacity(0.85)),
                       style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
        }
    }
}
