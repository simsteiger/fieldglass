import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Spatial Imaging (Native Resizable Subwindow · 3 Tabs)

private struct SpatialPointsAnalyticsCache: Equatable, Sendable {
    let generation: Int
    let bundleURL: URL?
    let totalPoints: Int
    let reassignedCount: Int
    let zConflictCount: Int
    let meanStability: Double
    let stabilityBins: [Int]
    let reassignedBins: [Int]
    let zConflictBins: [Int]
    let reassignedZConflictBins: [Int]
    let derivedFragileCells: [SpatialFragileCell]

    static let empty = SpatialPointsAnalyticsCache(
        generation: -1,
        bundleURL: nil,
        totalPoints: 0,
        reassignedCount: 0,
        zConflictCount: 0,
        meanStability: 1.0,
        stabilityBins: Array(repeating: 0, count: 50),
        reassignedBins: Array(repeating: 0, count: 50),
        zConflictBins: Array(repeating: 0, count: 50),
        reassignedZConflictBins: Array(repeating: 0, count: 50),
        derivedFragileCells: []
    )
}

private struct SpatialFilteredStabilityState: Equatable, Sendable {
    let bins: [Int]
    let activeCount: Int
    let totalCount: Int

    static let empty = SpatialFilteredStabilityState(
        bins: Array(repeating: 0, count: 50),
        activeCount: 0,
        totalCount: 0
    )
}

struct SpatialWorkbenchView: View {
    let model: AppModel
    @ViewState private var geneSearch: String = ""
    @FocusState private var isGeneFilterFocused: Bool
    @ViewState private var verdictNote: String = ""
    @ViewState private var bigWarpSortSpec: ScientificSortSpec? = nil
    @ViewState private var selectedBigWarpID: String? = nil
    @ViewState private var validationSortSpec: ScientificSortSpec? = nil
    @ViewState private var selectedValidationID: String? = nil
    @ViewState private var fragileSortSpec: ScientificSortSpec? = nil
    @ViewState private var selectedFragileID: String? = nil
    @ViewState private var priorityROISortSpec: ScientificSortSpec? = nil
    @ViewState private var pointsAnalytics: SpatialPointsAnalyticsCache = .empty
    @ViewState private var analyticsToken: Int = 0
    @ViewState private var analyticsTask: Task<Void, Never>? = nil
    @ViewState private var filteredStabilityState: SpatialFilteredStabilityState = .empty
    @ViewState private var filteredBinsToken: Int = 0
    @ViewState private var filteredBinsTask: Task<Void, Never>? = nil

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            Group {
                switch model.activeSpatialTab {
                case .registration:
                    registrationTab
                case .segmentation:
                    segmentationTab
                case .adjudication:
                    adjudicationTab
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            refreshPointsAnalyticsIfNeeded()
        }
        .onDisappear {
            analyticsTask?.cancel()
            analyticsTask = nil
            filteredBinsTask?.cancel()
            filteredBinsTask = nil
        }
        .onChange(of: model.spatialGeneration) { _, _ in
            refreshPointsAnalyticsIfNeeded()
        }
        .onChange(of: model.spatialMinQV) { _, _ in
            scheduleFilteredStabilityBinsRefresh(debounceMs: 80)
        }
        .onChange(of: model.spatialMinStability) { _, _ in
            scheduleFilteredStabilityBinsRefresh(debounceMs: 50)
        }
        .onChange(of: model.spatialMaxStability) { _, _ in
            scheduleFilteredStabilityBinsRefresh(debounceMs: 50)
        }
        .onChange(of: model.spatialOnlyReassigned) { _, _ in
            scheduleFilteredStabilityBinsRefresh(debounceMs: 30)
        }
        .onChange(of: model.spatialOnlyZConflict) { _, _ in
            scheduleFilteredStabilityBinsRefresh(debounceMs: 30)
        }
        .onChange(of: model.spatialHiddenGeneIDs) { _, _ in
            scheduleFilteredStabilityBinsRefresh(debounceMs: 60)
        }
        .onChange(of: model.selectedPriorityROIID) { _, _ in
            verdictNote = ""
        }
        .onChange(of: model.focusSearchSignal) { _, _ in
            guard model.focusSearchTargetKind == .spatialCompanion else { return }
            if model.activeSpatialTab != .segmentation {
                model.activeSpatialTab = .segmentation
            }
            isGeneFilterFocused = true
            Task { @MainActor in
                isGeneFilterFocused = true
            }
        }
    }

    // MARK: - Top Header & Tab Switcher

    private func shortTabTitle(_ tab: SpatialWorkbenchTab) -> String {
        switch tab {
        case .registration: return "Registration"
        case .segmentation: return "Masks & Tx"
        case .adjudication: return "Adjudicate"
        }
    }

    private func tabOrientationHint(for tab: SpatialWorkbenchTab) -> String {
        switch tab {
        case .registration:
            return "Align cross-modality partner channels, refine BigWarp landmarks, and audit local registration error."
        case .segmentation:
            return "Compare Mask A vs. Mask B cell assignments, inspect fragile cells, and filter spatial transcripts by gene."
        case .adjudication:
            return "Review ambiguity-ranked priority ROIs and record append-only adjudication verdicts."
        }
    }

    private func pointColorModeTitle(_ mode: SpatialPointColorMode) -> String {
        switch mode {
        case .gene: return "Gene"
        case .stabilityTraffic: return "Stability (Tier)"
        case .reassignment: return "Reassigned"
        case .stabilityViridis: return "Stability (Viridis)"
        }
    }

    private static let smcHelpText = "Transcript assignment stability across competing masks (1.0 = identical)"

    private static let mergedClassColor = Color(red: 0.96, green: 0.50, blue: 0.32)

    private static func matchClassBadge(for rawClass: String) -> ScientificCellBadge {
        switch rawClass.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1:1":
            return ScientificCellBadge("1:1", color: WorkbenchPalette.emerald)
        case "split":
            return ScientificCellBadge("Split", color: WorkbenchPalette.amber)
        case "merge", "merged":
            return ScientificCellBadge("Merged", color: mergedClassColor)
        case "unmatched":
            return ScientificCellBadge("Unmatched", color: WorkbenchPalette.red)
        default:
            let label = rawClass.isEmpty ? "1:1" : rawClass.prefix(1).uppercased() + rawClass.dropFirst()
            return ScientificCellBadge(label, color: WorkbenchPalette.amber)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: model.spatialBundle?.manifest.studyName ?? model.bundle?.title ?? "Spatial Imaging")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let sb = model.spatialBundle {
                    let pts = sb.points?.pointCount ?? sb.manifest.pointCount
                    Text(verbatim: "\(sb.manifest.widthPx)×\(sb.manifest.heightPx) px · \(String(format: "%.4f", sb.manifest.pixelSizeUm)) µm/px · \(Fmt.grouped(pts)) tx · \(sb.maskDescriptors.count) masks")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if let partner = model.arbitraryPartnerLabel {
                    Text(verbatim: "Partner: \(partner)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                ForEach(SpatialWorkbenchTab.allCases, id: \.self) { tab in
                    let isSelected = (model.activeSpatialTab == tab)
                    Button {
                        if !isSelected { model.activeSpatialTab = tab }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 10.5, weight: .medium))
                            Text(verbatim: shortTabTitle(tab))
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Darkroom.secondary)
                        .padding(.horizontal, 7)
                        .frame(maxHeight: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                .fill(isSelected ? Color.white.opacity(0.16) : Color.clear)
                                .shadow(color: isSelected ? Color.black.opacity(0.35) : .clear, radius: 1, y: 0.5)
                        )
                        .overlay {
                            if isSelected {
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .strokeBorder(
                                        LinearGradient(
                                            colors: [Color.white.opacity(0.14), .clear],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        ),
                                        lineWidth: 0.5
                                    )
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(tabOrientationHint(for: tab))
                }
            }
            .padding(2)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(Darkroom.well)
            )
            .animation(.easeOut(duration: 0.12), value: model.activeSpatialTab)

            Divider().frame(height: 18).overlay(Darkroom.hairline)

            Button {
                model.presentOpenSpatialBundlePanel()
            } label: {
                Label("Open…", systemImage: "folder")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Open a .fgspatial bundle (⇧⌘B)")

            WorkbenchWindowTrailingControls(model: model, kind: .spatialCompanion, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Darkroom.sidebar)
    }

    // MARK: - Tab 1: Registration & Error Audit

    private var registrationTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                registrationStudioCard
                partnerCompareCard

