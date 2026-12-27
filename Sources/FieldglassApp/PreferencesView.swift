import AppKit
import Metal
import Observation
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Tabbed Darkroom Preferences / Settings Window

enum PreferencesTab: String, CaseIterable, Identifiable {
    case general = "General"
    case sidebarAutoSave = "Workspace"
    case fijiLUTs = "Fiji & LUTs"
    case pythonGPU = "Python & GPU"
    case aiMCPCLI = "AI / MCP & CLI"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .sidebarAutoSave: return "sidebar.right"
        case .fijiLUTs: return "paintpalette"
        case .pythonGPU: return "cpu"
        case .aiMCPCLI: return "terminal"
        }
    }
}

struct PreferencesView: View {
    let model: AppModel
    @ViewState private var copiedMCPConfig = false
    @ViewState private var cliRefreshToken = 0
    @ViewState private var cliInstallError: String? = nil
    @ViewState private var hotKeyPresetTitle: String = QuickViewHotKeyPreset.stored.title
    @ViewState private var activeWindowRevision = 0
    private var suite: ManagedSuiteController { model.pythonSuite }

    private var activeTab: PreferencesTab {
        model.activePreferencesTab
    }

    private enum ChannelDensityChoice: Hashable {
        case auto
        case detailed
        case compact
    }

    var body: some View {
        VStack(spacing: 0) {
            tabHeader
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: DarkroomMetrics.spaceSM) {
                    switch activeTab {
                    case .general:
                        generalTab
                    case .sidebarAutoSave:
                        sidebarAndAutoSaveTab
                    case .fijiLUTs:
                        fijiAndLUTsTab
                    case .pythonGPU:
                        pythonAndGPUTab
                    case .aiMCPCLI:
                        aiMCPAndCLITab
                    }
                }
                .padding(.horizontal, DarkroomMetrics.spaceLG)
                .padding(.vertical, 10)
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            footerBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onReceive(NotificationCenter.default.publisher(for: .fieldglassHotKeyDidChange).receive(on: DispatchQueue.main)) { _ in
            hotKeyPresetTitle = QuickViewHotKeyPreset.stored.title
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            activeWindowRevision &+= 1
        }
    }

    // MARK: - Top Tab Strip

