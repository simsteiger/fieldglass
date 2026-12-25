import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Unified Spots & RS-FISH Workspace (⇧⌘O Layers & Table · ⌥⌘O PSF & Overlap)
//
// Single cohesive window combining:
//  - Tab 1 (Layers & Table): Multi-layer spot stack (Spotiflow, Instant DoG + Radial Symmetry,
//    Fiji RS-FISH, TrackMate, Big-FISH CSV), channel-targeted instant detection, display style/color,
//    A↔B consensus comparison, and full-width filterable spot explorer.
//  - Tab 2 (PSF & Overlap): Spatial-scoped 8× PSF loupe, probability histogram, per-channel
//    thresholds, ranked cells, and cross-channel subpixel overlap analysis.

private enum SpotTableSortKey: String, CaseIterable, Identifiable {
    case probDesc = "Prob ↓"
    case intensityDesc = "Intensity ↓"
    case cellAsc = "Cell ↑"
    case channelAsc = "Channel"
    var id: String { rawValue }
}

struct SpotManagerView: View {
    let model: AppModel
    @ViewState private var editingRunID: String?
    @ViewState private var renameDraft = ""
    @FocusState private var renameFieldFocused: Bool
    @ViewState private var colorPickerRunID: String?
    @ViewState private var showExportPopover = false
    @ViewState private var spotFilterText = ""
    @ViewState private var sortKey: SpotTableSortKey = .probDesc
    @ViewState private var spotRunScope: ROIRunScope = .fullImage
    @ViewState private var instantSigma: Double = 1.5
    @ViewState private var instantSNR: Double = 5.0
    @ViewState private var detectFeedback: String?
    @ViewState private var rsInstalled: Bool = FijiRSFishLauncher.isRSFishInstalled()
    @ViewState private var rsStatus: String?
    @ViewState private var rsError: String?
    @ViewState private var showRSFishSettings = false
    @ViewState private var rsInteractiveMode = false
    @ViewState private var rsCustomThresholdEnabled = false
    @ViewState private var rsCustomThreshold: Double = 0.007
    @ViewState private var rsCustomSpotMinEnabled = false
    @ViewState private var rsCustomSpotMin: Double = 0.0
    @ViewState private var rsSupportRadius: Int = 3
    @ViewState private var rsMaxError: Double = 1.5
    @ViewState private var rsMinInlierRatio: Double = 0.10
    @ViewState private var rsBackgroundMethod: FijiRSFishParams.BackgroundMethod = .none
    @ViewState private var rsIntensityMethod: FijiRSFishParams.IntensityMethod = .linear

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Darkroom.hairline)

            if model.activeSpotsTab == .inspector {
                SpotiflowInvestigatorView(model: model, embedded: true)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    layersPane
                        .frame(width: 318)
                        .clipped()
                    Divider().overlay(Darkroom.hairline)
                    spotExplorerPane
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            rsInstalled = FijiRSFishLauncher.isRSFishInstalled()
            model.ensureSpotDetectionChannelsInitialized()
        }
        .onChange(of: model.textureGeneration) { _, _ in
            model.ensureSpotDetectionChannelsInitialized()
        }
        .onChange(of: model.allSpotiflowRuns.count) { oldCount, newCount in
            if newCount > oldCount && rsStatus != nil {
                rsStatus = nil
            }
        }
    }

    private func runInstantDetect(scope: ROIRunScope) {
        let clampedSigma = min(max(instantSigma, 0.8), 5.0)
        let clampedSNR = min(max(instantSNR, 1.5), 20.0)
        instantSigma = clampedSigma
        instantSNR = clampedSNR
        detectFeedback = nil
        rsStatus = nil
        rsError = nil
        model.runInstantRadialSymmetryLayer(scope: scope, sigma: clampedSigma, snr: clampedSNR) { summary in
            detectFeedback = summary
        }
    }

    private func resolvedFijiRSFishTargetChannel() -> LoadedChannel? {
        guard let b = model.bundle, !b.channels.isEmpty else { return nil }
        let picked = model.resolvedSpotDetectionChannelIndices()
        if let firstIdx = picked.first, b.channels.indices.contains(firstIdx) {
            return b.channels[firstIdx]
        }
        return b.channels.first(where: \.display.isVisible) ?? b.channels[0]
    }

    private func buildFijiRSFishParams(for ch: LoadedChannel, interactiveOverride: Bool? = nil) -> FijiRSFishParams {
        var params = FijiRSFishParams.calibrated(
            for: ch.plane,
            sigma: min(max(instantSigma, 0.8), 5.0),
            snr: min(max(instantSNR, 1.5), 20.0),
            interactive: interactiveOverride ?? rsInteractiveMode,
            backgroundMethod: rsBackgroundMethod,
            intensityMethod: rsIntensityMethod
        )
        if rsCustomThresholdEnabled {
            params.dogThreshold = min(max(rsCustomThreshold, 0.0001), 0.95)
        }
        if rsCustomSpotMinEnabled {
            params.spotIntensityThreshold = max(0.0, rsCustomSpotMin)
        }
        params.supportRadius = max(1, min(10, rsSupportRadius))
        params.maxError = min(max(rsMaxError, 0.1), 10.0)
        params.minInlierRatio = min(max(rsMinInlierRatio, 0.01), 0.99)
        return params
    }

    private func launchFijiRSFish(interactiveOverride: Bool? = nil) {
        guard let b = model.bundle,
              let targetCh = resolvedFijiRSFishTargetChannel(),
              let firstURL = b.sourceURLs.first ?? b.channels.first?.plane.url else { return }
        rsError = nil
        detectFeedback = nil
        rsInstalled = FijiRSFishLauncher.isRSFishInstalled()
        let stem = DIPSInspector.tiffStem(of: firstURL)

        let channelToken = targetCh.wavelengthNm.map { "\($0)nm" } ?? "c\(targetCh.index + 1)"
        let outCSV = b.sourceDirectory.appendingPathComponent("\(stem)_\(channelToken)_rsfish_spots.csv")

        var launchURL = targetCh.plane.url
        let targetFilePath = targetCh.plane.url.standardizedFileURL.path
        let sharesFileWithOtherChannels = b.channels.filter { $0.plane.url.standardizedFileURL.path == targetFilePath }.count > 1
        if sharesFileWithOtherChannels {
            let handoffDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/Fieldglass/FijiHandoff", isDirectory: true)
            let safeCh = targetCh.label.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            let stagedURL = handoffDir.appendingPathComponent("\(stem)_\(safeCh)_rsfish_input.tif")
            var single = b
            var chCopy = targetCh
            chCopy.display.isVisible = true
            single.channels = [chCopy]
            if (try? HeadlessExporter.writeRaw16BitTIFF(bundle: single, to: stagedURL, showRaw: model.showRaw, preserveAllChannels: true)) != nil {
                launchURL = stagedURL
            }
        }

        let params = buildFijiRSFishParams(for: targetCh, interactiveOverride: interactiveOverride)
        FijiRSFishLauncher.launch(
            imageURL: launchURL,
            outputCSVURL: outCSV,
            params: params
        ) { msg, isErr in
            if isErr {
                rsError = msg
                model.errorMessage = msg
            } else {
                rsStatus = params.interactive
                    ? "Interactive in Fiji — click OK to import…"
                    : "Watching \(outCSV.lastPathComponent)…"
                model.watchFijiRSFishOutputCSV(outCSV)
                model.flashStatus(msg)
            }
        }
    }

    private func filteredCount(for run: SpotiflowRun) -> Int {
        model.filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false).count
    }

    private func exportFilteredRSFishCSV(for run: SpotiflowRun, spotsOverride: [SpotiflowSpot]? = nil) {
        let count = spotsOverride?.count ?? filteredCount(for: run)
        guard count > 0 else {
            if spotsOverride != nil {
                model.flashStatus("0 spots match the current filter in “\(model.spotLayerDisplayName(run))”")
            } else {
                model.flashStatus(String(format: "0 spots pass p ≥ %.2f in “%@” — lower threshold to export", model.spotProbThreshold, model.spotLayerDisplayName(run)))
            }
            return
        }
        model.exportSpotLayerRSFishCSV(run.id, spotsOverride: spotsOverride)
    }

    private func colorFromARGB(_ argb: UInt32) -> Color {
        Color(
            red: Double((argb >> 16) & 0xFF) / 255.0,
            green: Double((argb >> 8) & 0xFF) / 255.0,
            blue: Double(argb & 0xFF) / 255.0
        )
    }

    // MARK: - Unified Calm Header Bar (Zero Overflow at Any Width)

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.spotManager)
        return ViewThatFits(in: .horizontal) {
            headerBarRow(compact: false, isPinned: isPinned)
            headerBarRow(compact: true, isPinned: isPinned)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func headerBarRow(compact: Bool, isPinned: Bool) -> some View {
        HStack(spacing: compact ? 5 : 8) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text("Spots")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            // Unified 2-mode switcher (matches Analysis Studio & Export)
            HStack(spacing: 2) {
                ForEach(SpotsWorkspaceTab.allCases) { tab in
                    Button(tab.rawValue) {
                        model.activeSpotsTab = tab
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeSpotsTab == tab))
                    .fixedSize()
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
            .fixedSize()

            Spacer(minLength: 6)

            Button {
                model.openRunner(.spots)
            } label: {
                Label(compact ? "Spotiflow" : "Spotiflow…", systemImage: "play.rectangle")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Open Spotiflow Batch Runner (MPS/GPU)")

            Button {
                model.presentLoadSpotiflowCSVPanel()
            } label: {
                Label(compact ? "Import" : "Import CSV…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Import Fiji RS-FISH, TrackMate, Big-FISH, or Spotiflow CSV detections as a new spot layer")

            Button {
                showExportPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up")
                    Text("Export")
                    Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .bold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showExportPopover))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Copy TSV, export RS-FISH CSV, or export measurements folder")
            .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 5) {
                    if let active = model.activeSpotiflowRun {
                        let activeSpots: [SpotiflowSpot] = model.activeSpotsTab == .layers
                            ? filteredActiveSpots
                            : model.filteredSpots(in: active.dataset, ignoringImageSync: false)
                        Button {
                            showExportPopover = false
                            model.copySpotLayerTSV(active.id, spotsOverride: activeSpots)
                        } label: {
                            Label("Copy Active Layer TSV", systemImage: "doc.on.doc")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(activeSpots.isEmpty)

                        Button {
                            showExportPopover = false
                            exportFilteredRSFishCSV(for: active, spotsOverride: activeSpots)
                        } label: {
                            Label("Export RS-FISH CSV…", systemImage: "tablecells")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(activeSpots.isEmpty)
                    }
                    Button {
                        showExportPopover = false
                        ExportDataBridge.presentDataBundleFolderExport(model: model)
                    } label: {
                        Label("Export Measurements…", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(model.bundle == nil)
                }
                .padding(8)
                .frame(width: 214)
                .background(Darkroom.card)
            }

            Button {
                model.toggleSubwindowFloating(.spotManager)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .fixedSize()
            .help(isPinned ? "Pinned above canvas" : "Pin Spots above canvas")

            Button("Done") { model.closeSubwindow(.spotManager) }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .help("Close Spots (Esc)")
        }
    }

    // MARK: - Left Pane: Multi-Layer Spot Stack, Overlay Style & Channel-Targeted Instant Detection

    private var layersPane: some View {
        let runs = model.allSpotiflowRuns
        let channels = model.bundle?.channels ?? []
        let selectedChIndices = Set(model.resolvedSpotDetectionChannelIndices())
        let scopeROIs = model.resolveROIGeometries(for: spotRunScope)
        let scopeNeedsROI = (spotRunScope != .fullImage && scopeROIs.isEmpty)

        return VStack(spacing: 0) {
            // Top Visualizer Controls
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(verbatim: "LAYERS (\(runs.count))")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if model.hasRemovedDiscoveredSpotLayers {
                        Button("Restore") {
                            model.restoreDiscoveredSpotLayers()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .help("Restore auto-discovered disk spot layers hidden in this session")
                    }
                    Button(model.showSpotiflowOverlay ? "Overlay On" : "Overlay Off") {
                        model.toggleSpots()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowOverlay))
                    .fixedSize()
                    .disabled(runs.isEmpty)
                }

                HStack(spacing: 4) {
                    Text("Style")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 34, alignment: .leading)
                    ForEach([(0, "Rings"), (1, "Dots"), (2, "Cross")], id: \.0) { code, label in
                        Button(label) {
                            model.spotMarkerStyle = code
                            if !model.showSpotiflowOverlay && !runs.isEmpty { model.toggleSpots() }
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotMarkerStyle == code))
                        .fixedSize()
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 4) {
                    Text("Color")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 34, alignment: .leading)
                    ForEach(SpotColorMode.allCases, id: \.self) { mode in
                        Button(mode.rawValue) {
                            model.spotColorMode = mode
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotColorMode == mode))
                        .fixedSize()
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            Divider().overlay(Darkroom.hairline)

            // Find Spots (DoG + Radial Symmetry) with explicit channel selection & scope guard
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(WorkbenchPalette.amber)
                    Text("FIND SPOTS (DoG + RS)")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .tracking(0.5)
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Picker("", selection: $spotRunScope) {
                        ForEach(ROIRunScope.allCases) { sc in
                            Text(verbatim: sc.rawValue).tag(sc)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 118)
                }

                // Channel selector pills (shows exact target channels before running!)
                if !channels.isEmpty {
                    HStack(spacing: 4) {
                        Text("Ch")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 3.5) {
                                ForEach(channels) { ch in
                                    let on = selectedChIndices.contains(ch.index)
                                    let chipLabel = ch.wavelengthNm.map { "\($0)" } ?? ch.label
                                    Button {
                                        model.toggleSpotDetectionChannel(ch.index)
                                    } label: {
                                        HStack(spacing: 3.5) {
                                            Circle()
                                                .fill(ch.display.tint.color)
                                                .frame(width: 6, height: 6)
                                                .opacity(on ? 1 : 0.3)
                                            Text(verbatim: chipLabel)
                                                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                                .lineLimit(1)
                                        }
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: on))
                                    .fixedSize()
                                    .help(ch.label)
                                }
                            }
                        }
                        .frame(minWidth: 0, maxWidth: .infinity)

                        if channels.count > 1 {
                            Button("Vis") {
                                model.selectSpotDetectionChannelsVisibleOnly()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .help("Match currently visible / soloed channels on the canvas")
                        }
                    }
                }

                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Text("σ").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                        TextField("1.5", value: $instantSigma, format: .number.precision(.fractionLength(1)))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(width: 40)
                    }
                    HStack(spacing: 3) {
                        Text("SNR").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                        TextField("5.0", value: $instantSNR, format: .number.precision(.fractionLength(1)))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(width: 40)
                    }
                    Spacer(minLength: 4)
                    Button {
                        runInstantDetect(scope: spotRunScope)
                    } label: {
                        HStack(spacing: 4) {
                            if model.isRunningInstantSpots {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "bolt.fill")
                            }
                            Text("Find Spots")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                    .disabled(model.isRunningInstantSpots || model.bundle == nil || selectedChIndices.isEmpty || scopeNeedsROI)
                    .help(selectedChIndices.isEmpty
                          ? "Select at least one channel above"
                          : (scopeNeedsROI
                             ? "Draw a crop box (X) or add an ROI first, or switch scope to Full Image"
                             : "Find subpixel spots with native 2D DoG + Radial Symmetry on selected channel(s)"))
                }

                HStack(spacing: 5) {
                    Button {
                        launchFijiRSFish()
                    } label: {
                        Label(
                            rsInstalled ? (rsInteractiveMode ? "Fiji RS-FISH (Interactive)" : "Fiji RS-FISH") : "Fiji RS-FISH (Install)",
                            systemImage: "arrow.up.forward.app"
                        )
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(model.bundle == nil || selectedChIndices.isEmpty)
                    .help(rsInstalled
                          ? (rsInteractiveMode
                             ? "Open Fiji RS-FISH in Interactive slider preview mode with exact image min/max; click OK in Fiji to auto-import"
                             : "Run Fiji RS-FISH with exact image min/max and DoG/intensity thresholds calibrated from σ and SNR")
                          : "Launch Fiji RS-FISH plugin (not detected in Fiji.app — enable Radial Symmetry update site in Fiji)")

                    Button {
                        if let ch = resolvedFijiRSFishTargetChannel() {
                            let autoParams = FijiRSFishParams.calibrated(
                                for: ch.plane,
                                sigma: min(max(instantSigma, 0.8), 5.0),
                                snr: min(max(instantSNR, 1.5), 20.0)
                            )
                            if !rsCustomThresholdEnabled { rsCustomThreshold = autoParams.dogThreshold }
                            if !rsCustomSpotMinEnabled { rsCustomSpotMin = autoParams.spotIntensityThreshold }
                        }
                        showRSFishSettings.toggle()
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showRSFishSettings || rsInteractiveMode || rsCustomThresholdEnabled || rsCustomSpotMinEnabled))
                    .fixedSize()
                    .disabled(model.bundle == nil || selectedChIndices.isEmpty)
                    .help("Configure Fiji RS-FISH mode (Auto calibrated vs Interactive preview) and RANSAC thresholds")
                    .popover(isPresented: $showRSFishSettings, arrowEdge: .trailing) {
                        fijiRSFishSettingsPopover
                    }

                    if let rsStatus {
                        Text(verbatim: rsStatus)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            .help(rsStatus)
                    } else {
                        Spacer(minLength: 0)
                    }
                }

                if selectedChIndices.isEmpty && !channels.isEmpty {
                    Text("Select at least one channel above.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Darkroom.amber)
                } else if scopeNeedsROI {
                    Text("Draw a crop box (X) or add an ROI, or switch scope to Full Image.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Darkroom.amber)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let feedback = detectFeedback {
                    Text(verbatim: feedback)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(feedback.hasPrefix("0 ") ? Darkroom.amber : WorkbenchPalette.emerald)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let rsError {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(WorkbenchPalette.amber)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: rsError)
                                .font(.system(size: 9.5))
                                .foregroundStyle(Darkroom.text)
                                .fixedSize(horizontal: false, vertical: true)
                            if !rsInstalled {
                                HStack(spacing: 5) {
                                    Button {
                                        FijiRSFishLauncher.openFijiApp { msg, isErr in
                                            if isErr {
                                                self.rsError = msg
                                                model.errorMessage = msg
                                            } else {
                                                self.rsStatus = msg
                                                model.flashStatus(msg)
                                            }
                                        }
                                    } label: {
                                        Label("Open Fiji…", systemImage: "arrow.up.forward.app")
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    Text("Enable Radial Symmetry update site.")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(Darkroom.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        Spacer(minLength: 2)
                        Button { self.rsError = nil } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Darkroom.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Dismiss RS-FISH notice")
                    }
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(hex: 0x2A1B14)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(WorkbenchPalette.amber.opacity(0.45)))
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Darkroom.card.opacity(0.45))

            Divider().overlay(Darkroom.hairline)

            if runs.isEmpty {
                ScrollView {
                    VStack(spacing: 10) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 26, weight: .light))
                            .foregroundStyle(Darkroom.tertiary)
                        Text("No spot layers loaded")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Text("Pick channels above and click Find Spots, run Spotiflow, or import a CSV (RS-FISH, TrackMate, Big-FISH).")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 14)
                        VStack(spacing: 6) {
                            Button {
                                model.openRunner(.spots)
                            } label: {
                                Label("Run Spotiflow…", systemImage: "play.rectangle")
                                    .frame(maxWidth: 210)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.bundle == nil)

                            Button {
                                model.presentLoadSpotiflowCSVPanel()
                            } label: {
                                Label("Import CSV…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: 210)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.bundle == nil)
                        }
                    }
                    .padding(.vertical, 20)
                    .frame(maxWidth: .infinity)
                }
                .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(runs) { run in
                            layerCard(run, totalRunCount: runs.count)
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 80, maxHeight: .infinity)

                // Compact Active Layer Footer (switches directly to PSF & Overlap tab in this window!)
                if let active = model.activeSpotiflowRun {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "ACTIVE: \(model.spotLayerDisplayName(active).uppercased())")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .tracking(0.5)
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Button {
                            model.openSpotiflowInvestigator()
                        } label: {
                            Label("PSF & Overlap", systemImage: "scope")
                                .font(.system(size: 11.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Darkroom.card.opacity(0.65))
                }
            }

            Divider().overlay(Darkroom.hairline)
            Text("Double-click layer to rename · Double-click spot for PSF")
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Darkroom.sidebar.opacity(0.5))
        }
        .background(Darkroom.sidebar.opacity(0.35))
    }

    private func layerCard(_ run: SpotiflowRun, totalRunCount: Int) -> some View {
        let isActive = model.activeSpotiflowRun?.id == run.id
        let isCompareB = model.compareSpotiflowRunID == run.id
        let isVisible = model.isSpotLayerVisible(run.id)
        let argb = model.spotLayerColorARGB(run)
        let col = colorFromARGB(argb)
        let displayName = model.spotLayerDisplayName(run)

        return HStack(spacing: 7) {
            Button {
                colorPickerRunID = (colorPickerRunID == run.id) ? nil : run.id
            } label: {
                Circle()
                    .fill(col)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.4), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .help("Change spot layer color")
            .popover(isPresented: Binding(
                get: { colorPickerRunID == run.id },
                set: { if !$0 { colorPickerRunID = nil } }
            ), arrowEdge: .trailing) {
                HStack(spacing: 6) {
                    ForEach(AppModel.roiPaletteNamed, id: \.argb) { sw in
                        let c = colorFromARGB(sw.argb)
                        Button {
                            model.setSpotLayerColor(run.id, argb: sw.argb)
                            colorPickerRunID = nil
                        } label: {
                            Circle().fill(c).frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(argb == sw.argb ? Color.white : Color.white.opacity(0.2), lineWidth: argb == sw.argb ? 2 : 0.8))
                        }
                        .buttonStyle(.plain)
                        .help(sw.name)
                    }
                }
                .padding(8)
                .background(Darkroom.card)
            }

            VStack(alignment: .leading, spacing: 2) {
                if editingRunID == run.id {
                    TextField("Layer name", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .focused($renameFieldFocused)
                        .onAppear { renameFieldFocused = true }
                        .onChange(of: renameFieldFocused) { _, focused in
                            if !focused { editingRunID = nil }
                        }
                        .onSubmit {
                            model.renameSpotLayer(run.id, to: renameDraft)
                            editingRunID = nil
                            renameFieldFocused = false
                        }
                        .onExitCommand {
                            editingRunID = nil
                            renameFieldFocused = false
                        }
                } else {
                    HStack(spacing: 5) {
                        Text(verbatim: displayName)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(verbatim: run.modelName ?? "Spots")
                            .font(.system(size: 8, weight: .bold, design: .rounded))
                            .padding(.horizontal, 4.5).padding(.vertical, 1)
                            .foregroundStyle(col)
                            .background(Capsule().fill(col.opacity(0.15)))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .onTapGesture(count: 2) {
                        renameDraft = displayName
                        editingRunID = run.id
                        renameFieldFocused = true
                    }
                }
                HStack(spacing: 5) {
                    Text(verbatim: "\(Fmt.grouped(run.dataset.totalCount)) spots · \(run.dataset.channels.count) ch")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .lineLimit(1)
                    if isCompareB {
                        Text("B Compare")
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .foregroundStyle(WorkbenchPalette.amber)
                            .padding(.horizontal, 4).padding(.vertical, 0.5)
                            .background(Capsule().fill(WorkbenchPalette.amber.opacity(0.18)))
                            .fixedSize()
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if totalRunCount >= 2 && !isActive {
                Button {
                    model.toggleSpotiflowCompare(with: run.id)
                } label: {
                    Text("B")
                        .font(.system(size: 9, weight: .heavy, design: .monospaced))
                        .frame(width: 17, height: 17)
                        .foregroundStyle(isCompareB ? Color.black.opacity(0.88) : Darkroom.secondary)
                        .background(RoundedRectangle(cornerRadius: 4).fill(isCompareB ? WorkbenchPalette.amber : Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .help(isCompareB ? "Stop A↔B comparison with \(displayName)" : "Compare active layer A against \(displayName) (B)")
            }

            let runSpotsOverride: [SpotiflowSpot]? = isActive ? filteredActiveSpots : nil
            let runFilteredCount = runSpotsOverride?.count ?? filteredCount(for: run)
            Button {
                exportFilteredRSFishCSV(for: run, spotsOverride: runSpotsOverride)
            } label: {
                Image(systemName: "square.and.arrow.down").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(runFilteredCount == 0 ? Darkroom.tertiary.opacity(0.5) : Darkroom.secondary)
            .disabled(runFilteredCount == 0)
            .help(runFilteredCount == 0
                  ? "0 spots pass current threshold — lower threshold to export \(displayName)"
                  : "Save filtered \(displayName) spots as Fiji RS-FISH CSV")

            Button {
                model.toggleSpotLayerVisibility(run.id)
            } label: {
                Image(systemName: isVisible ? "eye" : "eye.slash")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(isVisible ? Darkroom.secondary : Darkroom.tertiary)
            .help(isVisible ? "Hide \(displayName) on canvas" : "Show \(displayName) on canvas")

            Button {
                model.removeSpotLayer(run.id)
            } label: {
                Image(systemName: "trash").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.tertiary)
            .help("Remove \(displayName) from session (files on disk are untouched)")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(isActive ? Color.white.opacity(0.11) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isActive ? col.opacity(0.75) : (isCompareB ? WorkbenchPalette.amber.opacity(0.55) : Darkroom.hairline)))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            model.selectSpotiflowRun(run.id)
        }
    }

    // MARK: - Right Pane: Responsive Filterable Spot Explorer & Full-Width Table

    private var filteredActiveSpots: [SpotiflowSpot] {
        guard let active = model.activeSpotiflowRun else { return [] }
        let base = model.filteredSpots(in: active.dataset, ignoringImageSync: false)
        let q = spotFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matched: [SpotiflowSpot]
        if q.isEmpty {
            matched = base
        } else {
            let numericQ = q.hasPrefix("#") ? String(q.dropFirst()) : q
            matched = base.filter { sp in
                sp.channelLabel.lowercased().contains(q)
                || "\(sp.id)".contains(numericQ)
                || (sp.cellID.map { "\($0)".contains(numericQ) || "cell \($0)".contains(q) } ?? false)
            }
        }
        switch sortKey {
        case .probDesc:
            return matched.sorted { $0.probability != $1.probability ? $0.probability > $1.probability : $0.id < $1.id }
        case .intensityDesc:
            return matched.sorted { ($0.peakIntensity ?? 0) != ($1.peakIntensity ?? 0) ? ($0.peakIntensity ?? 0) > ($1.peakIntensity ?? 0) : $0.probability > $1.probability }
        case .cellAsc:
            return matched.sorted {
                let a = $0.cellID.map(Int.init) ?? Int.max
                let b = $1.cellID.map(Int.init) ?? Int.max
                return a != b ? a < b : $0.probability > $1.probability
            }
        case .channelAsc:
            return matched.sorted {
                $0.channelLabel != $1.channelLabel ? $0.channelLabel < $1.channelLabel : $0.probability > $1.probability
            }
        }
    }

    private var spotExplorerPane: some View {
        let activeRun = model.activeSpotiflowRun
        let activeDS = activeRun?.dataset
        let spots = filteredActiveSpots
        let totalCount = activeDS?.totalCount ?? 0

        return VStack(spacing: 0) {
            // Row 1: Layer Title + Count Badge + Export Actions
            HStack(spacing: 6) {
                Text(verbatim: activeRun.map { model.spotLayerDisplayName($0) } ?? "No Active Layer")
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if activeRun != nil {
                    Text(verbatim: "\(Fmt.grouped(spots.count))/\(Fmt.grouped(totalCount))")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(spots.isEmpty ? WorkbenchPalette.amber : WorkbenchPalette.emerald)
                        .background(Capsule().fill((spots.isEmpty ? WorkbenchPalette.amber : WorkbenchPalette.emerald).opacity(0.14)))
                        .fixedSize()
                }

                Button {
                    if let id = activeRun?.id { model.copySpotLayerTSV(id, spotsOverride: spots) }
                } label: {
                    Label("Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(activeRun == nil || spots.isEmpty)
                .help(spots.isEmpty
                      ? "0 spots pass current filter/threshold — lower threshold to copy"
                      : "Copy filtered spots as TSV (Excel / Prism / R)")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Adaptive Filter Bar (1 crisp row when wide, clean 2-row stack when narrow — NEVER overflows!)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    probSliderControl
                    cellFilterControl
                    searchFilterField.frame(minWidth: 110, maxWidth: 190)
                    Spacer(minLength: 2)
                    sortPickerControl
                }

                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        probSliderControl
                        Spacer(minLength: 4)
                        cellFilterControl
                    }
                    HStack(spacing: 6) {
                        searchFilterField.frame(minWidth: 0, maxWidth: .infinity)
                        sortPickerControl
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.35))

            if let cmp = model.activeSpotiflowComparison() {
                HStack(spacing: 8) {
                    Text(verbatim: "A↔B: \(cmp.runAName) vs \(cmp.runBName)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.amber)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 0, alignment: .leading)
                    Text(verbatim: String(format: "F1 %.2f · J %.2f · ✓%d  A+%d  B+%d",
                                          cmp.f1Score, cmp.jaccard, cmp.sharedCount, cmp.onlyInA.count, cmp.onlyInB.count))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .fixedSize()
                    Spacer(minLength: 4)
                    Button("Stop A↔B") {
                        model.compareSpotiflowRunID = nil
                        model.spotCompareFilter = .all
                        model.invalidateSpotCaches()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(WorkbenchPalette.amber.opacity(0.10))
            }

            // Per-channel spot visibility bar when active dataset has multiple channels
            if let ds = activeDS, ds.channels.count > 1 {
                let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: ds)
                HStack(spacing: 5) {
                    Text("CHANNELS")
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                    Button("All") { model.showAllSpotChannels() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                        .fixedSize()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(ds.channels) { ch in
                                let hidden = hiddenLabels.contains(ch.label)
                                let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                                Button {
                                    model.toggleSpotChannel(ch.id)
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle().fill(tint).frame(width: 6, height: 6).opacity(hidden ? 0.25 : 1)
                                        Text(verbatim: "\(ch.label) (\(Fmt.grouped(ch.totalSpots)))")
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: !hidden))
                                .fixedSize()
                            }
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    Button {
                        model.toggleSpotSyncWithImageChannels()
                    } label: {
                        Label("Sync", systemImage: "link")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotSyncWithImageChannels))
                    .fixedSize()
                    .help("Sync visible spot channels with the image's visible/soloed channels")
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Darkroom.sidebar.opacity(0.22))
            }

            Divider().overlay(Darkroom.hairline)

            if spots.isEmpty {
                VStack(spacing: 8) {
                    Text(activeRun == nil
                         ? "Select channels on the left and click Find Spots, or import a CSV."
                         : "No spots pass the current threshold (p ≥ \(String(format: "%.2f", model.spotProbThreshold))) or filter.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { tableGeo in
                    let tableWidth = max(620, tableGeo.size.width)
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                ForEach(spots.prefix(1000)) { spot in
                                    spotRow(spot)
                                    Divider().overlay(Darkroom.hairline.opacity(0.35))
                                }
                                if spots.count > 1000 {
                                    Text(verbatim: "Showing top 1,000 of \(Fmt.grouped(spots.count)) spots (Copy TSV / RS-FISH CSV exports all \(Fmt.grouped(spots.count)) rows)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .padding(10)
                                }
                            } header: {
                                spotTableHeader
                            }
                        }
                        .frame(minWidth: tableWidth, alignment: .leading)
                    }
                }
            }
        }
    }

    private var probSliderControl: some View {
        HStack(spacing: 4) {
            Text(verbatim: String(format: "p≥%.2f", model.spotProbThreshold))
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(WorkbenchPalette.emerald)
                .fixedSize()
            Slider(
                value: Binding(
                    get: { model.spotProbThreshold },
                    set: { model.setSpotProbThreshold($0) }
                ),
                in: 0.0...0.99
            )
            .controlSize(.mini)
            .frame(width: 68)
        }
        .fixedSize()
    }

    private var cellFilterControl: some View {
        HStack(spacing: 2) {
            ForEach(SpotCellFilter.allCases, id: \.self) { f in
                Button(f.rawValue) {
                    model.spotCellFilter = f
                    model.invalidateSpotCaches()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotCellFilter == f))
                .disabled(f != .all && model.bundle?.hasMaskOverlay != true)
            }
        }
        .fixedSize()
    }

    private var searchFilterField: some View {
        HStack(spacing: 4) {
            Image(systemName: "magnifyingglass").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
            TextField("Filter channel, cell…", text: $spotFilterText)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.text)
            if !spotFilterText.isEmpty {
                Button { spotFilterText = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 3.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))
    }

    private var fijiRSFishSettingsPopover: some View {
        let targetCh = resolvedFijiRSFishTargetChannel()
        let previewParams = targetCh.map { buildFijiRSFishParams(for: $0) }
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Fiji RS-FISH Settings")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if let ch = targetCh {
                    Text(verbatim: ch.wavelengthNm.map { "\($0) nm" } ?? ch.label)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ch.display.tint.color)
                }
            }
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            HStack(spacing: 4) {
                Button("Auto (Calibrated)") { rsInteractiveMode = false }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: !rsInteractiveMode))
                Button("Interactive Sliders") { rsInteractiveMode = true }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: rsInteractiveMode))
            }

            if rsInteractiveMode {
                Text("Opens Fiji's live RS-FISH DoG & RANSAC preview with exact 16-bit image min/max. Click OK in Fiji to auto-import detections.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Toggle("DoG thr", isOn: $rsCustomThresholdEnabled)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10.5))
                            .frame(width: 82, alignment: .leading)
                        if rsCustomThresholdEnabled {
                            TextField("0.007", value: $rsCustomThreshold, format: .number.precision(.fractionLength(4)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10.5, design: .monospaced))
                                .frame(width: 78)
                        } else if let p = previewParams {
                            Text(verbatim: String(format: "%.4f (auto)", p.dogThreshold))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 6) {
                        Toggle("Spot min", isOn: $rsCustomSpotMinEnabled)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 10.5))
                            .frame(width: 82, alignment: .leading)
                        if rsCustomSpotMinEnabled {
                            TextField("0", value: $rsCustomSpotMin, format: .number.precision(.fractionLength(0)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10.5, design: .monospaced))
                                .frame(width: 78)
                        } else if let p = previewParams {
                            Text(verbatim: String(format: "%.0f ADU (auto)", p.spotIntensityThreshold))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 8) {
                        HStack(spacing: 3) {
                            Text("Support").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            TextField("3", value: $rsSupportRadius, format: .number)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(width: 34)
                        }
                        HStack(spacing: 3) {
                            Text("MaxErr").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            TextField("1.5", value: $rsMaxError, format: .number.precision(.fractionLength(2)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(width: 44)
                        }
                        HStack(spacing: 3) {
                            Text("Inlier").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                            TextField("0.10", value: $rsMinInlierRatio, format: .number.precision(.fractionLength(2)))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 10, design: .monospaced))
                                .frame(width: 44)
                        }
                    }

                    HStack(spacing: 6) {
                        Text("Background").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary).frame(width: 72, alignment: .leading)
                        Picker("", selection: $rsBackgroundMethod) {
                            ForEach(FijiRSFishParams.BackgroundMethod.allCases) { m in
                                Text(m.shortLabel).tag(m)
                            }
                        }
                        .labelsHidden()
                        .controlSize(.small)
                    }
                }
            }

            HStack(spacing: 6) {
                Text("Intensity").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary).frame(width: 72, alignment: .leading)
                Picker("", selection: $rsIntensityMethod) {
                    ForEach(FijiRSFishParams.IntensityMethod.allCases) { m in
                        Text(m.shortLabel).tag(m)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            HStack(spacing: 6) {
                Button("Reset Auto") {
                    rsInteractiveMode = false
                    rsCustomThresholdEnabled = false
                    rsCustomSpotMinEnabled = false
                    rsSupportRadius = 3
                    rsMaxError = 1.5
                    rsMinInlierRatio = 0.10
                    rsBackgroundMethod = .none
                    rsIntensityMethod = .linear
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                Spacer()
                Button("Launch RS-FISH") {
                    showRSFishSettings = false
                    launchFijiRSFish()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            }
        }
        .padding(11)
        .frame(width: 300)
        .background(Darkroom.card)
    }

    private var sortPickerControl: some View {
        Picker("", selection: $sortKey) {
            ForEach(SpotTableSortKey.allCases) { sk in
                Text(sk.rawValue).tag(sk)
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .frame(width: 98)
        .help("Sort spots")
    }

    private var spotTableHeader: some View {
        HStack(spacing: 10) {
            Text("ID").frame(width: 60, alignment: .leading)
            Text("Channel").frame(minWidth: 106, maxWidth: .infinity, alignment: .leading)
            Text("X").frame(width: 74, alignment: .trailing)
            Text("Y").frame(width: 74, alignment: .trailing)
            Text("Prob").frame(width: 58, alignment: .trailing)
            Text("Peak").frame(width: 72, alignment: .trailing)
            Text("Cell #").frame(width: 68, alignment: .trailing)
        }
        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Darkroom.sidebar)
        .overlay(alignment: .bottom) { Divider().overlay(Darkroom.hairline) }
    }

    private func spotRow(_ spot: SpotiflowSpot) -> some View {
        let activeRunID = model.activeSpotiflowRun?.id
        let isSel = (model.selectedSpotID == spot.id) && (model.selectedSpotRunID == nil || model.selectedSpotRunID == activeRunID)
        let chCol = model.spotChannelColor(wavelengthNm: spot.wavelengthNm, label: spot.channelLabel)
        let probCol: Color = spot.probability >= 0.85
            ? WorkbenchPalette.emerald
            : (spot.probability >= 0.60 ? WorkbenchPalette.amber : WorkbenchPalette.red)

        return HStack(spacing: 10) {
            Text(verbatim: "#\(spot.id)")
                .foregroundStyle(isSel ? WorkbenchPalette.gold : Darkroom.text)
                .fontWeight(isSel ? .bold : .medium)
                .frame(width: 60, alignment: .leading)

            HStack(spacing: 5) {
                Circle().fill(chCol).frame(width: 6.5, height: 6.5)
                Text(verbatim: spot.channelLabel)
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(minWidth: 106, maxWidth: .infinity, alignment: .leading)

            Text(verbatim: String(format: "%.2f", spot.xPx))
                .frame(width: 74, alignment: .trailing)
            Text(verbatim: String(format: "%.2f", spot.yPx))
                .frame(width: 74, alignment: .trailing)
            Text(verbatim: String(format: "%.3f", spot.probability))
                .foregroundStyle(probCol)
                .frame(width: 58, alignment: .trailing)
            Text(verbatim: spot.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—")
                .foregroundStyle(Darkroom.text)
                .frame(width: 72, alignment: .trailing)
            Text(verbatim: spot.cellID.map { "#\($0)" } ?? "bg")
                .foregroundStyle(spot.cellID != nil ? WorkbenchPalette.gold : Darkroom.tertiary)
                .frame(width: 68, alignment: .trailing)
        }
        .font(.system(size: 10, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(isSel ? Color.white.opacity(0.09) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            model.selectedSpotID = spot.id
            model.selectedSpotRunID = activeRunID
            model.openSpotiflowInvestigator(scope: .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 64))
        }
        .onTapGesture {
            model.selectedSpotID = spot.id
            model.selectedSpotRunID = activeRunID
            model.zoomToSpot(spot, runID: activeRunID)
        }
        .contextMenu {
            Button("Zoom to Spot #\(spot.id)") {
                model.selectedSpotID = spot.id
                model.selectedSpotRunID = activeRunID
                model.zoomToSpot(spot, runID: activeRunID)
            }
            Button("Inspect PSF & Overlap…") {
                model.selectedSpotID = spot.id
                model.selectedSpotRunID = activeRunID
                model.openSpotiflowInvestigator(scope: .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 64))
            }
            if model.canOpenZOrtho {
                Button("3D Z-View around Spot #\(spot.id)") {
                    model.selectedSpotID = spot.id
                    model.selectedSpotRunID = activeRunID
                    model.openZOrthoForScope(.spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 72))
                }
            }
            Button("Create ROI Around Spot #\(spot.id)") {
                model.createROIAroundSpot(spot)
            }
        }
    }
}