                // Multi-Channel Partner Controls (e.g. 405 DAPI / 488 γH2AX / 561 PML / 637 ALT-FISH over Xenium)
                if !model.partnerChannelStates.isEmpty {
                    sectionCard(title: "Partner Channels (\(model.partnerChannelStates.count))", icon: "square.3.layers.3d") {
                        VStack(spacing: 6) {
                            ForEach(model.partnerChannelStates) { ch in
                                HStack(spacing: 8) {
                                    DarkroomEyeToggle(
                                        isVisible: ch.isVisible,
                                        helpText: ch.isVisible ? "Hide \(ch.label)" : "Show \(ch.label)"
                                    ) {
                                        model.setPartnerChannelVisible(ch.id, !ch.isVisible)
                                    }

                                    Circle()
                                        .fill(ch.tint.color)
                                        .frame(width: 8, height: 8)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(verbatim: ch.label)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(ch.isVisible ? Darkroom.text : Darkroom.tertiary)
                                            .lineLimit(1)
                                        Text(verbatim: "B \(ch.blackPoint) · W \(ch.whitePoint)\(ch.wavelengthNm.map { " · \($0) nm" } ?? "")")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(Darkroom.tertiary)
                                    }
                                    .frame(width: 165, alignment: .leading)

                                    ColorLUTChip(
                                        channelTitle: ch.label,
                                        tint: ch.tint,
                                        lut: ch.lut,
                                        customLUTName: ch.customLUTName,
                                        customLUTPath: ch.customLUTPath,
                                        installedFijiLUTs: model.installedFijiLUTs,
                                        compact: false,
                                        onPickTint: { model.setPartnerChannelTint(ch.id, $0) },
                                        onPickLUT: { model.setPartnerChannelLUT(ch.id, $0) },
                                        onPickFijiLUT: { model.setPartnerCustomLUT(ch.id, lut: $0) },
                                        onImportLUT: { model.presentImportPartnerLUTPanel(channelIndex: ch.id) },
                                        onReloadLUTs: { model.refreshInstalledFijiLUTs() }
                                    )

                                    Text("α")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                    Slider(value: Binding(
                                        get: { Double(ch.opacity) },
                                        set: { model.setPartnerChannelOpacity(ch.id, Float($0)) }
                                    ), in: 0.0...1.0)
                                    .frame(width: 96)
                                    Text(verbatim: "\(Int((ch.opacity * 100).rounded()))%")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                        .frame(width: 38, alignment: .trailing)

                                    Button("Auto") {
                                        model.autoContrastPartnerChannel(ch.id)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    .help("Auto-stretch partner channel B/W (p01–p99.9)")
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.canvas.opacity(0.60)))
                            }
                        }
                    }
                }

                // Live 60 fps GPU Warp & Alignment panel
                if model.compareSource == .externalPartner {
                    liveGPUWarpCard
                }

                // BigWarp Interactive Landmark Editor
                sectionCard(title: "BigWarp Landmarks (Fiji CSV)", icon: "mappin.and.ellipse") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            DarkroomEyeToggle(
                                isVisible: model.showBigWarpLandmarks,
                                label: "Landmarks",
                                helpText: "Show or hide BigWarp landmarks on the canvas"
                            ) {
                                model.toggleBigWarpLandmarks()
                            }
                            .disabled(model.bigWarpLandmarks.isEmpty)

                            Button {
                                model.toggleLandmarkPlacement()
                            } label: {
                                Label(
                                    model.isPlacingLandmark ? "Placing (Esc)" : "Place Landmark",
                                    systemImage: "plus.viewfinder"
                                )
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPlacingLandmark))
                            .disabled(model.bundle == nil)

                            if model.hasExternalPartnerChannels {
                                Button {
                                    model.activateSideBySideCompare()
                                } label: {
                                    Label("Side-by-Side", systemImage: "rectangle.split.2x1")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSideBySideCompareActive))
                                .help("Pair Fixed (left) and Moving (right) landmarks cleanly side-by-side")
                            }

                            Spacer(minLength: 4)

                            Button {
                                model.runAutoRegisterPartnerWithDIPSSpatial(backend: model.registrationBackend.rawValue)
                            } label: {
                                Label(
                                    model.isRefittingRegistration ? "Registering…" : "Apply via dips-spatial",
                                    systemImage: "viewfinder"
                                )
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.isRefittingRegistration || !model.hasExternalPartnerChannels)
                        }

                        HStack(spacing: 6) {
                            Button {
                                model.presentImportBigWarpCSVPanel()
                            } label: {
                                Label("Import CSV…", systemImage: "square.and.arrow.down")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            Button {
                                let csv = BigWarpCSV.serialize(model.bigWarpLandmarks)
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(csv, forType: .string)
                                model.flashStatus("Copied \(model.bigWarpLandmarks.count) BigWarp landmarks (CSV) to clipboard")
                            } label: {
                                Label("Copy CSV", systemImage: "doc.on.doc")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.bigWarpLandmarks.isEmpty)

                            Button {
                                model.presentExportBigWarpCSVPanel()
                            } label: {
                                Label("Export CSV…", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.bigWarpLandmarks.isEmpty)

                            Spacer(minLength: 4)

                            if model.isDIPSStudioInstalled {
                                Button {
                                    model.openSpatialInDIPSStudio(subcommand: "audit")
                                } label: {
                                    Label("Audit in DIPS Studio", systemImage: "checkmark.shield")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Run `dips spatial audit` in DIPS Studio")

                                Button {
                                    model.openSpatialInDIPSStudio(subcommand: "prioritize")
                                } label: {
                                    Label("Prioritize", systemImage: "scope")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Run `dips spatial prioritize` in DIPS Studio")

                                Button {
                                    model.openSpatialInDIPSStudio(subcommand: "export-view")
                                } label: {
                                    Label("Export Bundle", systemImage: "rectangle.on.rectangle.angled")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Run `dips spatial export-view` in DIPS Studio")
                            }
                        }
                    }

                    if model.isPlacingLandmark {
                        Text(verbatim: model.pendingFixedPoint.map {
                            String(format: "Fixed point set at (%.1f, %.1f) px — click the matching Moving nucleus%@ (Esc cancels).",
                                   $0.x, $0.y,
                                   model.isSideBySideCompareActive ? " on the right Partner pane" : " on the canvas")
                        } ?? (model.isSideBySideCompareActive
                              ? "Side-by-Side Landmark Mode: click a Fixed nucleus on the Left (Primary) pane, then its matching Moving nucleus on the Right (Partner) pane."
                              : "Click a Fixed nucleus on the Primary image, then click its matching Moving nucleus on the Partner image (switch to Side-by-Side if shapes differ)."))
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Darkroom.amber)
                    }

                    if let fit = model.lastAffineFit {
                        HStack(spacing: 8) {
                            metricChip("Active Pts", "\(fit.activeCount)", accent: Darkroom.text)
                            metricChip("Affine Median", String(format: "%.3f µm", fit.medianResidualUm), accent: fit.medianResidualUm > 1.0 ? Darkroom.amber : Darkroom.text)
                            metricChip("Affine P95", String(format: "%.3f µm", fit.p95ResidualUm), accent: fit.p95ResidualUm > 2.0 ? Darkroom.amber : Darkroom.text)
                            metricChip("Rotation", String(format: "%+.2f°", fit.rotationDeg), accent: Darkroom.text)
                            metricChip("Scale X/Y", String(format: "%.3f / %.3f", fit.scaleX, fit.scaleY), accent: Darkroom.text)
                        }
                    }

                    if model.bigWarpLandmarks.isEmpty {
                        Text("No BigWarp landmarks loaded. Click “Place Landmark” (great in Side-by-Side or Anaglyph mode) to pair nuclei interactively, import a Fiji BigWarp CSV, or run Auto-Register above.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                    } else {
                        let bwColumns: [ScientificTableColumn] = [
                            ScientificTableColumn(id: "active", title: "On", width: .fixed(38), alignment: .center),
                            ScientificTableColumn(id: "name", title: "Landmark", width: .fixed(78), alignment: .leading),
                            ScientificTableColumn(id: "fixed", title: "Fixed (px)", width: .flexible(min: 115, ideal: 135), alignment: .trailing),
                            ScientificTableColumn(id: "moving", title: "Moving (px)", width: .flexible(min: 115, ideal: 135), alignment: .trailing),
                            ScientificTableColumn(id: "residual", title: "Residual (µm)", width: .fixed(98), alignment: .trailing),
                        ]
                        let bwLookup = Dictionary(uniqueKeysWithValues: model.bigWarpLandmarks.map { ($0.id.uuidString, $0) })
                        let bwRows: [ScientificTableRow] = model.bigWarpLandmarks.map { lm in
                            let resUm = model.lastAffineFit?.residualUmByID[lm.id]
                            let resColor: Color = {
                                guard let r = resUm else { return Darkroom.tertiary }
                                if r <= 1.0 { return WorkbenchPalette.emerald }
                                if r <= 2.5 { return Darkroom.amber }
                                return WorkbenchPalette.red
                            }()
                            return ScientificTableRow(
                                id: lm.id.uuidString,
                                cells: [
                                    "active": ScientificCellContent(
                                        lm.active ? "✓" : "—",
                                        textColor: lm.active ? WorkbenchPalette.emerald : Darkroom.tertiary,
                                        isMonospaced: true,
                                        isBold: lm.active,
                                        sortNumber: lm.active ? 1 : 0
                                    ),
                                    "name": ScientificCellContent(
                                        lm.name,
                                        textColor: lm.active ? Darkroom.text : Darkroom.tertiary,
                                        isMonospaced: true,
                                        isBold: true,
                                        sortText: lm.name
                                    ),
                                    "fixed": ScientificCellContent(
                                        String(format: "%.1f, %.1f", lm.fixedX, lm.fixedY),
                                        textColor: Darkroom.secondary,
                                        isMonospaced: true,
                                        sortNumber: lm.fixedX
                                    ),
                                    "moving": ScientificCellContent(
                                        String(format: "%.1f, %.1f", lm.movingX, lm.movingY),
                                        textColor: Darkroom.secondary,
                                        isMonospaced: true,
                                        sortNumber: lm.movingX
                                    ),
                                    "residual": resUm.map {
                                        ScientificCellContent(
                                            String(format: "%.3f", $0),
                                            textColor: resColor,
                                            isMonospaced: true,
                                            isBold: true,
                                            sortNumber: $0
                                        )
                                    } ?? .dash,
                                ],
                                isDimmed: !lm.active
                            )
                        }
                        let bwTableHeight = min(220, max(96, CGFloat(bwRows.count) * 25 + 32))
                        ScientificDataTable(
                            columns: bwColumns,
                            rows: bwRows,
                            sortSpec: $bigWarpSortSpec,
                            selectedRowID: selectedBigWarpID,
                            onSelectRow: { row in selectedBigWarpID = row.id },
                            onDoubleClickRow: { row in
                                if let lm = bwLookup[row.id] {
                                    model.flyToSpatialPoint(x: lm.fixedX, y: lm.fixedY, scale: 3.0)
                                }
                            },
                            emptyTitle: "No BigWarp landmarks"
                        ) { row in
                            if let lm = bwLookup[row.id] {
                                Button("Fly to Landmark") {
                                    model.flyToSpatialPoint(x: lm.fixedX, y: lm.fixedY, scale: 3.0)
                                }
                                Button(lm.active ? "Disable Landmark" : "Enable Landmark") {
                                    model.toggleLandmark(id: lm.id)
                                }
                                Divider()
                                Button("Remove Landmark", role: .destructive) {
                                    model.removeLandmark(id: lm.id)
                                }
                            }
                        }
                        .frame(height: bwTableHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                        if let selID = selectedBigWarpID, let lm = bwLookup[selID] {
                            HStack(spacing: 6) {
                                Text(verbatim: "Selected: \(lm.name)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Darkroom.secondary)
                                Spacer()
                                Button(lm.active ? "Disable" : "Enable") {
                                    model.toggleLandmark(id: lm.id)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                Button("Fly") {
                                    model.flyToSpatialPoint(x: lm.fixedX, y: lm.fixedY, scale: 3.0)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                Button("Remove") {
                                    model.removeLandmark(id: lm.id)
                                    selectedBigWarpID = nil
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                        }
                    }
                }

                // 3D Z-Alignment & Automatic Global Pose card (when present in registration.json)
                if let reg = model.activeRegistrationReport,
                   (reg.zAlignment != nil || reg.detectedRotationDeg != nil || reg.wholeSlideBboxPx != nil || reg.detectedFlipX == true || reg.detectedFlipY == true) {
                    sectionCard(title: "Global Pose & 3D Axial Z-Alignment", icon: "cube.transparent") {
                        HStack(spacing: 8) {
                            if let m = reg.effectiveMethod {
                                metricChip("Method", m, accent: Darkroom.text)
                            }
                            if let rot = reg.detectedRotationDeg {
                                metricChip("Detected Rot", String(format: "%+.2f°", rot), accent: Darkroom.text)
                            }
                            if reg.detectedFlipX != nil || reg.detectedFlipY != nil {
                                let fx = reg.detectedFlipX == true
                                let fy = reg.detectedFlipY == true
                                let flipStr = (fx && fy) ? "Flip H+V" : (fx ? "Flip H" : (fy ? "Flip V" : "None"))
                                metricChip("Mirror", flipStr, accent: (fx || fy) ? Darkroom.amber : Darkroom.text)
                            }
                            if let sc = reg.detectedScaleRatio {
                                metricChip("Scale Ratio", String(format: "%.4f×", sc), accent: Darkroom.text)
                            }
                            if let bbox = reg.wholeSlideBboxPx, bbox.count >= 4 {
                                metricChip("Whole-Slide ROI", String(format: "[%.0f, %.0f, %.0f×%.0f]", bbox[0], bbox[1], bbox[2], bbox[3]), accent: Darkroom.text)
                            }
                        }
                        if let z = reg.zAlignment {
                            HStack(spacing: 8) {
                                metricChip("Z Offset", String(format: "%+.2f µm", z.zOffsetUm), accent: Darkroom.text)
                                metricChip("Z Tilt X / Y", String(format: "%.4f / %.4f", z.zTiltX, z.zTiltY), accent: Darkroom.text)
                                metricChip("Z Correlation", String(format: "r = %.3f", z.zCorrelation), accent: z.zCorrelation < 0.7 ? Darkroom.amber : Darkroom.text)
                                if let mz = z.movingZStepUm {
                                    let fzStr = z.fixedZStepUm.map { String(format: " / %.2f µm", $0) } ?? ""
                                    metricChip("Z Step (Mov/Fix)", String(format: "%.2f µm%@", mz, fzStr), accent: Darkroom.text)
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                }

                // Registration Error Heatmap & 3D Z-View card
                sectionCard(title: "Registration Error Heatmap", icon: "flame") {
                    if model.canOpenZOrtho {
                        HStack(spacing: 8) {
                            Button {
                                model.openZOrthoForSelectedCell()
                            } label: {
                                Label("3D Z-View ⌥⌘Z", systemImage: "cube")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Inspect 3D orthogonal XY / XZ / YZ slices for the selected cell or region")
                            Spacer()
                        }
                    }

                    if let em = model.activeErrorMap {
                        HStack(spacing: 10) {
                            DarkroomEyeToggle(
                                isVisible: model.showRegistrationErrorHeatmap,
                                label: "Error Heatmap",
                                helpText: "Show or hide registration error heatmap overlay"
                            ) {
                                model.toggleRegistrationErrorHeatmap()
                            }

                            Text("Opacity")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.secondary)
                            Slider(value: Binding(
                                get: { Double(model.registrationErrorOpacity) },
                                set: { model.registrationErrorOpacity = Float($0); model.requestRedraw() }
                            ), in: 0.1...0.9)
                            .frame(width: 110)

                            Text("Max µm")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.secondary)
                            Slider(value: Binding(
                                get: { Double(model.registrationErrorMaxUm) },
                                set: { model.registrationErrorMaxUm = Float($0); model.requestRedraw() }
                            ), in: 0.25...max(5.0, Double(em.maxErrorUm)))
                            .frame(width: 120)
                            Text(verbatim: String(format: "%.2f µm", model.registrationErrorMaxUm))
                                .font(Darkroom.mono)
                                .foregroundStyle(Darkroom.text)
                                .frame(width: 58, alignment: .trailing)

                            Spacer(minLength: 4)
                        }

                        HStack(spacing: 8) {
                            Text("0 µm").font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.secondary)
                            LUTSwatch(lut: .fire).frame(height: 8)
                            Text(verbatim: String(format: "≥ %.2f µm", model.registrationErrorMaxUm))
                                .font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.amber)
                            Text(verbatim: "· Grid \(em.width)×\(em.height) · P95 \(String(format: "%.2f", em.p95ErrorUm)) µm · Max \(String(format: "%.2f", em.maxErrorUm)) µm")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                    } else {
                        Text("No dense registration error map loaded. Export a .fgspatial bundle with registration_error_um.f32bin to enable spatially resolved error overlays.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                    }

                    if let reg = model.activeRegistrationReport {
                        let medErrAccent: Color = (reg.medianErrorUm ?? 0) > 1.0 ? Darkroom.amber : Darkroom.text
                        let p95ErrAccent: Color = (reg.p95ErrorUm ?? 0) > 2.0 ? Darkroom.amber : Darkroom.text
                        let ambigAccent: Color = (reg.ambiguousNuclei ?? 0) > 0 ? WorkbenchPalette.red : Darkroom.text
                        let unresolvedAccent: Color = (reg.unresolvedFraction ?? 0) > 0.10 ? Darkroom.amber : Darkroom.text
                        HStack(spacing: 8) {
                            metricChip("Median Err", reg.medianErrorUm.map { String(format: "%.3f µm", $0) } ?? "—", accent: medErrAccent)
                            metricChip("P95 Err", reg.p95ErrorUm.map { String(format: "%.3f µm", $0) } ?? "—", accent: p95ErrAccent)
                            metricChip("Matched Nuclei", reg.matchedNuclei.map(Fmt.grouped) ?? "—", accent: Darkroom.text)
                            metricChip("Unmatched", reg.unmatchedNuclei.map(Fmt.grouped) ?? "—", accent: Darkroom.text)
                            metricChip("Ambiguous", reg.ambiguousNuclei.map(Fmt.grouped) ?? "—", accent: ambigAccent)
                            metricChip("Unresolved", reg.unresolvedFraction.map { String(format: "%.1f%%", $0 * 100) } ?? "—", accent: unresolvedAccent)
                        }
                        .padding(.top, 4)

                        if !reg.landmarks.isEmpty {
                            let valColumns: [ScientificTableColumn] = [
                                ScientificTableColumn(id: "id", title: "Landmark", width: .fixed(92), alignment: .leading),
                                ScientificTableColumn(id: "pos", title: "Position (px)", width: .flexible(min: 115, ideal: 140), alignment: .trailing),
                                ScientificTableColumn(id: "residual", title: "Residual (µm)", width: .fixed(105), alignment: .trailing),
                                ScientificTableColumn(id: "status", title: "Status", width: .fixed(96), alignment: .trailing),
                            ]
                            let valLookup = Dictionary(uniqueKeysWithValues: reg.landmarks.map { ($0.id, $0) })
                            let valRows: [ScientificTableRow] = reg.landmarks.map { lm in
                                ScientificTableRow(
                                    id: lm.id,
                                    cells: [
                                        "id": ScientificCellContent(lm.id, textColor: Darkroom.text, isMonospaced: true, isBold: true, sortText: lm.id),
                                        "pos": ScientificCellContent(
                                            String(format: "%.0f, %.0f", lm.xPx, lm.yPx),
                                            textColor: Darkroom.secondary,
                                            isMonospaced: true,
                                            sortNumber: lm.xPx
                                        ),
                                        "residual": ScientificCellContent(
                                            String(format: "%.3f", lm.residualUm),
                                            textColor: lm.residualUm > 1.0 ? WorkbenchPalette.red : WorkbenchPalette.emerald,
                                            isMonospaced: true,
                                            isBold: true,
                                            sortNumber: lm.residualUm
                                        ),
                                        "status": ScientificCellContent(
                                            lm.status,
                                            textColor: Darkroom.secondary,
                                            isMonospaced: true,
                                            sortText: lm.status
                                        ),
                                    ]
                                )
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Text(verbatim: "Held-Out Validation Landmarks (\(reg.landmarks.count))")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Darkroom.secondary)
                                    Spacer()
                                    if let sel = selectedValidationID, let lm = valLookup[sel] {
                                        Button("Fly to \(lm.id)") {
                                            model.flyToSpatialPoint(x: lm.xPx, y: lm.yPx, scale: 3.0)
                                        }
                                        .buttonStyle(DarkroomButtonStyle(compact: true))
                                    }
                                }
                                let valTableHeight = min(260, max(110, CGFloat(valRows.count) * 25 + 32))
                                ScientificDataTable(
                                    columns: valColumns,
                                    rows: valRows,
                                    sortSpec: $validationSortSpec,
                                    selectedRowID: selectedValidationID,
                                    onSelectRow: { row in selectedValidationID = row.id },
                                    onDoubleClickRow: { row in
                                        if let lm = valLookup[row.id] {
                                            model.flyToSpatialPoint(x: lm.xPx, y: lm.yPx, scale: 3.0)
                                        }
                                    },
                                    emptyTitle: "No validation landmarks"
                                ) { row in
                                    if let lm = valLookup[row.id] {
                                        Button("Fly to \(lm.id)") {
                                            model.flyToSpatialPoint(x: lm.xPx, y: lm.yPx, scale: 3.0)
                                        }
                                    }
                                }
                                .frame(height: valTableHeight)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                            }
                            .padding(.top, 4)
                        }
                    }
                }

                // Tile Coordinates & Stitch Audit card
                sectionCard(title: "Tile Coordinates & Stitch Audit", icon: "map") {
                    if let overlay = model.bundle?.stitchOverlay {
                        HStack(spacing: 8) {
                            metricChip("Schema", "v\(overlay.schemaVersion)", accent: overlay.isAuthoritativeV2 ? Darkroom.text : Darkroom.amber)
                            metricChip("Grid", "\(overlay.gridCols)×\(overlay.gridRows) (\(overlay.tileCount) tiles)", accent: Darkroom.text)
                            metricChip("Accepted Seams", "\(overlay.seams.count)", accent: Darkroom.text)
                            metricChip("Rejected Seams", "\(overlay.rejectedSeams.count)", accent: overlay.rejectedSeams.isEmpty ? Darkroom.text : WorkbenchPalette.red)
                            metricChip("Mean Residual", String(format: "%.2f px", overlay.meanResidualPx), accent: overlay.meanResidualPx > 2.5 ? Darkroom.amber : Darkroom.text)
                        }
                        if let p = model.cursor, let prov = model.pixelProvenance(at: p) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: "Cursor (\(p.x), \(p.y)) → Tile \(prov.fieldToken) (id \(prov.tileID), col \(prov.gridCol) row \(prov.gridRow)) · local (\(String(format: "%.1f", prov.localX)), \(String(format: "%.1f", prov.localY))) px")
                                    .font(Darkroom.mono)
                                    .foregroundStyle(WorkbenchPalette.emerald)
                                if let px = prov.physicalXUm, let py = prov.physicalYUm {
                                    Text(verbatim: String(format: "Physical stage: X %.2f µm · Y %.2f µm%@", px, py, prov.physicalZUm.map { String(format: " · Z %.2f µm", $0) } ?? ""))
                                        .font(Darkroom.mono)
                                        .foregroundStyle(Darkroom.secondary)
                                }
                                if prov.overlappingTileIDs.count > 1 {
                                    Text(verbatim: "Overlap corridor tiles: \(prov.overlappingTileIDs.map { "F\($0)" }.joined(separator: ", "))")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.amber)
                                }
                            }
                            .padding(.top, 4)
                        } else {
                            Text("Hover over the stitched mosaic canvas to inspect the tile ID, local (x, y) coordinates, and physical µm stage position.")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                    } else {
                        Text("No DIPS stitching_metadata.json attached to the current image. Open a DIPS stitched mosaic to inspect tile coordinates and stitch seams.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                }
            }
            .padding(14)
        }
    }

    // MARK: - Tab 2: Multi-Tool Segmentation & Assignment

    private var segmentationTab: some View {
        Group {
            if model.spatialBundle == nil {
                spatialBundleEmptyState(
                    title: "No .fgspatial Bundle Loaded",
                    subtitle: "Open a .fgspatial bundle to inspect dual-mask disagreement, transcript clouds, and per-gene visibility filters."
                )
            } else {
                HStack(spacing: 0) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            // Dual-Mask Picker & Disagreement Overlay
                            sectionCard(title: "Dual-Mask Comparison", icon: "square.on.square.dashed") {
                                if let sb = model.spatialBundle, !sb.maskDescriptors.isEmpty {
                                    let maskOptions: [(value: String, title: String)] =
                                        [(value: "", title: "None")]
                                        + sb.maskDescriptors.map { desc in
                                            (value: desc.id, title: "\(desc.label) [\(desc.tool)] (\(Fmt.grouped(desc.cellCount)))")
                                        }
                                    HStack(spacing: 10) {
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text("Mask A (Cyan Outline)")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(Color(hex: 0x56B4D3))
                                            DarkroomPopUp(
                                                options: maskOptions,
                                                selection: model.spatialMaskAId ?? "",
                                                compact: true,
                                                fill: true
                                            ) { next in
                                                model.selectSpatialMaskA(id: next.isEmpty ? nil : next)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                        VStack(alignment: .leading, spacing: 3) {
                                            Text("Mask B (Gold Outline)")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(WorkbenchPalette.gold)
                                            DarkroomPopUp(
                                                options: maskOptions,
                                                selection: model.spatialMaskBId ?? "",
                                                compact: true,
                                                fill: true
                                            ) { next in
                                                model.selectSpatialMaskB(id: next.isEmpty ? nil : next)
                                            }
                                        }
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    }

                                    HStack(spacing: 10) {
                                        DarkroomEyeToggle(
                                            isVisible: model.showDualMaskOverlay,
                                            label: "Dual-Mask Disagreement",
                                            helpText: "Show or hide dual-mask disagreement overlay"
                                        ) {
                                            model.toggleDualMaskOverlay()
                                        }
                                        .disabled(!model.canShowDualMask)

                                        legendDot(Color(red: 1.00, green: 0.28, blue: 0.52), "Disagreement")
                                        Spacer(minLength: 0)
                                    }
                                    .font(.system(size: 10, design: .monospaced))
                                } else {
                                    Text("No spatial segmentation masks loaded. Open a .fgspatial bundle to compare vendor Zarr, Cellpose, Proseg, Baysor, StarDist, or InstanSeg masks.")
                                        .font(.system(size: 11))
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                            }

                            // Unified 5-column instrument readout strip (borderless Darkroom.card + 0.5 pt hairlines)
                            if let diff = model.spatialBundle?.maskDiff {
                                if model.isSpatialMaskDiffStaleForActiveSelection {
                                    staleMaskDiffNoticeBadge
                                }
                                instrumentReadoutStrip([
                                    (
                                        label: "Reassigned",
                                        value: "\(Fmt.grouped(diff.reassignedTranscripts)) (\(String(format: "%.1f%%", diff.reassignedFraction * 100)))",
                                        accent: diff.reassignedTranscripts > 0 ? Darkroom.amber : Darkroom.text,
                                        help: nil
                                    ),
                                    (
                                        label: "1:1 Match",
                                        value: Fmt.grouped(diff.matched1to1),
                                        accent: Darkroom.text,
                                        help: nil
                                    ),
                                    (
                                        label: "Splits",
                                        value: Fmt.grouped(diff.splitCount),
                                        accent: Darkroom.text,
                                        help: nil
                                    ),
                                    (
                                        label: "Merges",
                                        value: Fmt.grouped(diff.mergeCount),
                                        accent: Darkroom.text,
                                        help: nil
                                    ),
                                    (
                                        label: "Mean Sₘc",
                                        value: diff.meanStability.map { String(format: "%.3f", $0) } ?? "—",
                                        accent: Darkroom.text,
                                        help: Self.smcHelpText
                                    ),
                                ])
                            }

                            // Transcript Point Cloud Controls
                            sectionCard(title: "Transcript Point Cloud", icon: "dot.scope") {
                                HStack(spacing: 8) {
                                    DarkroomEyeToggle(
                                        isVisible: model.showSpatialPoints && model.canShowSpatialPoints,
                                        label: "Points",
                                        helpText: "Show or hide spatial transcript points on the canvas"
                                    ) {
                                        model.toggleSpatialPoints()
                                    }
                                    .disabled(!model.canShowSpatialPoints)

                                    DarkroomSegmentedSwitch(
                                        options: SpatialPointColorMode.allCases.map { (value: $0, title: pointColorModeTitle($0)) },
                                        selection: model.spatialPointColorMode,
                                        compact: true,
                                        helpText: Self.smcHelpText
                                    ) { mode in
                                        model.spatialPointColorMode = mode
                                        model.requestRedraw()
                                    }
                                    Spacer(minLength: 0)
                                }

                                // Smooth continuous sliders (zero stepped tick clutter) rounding cleanly on set
                                HStack(spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: String(format: "Min QV: %.1f", model.spatialMinQV))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(Darkroom.secondary)
                                        Slider(value: Binding(
                                            get: { model.spatialMinQV },
                                            set: {
                                                model.spatialMinQV = ($0 * 2.0).rounded() / 2.0
                                                model.requestRedraw()
                                            }
                                        ), in: 0...40)
                                        .controlSize(.small)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: String(format: "Sₘc Min: %.2f", model.spatialMinStability))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(Darkroom.secondary)
                                            .help(Self.smcHelpText)
                                        Slider(value: Binding(
                                            get: { model.spatialMinStability },
                                            set: {
                                                let rounded = ($0 * 50.0).rounded() / 50.0
                                                model.spatialMinStability = min(rounded, model.spatialMaxStability)
                                                model.requestRedraw()
                                            }
                                        ), in: 0...1)
                                        .controlSize(.small)
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(verbatim: String(format: "Sₘc Max: %.2f", model.spatialMaxStability))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(Darkroom.secondary)
                                            .help(Self.smcHelpText)
                                        Slider(value: Binding(
                                            get: { model.spatialMaxStability },
                                            set: {
                                                let rounded = ($0 * 50.0).rounded() / 50.0
                                                model.spatialMaxStability = max(rounded, model.spatialMinStability)
                                                model.requestRedraw()
                                            }
                                        ), in: 0...1)
                                        .controlSize(.small)
                                    }
                                }

                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 12) {
                                        DarkroomSwitchToggle("Only Reassigned (A ≠ B)", isOn: Binding(
                                            get: { model.spatialOnlyReassigned },
                                            set: { model.spatialOnlyReassigned = $0; model.requestRedraw() }
                                        ), compact: true, fill: true)

                                        DarkroomSwitchToggle("Only Z-Conflict", isOn: Binding(
                                            get: { model.spatialOnlyZConflict },
                                            set: { model.spatialOnlyZConflict = $0; model.requestRedraw() }
                                        ), compact: true, fill: true)
                                    }

                                    HStack(spacing: 14) {
                                        HStack(spacing: 8) {
                                            Text("Size").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                                            Slider(value: Binding(
                                                get: { Double(model.spatialPointRadiusPx) },
                                                set: { model.spatialPointRadiusPx = Float($0); model.requestRedraw() }
                                            ), in: 1.5...8.0)
                                            .controlSize(.small)
                                            .frame(width: 92)
                                            Text(verbatim: String(format: "%.1f px", model.spatialPointRadiusPx))
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .monospacedDigit()
                                                .foregroundStyle(Darkroom.text)
                                                .frame(width: 40, alignment: .trailing)
                                        }

                                        Divider()
                                            .frame(height: 12)

                                        HStack(spacing: 8) {
                                            Text("Alpha").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                                            Slider(value: Binding(
                                                get: { Double(model.spatialPointOpacity) },
                                                set: { model.spatialPointOpacity = Float($0); model.requestRedraw() }
                                            ), in: 0.15...1.0)
                                            .controlSize(.small)
                                            .frame(width: 92)
                                            Text(verbatim: "\(Int((model.spatialPointOpacity * 100).rounded()))%")
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .monospacedDigit()
                                                .foregroundStyle(Darkroom.text)
                                                .frame(width: 34, alignment: .trailing)
                                        }

                                        Spacer(minLength: 0)
                                    }
                                }
                            }

                            // Primary Live Visual Card: Transcript Stability & Assignment Breakdown
                            transcriptStabilityBreakdownCard

                            // High-Fragility & Mixed-State Cells (bundle summary or fast cached point-derived fallback!)
                            let bundleFragile = model.spatialBundle?.maskDiff?.topFragileCells ?? []
                            let fragile = !bundleFragile.isEmpty ? bundleFragile : pointsAnalytics.derivedFragileCells
                            let isDerivedFragile = bundleFragile.isEmpty && !fragile.isEmpty
                            if !fragile.isEmpty {
                                sectionCard(
                                    title: isDerivedFragile
                                        ? "High-Fragility & Mixed-State Cells (\(Fmt.grouped(fragile.count)) · from points)"
                                        : "High-Fragility & Mixed-State Cells (\(Fmt.grouped(fragile.count)))",
                                    icon: "exclamationmark.triangle"
                                ) {
                                    if model.isSpatialMaskDiffStaleForActiveSelection {
                                        staleMaskDiffNoticeBadge
                                    }
                                    let fCols: [ScientificTableColumn] = [
                                        ScientificTableColumn(id: "cell", title: "Cell", width: .flexible(min: 84, ideal: 110), alignment: .leading),
                                        ScientificTableColumn(id: "class", title: "Class", width: .flexible(min: 92, ideal: 120), alignment: .leading),
                                        ScientificTableColumn(id: "reass", title: "Reassigned", width: .flexible(min: 84, ideal: 110), alignment: .trailing),
                                        ScientificTableColumn(id: "smc", title: "Mean Sₘc", width: .flexible(min: 80, ideal: 105), alignment: .trailing, help: Self.smcHelpText),
                                        ScientificTableColumn(id: "tx", title: "Transcripts", width: .flexible(min: 80, ideal: 105), alignment: .trailing),
                                    ]
                                    let fLookup = Dictionary(uniqueKeysWithValues: fragile.map { (String($0.cellId), $0) })
                                    let fRows: [ScientificTableRow] = fragile.map { cell in
                                        let key = String(cell.cellId)
                                        return ScientificTableRow(
                                            id: key,
                                            cells: [
                                                "cell": ScientificCellContent(
                                                    "#\(cell.cellId)",
                                                    textColor: Darkroom.text,
                                                    isMonospaced: true,
                                                    isBold: true,
                                                    sortNumber: Double(cell.cellId)
                                                ),
                                                "class": ScientificCellContent(
                                                    "",
                                                    badge: Self.matchClassBadge(for: cell.matchClass),
                                                    sortText: cell.matchClass
                                                ),
                                                "reass": ScientificCellContent(
                                                    String(format: "%.1f%%", cell.reassignedFraction * 100),
                                                    textColor: cell.reassignedFraction > 0.3 ? Darkroom.amber : Darkroom.secondary,
                                                    isMonospaced: true,
                                                    sortNumber: cell.reassignedFraction
                                                ),
                                                "smc": ScientificCellContent(
                                                    String(format: "%.3f", cell.meanStability),
                                                    textColor: cell.meanStability < 0.5 ? WorkbenchPalette.red : Darkroom.text,
                                                    isMonospaced: true,
                                                    sortNumber: cell.meanStability
                                                ),
                                                "tx": ScientificCellContent(
                                                    Fmt.grouped(cell.transcriptCount),
                                                    textColor: Darkroom.secondary,
                                                    isMonospaced: true,
                                                    sortNumber: Double(cell.transcriptCount)
                                                ),
                                            ]
                                        )
                                    }
                                    let rawTableH = CGFloat(fRows.count) * 25 + 32
                                    let fHeight = min(182, max(150, rawTableH))
                                    let tableOverflows = rawTableH > fHeight
                                    ScientificDataTable(
                                        columns: fCols,
                                        rows: fRows,
                                        sortSpec: $fragileSortSpec,
                                        selectedRowID: selectedFragileID,
                                        onSelectRow: { row in selectedFragileID = row.id },
                                        onDoubleClickRow: { row in
                                            if let c = fLookup[row.id] {
                                                model.flyToSpatialPoint(x: c.xPx, y: c.yPx, cellID: c.cellId, scale: 3.5)
                                            }
                                        },
                                        emptyTitle: "No fragile cells"
                                    ) { row in
                                        if let c = fLookup[row.id] {
                                            Button("Inspect Cell #\(c.cellId)") {
                                                model.flyToSpatialPoint(x: c.xPx, y: c.yPx, cellID: c.cellId, scale: 3.5)
                                            }
                                        }
                                    }
                                    .frame(height: fHeight)
                                    .overlay(alignment: .bottom) {
                                        if tableOverflows {
                                            LinearGradient(
                                                colors: [Darkroom.card.opacity(0), Darkroom.card.opacity(0.92)],
                                                startPoint: .top,
                                                endPoint: .bottom
                                            )
                                            .frame(height: 14)
                                            .allowsHitTesting(false)
                                        }
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                                    .padding(.bottom, 14)
                                    if let sel = selectedFragileID, let c = fLookup[sel] {
                                        HStack {
                                            Text(verbatim: "Cell #\(c.cellId) · (\(Int(c.xPx)), \(Int(c.yPx))) px")
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(Darkroom.secondary)
                                            Spacer()
                                            Button("Inspect on Canvas") {
                                                model.flyToSpatialPoint(x: c.xPx, y: c.yPx, cellID: c.cellId, scale: 3.5)
                                            }
                                            .buttonStyle(DarkroomButtonStyle(compact: true))
                                        }
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .padding(.bottom, 14)
                    }
                    .mask {
                        VStack(spacing: 0) {
                            Color.black
                            LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                .frame(height: 14)
                        }
                    }

                    Rectangle().fill(Darkroom.hairline).frame(width: 1)

                    // Right rail: Calm hairline-divided Gene Palette & Visibility Bitmask Filter
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text("Genes")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            Spacer()
                            Button("All") { model.setAllSpatialGenesVisible(true) }
                                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                            Button("None") { model.setAllSpatialGenesVisible(false) }
                                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        }
                        TextField("Filter genes…", text: $geneSearch)
                            .font(.system(size: 11))
                            .darkroomField(height: 24)
                            .focused($isGeneFilterFocused)
                            .onSubmit {
                                isGeneFilterFocused = false
                                NSApp.keyWindow?.makeFirstResponder(nil)
                            }
                            .onExitCommand {
                                isGeneFilterFocused = false
                                NSApp.keyWindow?.makeFirstResponder(nil)
                            }

                        let allGenes = model.spatialBundle?.genes ?? []
                        let needle = geneSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let shownGenes = needle.isEmpty ? allGenes : allGenes.filter { $0.name.lowercased().contains(needle) }
                        let maxGeneCount = max(1, allGenes.map(\.totalCount).max() ?? 1)
                        let activeGenesCount = allGenes.reduce(0) { $0 + (model.spatialHiddenGeneIDs.contains($1.id) ? 0 : 1) }
                        let activeGeneTxCount = allGenes.reduce(0) { $0 + (model.spatialHiddenGeneIDs.contains($1.id) ? 0 : $1.totalCount) }

                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(shownGenes) { gene in
                                    let visible = !model.spatialHiddenGeneIDs.contains(gene.id)
                                    let barFrac = min(1.0, max(0.0, CGFloat(gene.totalCount) / CGFloat(maxGeneCount)))
                                    let geneColor = Color(hex: gene.colorHex)
                                    Button {
                                        model.toggleSpatialGene(id: gene.id)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 7) {
                                                Image(systemName: visible ? "eye" : "eye.slash")
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundStyle(visible ? Darkroom.secondary : Darkroom.tertiary)
                                                    .frame(width: 14)
                                                Circle()
                                                    .fill(geneColor.opacity(visible ? 1.0 : 0.35))
                                                    .frame(width: 8, height: 8)
                                                Text(verbatim: gene.name)
                                                    .font(.system(size: 11.5, weight: .medium))
                                                    .foregroundStyle(visible ? Darkroom.text : Darkroom.tertiary)
                                                    .lineLimit(1)
                                                    .truncationMode(.tail)
                                                Spacer(minLength: 6)
                                                Text(verbatim: Fmt.grouped(gene.totalCount))
                                                    .font(.system(size: 10.5, design: .monospaced))
                                                    .monospacedDigit()
                                                    .foregroundStyle(visible ? Darkroom.secondary : Darkroom.tertiary)
                                            }
                                            GeometryReader { barGeo in
                                                ZStack(alignment: .leading) {
                                                    Capsule()
                                                        .fill(Color.white.opacity(0.05))
                                                    Capsule()
                                                        .fill(Color.white.opacity(visible ? 0.18 : 0.06))
                                                        .frame(width: max(2, barGeo.size.width * barFrac))
                                                }
                                            }
                                            .frame(height: 2)
                                        }
                                        .padding(.horizontal, 6)
                                        .padding(.top, 6)
                                        .padding(.bottom, 5)
                                        .overlay(alignment: .bottom) {
                                            Rectangle()
                                                .fill(Darkroom.hairline)
                                                .frame(height: 0.5)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.bottom, 14)
                        }
                        .mask {
                            VStack(spacing: 0) {
                                Color.black
                                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                    .frame(height: 12)
                            }
                        }

                        Rectangle().fill(Darkroom.hairline).frame(height: 1)

                        HStack(spacing: 6) {
                            Text(verbatim: "\(Fmt.grouped(activeGenesCount)) / \(Fmt.grouped(allGenes.count)) genes")
                                .foregroundStyle(Darkroom.text)
                            Text("·")
                                .foregroundStyle(Darkroom.tertiary)
                            Text(verbatim: "\(Fmt.grouped(activeGeneTxCount)) tx active")
                                .foregroundStyle(Darkroom.secondary)
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .padding(.top, 2)
                    }
                    .padding(12)
                    .frame(width: 280)
                    .background(Darkroom.sidebar)
                }
            }
        }
    }

    private func spatialBundleEmptyState(title: String, subtitle: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text(verbatim: title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text(verbatim: subtitle)
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            Button {
                model.presentOpenSpatialBundlePanel()
            } label: {
                Label("Open .fgspatial Bundle… ⇧⌘B", systemImage: "folder")
            }
            .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Tab 3: Acquisition Priority & Adjudication Queue

    private var adjudicationTab: some View {
        let rois = model.spatialBundle?.priorityROIs ?? []
        let selectedROI = model.selectedPriorityROIID.flatMap { targetID in
            rois.first { $0.id == targetID }
        }
        let adjudications = model.spatialBundle?.adjudications ?? []

        return Group {
            if model.spatialBundle == nil {
                spatialBundleEmptyState(
                    title: "No .fgspatial Bundle Loaded",
                    subtitle: "Open a fieldglass-spatial/v1 companion bundle to review ranked priority acquisition ROIs and record append-only adjudication verdicts."
                )
            } else {
        HStack(spacing: 0) {
            // Left: Ranked Priority ROIs queue
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(verbatim: "Priority Queue (\(rois.count))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button {
                        func sanitizeTSV(_ text: String) -> String {
                            text
                                .replacingOccurrences(of: "\t", with: " ")
                                .replacingOccurrences(of: "\r", with: " ")
                                .replacingOccurrences(of: "\n", with: " ")
                        }
                        var lines = ["rank\troi_id\tx_px\ty_px\tw_px\th_px\tu_score\tambiguity\treason"]
                        for r in rois {
                            let rc = r.rectPx
                            lines.append(String(format: "%d\t%@\t%.1f\t%.1f\t%.1f\t%.1f\t%.4f\t%.4f\t%@",
                                                r.rank, sanitizeTSV(r.id), rc.x, rc.y, rc.width, rc.height,
                                                r.uScore, r.ambiguity ?? 0, sanitizeTSV(r.reason)))
                        }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(lines.joined(separator: "\n") + "\n", forType: .string)
                        model.flashStatus("Copied \(rois.count) priority ROIs (TSV) to clipboard")
                    } label: {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(rois.isEmpty)
                    .help("Copy priority ROIs as TSV")

                    Button {
                        model.presentExportStageListPanel(format: .csv)
                    } label: {
                        Label("CSV…", systemImage: "tablecells")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(rois.isEmpty)

                    Button {
                        model.presentExportStageListPanel(format: .json)
                    } label: {
                        Label("JSON…", systemImage: "curlybraces")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(rois.isEmpty)
                }

                if rois.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("No priority_rois.json entries loaded. Run `dips spatial prioritize` and `dips spatial export-view` to generate a ranked acquisition queue.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                        if model.isDIPSStudioInstalled {
                            HStack(spacing: 6) {
                                Button {
                                    model.openSpatialInDIPSStudio(subcommand: "prioritize")
                                } label: {
                                    Label("Run Spatial Prioritize in DIPS Studio", systemImage: "scope")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                Button {
                                    model.openSpatialInDIPSStudio(subcommand: "audit")
                                } label: {
                                    Label("Audit", systemImage: "checkmark.shield")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                Button {
                                    model.openSpatialInDIPSStudio(subcommand: "export-view")
                                } label: {
                                    Label("Export Bundle", systemImage: "rectangle.on.rectangle.angled")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                        }
                    }
                    .padding(.vertical, 12)
                    Spacer()
                } else {
                    let roiColumns: [ScientificTableColumn] = [
                        ScientificTableColumn(id: "rank", title: "#", width: .fixed(42), alignment: .trailing),
                        ScientificTableColumn(id: "id", title: "ROI ID", width: .fixed(96), alignment: .leading),
                        ScientificTableColumn(id: "uScore", title: "U Score", width: .fixed(72), alignment: .trailing),
                        ScientificTableColumn(id: "ambig", title: "Ambiguity", width: .fixed(76), alignment: .trailing),
                        ScientificTableColumn(id: "verdict", title: "Verdict", width: .fixed(96), alignment: .leading),
                        ScientificTableColumn(id: "reason", title: "Reason", width: .flexible(min: 110, ideal: 160), alignment: .leading),
                    ]
                    let roiLookup = Dictionary(uniqueKeysWithValues: rois.map { ($0.id, $0) })
                    let roiRows: [ScientificTableRow] = rois.map { roi in
                        let latest = model.latestAdjudication(forROI: roi.id)
                        return ScientificTableRow(
                            id: roi.id,
                            cells: [
                                "rank": ScientificCellContent(
                                    "#\(roi.rank)",
                                    textColor: Darkroom.amber,
                                    isMonospaced: true,
                                    isBold: true,
                                    sortNumber: Double(roi.rank)
                                ),
                                "id": ScientificCellContent(
                                    roi.id,
                                    textColor: Darkroom.text,
                                    isMonospaced: true,
                                    isBold: true,
                                    sortText: roi.id
                                ),
                                "uScore": ScientificCellContent(
                                    String(format: "%.3f", roi.uScore),
                                    textColor: Darkroom.text,
                                    isMonospaced: true,
                                    isBold: true,
                                    sortNumber: roi.uScore
                                ),
                                "ambig": roi.ambiguity.map {
                                    ScientificCellContent(
                                        String(format: "%.3f", $0),
                                        textColor: Darkroom.secondary,
                                        isMonospaced: true,
                                        sortNumber: $0
                                    )
                                } ?? .dash,
                                "verdict": latest.map {
                                    ScientificCellContent(
                                        $0.verdict.label,
                                        badge: ScientificCellBadge($0.verdict.label, color: WorkbenchPalette.emerald),
                                        sortText: $0.verdict.label
                                    )
                                } ?? .dash,
                                "reason": ScientificCellContent(
                                    roi.reason.isEmpty ? "High ambiguity candidate" : roi.reason,
                                    textColor: Darkroom.secondary,
                                    sortText: roi.reason
                                ),
                            ]
                        )
                    }
                    ScientificDataTable(
                        columns: roiColumns,
                        rows: roiRows,
                        sortSpec: $priorityROISortSpec,
                        selectedRowID: selectedROI?.id,
                        onSelectRow: { row in
                            model.clearSpatialCellSelection()
                            model.selectedPriorityROIID = row.id
                        },
                        onDoubleClickRow: { row in
                            if let roi = roiLookup[row.id] {
                                model.flyToPriorityROI(roi)
                            }
                        },
                        emptyTitle: "No priority ROIs"
                    ) { row in
                        if let roi = roiLookup[row.id] {
                            Button("Fly to \(roi.id)") {
                                model.flyToPriorityROI(roi)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairline))

                    HStack(spacing: 6) {
                        if let roi = selectedROI {
                            Button {
                                model.flyToPriorityROI(roi)
                            } label: {
                                Label("Fly to #\(roi.rank) \(roi.id)", systemImage: "scope")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                        }
                        Spacer(minLength: 4)
                        if model.isDIPSStudioInstalled {
                            Button {
                                model.openSpatialInDIPSStudio(subcommand: "prioritize")
                            } label: {
                                Label("Re-run Prioritize", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Open in DIPS Studio (`dips spatial prioritize`)")
                            Button {
                                model.openSpatialInDIPSStudio(subcommand: "export-view")
                            } label: {
                                Label("Export Bundle", systemImage: "rectangle.on.rectangle.angled")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Open in DIPS Studio (`dips spatial export-view`)")
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(width: 1)

            // Right: 1-Click Adjudication Verdicts & Append-Only Log
            VStack(alignment: .leading, spacing: 12) {
                sectionCard(title: "Adjudication", icon: "checkmark.seal") {
                    if let roi = selectedROI {
                        let r = roi.rectPx
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: "Selected: #\(roi.rank) \(roi.id) · \(Int(r.width))×\(Int(r.height)) px")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            Text(verbatim: roi.reason)
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.secondary)
                        }
                    } else if let forensics = model.selectedSpatialCellForensics {
                        let cellTitle: String = {
                            if forensics.cellA > 0 {
                                return "Selected Canvas Cell #\(forensics.cellA)"
                            }
                            if forensics.cellB > 0 {
                                return "Selected Canvas Cell B#\(forensics.cellB)"
                            }
                            return "Selected Canvas Location"
                        }()
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: cellTitle)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            Text(verbatim: String(format: "(%.1f, %.1f) px · %@", forensics.clickX, forensics.clickY, forensics.matchStatus))
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                        }
                    } else if let cid = model.selectedCellID32, cid > 0 {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: "Selected Canvas Cell #\(cid)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            Text("Verdict logs cell ID without binding a priority ROI.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.secondary)
                        }
                    } else {
                        Text("Select a Priority ROI or click a cell on the canvas to target a verdict.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                    }

                    TextField("Optional note (e.g. stacked nuclei in Z)…", text: $verdictNote)
                        .font(.system(size: 11))
                        .darkroomField(height: 24)
                        .onSubmit { NSApp.keyWindow?.makeFirstResponder(nil) }
                        .onExitCommand { NSApp.keyWindow?.makeFirstResponder(nil) }

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        ForEach(SpatialAdjudicationVerdict.allCases, id: \.self) { verdict in
                            Button {
                                let forensics = model.selectedSpatialCellForensics
                                let targetROI = selectedROI
                                let center = targetROI?.centerPx
                                let cellIdA: UInt32? = {
                                    if let f = forensics { return f.cellA > 0 ? f.cellA : nil }
                                    return model.selectedCellID32.flatMap { $0 > 0 ? $0 : nil }
                                }()
                                let cellIdB: UInt32? = forensics.flatMap { $0.cellB > 0 ? $0.cellB : nil }
                                model.recordSpatialAdjudication(
                                    roiID: targetROI?.id,
                                    cellIdA: cellIdA,
                                    cellIdB: cellIdB,
                                    xPx: targetROI != nil ? center?.x : forensics?.clickX,
                                    yPx: targetROI != nil ? center?.y : forensics?.clickY,
                                    verdict: verdict,
                                    note: verdictNote
                                )
                                verdictNote = ""
                            } label: {
                                Text(verbatim: verdict.label)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                            .disabled(model.spatialBundle == nil)
                        }
                    }
                }

                sectionCard(title: "Adjudication Log (\(adjudications.count))", icon: "clock.arrow.circlepath") {
                    if adjudications.isEmpty {
                        Text("No verdicts recorded yet. Decisions append atomically to adjudications.jsonl without modifying raw data.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(adjudications.reversed()) { rec in
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(verbatim: rec.verdict.label)
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(WorkbenchPalette.emerald)
                                            if let rid = rec.roiId {
                                                Text(verbatim: rid)
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(Darkroom.text)
                                            } else if let cid = rec.cellIdA {
                                                Text(verbatim: "Cell #\(cid)")
                                                    .font(.system(size: 10, design: .monospaced))
                                                    .foregroundStyle(Darkroom.text)
                                            }
                                            Spacer()
                                            Text(verbatim: String(rec.timestamp.prefix(19)))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(Darkroom.tertiary)
                                        }
                                        if let note = rec.note, !note.isEmpty {
                                            Text(verbatim: note)
                                                .font(.system(size: 10))
                                                .foregroundStyle(Darkroom.secondary)
                                        }
                                    }
                                    .padding(6)
                                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.canvas.opacity(0.65)))
                                }
                            }
                        }
                        .frame(maxHeight: 280)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(14)
            .frame(width: 376)
            .background(Darkroom.sidebar)
        }
            }
        }
    }

    // MARK: - Transcript Stability & Assignment Breakdown (Cached Single-Pass Analytics)

    private func refreshPointsAnalyticsIfNeeded() {
        let gen = model.spatialGeneration
        let url = model.spatialBundle?.bundleURL
        if pointsAnalytics.generation == gen && pointsAnalytics.bundleURL == url {
            scheduleFilteredStabilityBinsRefresh(debounceMs: 0)
            return
        }
        analyticsTask?.cancel()
        analyticsTask = nil
        analyticsToken &+= 1
        let token = analyticsToken

        guard let mapped = model.spatialBundle?.points, mapped.pointCount > 0 else {
            pointsAnalytics = SpatialPointsAnalyticsCache(
                generation: gen,
                bundleURL: url,
                totalPoints: 0,
                reassignedCount: 0,
                zConflictCount: 0,
                meanStability: 1.0,
                stabilityBins: Array(repeating: 0, count: 50),
                reassignedBins: Array(repeating: 0, count: 50),
                zConflictBins: Array(repeating: 0, count: 50),
                reassignedZConflictBins: Array(repeating: 0, count: 50),
                derivedFragileCells: []
            )
            filteredBinsTask?.cancel()
            filteredBinsTask = nil
            filteredStabilityState = .empty
            return
        }

        let needDerivedFragile = (model.spatialBundle?.maskDiff?.topFragileCells.isEmpty ?? true)
        analyticsTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> SpatialPointsAnalyticsCache? in
                if Task.isCancelled { return nil }
                let binCount = 50
                var allBins = [Int](repeating: 0, count: binCount)
                var reassBins = [Int](repeating: 0, count: binCount)
                var zBins = [Int](repeating: 0, count: binCount)
                var bothBins = [Int](repeating: 0, count: binCount)
                var reassignedTotal = 0
                var zConflictTotal = 0
                var stabSum = 0.0

                struct CellAccum {
                    var count: Int = 0
                    var reassigned: Int = 0
                    var sumStab: Double = 0
                    var sumX: Double = 0
                    var sumY: Double = 0
                    var unassignedBCount: Int = 0
                    var cellBCounts: [UInt32: Int] = [:]
                }

                var cells: [UInt32: CellAccum] = [:]
                if needDerivedFragile {
                    cells.reserveCapacity(min(8192, max(64, mapped.pointCount / 16)))
                }
                let cellStride = mapped.pointCount > 1_000_000 ? max(1, mapped.pointCount / 500_000) : 1
                var aborted = false

                mapped.withRawPointBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    let n = min(mapped.pointCount, raw.count / SpatialMappedPoints.recordSize)
                    for i in 0..<n {
                        if (i & 0x3FFF) == 0 && Task.isCancelled {
                            aborted = true
                            return
                        }
                        let p = base.advanced(by: i * SpatialMappedPoints.recordSize)
                        let cellA = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
                        let cellB = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
                        let stab1000 = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 24, as: UInt16.self))
                        let flags = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 26, as: UInt16.self))

                        let clampedStab = min(1000, Int(stab1000))
                        let stab = Double(clampedStab) / 1000.0
                        stabSum += stab
                        let bi = min(binCount - 1, max(0, clampedStab / 20))
                        let isReass = (flags & SpatialPointGPU.flagReassigned) != 0 || cellA != cellB
                        let isZConf = (flags & SpatialPointGPU.flagVerticalZConflict) != 0

                        allBins[bi] += 1
                        if isReass {
                            reassignedTotal += 1
                            reassBins[bi] += 1
                        }
                        if isZConf {
                            zConflictTotal += 1
                            zBins[bi] += 1
                        }
                        if isReass && isZConf {
                            bothBins[bi] += 1
                        }

                        if needDerivedFragile && cellA > 0 && (cellStride == 1 || i % cellStride == 0) {
                            let xBits = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 0, as: UInt32.self))
                            let yBits = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                            let px = Double(Float(bitPattern: xBits))
                            let py = Double(Float(bitPattern: yBits))
                            var acc = cells[cellA] ?? CellAccum()
                            acc.count += 1
                            if isReass { acc.reassigned += 1 }
                            acc.sumStab += stab
                            acc.sumX += px
                            acc.sumY += py
                            if cellB > 0 {
                                acc.cellBCounts[cellB, default: 0] += 1
                            } else {
                                acc.unassignedBCount += 1
                            }
                            cells[cellA] = acc
                        }
                    }
                }

                if aborted || Task.isCancelled { return nil }

                var derived: [SpatialFragileCell] = []
                if needDerivedFragile && !cells.isEmpty {
                    // Two-pass bipartite classification so Split, Merged, Unmatched, and 1:1 reflect true cell correspondence.
                    var primaryBByA: [UInt32: UInt32] = [:]
                    var sigTargetCountByA: [UInt32: Int] = [:]
                    var aCountPerPrimaryB: [UInt32: Int] = [:]
                    primaryBByA.reserveCapacity(cells.count)
                    sigTargetCountByA.reserveCapacity(cells.count)

                    for (cid, acc) in cells where acc.count > 0 {
                        let unassignedFrac = Double(acc.unassignedBCount) / Double(acc.count)
                        guard !acc.cellBCounts.isEmpty, unassignedFrac < 0.85 else { continue }
                        let sigMin = max(1, Int(ceil(Double(acc.count) * 0.15)))
                        let sigCount = acc.cellBCounts.values.reduce(0) { $0 + ($1 >= sigMin ? 1 : 0) }
                        sigTargetCountByA[cid] = sigCount
                        if let primaryB = acc.cellBCounts.max(by: { lhs, rhs in
                            lhs.value != rhs.value ? lhs.value < rhs.value : lhs.key > rhs.key
                        })?.key {
                            primaryBByA[cid] = primaryB
                            aCountPerPrimaryB[primaryB, default: 0] += 1
                        }
                    }

                    derived.reserveCapacity(cells.count)
                    for (cid, acc) in cells where acc.count > 0 {
                        let cDouble = Double(acc.count)
                        let rFrac = Double(acc.reassigned) / cDouble
                        let mStab = acc.sumStab / cDouble
                        let matchClass: String
                        if let primaryB = primaryBByA[cid] {
                            let sigCount = sigTargetCountByA[cid] ?? 0
                            if sigCount >= 2 {
                                matchClass = "Split"
                            } else if (aCountPerPrimaryB[primaryB] ?? 0) >= 2 {
                                matchClass = "Merged"
                            } else {
                                matchClass = "1:1"
                            }
                        } else {
                            matchClass = "Unmatched"
                        }
                        derived.append(
                            SpatialFragileCell(
                                cellId: cid,
                                xPx: acc.sumX / cDouble,
                                yPx: acc.sumY / cDouble,
                                matchClass: matchClass,
                                reassignedFraction: rFrac,
                                meanStability: mStab,
                                transcriptCount: acc.count * cellStride
                            )
                        )
                    }
                    let nonTrivial = derived.filter {
                        $0.matchClass != "1:1" || $0.reassignedFraction > 0 || $0.meanStability < 0.70
                    }
                    let pool = nonTrivial.isEmpty ? derived : nonTrivial
                    derived = Array(
                        pool.sorted { a, b in
                            if abs(a.reassignedFraction - b.reassignedFraction) > 1e-6 {
                                return a.reassignedFraction > b.reassignedFraction
                            }
                            if abs(a.meanStability - b.meanStability) > 1e-6 {
                                return a.meanStability < b.meanStability
                            }
                            if a.transcriptCount != b.transcriptCount {
                                return a.transcriptCount > b.transcriptCount
                            }
                            return a.cellId < b.cellId
                        }
                        .prefix(200)
                    )
                }

                if Task.isCancelled { return nil }
                let total = mapped.pointCount
                return SpatialPointsAnalyticsCache(
                    generation: gen,
                    bundleURL: url,
                    totalPoints: total,
                    reassignedCount: reassignedTotal,
                    zConflictCount: zConflictTotal,
                    meanStability: total > 0 ? (stabSum / Double(total)) : 1.0,
                    stabilityBins: allBins,
                    reassignedBins: reassBins,
                    zConflictBins: zBins,
                    reassignedZConflictBins: bothBins,
                    derivedFragileCells: derived
                )
            }
            let computed = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, token == analyticsToken, let computed else { return }
            pointsAnalytics = computed
            scheduleFilteredStabilityBinsRefresh(debounceMs: 0)
        }
    }

    private nonisolated static func sumActiveStabilityBins(
        _ baseBins: [Int],
        minS: Double,
        maxS: Double,
        total: Int
    ) -> SpatialFilteredStabilityState {
        let binCount = baseBins.count
        var activeCount = 0
        for i in 0..<binCount {
            let center = (Double(i) + 0.5) / Double(max(1, binCount))
            let inside = (center >= minS - 1e-6 && center <= maxS + 1e-6)
                || (minS == 0 && maxS == 0 && i == 0)
            if inside {
                activeCount += baseBins[i]
            }
        }
        return SpatialFilteredStabilityState(
            bins: baseBins,
            activeCount: min(total, activeCount),
            totalCount: total
        )
    }

    private func scheduleFilteredStabilityBinsRefresh(debounceMs: Int) {
        filteredBinsTask?.cancel()
        filteredBinsTask = nil
        filteredBinsToken &+= 1
        let token = filteredBinsToken

        let analytics = pointsAnalytics
        let total = analytics.totalPoints
        guard total > 0 else {
            filteredStabilityState = .empty
            return
        }

        let minS = model.spatialMinStability
        let maxS = model.spatialMaxStability
        let minQV = model.spatialMinQV
        let onlyReass = model.spatialOnlyReassigned
        let onlyZ = model.spatialOnlyZConflict
        let hiddenGenes = model.spatialHiddenGeneIDs

        // Fast O(50) cached-bin path when no QV or gene mask filter requires scanning points.
        if minQV <= 0.001 && hiddenGenes.isEmpty {
            let baseBins: [Int]
            if onlyReass && onlyZ {
                baseBins = analytics.reassignedZConflictBins
            } else if onlyReass {
                baseBins = analytics.reassignedBins
            } else if onlyZ {
                baseBins = analytics.zConflictBins
            } else {
                baseBins = analytics.stabilityBins
            }
            filteredStabilityState = Self.sumActiveStabilityBins(baseBins, minS: minS, maxS: maxS, total: total)
            return
        }

        guard let mapped = model.spatialBundle?.points, mapped.pointCount > 0 else {
            filteredStabilityState = Self.sumActiveStabilityBins(analytics.stabilityBins, minS: minS, maxS: maxS, total: total)
            return
        }

        filteredBinsTask = Task {
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled, token == filteredBinsToken else { return }

            let worker = Task.detached(priority: .userInitiated) { () -> SpatialFilteredStabilityState? in
                if Task.isCancelled { return nil }
                let binCount = 50
                var filtered = [Int](repeating: 0, count: binCount)
                let qvMin100 = UInt16(clamping: Int((minQV * 100.0).rounded()))
                let strideStep = mapped.pointCount > 250_000 ? max(1, mapped.pointCount / 250_000) : 1
                var aborted = false

                mapped.withRawPointBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    let n = min(mapped.pointCount, raw.count / SpatialMappedPoints.recordSize)
                    var i = 0
                    var iter = 0
                    while i < n {
                        if (iter & 0x3FFF) == 0 && Task.isCancelled {
                            aborted = true
                            return
                        }
                        let p = base.advanced(by: i * SpatialMappedPoints.recordSize)
                        let geneId = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 12, as: UInt16.self))
                        if !hiddenGenes.contains(geneId) {
                            let qv100 = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 14, as: UInt16.self))
                            if qv100 >= qvMin100 {
                                let cellA = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 16, as: UInt32.self))
                                let cellB = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 20, as: UInt32.self))
                                let flags = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 26, as: UInt16.self))
                                let isReass = (flags & SpatialPointGPU.flagReassigned) != 0 || cellA != cellB
                                let isZConf = (flags & SpatialPointGPU.flagVerticalZConflict) != 0
                                if (!onlyReass || isReass) && (!onlyZ || isZConf) {
                                    let stab1000 = UInt16(littleEndian: p.loadUnaligned(fromByteOffset: 24, as: UInt16.self))
                                    let bi = min(binCount - 1, max(0, min(1000, Int(stab1000)) / 20))
                                    filtered[bi] += strideStep
                                }
                            }
                        }
                        i += strideStep
                        iter += 1
                    }
                }
                if aborted || Task.isCancelled { return nil }
                return Self.sumActiveStabilityBins(filtered, minS: minS, maxS: maxS, total: total)
            }
            let computed = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, token == filteredBinsToken, let computed else { return }
            filteredStabilityState = computed
        }
    }

    private var transcriptStabilityBreakdownCard: some View {
        let diff = model.spatialBundle?.maskDiff
        let splitColor = WorkbenchPalette.amber
        let mergedColor = Self.mergedClassColor
        let reassignedColor = Color(red: 1.00, green: 0.52, blue: 0.24)

        let match1to1 = diff?.matched1to1 ?? 0
        let splits = diff?.splitCount ?? 0
        let merges = diff?.mergeCount ?? 0
        let totalCells = match1to1 + splits + merges

        let totalTx = (diff?.totalTranscripts ?? 0) > 0 ? (diff?.totalTranscripts ?? 0) : pointsAnalytics.totalPoints
        let reassignedTx = (diff?.totalTranscripts ?? 0) > 0 ? (diff?.reassignedTranscripts ?? 0) : pointsAnalytics.reassignedCount
        let invariantTx = max(0, totalTx - reassignedTx)

        let liveHist = filteredStabilityState
        let shownPct = liveHist.totalCount > 0
            ? (Double(liveHist.activeCount) / Double(liveHist.totalCount)) * 100.0
            : 0.0

        return sectionCard(title: "Transcript Stability & Assignment Breakdown", icon: "chart.bar.xaxis") {
            if diff != nil && model.isSpatialMaskDiffStaleForActiveSelection {
                staleMaskDiffNoticeBadge
            }
            if totalCells > 0 || totalTx > 0 {
                HStack(alignment: .top, spacing: 24) {
                    if totalCells > 0 {
                        let match1to1Pct = Double(match1to1) / Double(totalCells) * 100.0
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("Cell Match")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                    .fixedSize()
                                Spacer(minLength: 4)
                                HStack(spacing: 5) {
                                    legendDot(
                                        WorkbenchPalette.emerald,
                                        "1:1 \(Fmt.grouped(match1to1)) (\(String(format: "%.0f%%", match1to1Pct)))"
                                    )
                                    Text("·").foregroundStyle(Darkroom.tertiary)
                                    legendDot(splitColor, "Split \(Fmt.grouped(splits))")
                                    Text("·").foregroundStyle(Darkroom.tertiary)
                                    legendDot(mergedColor, "Merged \(Fmt.grouped(merges))")
                                }
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .lineLimit(1)
                            }
                            stackedProportionalBar(segments: [
                                (Double(match1to1), WorkbenchPalette.emerald),
                                (Double(splits), splitColor),
                                (Double(merges), mergedColor),
                            ])
                        }
                        .frame(maxWidth: .infinity)
                    }

                    if totalTx > 0 {
                        let invPct = Double(invariantTx) / Double(totalTx) * 100.0
                        let reassPct = Double(reassignedTx) / Double(totalTx) * 100.0
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("Assignment")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                Spacer(minLength: 4)
                                HStack(spacing: 7) {
                                    legendDot(WorkbenchPalette.emerald, "Invariant \(String(format: "%.1f%%", invPct))")
                                    legendDot(reassignedColor, "Reassigned \(String(format: "%.1f%%", reassPct))")
                                }
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                            }
                            stackedProportionalBar(segments: [
                                (Double(invariantTx), WorkbenchPalette.emerald),
                                (Double(reassignedTx), reassignedColor),
                            ])
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .overlay(alignment: .center) {
                    if totalCells > 0 && totalTx > 0 {
                        Rectangle()
                            .fill(Darkroom.hairline)
                            .frame(width: 1)
                            .padding(.vertical, 1)
                            .allowsHitTesting(false)
                    }
                }
            }

            if pointsAnalytics.totalPoints > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("Sₘc Stability Histogram")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                            .help(Self.smcHelpText)
                        Spacer(minLength: 4)
                        Text(verbatim: String(
                            format: "Showing %@ / %@ tx (%.1f%%)",
                            Fmt.grouped(liveHist.activeCount),
                            Fmt.grouped(liveHist.totalCount),
                            shownPct
                        ))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.text)
                    }

                    SpatialStabilityHistogramCanvas(
                        bins: liveHist.bins,
                        minStability: model.spatialMinStability,
                        maxStability: model.spatialMaxStability
                    )
                    .frame(height: 64)
                    .help(Self.smcHelpText)
                }
            } else {
                Text("No mapped transcript points in this bundle. Load a .fgspatial bundle containing points.fgpts to inspect the live Sₘc stability distribution.")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
    }

    private func stackedProportionalBar(segments: [(value: Double, color: Color)]) -> some View {
        let total = segments.reduce(0.0) { $0 + max(0, $1.value) }
        return GeometryReader { geo in
            let w = max(1, geo.size.width)
            let nonZero = segments.filter { $0.value > 0 }
            let gapCount = max(0, nonZero.count - 1)
            let gapW: CGFloat = 1.5
            let usableW = max(1, w - CGFloat(gapCount) * gapW)
            HStack(spacing: gapW) {
                ForEach(Array(nonZero.enumerated()), id: \.offset) { _, seg in
                    let frac = total > 0 ? CGFloat(seg.value / total) : 0
                    Rectangle()
                        .fill(seg.color.opacity(0.88))
                        .frame(width: max(2, usableW * frac))
                }
            }
            .frame(width: w, height: geo.size.height, alignment: .leading)
            .background(Darkroom.well)
            .clipShape(RoundedRectangle(cornerRadius: 3.5))
        }
        .frame(height: 7)
    }

    // MARK: - Registration Studio Subviews

    private var registrationStudioCard: some View {
        let hasPartner = model.compareSource == .externalPartner && model.compareBundle != nil
        let activeLMCount = model.bigWarpLandmarks.filter(\.active).count
        return sectionCard(title: "Registration Studio", icon: "viewfinder") {
            VStack(alignment: .leading, spacing: 8) {
                // Row 1: Primary 1-Click Workflow Strip
                HStack(spacing: 6) {
                    Button {
                        model.presentComparePartnerPanel()
                    } label: {
                        Label("Load Partner (⌃⌘D)", systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: !hasPartner))
                    .disabled(model.bundle == nil)
                    .help("Load any TIFF, OME-TIFF, or Imaris .ims partner image (any dimensions supported)")

                    Button {
                        model.runAutoRegisterPartnerWithDIPSSpatial(backend: model.registrationBackend.rawValue)
                    } label: {
                        Label(
                            model.isRefittingRegistration ? "Registering…" : "Auto-Register (dips-spatial)",
                            systemImage: "dot.scope"
                        )
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: hasPartner))
                    .disabled(!hasPartner || model.isRefittingRegistration)
                    .help("Run dips-spatial registration on Primary + Partner using calibrated pixel sizes and selected backend")

                    if model.isRefittingRegistration {
                        Button("Cancel") {
                            model.cancelSpatialRegistration()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Terminate running dips-spatial registration subprocess")
                    }

                    Spacer(minLength: 4)

                    Button {
                        model.presentExportSpatialBundlePanel()
                    } label: {
                        Label("Save .fgspatial…", systemImage: "archivebox")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(model.bundle == nil)
                    .help("Export Primary, Partner, landmarks, error map, and registration report as a .fgspatial bundle")
                }

                // Row 2: Backend Picker + Explicit Landmarks-Only Toggle
                HStack(spacing: 8) {
                    Text("Backend")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    DarkroomSegmentedSwitch(
                        options: RegistrationBackendOption.allCases.map { ($0, $0.displayName) },
                        selection: model.registrationBackend,
                        compact: true,
                        helpText: "Registration solver backend passed to dips-spatial register"
                    ) { next in
                        model.registrationBackend = next
                    }
                    if activeLMCount >= 3 {
                        DarkroomTogglePill(
                            "Landmarks Only",
                            isOn: model.registrationLandmarksOnly,
                            compact: true,
                            helpText: "When ON, passes --landmarks-only to fit directly from BigWarp landmarks without automatic refinement"
                        ) {
                            model.registrationLandmarksOnly.toggle()
                        }
                    }
                    Spacer(minLength: 0)
                }

                // Row 3: Fiji BigWarp & bUnwarpJ Bridges + Partner Dimensions Badge
                HStack(spacing: 6) {
                    Button {
                        model.launchFijiBigWarp()
                    } label: {
                        Label("Fiji BigWarp…", systemImage: "arrow.up.forward.app")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(!hasPartner)
                    .help("Open Primary & Partner in Fiji BigWarp for interactive landmark refinement")

                    Button {
                        model.launchFijiBUnwarpJ()
                    } label: {
                        Label("Fiji bUnwarpJ…", systemImage: "grid")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(!hasPartner)
                    .help("Open Primary & Partner in Fiji bUnwarpJ and watch for saved *_direct_transf.txt transforms")

                    Button {
                        model.presentImportBUnwarpJTransformPanel()
                    } label: {
                        Label("Import bUnwarpJ .txt…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(model.bundle == nil)
                    .help("Load any Fiji bUnwarpJ raw dense or cubic B-spline transform .txt into live 60 fps GPU warp")

                    Spacer(minLength: 4)

                    if let primary = model.bundle, let partner = model.compareBundle, model.compareSource == .externalPartner {
                        let mismatch = (partner.width != primary.width || partner.height != primary.height)
                        Text(verbatim: mismatch
                             ? "\(partner.width)×\(partner.height) → \(primary.width)×\(primary.height)"
                             : "\(partner.width)×\(partner.height) · \(partner.channels.count) ch")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(mismatch ? Darkroom.amber : Darkroom.secondary)
                        Button("Clear") {
                            model.clearExternalPartnerCompare()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    }
                }

                if let status = model.spatialRefitStatus ?? model.lastRefitStatus {
                    HStack(spacing: 6) {
                        if model.isRefittingRegistration {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.75)
                        }
                        Text(verbatim: status)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                    .padding(.top, 1)
                }
            }
        }
    }

    private var partnerCompareCard: some View {
        sectionCard(title: "Compare Mode", icon: "rectangle.split.2x1") {
            HStack(spacing: 6) {
                compareModeButton("Off", mode: .off)
                compareModeButton("Wipe", mode: .wipe)
                compareModeButton("Residual", mode: .difference)
                compareModeButton("Anaglyph (C/M)", mode: .anaglyph)
                compareModeButton("Overlay", mode: .partnerOverlay)
                Button {
                    model.activateSideBySideCompare()
                } label: {
                    Text("Side-by-Side")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSideBySideCompareActive))
                .disabled(!model.hasExternalPartnerChannels)
                .help("2-Up synchronized Primary (left) & Partner (right) view for landmark placement")
                Spacer(minLength: 4)
            }

            if model.isSideBySideCompareActive {
                HStack(spacing: 10) {
                    legendDot(Color(hex: 0x56B4D3), "Left: Fixed (\(model.compareLabels.current))")
                    legendDot(Color(red: 1.00, green: 0.22, blue: 0.88), "Right: Moving (\(model.compareLabels.partner))")
                }
                .font(.system(size: 10, design: .monospaced))
                .padding(.top, 2)
            } else if model.activeCompare == .anaglyph {
                HStack(spacing: 12) {
                    legendDot(Color(hex: 0x56B4D3), "Cyan: \(model.compareLabels.current)")
                    legendDot(Color(red: 1.00, green: 0.22, blue: 0.88), "Magenta: \(model.compareLabels.partner)")
                    legendDot(.white, "White: Aligned")
                }
                .font(.system(size: 10, design: .monospaced))
                .padding(.top, 2)
            } else if model.activeCompare == .partnerOverlay {
                HStack(spacing: 8) {
                    Text("Partner Composite Opacity")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                    Slider(value: Binding(
                        get: { Double(model.partnerOverlayOpacity) },
                        set: { model.partnerOverlayOpacity = Float($0); model.requestRedraw() }
                    ), in: 0.05...1.0)
                    .frame(width: 150)
                    Text(verbatim: "\(Int((model.partnerOverlayOpacity * 100).rounded()))%")
                        .font(Darkroom.mono)
                        .foregroundStyle(Darkroom.text)
                        .frame(width: 40, alignment: .trailing)
                }
                .padding(.top, 2)
            } else if model.activeCompare == .difference {
                HStack(spacing: 8) {
                    Text("Residual Gain")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                    Slider(value: Binding(
                        get: { Double(model.diffGain) },
                        set: { model.setDiffGain(Float($0)) }
                    ), in: 1...10, step: 1)
                    .frame(width: 140)
                    Text(verbatim: "\(Int(model.diffGain))×")
                        .font(Darkroom.mono)
                        .foregroundStyle(Darkroom.text)
                }
            }
        }
    }

    private var liveGPUWarpCard: some View {
        let activePts = model.bigWarpLandmarks.filter(\.active).count
        let disabledModes: Set<PartnerLiveWarpMode> = {
            var set: Set<PartnerLiveWarpMode> = []
            if activePts < 3 && model.partnerLiveWarpMode != .landmarkAffine { set.insert(.landmarkAffine) }
            if activePts < 4 && model.partnerLiveWarpMode != .landmarkTPS { set.insert(.landmarkTPS) }
            return set
        }()
        let maxShift = max(250.0, Double(max(model.bundle?.width ?? 512, model.bundle?.height ?? 512)) * 0.5)

        return sectionCard(title: "Live 60 fps GPU Warp & Alignment", icon: "slider.horizontal.3") {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    DarkroomSegmentedSwitch(
                        options: PartnerLiveWarpMode.allCases.map { ($0, $0.shortLabel) },
                        selection: model.partnerLiveWarpMode,
                        compact: true,
                        disabledValues: disabledModes,
                        helpText: "Switch live 60 fps Metal GPU transform: Manual Nudge, Live Affine (≥3 pts), Live TPS (≥4 pts), or Fiji bUnwarpJ field"
                    ) { mode in
                        model.setPartnerLiveWarpMode(mode)
                    }

                    liveWarpResidualBadge

                    Spacer(minLength: 4)

                    Button {
                        model.runAutoRegisterPartnerWithDIPSSpatial(backend: model.registrationBackend.rawValue)
                    } label: {
                        Label("Apply to Partner (dips-spatial)", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(model.isRefittingRegistration)
                    .help("Bake multi-channel 16-bit warped Partner TIFF and dense error map via dips-spatial")
                }

                if model.partnerLiveWarpMode == .manualNudge {
                    HStack(spacing: 12) {
                        nudgeSlider(
                            label: "ΔX px",
                            value: Binding(
                                get: { model.partnerNudge.dxPx },
                                set: { model.partnerNudge.dxPx = $0; model.requestRedraw() }
                            ),
                            range: -maxShift...maxShift,
                            step: 0.5,
                            format: "%+.1f px"
                        )
                        nudgeSlider(
                            label: "ΔY px",
                            value: Binding(
                                get: { model.partnerNudge.dyPx },
                                set: { model.partnerNudge.dyPx = $0; model.requestRedraw() }
                            ),
                            range: -maxShift...maxShift,
                            step: 0.5,
                            format: "%+.1f px"
                        )
                    }
                    HStack(spacing: 12) {
                        nudgeSlider(
                            label: "Δθ °",
                            value: Binding(
                                get: { model.partnerNudge.dthetaDeg },
                                set: { model.partnerNudge.dthetaDeg = $0; model.requestRedraw() }
                            ),
                            range: -180...180,
                            step: 0.25,
                            format: "%+.2f°"
                        )
                        nudgeSlider(
                            label: "Scale",
                            value: Binding(
                                get: { model.partnerNudge.dscale },
                                set: { model.partnerNudge.dscale = $0; model.requestRedraw() }
                            ),
                            range: 0.10...4.0,
                            step: 0.002,
                            format: "%.3f×"
                        )
                    }
                    HStack(spacing: 8) {
                        Button {
                            model.partnerNudge.flipX.toggle()
                            model.requestRedraw()
                        } label: {
                            Label("Flip H", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.partnerNudge.flipX))

                        Button {
                            model.partnerNudge.flipY.toggle()
                            model.requestRedraw()
                        } label: {
                            Label("Flip V", systemImage: "arrow.up.and.down.righttriangle.up.righttriangle.down")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.partnerNudge.flipY))

                        Spacer(minLength: 8)

                        Button("Reset Alignment") {
                            model.resetPartnerNudge()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(model.partnerNudge.isIdentity)

                        Button {
                            model.savePartnerNudgeToBundle()
                        } label: {
                            Label("Save to Bundle", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(model.spatialBundle == nil)
                    }
                } else if model.partnerLiveWarpMode == .externalField {
                    HStack(spacing: 8) {
                        Text(verbatim: model.loadedBUnwarpJURL.map { "Active field: \($0.lastPathComponent)" } ?? "No bUnwarpJ transform loaded yet.")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("Load Different .txt…") {
                            model.presentImportBUnwarpJTransformPanel()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    }
                } else {
                    Text(verbatim: model.partnerLiveWarpMode == .landmarkTPS
                         ? "Live 60 fps Thin-Plate Spline GPU warp recomputes automatically as you add, toggle, or remove landmarks."
                         : "Live 60 fps 2D Affine GPU warp updates automatically from your active BigWarp landmarks (≥ 3 pts).")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                }
            }
        }
    }

    @ViewBuilder
    private var liveWarpResidualBadge: some View {
        switch model.partnerLiveWarpMode {
        case .manualNudge:
            if !model.partnerNudge.isIdentity {
                Text(verbatim: String(format: "Δ%.0f,%.0f · %.2f×", model.partnerNudge.dxPx, model.partnerNudge.dyPx, model.partnerNudge.dscale))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.amber)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
            }
        case .landmarkAffine:
            if let fit = model.lastAffineFit {
                let good = fit.medianResidualUm <= 1.0
                Text(verbatim: String(format: "Med %.2f µm · P95 %.2f µm", fit.medianResidualUm, fit.p95ResidualUm))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(good ? WorkbenchPalette.emerald : Darkroom.amber)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill((good ? WorkbenchPalette.emerald : Darkroom.amber).opacity(0.14)))
            } else {
                Text("Need ≥ 3 pts")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
            }
        case .landmarkTPS:
            if let field = model.activeWarpField {
                Text(verbatim: "\(field.sourceLabel) · \(field.gridWidth)×\(field.gridHeight)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.08)))
            } else {
                Text("Need ≥ 4 pts")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.amber)
            }
        case .externalField:
            if let field = model.activeWarpField {
                Text(verbatim: "\(field.gridWidth)×\(field.gridHeight) GPU Field")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(WorkbenchPalette.emerald)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
            }
        }
    }

    // MARK: - Small UI Helpers

    private func compareModeButton(_ title: String, mode: StageCompareMode) -> some View {
        Button(title) {
            model.selectRegistrationCompareMode(mode)
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.isSideBySideCompareActive && model.activeCompare == mode))
        .disabled(mode != .off && !model.hasPartnerAvailable)
    }

    private func nudgeSlider(
        label: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        format: String
    ) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: label)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
                .frame(width: 48, alignment: .leading)
            Slider(value: value, in: range, step: step)
            Text(verbatim: String(format: format, value.wrappedValue))
                .font(Darkroom.mono)
                .foregroundStyle(Darkroom.text)
                .frame(width: 68, alignment: .trailing)
        }
    }

    private var staleMaskDiffNoticeBadge: some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.amber)
            Text("Stats reflect original bundle mask pair")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.amber)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.amber.opacity(0.12)))
    }

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: label).foregroundStyle(Darkroom.secondary)
        }
    }

    private func instrumentReadoutStrip(
        _ items: [(label: String, value: String, accent: Color, help: String?)]
    ) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                if idx > 0 {
                    Rectangle()
                        .fill(Darkroom.hairline)
                        .frame(width: 0.5)
                        .padding(.vertical, 6)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.label)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                    Text(verbatim: item.value)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(item.accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(item.help ?? item.label)
            }
        }
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func metricChip(_ label: String, _ value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.tertiary)
            Text(verbatim: value)
                .font(.system(size: 11.5, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(accent)
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.white.opacity(0.035)))
    }

    private func sectionCard<Content: View>(title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }
}

