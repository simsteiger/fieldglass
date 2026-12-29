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
    @ViewState private var scaleBarDefault: Bool = (UserDefaults.standard.object(forKey: "FGShowScaleBar") as? Bool) ?? true
    private var suite: ManagedSuiteController { model.pythonSuite }

    private var resolvedDarkroomTarget: AppModel {
        if let candidate = AppDelegate.activeDarkroomModel, !candidate.isQuickView {
            return candidate
        }
        if let candidate = AppDelegate.activeWindowModel, !candidate.isQuickView {
            return candidate
        }
        return model
    }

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
                .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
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
                .padding(.top, 10)
                .padding(.bottom, 18)
            }
            .scrollIndicators(.automatic)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            footerBar
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            scaleBarDefault = (UserDefaults.standard.object(forKey: "FGShowScaleBar") as? Bool) ?? true
        }
        .onReceive(NotificationCenter.default.publisher(for: .fieldglassPreferencesDidChange).receive(on: DispatchQueue.main)) { _ in
            scaleBarDefault = (UserDefaults.standard.object(forKey: "FGShowScaleBar") as? Bool) ?? true
        }
        .onReceive(NotificationCenter.default.publisher(for: .fieldglassHotKeyDidChange).receive(on: DispatchQueue.main)) { _ in
            hotKeyPresetTitle = QuickViewHotKeyPreset.stored.title
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            activeWindowRevision &+= 1
        }
    }

    // MARK: - Top Tab Strip

    private var tabHeader: some View {
        let tabOptions: [(value: PreferencesTab, title: String, systemImage: String?, dotColor: Color?)] =
            PreferencesTab.allCases.map { tab in
                (value: tab, title: tab.rawValue, systemImage: Optional(tab.symbol), dotColor: Color?.none)
            }
        return DarkroomSegmentedSwitch(
            richOptions: tabOptions,
            selection: activeTab,
            compact: false,
            fill: true
        ) { next in
            model.activePreferencesTab = next
        }
        .padding(.horizontal, DarkroomMetrics.spaceLG)
        .padding(.vertical, DarkroomMetrics.spaceSM)
        .background(Darkroom.sidebar)
    }

    private var footerBar: some View {
        let _ = activeWindowRevision
        let activeTarget = resolvedDarkroomTarget
        let activeError: (message: String, clear: () -> Void)? = {
            if let err = model.errorMessage, !err.isEmpty {
                return (err, { model.errorMessage = nil })
            }
            if activeTarget !== model, let err = activeTarget.errorMessage, !err.isEmpty {
                return (err, { activeTarget.errorMessage = nil })
            }
            return nil
        }()
        let activeStatus: String? = {
            if let st = model.statusMessage, !st.isEmpty { return st }
            if activeTarget !== model, let st = activeTarget.statusMessage, !st.isEmpty { return st }
            return nil
        }()

        return HStack(spacing: 10) {
            if let activeError {
                HStack(spacing: 5) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.clipRed)
                    Text(verbatim: activeError.message)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.clipRed)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(activeError.message)
                    Button {
                        activeError.clear()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss error")
                }
            } else if let activeStatus {
                HStack(spacing: 5) {
                    Circle()
                        .fill(WorkbenchPalette.emerald)
                        .frame(width: 6, height: 6)
                    Text(verbatim: activeStatus)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(activeStatus)
                }
            } else {
                Text("Changes apply immediately.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
            }
            Spacer(minLength: 8)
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

        return VStack(alignment: .leading, spacing: 10) {
            settingsCard {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Default Workspace Mode")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Auto uses Simple for plain images and Advanced when masks, spots, ROIs, or DIPS data exist · ⌥⌘E")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    DarkroomSegmentedSwitch(
                        options: WorkspaceModePreference.allCases.map { pref in
                            (value: pref, title: pref == .auto ? "Auto" : pref.rawValue)
                        },
                        selection: model.workspaceModePreference,
                        compact: true
                    ) { pref in
                        model.setWorkspaceModePreference(pref)
                    }
                    .fixedSize()
                }
            }

            settingsCard(title: "Channel cards & playback") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Channel Card Density")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Focus expands the selected channel and keeps others compact · ⌥⌘L")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    DarkroomSegmentedSwitch(
                        options: [
                            (value: ChannelDensityChoice.auto, title: "Focus"),
                            (value: ChannelDensityChoice.detailed, title: "Detailed"),
                            (value: ChannelDensityChoice.compact, title: "Compact"),
                        ],
                        selection: densityChoice,
                        compact: true
                    ) { choice in
                        switch choice {
                        case .auto: model.setCompactChannelCards(nil)
                        case .detailed: model.setCompactChannelCards(false)
                        case .compact: model.setCompactChannelCards(true)
                        }
                    }
                    .fixedSize()
                }

                formRowDivider

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cine Playback Speed")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Z / T playback · \\")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 6) {
                        DarkroomSegmentedSwitch(
                            options: AppModel.supportedCineFPS.map { (value: $0, title: "\($0)") },
                            selection: model.cineFPS,
                            compact: true,
                            helpText: "Frames per second for Z / T cine playback"
                        ) { fps in
                            model.setCineFPS(fps)
                        }
                        .fixedSize()
                        Text("fps")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize()
                    }
                }
            }

            settingsCard(title: "Canvas rendering & overlays") {
                PreferenceToggleRow(
                    title: "Calibrated Scale Bar Default",
                    subtitle: "Shown whenever µm/px calibration is present",
                    shortcut: "B",
                    isOn: Binding(
                        get: { scaleBarDefault },
                        set: { enabled in
                            scaleBarDefault = enabled
                            model.setScaleBarDefault(enabled)
                        }
                    )
                )

                formRowDivider

                PreferenceToggleRow(
                    title: "Pixel Grid at ≥800% Zoom",
                    subtitle: "1-px borders at high zoom (excluded from exports)",
                    isOn: Binding(
                        get: { model.showPixelGrid },
                        set: { _ in model.togglePixelGrid() }
                    )
                )

                formRowDivider

                PreferenceToggleRow(
                    title: "Keep bright puncta when zoomed out",
                    subtitle: "Peak-preserving max-MIP downsampling below 100% zoom",
                    isOn: Binding(
                        get: { model.peakPreservingMip },
                        set: { _ in model.togglePeakPreservingMip() }
                    )
                )
            }

            settingsCard(
                title: "Floating utility panels",
                subtitle: "Pinned panels stay above the canvas when clicking the image."
            ) {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(minimum: 180), spacing: 20, alignment: .leading),
                        GridItem(.flexible(minimum: 180), spacing: 20, alignment: .leading),
                    ],
                    alignment: .leading,
                    spacing: 4
                ) {
                    floatingToggle("ROI Manager", kind: .roiManager)
                    floatingToggle("Masks", kind: .maskManager)
                    floatingToggle("Spots", kind: .spotManager)
                    floatingToggle("Analysis Studio", kind: .analysisStudio)
                    floatingToggle("3D Orthogonal Z-View", kind: .zOrtho)
                    floatingToggle("Export", kind: .exportStudio)
                    floatingToggle("Spatial Workbench", kind: .spatialCompanion)
                    floatingToggle("Pipeline & AI Runner", kind: .runner)
                    floatingToggle("Folder Lightbox", kind: .folderLightbox)
                    floatingToggle("Stitch QC", kind: .stitchInspector)
                    floatingToggle("Raw .ims Grid", kind: .imsTileGrid)
                    floatingToggle("Process QC", kind: .processInspector)
                    floatingToggle("Kymograph", kind: .kymograph)
                    floatingToggle("Shortcuts", kind: .shortcuts)
                }

                HStack(spacing: 8) {
                    Spacer(minLength: 6)
                    Button("Default Pins") {
                        applyFloatingDefaults(
                            [.roiManager, .maskManager, .spotManager, .analysisStudio],
                            toast: "Restored default floating panel pins"
                        )
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Pin ROI Manager, Masks, Spots, and Analysis Studio by default")

                    Button("Unpin All") {
                        applyFloatingDefaults([], toast: "Unpinned all floating utility panels")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(model.floatingSubwindows.isEmpty)
                    .help("Unpin every floating utility panel")
                }
                .padding(.top, 2)

                formRowDivider

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Window Positions & Sizes")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Clear saved panel frames and re-center utility windows on the active display.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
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

                formRowDivider

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("QuickView Global Hotkey")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.text)
                        Text("Change anytime from the menu bar icon")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    shortcutBadge(hotKeyPresetTitle)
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
        DarkroomSwitchToggle(
            title,
            isOn: Binding(
                get: { model.isSubwindowFloating(kind) },
                set: { _ in model.toggleSubwindowFloating(kind) }
            ),
            compact: true,
            fill: true
        )
    }

    // MARK: - Tab 2: Sidebar & Auto-Save

    private var sidebarAndAutoSaveTab: some View {
        let _ = activeWindowRevision
        let sidecarTarget = resolvedDarkroomTarget
        return VStack(alignment: .leading, spacing: 14) {
            settingsCard(title: "Resizable sidebar layout") {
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
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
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

            settingsCard(title: "Default collapsed sidebar modules") {
                Text("Choose which modules start collapsed in Advanced mode:")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)

                sidebarModuleRow(
                    id: "pipeline",
                    title: "DIPS Pipeline & Stepper",
                    detail: "IMS → Process → Denoise → Stitch → Segment → Stats rail"
                )
                formRowDivider
                sidebarModuleRow(
                    id: "timeseries",
                    title: "Time-Series / Bleaching",
                    detail: "Multi-channel T-trajectory plot & photobleaching retention curves"
                )
                formRowDivider
                sidebarModuleRow(
                    id: "spotiflow",
                    title: "Spotiflow Spots",
                    detail: "Per-channel spot toggles, probability sliders & Investigator launcher"
                )
                formRowDivider
                sidebarModuleRow(
                    id: "spatial",
                    title: "Spatial Companion",
                    detail: "Cross-modality partner controls, transcripts & BigWarp overlay"
                )
            }

            settingsCard(title: "Auto-save ROIs & masks sidecar") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        DarkroomSwitchToggle(
                            "Auto-Save ROIs & Masks Sidecar",
                            isOn: Binding(
                                get: { sidecarTarget.autoSaveROIsAndMasks },
                                set: { sidecarTarget.setAutoSaveROIsAndMasks($0) }
                            ),
                            compact: true,
                            fill: true
                        )

                        if sidecarTarget.bundle != nil {
                            Button("Save Sidecar Now") {
                                sidecarTarget.saveSidecarROIsAndMasksNow(silent: false)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .help("Write sidecar ROIs and mask layers beside the active image right now")
                        }
                    }

                    Text("Saves <stem>.fieldglass_rois.zip and unsaved *_mask.tif files beside the image and restores them when reopening that image.")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func sidebarModuleRow(id: String, title: String, detail: String) -> some View {
        let collapsed = model.isSidebarModuleCollapsed(id)
        return VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 8) {
                DarkroomSwitchToggle(
                    title,
                    isOn: Binding(
                        get: { collapsed },
                        set: { _ in model.toggleSidebarModule(id) }
                    ),
                    compact: true,
                    fill: true
                )
                statusPill(
                    collapsed ? "Collapsed" : "Expanded",
                    color: collapsed ? Darkroom.secondary : WorkbenchPalette.emerald
                )
                .fixedSize()
            }
            Text(verbatim: detail)
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.tertiary)
        }
    }

    // MARK: - Tab 3: Fiji & LUTs

    private var fijiAndLUTsTab: some View {
        let _ = activeWindowRevision
        let fijiURL = FijiBridge.fijiURL()
        let bigWarpInstalled = FijiBigWarpLauncher.isBigWarpInstalled(in: fijiURL)
        let rsFishInstalled = FijiRSFishLauncher.isRSFishInstalled(in: fijiURL)

        return VStack(alignment: .leading, spacing: 14) {
            settingsCard(title: "Fiji / ImageJ integration") {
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

                formRowDivider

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

                formRowDivider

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

                formRowDivider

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

            settingsCard(title: "Fiji / ImageJ lookup tables (.lut)") {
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
        return VStack(alignment: .leading, spacing: 14) {
            unifiedPythonSuiteCard

            settingsCard(title: "External CLI & Python environments") {
                ExecutableOverrideRow(
                    title: "DIPS CLI (`dips`)",
                    resolvedURL: model.runner.executable,
                    overrideValue: model.runner.executableOverride,
                    placeholder: model.runner.executable?.path ?? "/path/to/.venv/bin/dips",
                    onCommit: { model.runner.setExecutableOverride($0) },
                    onBrowse: { browseExecutable(title: "Select dips Executable") }
                )

                formRowDivider

                ExecutableOverrideRow(
                    title: "Cellpose Python (`cellpose` / `cpsam`)",
                    resolvedURL: model.runner.cellposePython,
                    overrideValue: model.runner.cellposePythonOverride,
                    placeholder: model.runner.cellposePython?.path ?? "/path/to/.venv/bin/python",
                    onCommit: { model.runner.setCellposePythonOverride($0) },
                    onBrowse: { browseExecutable(title: "Select Python with cellpose Installed") }
                )

                formRowDivider

                ExecutableOverrideRow(
                    title: "Spotiflow Python (`spotiflow`)",
                    resolvedURL: model.runner.spotiflowPython,
                    overrideValue: model.runner.spotiflowPythonOverride,
                    placeholder: model.runner.spotiflowPython?.path ?? "/path/to/.venv/bin/python",
                    onCommit: { model.runner.setSpotiflowPythonOverride($0) },
                    onBrowse: { browseExecutable(title: "Select Python with spotiflow Installed") }
                )
            }

            settingsCard(title: "Apple Silicon Metal & PyTorch MPS") {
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

        return settingsCard(title: "Unified Python suite (~/.fieldglass/env)") {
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
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color(red: 0.30, green: 0.79, blue: 0.94))
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(red: 0.30, green: 0.79, blue: 0.94).opacity(0.14)))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        Spacer(minLength: 4)
                        if let installed = pkg.installedVersion {
                            if pkg.hasUpdate, let latest = pkg.latestVersion {
                                Text(verbatim: "\(installed) → \(latest)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(Darkroom.amber)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Capsule().fill(Darkroom.amber.opacity(0.16)))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(2)
                            } else {
                                Text(verbatim: installed)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(WorkbenchPalette.emerald.opacity(0.95))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .layoutPriority(2)
                            }
                        } else {
                            Text(verbatim: pkg.spec.required ? "missing" : "optional")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(2)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.well))
                    .help(pkg.editableSourcePath.map { "\(pkg.spec.id) — \(pkg.spec.role) (editable: \($0))" } ?? "\(pkg.spec.id) — \(pkg.spec.role)")
                }
            }

            formRowDivider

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
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .darkroomField(height: 26)
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(
                            dipsValidation.isInvalid
                                ? Darkroom.clipRed.opacity(0.75)
                                : (dipsValidation.isValidForInstall ? WorkbenchPalette.emerald.opacity(0.55) : Color.clear)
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
                        .font(.system(size: 10))
                        .foregroundStyle(WorkbenchPalette.emerald)
                case .validRepo:
                    Text("Valid local DIPS repository (editable install).")
                        .font(.system(size: 10))
                        .foregroundStyle(WorkbenchPalette.emerald)
                case .validWheel:
                    Text("Valid local Python wheel (.whl).")
                        .font(.system(size: 10))
                        .foregroundStyle(WorkbenchPalette.emerald)
                case .invalid(let reason):
                    Text(verbatim: reason)
                        .font(.system(size: 10))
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
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                        .help("Create ~/.fieldglass/env and install PyTorch MPS, CellposeSAM, Spotiflow, and scientific I/O packages")
                    } else if updatesCount > 0 {
                        Button {
                            runUnifiedSuiteInstall(upgrade: true)
                        } label: {
                            Label("Update All Packages (\(updatesCount))", systemImage: "arrow.up.circle.fill")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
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
                    .disabled(!exists)
                    .help(exists
                          ? "Configure Fieldglass (Cellpose, Spotiflow, and DIPS if installed) to use ~/.fieldglass/env"
                          : "Install the unified Python suite at ~/.fieldglass/env first")

                    Spacer(minLength: 4)

                    if mpsReady {
                        Text("MPS")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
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
                                        .foregroundStyle(Darkroom.text.opacity(0.88))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Color.clear.frame(height: 1).id("suite-console-end")
                                }
                                .padding(8)
                            }
                            .frame(height: 135)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.well))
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
        let hasPython = fm.isExecutableFile(atPath: pyURL.path)
        let hasDips = fm.isExecutableFile(atPath: dipsURL.path)
        if hasPython {
            appModel.runner.setCellposePythonOverride(pyURL.path)
            appModel.runner.setSpotiflowPythonOverride(pyURL.path)
        }
        if hasDips {
            appModel.runner.setExecutableOverride(dipsURL.path)
        }
        if !silent {
            if hasPython {
                let suffix = hasDips ? "" : " (kept existing dips CLI path)"
                appModel.flashStatus("Using unified Python suite at ~/.fieldglass/env\(suffix)")
            } else {
                appModel.flashStatus("Unified Python suite is not installed at ~/.fieldglass/env")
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
        let _ = activeWindowRevision
        let _ = cliRefreshToken
        let cliPath: String? = [
            "/opt/homebrew/bin/fieldglass",
            "/usr/local/bin/fieldglass",
        ].first { FileManager.default.fileExists(atPath: $0) }
        let sampleJSON = FieldglassMCPServer.sampleClientConfigJSON()

        return VStack(alignment: .leading, spacing: 14) {
            settingsCard(title: "Command-line tool (`fieldglass`)") {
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

            settingsCard(title: "Native MCP server (`fieldglass --mcp`)") {
                HStack(spacing: 8) {
                    statusDot(ok: true)
                    Text("JSON-RPC 2.0 stdio server built directly into FieldglassCore")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                    Spacer()
                    statusPill("12 Tools", color: Color(hex: 0x56B4D3))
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
                    .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.well))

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

    // MARK: - Shared Form Group Chrome

    private var formRowDivider: some View {
        Rectangle()
            .fill(Darkroom.hairline)
            .frame(height: 1)
    }

    private func shortcutBadge(_ keys: String) -> some View {
        Text(verbatim: keys)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(Darkroom.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                    .fill(Color.white.opacity(0.08))
            )
            .fixedSize()
    }

    private func settingsCard<Content: View>(
        title: String? = nil,
        subtitle: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if let title, !title.isEmpty {
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.leading, 4)
            }

            VStack(alignment: .leading, spacing: 8) {
                if let subtitle, !subtitle.isEmpty {
                    Text(verbatim: subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                content()
            }
            .padding(.horizontal, DarkroomMetrics.spaceMD)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                    .fill(Darkroom.card)
            )
        }
    }

    private func statusDot(ok: Bool) -> some View {
        Circle()
            .fill(ok ? WorkbenchPalette.emerald : Darkroom.clipRed)
            .frame(width: 8, height: 8)
    }

    private func statusPill(_ text: String, color: Color) -> some View {
        Text(verbatim: text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .foregroundStyle(color)
            .background(Capsule().fill(color.opacity(0.14)))
    }
}

private struct ExecutableOverrideRow: View {
    let title: String
    let resolvedURL: URL?
    let overrideValue: String
    let placeholder: String
    let onCommit: (String) -> Void
    let onBrowse: () -> String?

    @ViewState private var draft: String
    @FocusState private var isFocused: Bool

    init(
        title: String,
        resolvedURL: URL?,
        overrideValue: String,
        placeholder: String,
        onCommit: @escaping (String) -> Void,
        onBrowse: @escaping () -> String?
    ) {
        self.title = title
        self.resolvedURL = resolvedURL
        self.overrideValue = overrideValue
        self.placeholder = placeholder
        self.onCommit = onCommit
        self.onBrowse = onBrowse
        self._draft = ViewState(initialValue: overrideValue)
    }

    private func commitDraftIfChanged() {
        if draft != overrideValue {
            onCommit(draft)
        }
    }

    var body: some View {
        let statusColor = resolvedURL != nil ? WorkbenchPalette.emerald : Darkroom.clipRed
        let hasOverrideText = !draft.trimmingCharacters(in: .whitespaces).isEmpty
            || !overrideValue.trimmingCharacters(in: .whitespaces).isEmpty

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 8, height: 8)
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Text(verbatim: resolvedURL != nil ? "Detected" : "Not Found")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .foregroundStyle(statusColor)
                    .background(Capsule().fill(statusColor.opacity(0.14)))
            }

            HStack(spacing: 6) {
                TextField(placeholder, text: $draft)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .darkroomField(height: 26)
                    .focused($isFocused)
                    .onSubmit {
                        commitDraftIfChanged()
                        isFocused = false
                    }

                if hasOverrideText {
                    Button("Auto") {
                        draft = ""
                        isFocused = false
                        onCommit("")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Clear custom override and use automatic detection")
                }

                Button("Browse…") {
                    if let path = onBrowse() {
                        draft = path
                        isFocused = false
                        onCommit(path)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }

            if let resolvedURL {
                Text(verbatim: "Resolved: \(resolvedURL.path)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .onAppear {
            if draft != overrideValue {
                draft = overrideValue
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused {
                commitDraftIfChanged()
            }
        }
        .onChange(of: overrideValue) { _, newValue in
            if draft != newValue {
                draft = newValue
            }
        }
        .onDisappear {
            commitDraftIfChanged()
        }
    }
}

private struct PreferenceToggleRow: View {
    let title: String
    let subtitle: String
    var shortcut: String? = nil
    @Binding var isOn: Bool

    @ViewState private var isHovered = false

    var body: some View {
        let trackFill: Color = isOn
            ? Color(hex: 0x2FA878)
            : Color.white.opacity(isHovered ? 0.20 : 0.14)
        let subtitleText: String = {
            if let shortcut, !shortcut.isEmpty {
                return "\(subtitle) · \(shortcut)"
            }
            return subtitle
        }()

        Button {
            isOn.toggle()
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: subtitleText)
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                ZStack {
                    Capsule()
                        .fill(trackFill)
                        .frame(width: 26, height: 14)

                    Circle()
                        .fill(Color.white.opacity(isOn ? 0.98 : 0.88))
                        .frame(width: 10, height: 10)
                        .shadow(color: .black.opacity(0.35), radius: 1, y: 0.5)
                        .offset(x: isOn ? 6 : -6)
                }
                .animation(.easeOut(duration: 0.14), value: isOn)
            }
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(isHovered ? Color.white.opacity(0.04) : Color.clear)
                    .padding(.horizontal, -4)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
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
