import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Native Floating Spots & RS-FISH Manager (⇧⌘O)
//
// Parallel to Masks & Cellpose Manager, dedicated to multi-layer subpixel spot detections
// (DIPS Spotiflow, Instant Native DoG + Radial Symmetry, Fiji RS-FISH, TrackMate, Big-FISH / CSV)
// with per-layer color, visibility, inline rename, A↔B consensus comparison, and fast 1,000-row spot explorer.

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
    @ViewState private var spotFilterText = ""
    @ViewState private var sortKey: SpotTableSortKey = .probDesc
    @ViewState private var spotRunScope: ROIRunScope = .fullImage
    @ViewState private var instantSigma: Double = 1.5
    @ViewState private var instantSNR: Double = 5.0

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Darkroom.hairline)
            HStack(spacing: 0) {
                layersPane
                    .frame(width: 336)
                Divider().overlay(Darkroom.hairline)
                spotExplorerPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 900, maxWidth: .infinity, minHeight: 520, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
    }

    private func runInstantDetect(scope: ROIRunScope) {
        let clampedSigma = min(max(instantSigma, 0.8), 5.0)
        let clampedSNR = min(max(instantSNR, 1.5), 20.0)
        instantSigma = clampedSigma
        instantSNR = clampedSNR
        model.runInstantRadialSymmetryLayer(scope: scope, sigma: clampedSigma, snr: clampedSNR)
    }

    private func filteredCount(for run: SpotiflowRun) -> Int {
        model.filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false).count
    }

    private func exportFilteredRSFishCSV(for run: SpotiflowRun) {
        let count = filteredCount(for: run)
        guard count > 0 else {
            model.flashStatus(String(format: "0 spots pass p ≥ %.2f in “%@” — lower threshold to export", model.spotProbThreshold, model.spotLayerDisplayName(run)))
            return
        }
        model.exportSpotLayerRSFishCSV(run.id)
    }

    private func colorFromARGB(_ argb: UInt32) -> Color {
        Color(
            red: Double((argb >> 16) & 0xFF) / 255.0,
            green: Double((argb >> 8) & 0xFF) / 255.0,
            blue: Double(argb & 0xFF) / 255.0
        )
    }

    // MARK: - Header Bar

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.spotManager)
        return HStack(spacing: 7) {
            Image(systemName: "sparkles")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text("Spots Manager")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)

            Divider().frame(height: 16).overlay(Darkroom.hairline)

            Button {
                model.openRunner(.spots)
            } label: {
                Label("Spotiflow…", systemImage: "play.rectangle")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.bundle == nil)
            .help("Open Spotiflow (MPS/GPU) & Fiji RS-FISH runner")

            Button {
                model.presentLoadSpotiflowCSVPanel()
            } label: {
                Label("Import CSV…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.bundle == nil)
            .help("Import Fiji RS-FISH, TrackMate, Big-FISH, or Spotiflow CSV detections as a new spot layer")

            Button {
                model.openSpotiflowInvestigator()
            } label: {
                Label("Spot Inspector…", systemImage: "scope")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.effectiveSpotiflow == nil)
            .help("Open Spot Inspector (PSF loupe, probability histogram & overlap, ⌥⌘O)")

            Spacer(minLength: 6)

            Button {
                ExportDataBridge.presentDataBundleFolderExport(model: model)
            } label: {
                Label("Export Measurements…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.bundle == nil)
            .help("Export measurements folder (spots, mask stats, ROI stats & manifest JSON)")

            Button {
                model.toggleSubwindowFloating(.spotManager)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .help(isPinned ? "Pinned above canvas" : "Pin Spots Manager above canvas")

            Button("Done") { model.closeSubwindow(.spotManager) }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .keyboardShortcut(.cancelAction)
                .help("Close Spots Manager (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    // MARK: - Left Pane: Multi-Layer Spot Stack & Visualizer Controls

    private var layersPane: some View {
        let runs = model.allSpotiflowRuns
        return VStack(spacing: 0) {
            // Top Visualizer Bar
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(verbatim: "SPOT LAYERS (\(runs.count))")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(Darkroom.secondary)
                    Spacer(minLength: 4)
                    if model.hasRemovedDiscoveredSpotLayers {
                        Button("Restore Discovered") {
                            model.restoreDiscoveredSpotLayers()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Restore auto-discovered disk spot layers hidden in this session")
                    }
                    Button(model.showSpotiflowOverlay ? "Overlay ON" : "Overlay OFF") {
                        model.toggleSpots()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowOverlay))
                    .disabled(runs.isEmpty)
                }

                HStack(spacing: 4) {
                    Text("Style")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 38, alignment: .leading)
                    ForEach([(0, "Rings"), (1, "Dots"), (2, "Crosshairs")], id: \.0) { code, label in
                        Button(label) {
                            model.spotMarkerStyle = code
                            if !model.showSpotiflowOverlay && !runs.isEmpty { model.toggleSpots() }
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotMarkerStyle == code))
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 4) {
                    Text("Color")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 38, alignment: .leading)
                    ForEach(SpotColorMode.allCases, id: \.self) { mode in
                        Button(mode.rawValue) {
                            model.spotColorMode = mode
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotColorMode == mode))
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            Divider().overlay(Darkroom.hairline)

            // Instant Detection Controls (Scope, σ, SNR, Detect) neatly docked in Left Pane
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.circle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(WorkbenchPalette.amber)
                    Text("INSTANT DETECTION")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .tracking(0.5)
                        .foregroundStyle(Darkroom.secondary)
                    Spacer(minLength: 4)
                    Picker("", selection: $spotRunScope) {
                        ForEach(ROIRunScope.allCases) { sc in
                            Text(verbatim: sc.rawValue).tag(sc)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 124)
                }

                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Text("σ").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                        TextField("1.5", value: $instantSigma, format: .number.precision(.fractionLength(1)))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(width: 42)
                    }
                    HStack(spacing: 3) {
                        Text("SNR").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.tertiary)
                        TextField("5.0", value: $instantSNR, format: .number.precision(.fractionLength(1)))
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10, design: .monospaced))
                            .frame(width: 42)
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
                    .disabled(model.isRunningInstantSpots || model.bundle == nil)
                    .help("Find subpixel spots with native 2D DoG + Radial Symmetry")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Darkroom.card.opacity(0.45))

            Divider().overlay(Darkroom.hairline)

            if runs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No spot layers loaded")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Run instant detection, launch Spotiflow, or import a CSV (RS-FISH, TrackMate, Big-FISH, Spotiflow).")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                    VStack(spacing: 6) {
                        Button {
                            runInstantDetect(scope: spotRunScope)
                        } label: {
                            HStack(spacing: 5) {
                                if model.isRunningInstantSpots { ProgressView().controlSize(.mini) }
                                Label("Find Spots", systemImage: "bolt.circle.fill")
                            }
                            .frame(maxWidth: 224)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .disabled(model.isRunningInstantSpots || model.bundle == nil)

                        Button {
                            model.openRunner(.spots)
                        } label: {
                            Label("Run Spotiflow…", systemImage: "play.rectangle")
                                .frame(maxWidth: 224)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(model.bundle == nil)

                        Button {
                            model.presentLoadSpotiflowCSVPanel()
                        } label: {
                            Label("Import RS-FISH / TrackMate / CSV…", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: 224)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(model.bundle == nil)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(runs) { run in
                            layerCard(run, totalRunCount: runs.count)
                        }
                    }
                    .padding(8)
                }

                // Active Layer Quick Actions Footer
                if let active = model.activeSpotiflowRun {
                    let activeFilteredCount = filteredCount(for: active)
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "ACTIVE: \(model.spotLayerDisplayName(active).uppercased())")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .tracking(0.5)
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                            Button {
                                model.openSpotiflowInvestigator()
                            } label: {
                                Label("Spot Inspector…", systemImage: "scope")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))

                            Button {
                                exportFilteredRSFishCSV(for: active)
                            } label: {
                                Label("RS-FISH CSV…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(activeFilteredCount == 0)
                            .help(activeFilteredCount == 0
                                  ? "0 spots pass the current threshold/filter — lower threshold to export"
                                  : "Export filtered spots in “\(model.spotLayerDisplayName(active))” as Fiji RS-FISH CSV")

                            Button {
                                model.presentExportPanel()
                            } label: {
                                Label("Export Image…", systemImage: "photo.badge.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Open Export with current spot overlays")

                            Button {
                                runInstantDetect(scope: .activeRegion)
                            } label: {
                                Label("Find in Active ROI", systemImage: "bolt.circle")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.isRunningInstantSpots || model.bundle == nil)
                            .help("Find spots scoped to the active ROI or crop box")
                        }
                    }
                    .padding(9)
                    .background(Darkroom.card.opacity(0.65))
                }
            }

            Divider().overlay(Darkroom.hairline)
            Text("Double-click to rename · Click row to focus")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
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

            let runFilteredCount = filteredCount(for: run)
            Button {
                exportFilteredRSFishCSV(for: run)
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

    // MARK: - Right Pane: Live Filterable Spot Explorer & Per-Channel Controls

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
            // Row 1: Layer Title + Count Badge + Export Actions (zero overflow at 900w!)
            HStack(spacing: 6) {
                Text(verbatim: activeRun.map { model.spotLayerDisplayName($0) } ?? "No Active Layer")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 72, maxWidth: 190, alignment: .leading)

                if activeRun != nil {
                    Text(verbatim: "\(Fmt.grouped(spots.count))/\(Fmt.grouped(totalCount))")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(spots.isEmpty ? WorkbenchPalette.amber : WorkbenchPalette.emerald)
                        .background(Capsule().fill((spots.isEmpty ? WorkbenchPalette.amber : WorkbenchPalette.emerald).opacity(0.14)))
                        .fixedSize()
                }

                Spacer(minLength: 4)

                Button {
                    if let id = activeRun?.id { model.copySpotLayerTSV(id) }
                } label: {
                    Label("Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(activeRun == nil || spots.isEmpty)
                .help(spots.isEmpty
                      ? "0 spots pass current filter/threshold — lower threshold to copy"
                      : "Copy filtered spots as TSV (Excel / Prism / R)")

                Button {
                    if let run = activeRun { exportFilteredRSFishCSV(for: run) }
                } label: {
                    Label("RS-FISH CSV…", systemImage: "tablecells")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(activeRun == nil || spots.isEmpty)
                .help(spots.isEmpty
                      ? "0 spots pass current filter/threshold — lower threshold to export"
                      : "Export filtered spots as Fiji RS-FISH CSV")
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Threshold Slider + Cell Filter + Search + Compact Sort Picker
            HStack(spacing: 6) {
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
                .frame(minWidth: 92, maxWidth: 160)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))

                Spacer(minLength: 2)

                Picker("", selection: $sortKey) {
                    ForEach(SpotTableSortKey.allCases) { sk in
                        Text(sk.rawValue).tag(sk)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 102)
                .help("Sort spots")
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
                    Text(verbatim: String(format: "F1 %.2f · J %.2f · ✓%d  A+%d  B+%d",
                                          cmp.f1Score, cmp.jaccard, cmp.sharedCount, cmp.onlyInA.count, cmp.onlyInB.count))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Stop A↔B") {
                        model.compareSpotiflowRunID = nil
                        model.spotCompareFilter = .all
                        model.invalidateSpotCaches()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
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
                    Button("All") { model.showAllSpotChannels() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                    ScrollView(.horizontal) {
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
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    Button {
                        model.toggleSpotSyncWithImageChannels()
                    } label: {
                        Label("Sync", systemImage: "link")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotSyncWithImageChannels))
                    .help("Sync visible spot channels with the image's visible/soloed channels")
                }
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(Darkroom.sidebar.opacity(0.22))
            }

            Divider().overlay(Darkroom.hairline)

            if spots.isEmpty {
                VStack(spacing: 8) {
                    Text(activeRun == nil
                         ? "Run detection on the left or import a spot CSV."
                         : "No spots pass the current threshold (p ≥ \(String(format: "%.2f", model.spotProbThreshold))) or filter.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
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
                }
            }
        }
    }

    private var spotTableHeader: some View {
        HStack(spacing: 10) {
            Text("ID").frame(width: 64, alignment: .leading)
            Text("Channel").frame(width: 116, alignment: .leading)
            Text("X").frame(width: 78, alignment: .trailing)
            Text("Y").frame(width: 78, alignment: .trailing)
            Text("Prob").frame(width: 62, alignment: .trailing)
            Text("Peak").frame(width: 76, alignment: .trailing)
            Text("Cell #").frame(width: 72, alignment: .trailing)
        }
        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Darkroom.sidebar)
        .overlay(alignment: .bottom) { Divider().overlay(Darkroom.hairline) }
    }

    private func spotRow(_ spot: SpotiflowSpot) -> some View {
        let isSel = (model.selectedSpotID == spot.id)
        let chCol = model.spotChannelColor(wavelengthNm: spot.wavelengthNm, label: spot.channelLabel)
        let probCol: Color = spot.probability >= 0.85
            ? WorkbenchPalette.emerald
            : (spot.probability >= 0.60 ? WorkbenchPalette.amber : WorkbenchPalette.red)

        return HStack(spacing: 10) {
            Text(verbatim: "#\(spot.id)")
                .foregroundStyle(isSel ? WorkbenchPalette.gold : Darkroom.text)
                .fontWeight(isSel ? .bold : .medium)
                .frame(width: 64, alignment: .leading)

            HStack(spacing: 5) {
                Circle().fill(chCol).frame(width: 6.5, height: 6.5)
                Text(verbatim: spot.channelLabel)
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
            }
            .frame(width: 116, alignment: .leading)

            Text(verbatim: String(format: "%.2f", spot.xPx))
                .frame(width: 78, alignment: .trailing)
            Text(verbatim: String(format: "%.2f", spot.yPx))
                .frame(width: 78, alignment: .trailing)
            Text(verbatim: String(format: "%.3f", spot.probability))
                .foregroundStyle(probCol)
                .frame(width: 62, alignment: .trailing)
            Text(verbatim: spot.peakIntensity.map { Fmt.grouped(Int($0)) } ?? "—")
                .foregroundStyle(Darkroom.text)
                .frame(width: 76, alignment: .trailing)
            Text(verbatim: spot.cellID.map { "#\($0)" } ?? "bg")
                .foregroundStyle(spot.cellID != nil ? WorkbenchPalette.gold : Darkroom.tertiary)
                .frame(width: 72, alignment: .trailing)
        }
        .font(.system(size: 10, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(isSel ? Color.white.opacity(0.09) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            model.selectedSpotID = spot.id
            model.zoomToSpot(spot)
        }
        .contextMenu {
            Button("Zoom to Spot #\(spot.id)") {
                model.selectedSpotID = spot.id
                model.zoomToSpot(spot)
            }
            Button("Open in Spot Inspector…") {
                model.selectedSpotID = spot.id
                model.openSpotiflowInvestigator(scope: .spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 64))
            }
            if model.canOpenZOrtho {
                Button("3D Z-View around Spot #\(spot.id)") {
                    model.selectedSpotID = spot.id
                    model.openZOrthoForScope(.spotNeighborhood(spotID: spot.id, centerX: spot.xPx, centerY: spot.yPx, radiusPx: 72))
                }
            }
            Button("Create ROI Around Spot #\(spot.id)") {
                model.createROIAroundSpot(spot)
            }
        }
    }
}