private struct SpatialStabilityHistogramCanvas: View {
    let bins: [Int]
    let minStability: Double
    let maxStability: Double

    var body: some View {
        Canvas { ctx, size in
            let bgRect = CGRect(origin: .zero, size: size)
            let bgPath = Path(roundedRect: bgRect, cornerRadius: 6)
            ctx.fill(bgPath, with: .color(Darkroom.well))

            let padL: CGFloat = 40
            let padR: CGFloat = 10
            let padT: CGFloat = 10
            let padB: CGFloat = 20
            let plotW = max(1, size.width - padL - padR)
            let plotH = max(1, size.height - padT - padB)
            let binCount = max(1, bins.count)
            let maxCount = max(1, bins.max() ?? 1)
            let midTone = Color.white.opacity(0.58)

            // Subtle horizontal gridlines
            for frac in [0.5, 1.0] {
                let gy = padT + plotH * CGFloat(1.0 - frac)
                var gPath = Path()
                gPath.move(to: CGPoint(x: padL, y: gy))
                gPath.addLine(to: CGPoint(x: padL + plotW, y: gy))
                ctx.stroke(gPath, with: .color(Color.white.opacity(0.07)), lineWidth: 0.75)
            }

            // Active stability range highlight band
            let xLo = padL + CGFloat(min(1, max(0, minStability))) * plotW
            let xHi = padL + CGFloat(min(1, max(0, maxStability))) * plotW
            if xHi > xLo {
                ctx.fill(
                    Path(CGRect(x: xLo, y: padT, width: xHi - xLo, height: plotH)),
                    with: .color(Color.white.opacity(0.07))
                )
            }

            // Histogram bars (strict >= 2 pt minimum height for non-zero bins so small counts remain visible next to 2.8k)
            let barW = plotW / CGFloat(binCount)
            let minNonZeroBarH: CGFloat = 2.0
            for i in 0..<binCount {
                let c = bins[i]
                guard c > 0 else { continue }
                let frac = CGFloat(c) / CGFloat(maxCount)
                let h = max(minNonZeroBarH, frac * plotH)
                let center = (Double(i) + 0.5) / Double(binCount)
                let inside = (center >= minStability - 1e-6 && center <= maxStability + 1e-6)
                    || (minStability == 0 && maxStability == 0 && i == 0)
                let activeColor: Color
                if center < 0.40 {
                    activeColor = Darkroom.amber
                } else if center < 0.75 {
                    activeColor = midTone
                } else {
                    activeColor = WorkbenchPalette.emerald
                }
                let rect = CGRect(
                    x: padL + CGFloat(i) * barW + 0.6,
                    y: padT + plotH - h,
                    width: max(1.2, barW - 1.2),
                    height: h
                )
                let barCorner: CGFloat = h <= 2.5 ? 0.6 : 1.2
                ctx.fill(
                    Path(roundedRect: rect, cornerRadius: barCorner),
                    with: .color(inside ? activeColor.opacity(0.90) : Color.white.opacity(0.18))
                )
            }

            // Baseline axis placed cleanly beneath non-zero bars so 2 pt bars are never clipped
            var basePath = Path()
            basePath.move(to: CGPoint(x: padL, y: padT + plotH + 0.5))
            basePath.addLine(to: CGPoint(x: padL + plotW, y: padT + plotH + 0.5))
            ctx.stroke(basePath, with: .color(Color.white.opacity(0.18)), lineWidth: 0.8)

            // Active S_mc min/max vertical markers
            var loLine = Path()
            loLine.move(to: CGPoint(x: xLo, y: padT - 2))
            loLine.addLine(to: CGPoint(x: xLo, y: padT + plotH))
            ctx.stroke(loLine, with: .color(Color.white.opacity(0.85)), lineWidth: 1.5)

            var hiLine = Path()
            hiLine.move(to: CGPoint(x: xHi, y: padT - 2))
            hiLine.addLine(to: CGPoint(x: xHi, y: padT + plotH))
            ctx.stroke(hiLine, with: .color(WorkbenchPalette.gold.opacity(0.92)), lineWidth: 1.5)

            // Y-axis count ticks
            let tickFont = Font.system(size: 10, design: .monospaced)
            ctx.draw(
                Text(verbatim: compactCount(maxCount)).font(tickFont).foregroundStyle(Darkroom.tertiary),
                at: CGPoint(x: padL - 5, y: padT),
                anchor: .topTrailing
            )
            ctx.draw(
                Text("0").font(tickFont).foregroundStyle(Darkroom.tertiary),
                at: CGPoint(x: padL - 5, y: padT + plotH),
                anchor: .bottomTrailing
            )

            // X-axis ticks (0.00, 0.25, 0.50, 0.75, 1.00)
            let xTicks: [(CGFloat, String, UnitPoint)] = [
                (0.0, "0.00", .topLeading),
                (0.25, "0.25", .top),
                (0.5, "0.50", .top),
                (0.75, "0.75", .top),
                (1.0, "1.00", .topTrailing),
            ]
            for (frac, lbl, anchor) in xTicks {
                let tx = padL + frac * plotW
                var tick = Path()
                tick.move(to: CGPoint(x: tx, y: padT + plotH))
                tick.addLine(to: CGPoint(x: tx, y: padT + plotH + 3))
                ctx.stroke(tick, with: .color(Color.white.opacity(0.28)), lineWidth: 0.8)
                ctx.draw(
                    Text(verbatim: lbl).font(tickFont).foregroundStyle(Darkroom.tertiary),
                    at: CGPoint(x: tx, y: padT + plotH + 4),
                    anchor: anchor
                )
            }

            ctx.stroke(bgPath, with: .color(Darkroom.hairline), lineWidth: 1)
        }
    }

    private func compactCount(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.1fM", Double(value) / 1_000_000.0) }
        if value >= 1_000 { return String(format: "%.1fk", Double(value) / 1_000.0) }
        return "\(value)"
    }
}