    private var tabHeader: some View {
        HStack(spacing: 2) {
            ForEach(PreferencesTab.allCases) { tab in
                let selected = activeTab == tab
                Button {
                    model.activePreferencesTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(verbatim: tab.rawValue)
                            .font(.system(size: 11, weight: selected ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .foregroundStyle(selected ? Color.white.opacity(0.96) : Darkroom.secondary)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1)
                            .fill(selected ? Color.white.opacity(0.15) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1)
                            .strokeBorder(selected ? Color.white.opacity(0.32) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Color.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
        .padding(.horizontal, DarkroomMetrics.spaceLG)
        .padding(.vertical, DarkroomMetrics.spaceSM)
        .background(Darkroom.sidebar)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Text("Changes apply immediately.")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
            Spacer()
            Button("Done") {
                model.closeSubwindow(.preferences)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .keyboardShortcut(.cancelAction)
            .help("Close Fieldglass Settings (Esc)")
        }
        .padding(.horizontal, DarkroomMetrics.spaceLG)
        .padding(.vertical, DarkroomMetrics.spaceSM)
        .background(Darkroom.sidebar)
    }

    // MARK: - Tab 1: General

    private var generalTab: some View {
        let densityChoice: ChannelDensityChoice = {
            switch model.compactChannelCardsOverride {
            case nil: return .auto
            case false?: return .detailed
            case true?: return .compact
            }
        }()

        return VStack(alignment: .leading, spacing: DarkroomMetrics.spaceSM) {
            settingsCard(title: "Workspace Mode", symbol: "eye") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("Default Workspace Mode")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Auto uses Simple for plain images and Advanced when masks, spots, ROIs, or DIPS data exist (⌥⌘E).")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 4) {
                        ForEach(WorkspaceModePreference.allCases) { pref in
                            Button(pref.rawValue) {
                                model.setWorkspaceModePreference(pref)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.workspaceModePreference == pref))
                        }
                    }
                }
            }

            settingsCard(title: "Channel Cards & Playback", symbol: "rectangle.stack") {
                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Text("Channel Card Density")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("⌥⌘L")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        Button("Auto (Focus)") { model.setCompactChannelCards(nil) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: densityChoice == .auto))
                        Button("Detailed") { model.setCompactChannelCards(false) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: densityChoice == .detailed))
                        Button("Compact") { model.setCompactChannelCards(true) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: densityChoice == .compact))
                    }
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Text("Cine Playback Speed")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text(verbatim: "Z / T playback (\\)")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        ForEach([4, 8, 15], id: \.self) { fps in
                            Button("\(fps) fps") { model.setCineFPS(fps) }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.cineFPS == fps))
                        }
                    }
                }
            }

            settingsCard(title: "Canvas Rendering & Overlays", symbol: "sparkles.rectangle.stack") {
                Toggle(isOn: Binding(
                    get: { model.showScaleBar },
                    set: { model.setScaleBarDefault($0) }
                )) {
                    HStack(spacing: 6) {
                        Text("Calibrated Scale Bar Default (B)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("— Shown whenever µm/px calibration is present")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                }
                .toggleStyle(.checkbox)

                Toggle(isOn: Binding(
                    get: { model.showPixelGrid },
                    set: { _ in model.togglePixelGrid() }
                )) {
                    HStack(spacing: 6) {
                        Text("Pixel Grid at ≥800% Zoom")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("— 1-px borders at high zoom (excluded from exports)")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                }
                .toggleStyle(.checkbox)

                Toggle(isOn: Binding(
                    get: { model.peakPreservingMip },
                    set: { _ in model.togglePeakPreservingMip() }
                )) {
                    HStack(spacing: 6) {
                        Text("Peak-Preserving Max Mip")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("— Preserves bright puncta when zoomed out below 100%")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                }
                .toggleStyle(.checkbox)
            }

            settingsCard(title: "Floating Utility Panels & QuickView", symbol: "pin") {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(minimum: 120), alignment: .leading),
                        GridItem(.flexible(minimum: 120), alignment: .leading),
                        GridItem(.flexible(minimum: 120), alignment: .leading),
                        GridItem(.flexible(minimum: 120), alignment: .leading),
                    ],
                    alignment: .leading,
                    spacing: 6
                ) {
                    floatingToggle("ROI Manager", kind: .roiManager)
                    floatingToggle("Masks Manager", kind: .maskManager)
                    floatingToggle("Spots", kind: .spotManager)
                    floatingToggle("Analysis Studio", kind: .analysisStudio)
                    floatingToggle("3D Z-View", kind: .zOrtho)
                    floatingToggle("Export", kind: .exportStudio)
                    floatingToggle("Spatial", kind: .spatialCompanion)
                    floatingToggle("Pipeline Runner", kind: .runner)
                }

                HStack(spacing: 8) {
                    Text("Pinned panels stay above the canvas while clicking the image.")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button("Default Pins") {
                        applyFloatingDefaults(
                            [.roiManager, .maskManager, .spotManager, .analysisStudio],
                            toast: "Restored default floating panel pins"
                        )
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Pin ROI Manager, Masks Manager, Spots, and Analysis Studio by default")

                    Button("Unpin All") {
                        applyFloatingDefaults([], toast: "Unpinned all floating utility panels")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(model.floatingSubwindows.isEmpty)
                    .help("Unpin every floating utility panel")
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text("Window Positions & Sizes")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Clear saved panel frames and re-center utility windows on the active display.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    Button {
                        model.resetAllWindowPositions()
                    } label: {
                        Label("Reset Window Positions", systemImage: "macwindow.on.rectangle")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Clear remembered subwindow positions and restore default frames")
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                HStack(spacing: 10) {
                    HStack(spacing: 6) {
                        Text("QuickView Global Hotkey")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("— Change anytime from the menu bar icon")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    KeyBadge(label: hotKeyPresetTitle)
                }
            }
        }
    }

    private func applyFloatingDefaults(_ targets: Set<WorkbenchWindowKind>, toast: String) {
        model.floatingSubwindows = targets
        UserDefaults.standard.set(targets.map(\.rawValue), forKey: "FGFloatingSubwindows")
        for kind in WorkbenchWindowKind.allCases where kind != .preferences {
            model.windowManager?.setFloating(kind, floating: targets.contains(kind))
        }
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: model)
        model.flashStatus(toast)
    }

    private func floatingToggle(_ title: String, kind: WorkbenchWindowKind) -> some View {
        Toggle(title, isOn: Binding(
            get: { model.isSubwindowFloating(kind) },
            set: { _ in model.toggleSubwindowFloating(kind) }
        ))
        .toggleStyle(.checkbox)
        .font(.system(size: 11, weight: .medium))
        .foregroundStyle(Darkroom.text)
    }

    // MARK: - Tab 2: Sidebar & Auto-Save

    private var sidebarAndAutoSaveTab: some View {
        let _ = activeWindowRevision
        let sidecarTarget = AppDelegate.activeWindowModel ?? model
        return VStack(alignment: .leading, spacing: 12) {
            settingsCard(title: "Resizable Sidebar Layout", symbol: "arrow.left.and.right") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Sidebar Width")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Drag the sidebar divider or adjust here (280–420 pt).")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    Text(verbatim: "\(Int(model.sidebarWidth.rounded())) pt")
                        .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .monospacedDigit()
                    Button("Reset Width (316 pt)") {
                        model.setSidebarWidth(316)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(abs(model.sidebarWidth - 316) < 0.5)
                }

                Slider(
                    value: Binding(
                        get: { Double(model.sidebarWidth) },
                        set: { model.setSidebarWidth(CGFloat($0.rounded())) }
                    ),
                    in: 280...420,
                    step: 2
                )
                .controlSize(.small)
            }

            settingsCard(title: "Default Collapsed Sidebar Modules", symbol: "rectangle.compress.vertical") {
                Text("Choose which modules start collapsed in Advanced mode:")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)

                VStack(alignment: .leading, spacing: 8) {
                    sidebarModuleRow(
                        id: "pipeline",
                        title: "DIPS Pipeline & Stepper",
                        detail: "IMS → Process → Denoise → Stitch → Segment → Stats rail"
                    )
                    sidebarModuleRow(
                        id: "timeseries",
                        title: "Time-Series / Bleaching",
                        detail: "Multi-channel T-trajectory plot & photobleaching retention curves"
                    )
                    sidebarModuleRow(
                        id: "spotiflow",
                        title: "Spotiflow Spots",
                        detail: "Per-channel spot toggles, probability sliders & Investigator launcher"
                    )
                    sidebarModuleRow(
                        id: "spatial",
                        title: "Spatial Companion",
                        detail: "Cross-modality partner controls, transcripts & BigWarp overlay"
                    )
                }
            }

            settingsCard(title: "Auto-Save ROIs & Masks Sidecar", symbol: "externaldrive.badge.checkmark") {
                HStack(alignment: .top, spacing: 10) {
                    Toggle(isOn: Binding(
                        get: { model.autoSaveROIsAndMasks },
                        set: { model.setAutoSaveROIsAndMasks($0) }
                    )) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Auto-Save ROIs & Masks Sidecar")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            Text("Saves <stem>.fieldglass_rois.zip and unsaved *_mask.tif files beside the image and restores them when reopening that image.")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.checkbox)

                    Spacer(minLength: 6)

                    if sidecarTarget.bundle != nil {
                        Button("Save Sidecar Now") {
                            sidecarTarget.saveSidecarROIsAndMasksNow(silent: false)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Write sidecar ROIs and mask layers beside the active image right now")
                    }
                }
            }
        }
    }

    private func sidebarModuleRow(id: String, title: String, detail: String) -> some View {
        let collapsed = model.isSidebarModuleCollapsed(id)
        return HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { collapsed },
                set: { _ in model.toggleSidebarModule(id) }
            )) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: detail)
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            statusPill(
                collapsed ? "Collapsed" : "Expanded",
                color: collapsed ? Darkroom.secondary : WorkbenchPalette.emerald
            )
        }
    }

    // MARK: - Tab 3: Fiji & LUTs

    private var fijiAndLUTsTab: some View {
        let fijiURL = FijiBridge.fijiURL()
        let bigWarpInstalled = FijiBigWarpLauncher.isBigWarpInstalled(in: fijiURL)
        let rsFishInstalled = FijiRSFishLauncher.isRSFishInstalled(in: fijiURL)

        return VStack(alignment: .leading, spacing: 12) {
            settingsCard(title: "Fiji / ImageJ Integration", symbol: "arrow.triangle.2.circlepath") {
                HStack(spacing: 10) {
                    statusDot(ok: fijiURL != nil)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Fiji.app Installation")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text(verbatim: fijiURL?.path ?? "Not detected in /Applications/Fiji.app, /Applications/Fiji/Fiji.app, or ~/Applications/Fiji.app — download at fiji.sc")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(fijiURL != nil ? Darkroom.secondary : Darkroom.amber)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    if let fijiURL {
                        Button("Reveal") { model.revealPathInFinder(fijiURL.path) }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                    }
                }

                Divider().overlay(Darkroom.hairline)

                HStack(spacing: 10) {
                    statusDot(ok: bigWarpInstalled)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("BigWarp Landmark Plugin")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text(bigWarpInstalled
                             ? "Ready for live TPS / affine landmark round-trip from Spatial Companion."
                             : "Enable the “BigDataViewer” update site in Fiji (Help › Update…) for BigWarp handoff.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    statusPill(
                        bigWarpInstalled ? "Installed" : "Missing",
                        color: bigWarpInstalled ? WorkbenchPalette.emerald : Darkroom.amber
                    )
                }

                Divider().overlay(Darkroom.hairline)

                HStack(spacing: 10) {
                    statusDot(ok: rsFishInstalled)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("RS-FISH Spot Detection Plugin")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text(rsFishInstalled
                             ? "Ready for radial-symmetry spot calling & CSV handoff from Fieldglass."
                             : "Enable the “Radial Symmetry” update site in Fiji (Help › Update…) for RS-FISH handoff.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    statusPill(
                        rsFishInstalled ? "Installed" : "Missing",
                        color: rsFishInstalled ? WorkbenchPalette.emerald : Darkroom.amber
                    )
                }

                Divider().overlay(Darkroom.hairline)

                HStack(spacing: 10) {
                    statusDot(ok: model.fijiAutoRunInstalled)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Fieldglass Companion Bridge Plugin")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Adds Plugins › Fieldglass › Send to Fieldglass inside Fiji for 1-click return to Metal.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    if model.fijiAutoRunInstalled {
                        Button("Uninstall Bridge") {
                            model.uninstallFijiBridgePlugin()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    } else {
                        Button("Install Bridge") {
                            model.installFijiBridgePlugin()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .disabled(fijiURL == nil)
                    }
                }
            }

            settingsCard(title: "Fiji / ImageJ Lookup Tables (.lut)", symbol: "paintpalette.fill") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: "\(model.installedFijiLUTs.count) Installed .lut Files")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Text("Auto-discovered from Fiji.app/luts/ and ~/Library/Application Support/Fieldglass/LUTs/.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer()
                    Button {
                        model.refreshInstalledFijiLUTs()
                        model.flashStatus("Reloaded \(model.installedFijiLUTs.count) Fiji LUTs")
                    } label: {
                        Label("Reload LUTs", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))

                    Button {
                        presentImportLUTPanel()
                    } label: {
                        Label("Import .lut…", systemImage: "plus")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: model.fijiAutoRunInstalled))
                }
            }
        }
    }

    private func presentImportLUTPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Fiji / ImageJ Lookup Table (.lut)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [UTType(filenameExtension: "lut") ?? .data]
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        var installedNames: [String] = []
        for url in panel.urls {
            do {
                let lut = try FijiLUTLibrary.installUserLUT(from: url)
                installedNames.append(lut.name)
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
        model.refreshInstalledFijiLUTs()
        if !installedNames.isEmpty {
            let summary = installedNames.count == 1
                ? "Imported LUT “\(installedNames[0])”"
                : "Imported \(installedNames.count) Fiji LUTs"
            model.flashStatus(summary)
        }
    }

    // MARK: - Tab 4: Python & GPU

    private var pythonAndGPUTab: some View {
        let gpuName = MTLCreateSystemDefaultDevice()?.name ?? "Apple Silicon GPU"
        return VStack(alignment: .leading, spacing: 12) {
            unifiedPythonSuiteCard

            settingsCard(title: "External CLI & Python Environments", symbol: "wrench.and.screwdriver") {
                executableOverrideRow(
                    title: "DIPS CLI (`dips`)",
                    resolvedURL: model.runner.executable,
                    overrideValue: model.runner.executableOverride,
                    placeholder: model.runner.executable?.path ?? "/path/to/.venv/bin/dips",
                    onChange: { model.runner.setExecutableOverride($0) },
                    onBrowse: {
                        if let path = browseExecutable(title: "Select dips Executable") {
                            model.runner.setExecutableOverride(path)
                        }
                    }
                )

                Divider().overlay(Darkroom.hairline)

                executableOverrideRow(
                    title: "Cellpose Python (`cellpose` / `cpsam`)",
                    resolvedURL: model.runner.cellposePython,
                    overrideValue: model.runner.cellposePythonOverride,
                    placeholder: model.runner.cellposePython?.path ?? "/path/to/.venv/bin/python",
                    onChange: { model.runner.setCellposePythonOverride($0) },
                    onBrowse: {
                        if let path = browseExecutable(title: "Select Python with cellpose Installed") {
                            model.runner.setCellposePythonOverride(path)
                        }
                    }
                )

                Divider().overlay(Darkroom.hairline)

                executableOverrideRow(
                    title: "Spotiflow Python (`spotiflow`)",
                    resolvedURL: model.runner.spotiflowPython,
                    overrideValue: model.runner.spotiflowPythonOverride,
                    placeholder: model.runner.spotiflowPython?.path ?? "/path/to/.venv/bin/python",
                    onChange: { model.runner.setSpotiflowPythonOverride($0) },
                    onBrowse: {
                        if let path = browseExecutable(title: "Select Python with spotiflow Installed") {
                            model.runner.setSpotiflowPythonOverride(path)
                        }
                    }
                )
            }

            settingsCard(title: "Apple Silicon Metal & PyTorch MPS", symbol: "bolt.shield") {
                let st = suite.status
                let mpsAvailable = st?.mpsAvailable == true
                let dotColor: Color = {
                    if mpsAvailable { return WorkbenchPalette.emerald }
                    return st == nil ? Darkroom.secondary : Darkroom.amber
                }()
                let pillText: String = {
                    guard let st else { return "Checking MPS…" }
                    if !st.exists { return "Suite Not Installed" }
                    return st.mpsAvailable ? "MPS Active" : "CPU Only"
                }()
                let pillColor: Color = {
                    guard let st else { return Darkroom.secondary }
                    return (st.exists && st.mpsAvailable) ? WorkbenchPalette.emerald : Darkroom.amber
                }()
                HStack(alignment: .top, spacing: 10) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                        .padding(.top, 3)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(verbatim: gpuName)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            statusPill(pillText, color: pillColor)
                        }
                        Text(mpsAvailable
                             ? "Runs Metal 16-bit compositing on GPU and sets PYTORCH_ENABLE_MPS_FALLBACK=1 for Cellpose and Spotiflow."
                             : "Metal GPU accelerates 16-bit compositing. PyTorch MPS acceleration is \(st?.exists == true ? "unavailable in this Python environment (CPU fallback)" : "inactive until the unified Python suite is installed").")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .task {
            await suite.inspectIfNeeded()
        }
    }

    private var unifiedPythonSuiteCard: some View {
        let st = suite.status
        let exists = st?.exists ?? false
        let updatesCount = st?.updatesAvailableCount ?? 0
        let allCore = st?.allCoreInstalled ?? false
        let mpsReady = st?.mpsAvailable ?? false

        let statusBadge: (String, Color) = {
            if suite.isRunning {
                return ("Installing…", Darkroom.amber)
            }
            guard let st else {
                return ("Inspecting…", Darkroom.secondary)
            }
            if !st.exists {
                return ("Not Installed", Darkroom.amber)
            }
            if st.updatesAvailableCount > 0 {
                return ("\(st.updatesAvailableCount) Update\(st.updatesAvailableCount == 1 ? "" : "s")", Darkroom.amber)
            }
            if st.allCoreInstalled {
                return (st.mpsAvailable ? "Ready · MPS" : "Ready", WorkbenchPalette.emerald)
            }
            let coreTotal = ManagedPythonEnvironment.corePackages.filter(\.required).count
            let coreDone = st.packages.filter { $0.spec.required && $0.isInstalled }.count
            return ("\(coreDone)/\(coreTotal) Core", Darkroom.amber)
        }()

        let displayedPackages: [ManagedPackageStatus] = {
            let coreSpecs = ManagedPythonEnvironment.corePackages
            if let st {
                var list = st.packages
                let existingIDs = Set(list.map(\.spec.id))
                for spec in coreSpecs where !existingIDs.contains(spec.id) {
                    list.append(ManagedPackageStatus(spec: spec, installedVersion: nil, latestVersion: nil))
                }
                return list
            }
            return coreSpecs.map {
                ManagedPackageStatus(spec: $0, installedVersion: nil, latestVersion: nil)
            }
        }()

        let columns = [
            GridItem(.flexible(minimum: 180), spacing: 8),
            GridItem(.flexible(minimum: 180), spacing: 8)
        ]

        let dipsValidation = ManagedPythonEnvironment.validateDipsSourcePath(suite.dipsLocalSourcePath)
        let dipsInstalled = st?.packages.first(where: { $0.spec.id == "dips" })?.isInstalled ?? false

        return settingsCard(title: "Unified Python Suite (~/.fieldglass/env)", symbol: "shippingbox.fill") {
            HStack(spacing: 8) {
                statusDot(ok: exists && allCore)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: ManagedPythonEnvironment.defaultRootURL.path)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Text("Shared venv for Fieldglass and DIPSStudio (PyTorch MPS, CellposeSAM, Spotiflow, DIPS).")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                }
                Spacer(minLength: 6)
                if let pyVer = st?.pythonVersion {
                    statusPill("Py \(pyVer)", color: Color(red: 0.30, green: 0.79, blue: 0.94))
                }
                statusPill(st?.installerTool ?? (ManagedPythonEnvironment.findUV() != nil ? "uv" : "pip"), color: Darkroom.secondary)
                statusPill(statusBadge.0, color: statusBadge.1)
            }

            if let note = st?.note, !note.isEmpty, !suite.isRunning {
                Text(verbatim: note)
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.secondary)
            }

            if let err = suite.errorMessage {
                Text(verbatim: err)
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.clipRed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // 2-column compact package grid
            LazyVGrid(columns: columns, alignment: .leading, spacing: 5) {
                ForEach(displayedPackages) { pkg in
                    HStack(spacing: 6) {
                        Circle()
                            .fill(pkg.isInstalled ? WorkbenchPalette.emerald : (pkg.spec.required ? Darkroom.clipRed.opacity(0.75) : Darkroom.tertiary.opacity(0.6)))
                            .frame(width: 6, height: 6)
                        Text(verbatim: pkg.spec.id)
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if pkg.isEditable {
                            Text("editable (local)")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.30, green: 0.79, blue: 0.94))
                                .padding(.horizontal, 4.5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(red: 0.30, green: 0.79, blue: 0.94).opacity(0.14)))
                                .overlay(Capsule().strokeBorder(Color(red: 0.30, green: 0.79, blue: 0.94).opacity(0.32)))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        Spacer(minLength: 4)
                        if let installed = pkg.installedVersion {
                            if pkg.hasUpdate, let latest = pkg.latestVersion {
                                Text(verbatim: "\(installed) → \(latest)")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Darkroom.amber)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(Darkroom.amber.opacity(0.16)))
                                    .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.35)))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(2)
                            } else {
                                Text(verbatim: installed)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.emerald.opacity(0.95))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(2)
                            }
                        } else {
                            Text(verbatim: pkg.spec.required ? "missing" : "optional")
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(2)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.24)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(pkg.hasUpdate ? Darkroom.amber.opacity(0.35) : Darkroom.hairline))
                    .help(pkg.editableSourcePath.map { "\(pkg.spec.id) — \(pkg.spec.role) (editable: \($0))" } ?? "\(pkg.spec.id) — \(pkg.spec.role)")
                }
            }

            Divider().overlay(Darkroom.hairline)

            // Optional DIPS package source (GitHub URL, local repo, or wheel)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("DIPS Package Source (optional)")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    if exists && allCore && !suite.isRunning {
                        Button {
                            let source = dipsValidation.isValidForInstall
                                ? suite.dipsLocalSourcePath
                                : ManagedPythonEnvironment.defaultGitHubDipsURL
                            if !dipsValidation.isValidForInstall {
                                suite.setDipsLocalSourcePath(source)
                            }
                            runUnifiedSuiteInstall(upgrade: dipsInstalled, installCore: false)
                        } label: {
                            Label(
                                dipsInstalled ? "Update dips" : "Install RippeLab/dips",
                                systemImage: "arrow.down.circle"
                            )
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(dipsValidation.isInvalid)
                        .help("Install or update the DIPS CLI from \(dipsValidation.isValidForInstall ? suite.dipsLocalSourcePath : ManagedPythonEnvironment.defaultGitHubDipsURL)")
                    }
                }
                HStack(spacing: 6) {
                    TextField("git+https://github.com/RippeLab/dips.git or local path", text: Binding(
                        get: { suite.dipsLocalSourcePath },
                        set: { suite.setDipsLocalSourcePath($0) }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6).strokeBorder(
                            dipsValidation.isInvalid
                                ? Darkroom.clipRed.opacity(0.75)
                                : (dipsValidation.isValidForInstall ? WorkbenchPalette.emerald.opacity(0.6) : Darkroom.hairline)
                        )
                    )
                    .disabled(suite.isRunning)

                    if suite.dipsLocalSourcePath.trimmingCharacters(in: .whitespacesAndNewlines) != ManagedPythonEnvironment.defaultGitHubDipsURL {
                        Button("GitHub Preset") {
                            suite.setDipsLocalSourcePath(ManagedPythonEnvironment.defaultGitHubDipsURL)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(suite.isRunning)
                        .help(ManagedPythonEnvironment.defaultGitHubDipsURL)
                    }

                    if !suite.dipsLocalSourcePath.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button("Clear") { suite.setDipsLocalSourcePath("") }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(suite.isRunning)
                    }

                    Button("Browse…") {
                        if let picked = browseDipsLocalSource() {
                            suite.setDipsLocalSourcePath(picked)
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(suite.isRunning)
                }

                switch dipsValidation {
                case .empty:
                    EmptyView()
                case .validGitURL:
                    Text("Valid Git/HTTPS package URL.")
                        .font(.system(size: 9.5))
                        .foregroundStyle(WorkbenchPalette.emerald)
                case .validRepo:
                    Text("Valid local DIPS repository (editable install).")
                        .font(.system(size: 9.5))
                        .foregroundStyle(WorkbenchPalette.emerald)
                case .validWheel:
                    Text("Valid local Python wheel (.whl).")
                        .font(.system(size: 9.5))
                        .foregroundStyle(WorkbenchPalette.emerald)
                case .invalid(let reason):
                    Text(verbatim: reason)
                        .font(.system(size: 9.5))
                        .foregroundStyle(Darkroom.clipRed)
                }
            }

            // Action button bar
            HStack(spacing: 6) {
                if suite.isRunning {
                    Button {
                        suite.stop()
                    } label: {
                        Label("Stop", systemImage: "stop.fill")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .help("Stop running suite installation / update (SIGTERM)")

                    ProgressView().controlSize(.mini)
                    Text("Running inside ~/.fieldglass/env…")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                } else {
                    if !exists || !allCore {
                        Button {
                            runUnifiedSuiteInstall(upgrade: false)
                        } label: {
                            Label("Install Unified Suite", systemImage: "arrow.down.circle.fill")
                        }
                        .buttonStyle(EmeraldPillStyle())
                        .help("Create ~/.fieldglass/env and install PyTorch MPS, CellposeSAM, Spotiflow, and scientific I/O packages")
                    } else if updatesCount > 0 {
                        Button {
                            runUnifiedSuiteInstall(upgrade: true)
                        } label: {
                            Label("Update All Packages (\(updatesCount))", systemImage: "arrow.up.circle.fill")
                        }
                        .buttonStyle(EmeraldPillStyle())
                        .help("Upgrade all packages inside ~/.fieldglass/env to the latest PyPI releases")
                    } else {
                        Button {
                            runUnifiedSuiteInstall(upgrade: true)
                        } label: {
                            Label("Update All Packages", systemImage: "arrow.up.circle")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .help("Upgrade all packages inside ~/.fieldglass/env")
                    }

                    Button {
                        Task { @MainActor in
                            await suite.inspect(checkPyPIUpdates: true)
                            if let updated = suite.status {
                                if updated.checkedPyPI {
                                    let msg = updated.updatesAvailableCount > 0
                                        ? "\(updated.updatesAvailableCount) PyPI update(s) available in ~/.fieldglass/env"
                                        : "All checked packages in ~/.fieldglass/env are up to date"
                                    model.flashStatus(msg)
                                } else {
                                    model.flashStatus(updated.exists
                                        ? "Local versions refreshed (update solver offline)"
                                        : "Unified environment not installed yet")
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            if suite.isCheckingUpdates {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text("Check Updates")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(suite.isInspecting)
                    .help("Probe ~/.fieldglass/env and check PyPI for newer releases")

                    Button {
                        applyUnifiedEnvOverrides()
                    } label: {
                        Label("Use Unified Env", systemImage: "checkmark.seal")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Configure Fieldglass (DIPS, Cellpose, Spotiflow) to use ~/.fieldglass/env")

                    Spacer(minLength: 4)

                    if mpsReady {
                        Text("MPS")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(WorkbenchPalette.emerald)
                    }

                    Button {
                        revealUnifiedEnvInFinder()
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Reveal ~/.fieldglass/env in Finder")
                }
            }

            // Collapsible live streaming console
            if suite.isRunning || !suite.console.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Button {
                            suite.showConsole.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: suite.showConsole ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .bold))
                                Text("Installer Log")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if let code = suite.exitCode, !suite.isRunning {
                            statusPill(
                                suite.wasCancelled ? "Stopped" : (code == 0 ? "Completed" : "Exit \(code)"),
                                color: (code == 0 && !suite.wasCancelled) ? WorkbenchPalette.emerald : Darkroom.clipRed
                            )
                        }
                        Spacer()
                    }

                    if suite.showConsole {
                        ScrollViewReader { proxy in
                            ScrollView {
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(verbatim: suite.console)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Color(hex: 0xC8D3E0))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Color.clear.frame(height: 1).id("suite-console-end")
                                }
                                .padding(8)
                            }
                            .frame(height: 135)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Color(hex: 0x070A0E)))
                            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))
                            .onChange(of: suite.console.count) {
                                proxy.scrollTo("suite-console-end", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
    }

    private func runUnifiedSuiteInstall(upgrade: Bool, installCore: Bool = true) {
        let appModel = model
        suite.startInstallOrUpdate(upgrade: upgrade, installCore: installCore) { code, cancelled in
            if code == 0, !cancelled {
                Self.applyUnifiedEnvOverrides(to: appModel, silent: true)
                let label: String
                if !installCore {
                    label = upgrade ? "Updated dips in ~/.fieldglass/env" : "Installed dips in ~/.fieldglass/env"
                } else {
                    label = upgrade ? "Updated unified Python suite (~/.fieldglass/env)" : "Installed unified Python suite (~/.fieldglass/env)"
                }
                appModel.flashStatus(label)
            } else if cancelled {
                appModel.flashStatus("Unified Python suite setup stopped")
            } else {
                appModel.flashStatus("Unified Python suite setup exited with status \(code)")
            }
        }
    }

    private func applyUnifiedEnvOverrides(silent: Bool = false) {
        Self.applyUnifiedEnvOverrides(to: model, silent: silent)
    }

    @MainActor
    private static func applyUnifiedEnvOverrides(to appModel: AppModel, silent: Bool) {
        let fm = FileManager.default
        let pyURL = ManagedPythonEnvironment.defaultPythonURL
        let dipsURL = ManagedPythonEnvironment.defaultDIPSURL
        appModel.runner.setCellposePythonOverride(fm.isExecutableFile(atPath: pyURL.path) ? pyURL.path : "")
        appModel.runner.setSpotiflowPythonOverride(fm.isExecutableFile(atPath: pyURL.path) ? pyURL.path : "")
        appModel.runner.setExecutableOverride(fm.isExecutableFile(atPath: dipsURL.path) ? dipsURL.path : "")
        if !silent {
            if fm.isExecutableFile(atPath: pyURL.path) {
                appModel.flashStatus("Using unified Python suite at ~/.fieldglass/env")
            } else {
                appModel.flashStatus("Cleared custom overrides (install ~/.fieldglass/env to activate unified suite)")
            }
        }
    }

    private func revealUnifiedEnvInFinder() {
        let fm = FileManager.default
        let root = ManagedPythonEnvironment.defaultRootURL
        if fm.fileExists(atPath: root.path) {
            NSWorkspace.shared.activateFileViewerSelecting([root])
        } else {
            let parent = root.deletingLastPathComponent()
            if fm.fileExists(atPath: parent.path) {
                NSWorkspace.shared.activateFileViewerSelecting([parent])
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([fm.homeDirectoryForCurrentUser])
            }
        }
    }

    private func browseDipsLocalSource() -> String? {
        let panel = NSOpenPanel()
        panel.title = "Select Local DIPS Repository Folder or .whl File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = false
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func executableOverrideRow(
        title: String,
        resolvedURL: URL?,
        overrideValue: String,
        placeholder: String,
        onChange: @escaping (String) -> Void,
        onBrowse: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                statusDot(ok: resolvedURL != nil)
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                statusPill(
                    resolvedURL != nil ? "Detected" : "Not Found",
                    color: resolvedURL != nil ? WorkbenchPalette.emerald : Darkroom.clipRed
                )
            }

            HStack(spacing: 6) {
                TextField(placeholder, text: Binding(
                    get: { overrideValue },
                    set: { onChange($0) }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.35)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))

                if !overrideValue.trimmingCharacters(in: .whitespaces).isEmpty {
                    Button("Auto") { onChange("") }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Clear custom override and use automatic detection")
                }

                Button("Browse…", action: onBrowse)
                    .buttonStyle(DarkroomButtonStyle(compact: true))
            }

            if let resolvedURL {
                Text(verbatim: "Resolved: \(resolvedURL.path)")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
    }

    private func browseExecutable(title: String) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private func installCLIBinary() {
        let fm = FileManager.default
        let appBinary = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/Fieldglass").path
        let exe = fm.isExecutableFile(atPath: appBinary)
            ? appBinary
            : (Bundle.main.executableURL?.path ?? appBinary)
        let targetDir = fm.fileExists(atPath: "/opt/homebrew/bin") ? "/opt/homebrew/bin" : "/usr/local/bin"
        let linkPath = "\(targetDir)/fieldglass"
        do {
            if (try? fm.attributesOfItem(atPath: linkPath)) != nil {
                try fm.removeItem(atPath: linkPath)
            }
            try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: exe)
            cliInstallError = nil
            cliRefreshToken &+= 1
            model.flashStatus("Installed `fieldglass` CLI tool at \(linkPath)")
        } catch {
            cliInstallError = "Could not link \(linkPath): \(error.localizedDescription) — run: ln -sf '\(exe)' '\(linkPath)'"
        }
    }

    // MARK: - Tab 5: AI / MCP & CLI

    private var aiMCPAndCLITab: some View {
        let _ = cliRefreshToken
        let cliPath: String? = [
            "/opt/homebrew/bin/fieldglass",
            "/usr/local/bin/fieldglass",
        ].first { FileManager.default.fileExists(atPath: $0) }
        let sampleJSON = FieldglassMCPServer.sampleClientConfigJSON()

        return VStack(alignment: .leading, spacing: 12) {
            settingsCard(title: "Command-Line Tool (`fieldglass`)", symbol: "apple.terminal") {
                HStack(spacing: 10) {
                    statusDot(ok: cliPath != nil)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("CLI Binary Status")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text(verbatim: cliPath ?? "Not symlinked in /opt/homebrew/bin/fieldglass or /usr/local/bin/fieldglass")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(cliPath != nil ? Darkroom.secondary : Darkroom.amber)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    statusPill(
                        cliPath != nil ? "Installed" : "Not Linked",
                        color: cliPath != nil ? WorkbenchPalette.emerald : Darkroom.amber
                    )
                    Button {
                        installCLIBinary()
                    } label: {
                        Label(cliPath != nil ? "Re-link CLI" : "Install CLI Tool", systemImage: "link.badge.plus")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Create a symlink for `fieldglass` in /opt/homebrew/bin or /usr/local/bin")
                }
                if let cliInstallError {
                    Text(verbatim: cliInstallError)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.clipRed)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            settingsCard(title: "Native MCP Server (`fieldglass --mcp`)", symbol: "cpu.fill") {
                HStack(spacing: 8) {
                    statusDot(ok: true)
                    Text("JSON-RPC 2.0 stdio server built directly into FieldglassCore")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                    Spacer()
                    statusPill("12 Tools", color: Color(red: 0.14, green: 0.90, blue: 0.96))
                }

                Text("Exposes 12 tools for image inspection, previews, ROIs, thresholding, colocalization, seams, spots, and spatial bundles over stdio.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text(verbatim: sampleJSON)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.text.opacity(0.88))
                    .textSelection(.enabled)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.42)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))

                HStack {
                    Spacer()
                    Button {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(sampleJSON, forType: .string)
                        copiedMCPConfig = true
                        model.flashStatus("Copied MCP server config JSON (paste into Claude Desktop, Cursor, or .mcp.json)")
                        Task { @MainActor in
                            try? await Task.sleep(for: .seconds(2.0))
                            copiedMCPConfig = false
                        }
                    } label: {
                        Label(
                            copiedMCPConfig ? "Copied MCP Server Config JSON" : "Copy MCP Server Config JSON",
                            systemImage: copiedMCPConfig ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true, active: copiedMCPConfig))
                }
            }
        }
    }

    // MARK: - Shared Card Chrome

    private func settingsCard<Content: View>(
        title: String,
        symbol: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.emerald)
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
            }
            content()
        }
        .padding(.horizontal, DarkroomMetrics.spaceMD)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
    }

    private func statusDot(ok: Bool) -> some View {
        Circle()
            .fill(ok ? WorkbenchPalette.emerald : Darkroom.clipRed)
            .frame(width: 8, height: 8)
    }

    private func statusPill(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.15)))
            .overlay(Capsule().strokeBorder(color.opacity(0.32)))
    }
}

// MARK: - Unified Python Suite Controller (Preferences Tab)

@MainActor
@Observable
final class ManagedSuiteController {
    static let dipsLocalSourceKey = "FGDipsLocalSourcePath"

    var status: ManagedEnvironmentStatus?
    var isInspecting = false
    var isCheckingUpdates = false
    var isRunning = false
    var console = ""
    var showConsole = false
    var exitCode: Int32?
    var wasCancelled = false
    var errorMessage: String?
    var dipsLocalSourcePath: String = UserDefaults.standard.string(forKey: dipsLocalSourceKey) ?? ""

    @ObservationIgnored private var process: DIPSRunningProcess?
    @ObservationIgnored private var runToken = 0
    @ObservationIgnored private var hasInitialInspect = false

    func setDipsLocalSourcePath(_ path: String) {
        dipsLocalSourcePath = path
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.dipsLocalSourceKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: Self.dipsLocalSourceKey)
        }
    }

    func inspectIfNeeded() async {
        guard !hasInitialInspect, !isInspecting else { return }
        hasInitialInspect = true
        await inspect(checkPyPIUpdates: false)
    }

    func inspect(checkPyPIUpdates: Bool) async {
        guard !isInspecting else { return }
        isInspecting = true
        if checkPyPIUpdates { isCheckingUpdates = true }
        defer {
            isInspecting = false
            isCheckingUpdates = false
        }
        status = await ManagedPythonEnvironment.inspect(checkPyPIUpdates: checkPyPIUpdates)
    }

    func startInstallOrUpdate(
        upgrade: Bool,
        installCore: Bool = true,
        onComplete: (@MainActor @Sendable (Int32, Bool) -> Void)? = nil
    ) {
        guard !isRunning else { return }
        errorMessage = nil
        exitCode = nil
        wasCancelled = false
        console = {
            if !installCore {
                return "$ Installing dips into unified Python suite at \(ManagedPythonEnvironment.defaultRootURL.path)…\n"
            }
            return upgrade
                ? "$ Updating unified Python suite at \(ManagedPythonEnvironment.defaultRootURL.path)…\n"
                : "$ Installing unified Python suite at \(ManagedPythonEnvironment.defaultRootURL.path)…\n"
        }()
        showConsole = true
        isRunning = true
        runToken += 1
        let token = runToken

        do {
            let proc = try ManagedPythonEnvironment.startInstallOrUpdate(
                upgrade: upgrade,
                installCore: installCore,
                dipsSourcePath: dipsLocalSourcePath
            ) { [weak self] chunk in
                Task { @MainActor [weak self] in
                    self?.appendConsole(chunk, token: token)
                }
            }
            process = proc
            Task { @MainActor [weak self] in
                let code = await proc.waitForExit()
                guard let self, self.runToken == token else { return }
                self.exitCode = code
                self.isRunning = false
                self.process = nil
                let cancelled = self.wasCancelled
                if code == 0, !cancelled {
                    await self.inspect(checkPyPIUpdates: false)
                }
                onComplete?(code, cancelled)
            }
        } catch {
            isRunning = false
            errorMessage = error.localizedDescription
            console += "\nERROR: \(error.localizedDescription)\n"
        }
    }

    func stop() {
        guard isRunning else { return }
        wasCancelled = true
        console += "\n⏹ Stop requested (SIGTERM)…\n"
        process?.cancel()
    }

    private func appendConsole(_ raw: String, token: Int) {
        guard token == runToken else { return }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        for ch in normalized {
            if ch == "\r" {
                if let nl = console.lastIndex(of: "\n") {
                    console.removeSubrange(console.index(after: nl)...)
                } else {
                    console = ""
                }
            } else {
                console.append(ch)
            }
        }
        if console.count > 80_000 {
            console = "… (older output trimmed)\n" + String(console.suffix(60_000))
        }
    }
}
