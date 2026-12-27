import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Spatial Imaging (Native Resizable Subwindow · 3 Tabs)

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

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            tabOrientationStrip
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
        .onChange(of: model.spatialGeneration) { _, _ in
            refreshPointsAnalyticsIfNeeded()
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

    private var activeTabOrientationHint: String {
        switch model.activeSpatialTab {
        case .registration:
            return "Align cross-modality partner channels, refine BigWarp landmarks, and audit local registration error."
        case .segmentation:
            return "Compare Mask A vs. Mask B cell assignments, inspect fragile cells, and filter spatial transcripts by gene."
        case .adjudication:
            return "Review ambiguity-ranked priority ROIs and record append-only adjudication verdicts."
        }
    }

    private var tabOrientationStrip: some View {
        HStack(spacing: 8) {
            Text(verbatim: model.activeSpatialTab.rawValue)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            Text("·")
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.tertiary)
            Text(verbatim: activeTabOrientationHint)
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Darkroom.canvas)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.00))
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
                ForEach(SpatialWorkbenchTab.allCases) { tab in
                    let isSelected = model.activeSpatialTab == tab
                    Button {
                        model.activeSpatialTab = tab
                    } label: {
                        Label(shortTabTitle(tab), systemImage: tab.systemImage)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4.5)
                            .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Darkroom.secondary)
                            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1).fill(isSelected ? Color.white.opacity(0.15) : Color.clear))
                            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1).strokeBorder(isSelected ? Color.white.opacity(0.32) : Color.clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(tab.rawValue)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard - 1).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard - 1).strokeBorder(Darkroom.hairline))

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
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    // MARK: - Tab 1: Registration & Error Audit

    private var registrationTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Cross-modality partner compare card
                sectionCard(title: "Partner Compare", icon: "rectangle.split.2x1") {
                    HStack(spacing: 6) {
                        compareModeButton("Off", mode: .off)
                        compareModeButton("Wipe", mode: .wipe)
                        compareModeButton("Residual", mode: .difference)
                        compareModeButton("Anaglyph (C/M)", mode: .anaglyph)
                        compareModeButton("Overlay", mode: .partnerOverlay)
                        Spacer(minLength: 8)
                        Button {
                            model.presentComparePartnerPanel()
                        } label: {
                            Label("Compare with… ⌃⌘D", systemImage: "doc.badge.plus")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: model.spatialBundle == nil && model.compareSource != .externalPartner))
                        if model.compareSource == .externalPartner {
                            Button("Clear") {
                                model.clearExternalPartnerCompare()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }

                    if model.activeCompare == .anaglyph {
                        HStack(spacing: 12) {
                            legendDot(Color(red: 0.14, green: 0.92, blue: 1.00), "Cyan: \(model.compareLabels.current)")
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

                // Live Registration Alignment panel
                if model.compareSource == .externalPartner {
                    sectionCard(title: "Live Alignment Adjustment", icon: "slider.horizontal.3") {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                nudgeSlider(
                                    label: "ΔX px",
                                    value: Binding(
                                        get: { model.partnerNudge.dxPx },
                                        set: { model.partnerNudge.dxPx = $0; model.requestRedraw() }
                                    ),
                                    range: -250...250,
                                    step: 0.5,
                                    format: "%+.1f px"
                                )
                                nudgeSlider(
                                    label: "ΔY px",
                                    value: Binding(
                                        get: { model.partnerNudge.dyPx },
                                        set: { model.partnerNudge.dyPx = $0; model.requestRedraw() }
                                    ),
                                    range: -250...250,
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
                                    range: 0.75...1.25,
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
                        }
                    }
                }

                // BigWarp Interactive Landmark Editor (2 clean grouped rows — zero overflow at 900w!)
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
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: model.isPlacingLandmark, active: model.isPlacingLandmark))
                            .disabled(model.bundle == nil)

                            Button {
                                model.launchFijiBigWarp()
                            } label: {
                                Label("Fiji BigWarp…", systemImage: "arrow.up.forward.app")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .disabled(model.bundle == nil)
                            .help("Open Primary & Partner in Fiji BigWarp for interactive TPS/affine landmark refinement")

                            Spacer(minLength: 4)

                            Button {
                                model.refitRegistrationViaDipsSpatial()
                            } label: {
                                Label(
                                    model.isRefittingRegistration ? "Re-fitting…" : "Re-fit via dips-spatial",
                                    systemImage: "wand.and.stars"
                                )
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: model.spatialBundle != nil))
                            .disabled(model.isRefittingRegistration || model.spatialBundle == nil)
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
                            String(format: "Fixed point set at (%.1f, %.1f) px — click the matching Moving nucleus on the canvas (Esc cancels).", $0.x, $0.y)
                        } ?? "Click a Fixed nucleus on the Primary canvas, then click its matching Moving nucleus on the Partner image.")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Darkroom.amber)
                    }

                    if let status = model.lastRefitStatus {
                        Text(verbatim: status)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.00))
                    }

                    if let fit = model.lastAffineFit {
                        HStack(spacing: 8) {
                            metricChip("Active Pts", "\(fit.activeCount)", accent: Color(red: 0.14, green: 0.92, blue: 1.00))
                            metricChip("Affine Median", String(format: "%.3f µm", fit.medianResidualUm), accent: fit.medianResidualUm <= 1.0 ? WorkbenchPalette.emerald : Darkroom.amber)
                            metricChip("Affine P95", String(format: "%.3f µm", fit.p95ResidualUm), accent: fit.p95ResidualUm <= 2.0 ? WorkbenchPalette.emerald : WorkbenchPalette.orange)
                            metricChip("Rotation", String(format: "%+.2f°", fit.rotationDeg), accent: Darkroom.text)
                            metricChip("Scale X/Y", String(format: "%.3f / %.3f", fit.scaleX, fit.scaleY), accent: Darkroom.secondary)
                        }
                    }

                    if model.bigWarpLandmarks.isEmpty {
                        Text("No BigWarp landmarks loaded. Click “Place Landmark” to pair nuclei interactively on the canvas or import a Fiji BigWarp CSV.")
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
                if let reg = model.spatialBundle?.registration,
                   (reg.zAlignment != nil || reg.detectedRotationDeg != nil || reg.wholeSlideBboxPx != nil || reg.detectedFlipX == true || reg.detectedFlipY == true) {
                    sectionCard(title: "Global Pose & 3D Axial Z-Alignment", icon: "cube.transparent") {
                        HStack(spacing: 8) {
                            if let m = reg.effectiveMethod {
                                metricChip("Method", m, accent: Color(red: 0.14, green: 0.92, blue: 1.00))
                            }
                            if let rot = reg.detectedRotationDeg {
                                metricChip("Detected Rot", String(format: "%+.2f°", rot), accent: Darkroom.text)
                            }
                            if reg.detectedFlipX != nil || reg.detectedFlipY != nil {
                                let fx = reg.detectedFlipX == true
                                let fy = reg.detectedFlipY == true
                                let flipStr = (fx && fy) ? "Flip H+V" : (fx ? "Flip H" : (fy ? "Flip V" : "None"))
                                metricChip("Mirror", flipStr, accent: (fx || fy) ? Darkroom.amber : WorkbenchPalette.emerald)
                            }
                            if let sc = reg.detectedScaleRatio {
                                metricChip("Scale Ratio", String(format: "%.4f×", sc), accent: Darkroom.secondary)
                            }
                            if let bbox = reg.wholeSlideBboxPx, bbox.count >= 4 {
                                metricChip("Whole-Slide ROI", String(format: "[%.0f, %.0f, %.0f×%.0f]", bbox[0], bbox[1], bbox[2], bbox[3]), accent: WorkbenchPalette.emerald)
                            }
                        }
                        if let z = reg.zAlignment {
                            HStack(spacing: 8) {
                                metricChip("Z Offset", String(format: "%+.2f µm", z.zOffsetUm), accent: Color(red: 0.14, green: 0.92, blue: 1.00))
                                metricChip("Z Tilt X / Y", String(format: "%.4f / %.4f", z.zTiltX, z.zTiltY), accent: Darkroom.text)
                                metricChip("Z Correlation", String(format: "r = %.3f", z.zCorrelation), accent: z.zCorrelation >= 0.7 ? WorkbenchPalette.emerald : Darkroom.amber)
                                if let mz = z.movingZStepUm {
                                    let fzStr = z.fixedZStepUm.map { String(format: " / %.2f µm", $0) } ?? ""
                                    metricChip("Z Step (Mov/Fix)", String(format: "%.2f µm%@", mz, fzStr), accent: Darkroom.secondary)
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

                    if let em = model.spatialBundle?.errorMap {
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

                    if let reg = model.spatialBundle?.registration {
                        HStack(spacing: 8) {
                            metricChip("Median Err", reg.medianErrorUm.map { String(format: "%.3f µm", $0) } ?? "—", accent: WorkbenchPalette.emerald)
                            metricChip("P95 Err", reg.p95ErrorUm.map { String(format: "%.3f µm", $0) } ?? "—", accent: Darkroom.amber)
                            metricChip("Matched Nuclei", reg.matchedNuclei.map(Fmt.grouped) ?? "—", accent: Color(red: 0.14, green: 0.92, blue: 1.00))
                            metricChip("Unmatched", reg.unmatchedNuclei.map(Fmt.grouped) ?? "—", accent: WorkbenchPalette.orange)
                            metricChip("Ambiguous", reg.ambiguousNuclei.map(Fmt.grouped) ?? "—", accent: WorkbenchPalette.red)
                            metricChip("Unresolved", reg.unresolvedFraction.map { String(format: "%.1f%%", $0 * 100) } ?? "—", accent: Color.purple)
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
                            metricChip("Schema", "v\(overlay.schemaVersion)", accent: overlay.isAuthoritativeV2 ? WorkbenchPalette.emerald : Darkroom.amber)
                            metricChip("Grid", "\(overlay.gridCols)×\(overlay.gridRows) (\(overlay.tileCount) tiles)", accent: Darkroom.text)
                            metricChip("Accepted Seams", "\(overlay.seams.count)", accent: WorkbenchPalette.emerald)
                            metricChip("Rejected Seams", "\(overlay.rejectedSeams.count)", accent: overlay.rejectedSeams.isEmpty ? Darkroom.secondary : WorkbenchPalette.red)
                            metricChip("Mean Residual", String(format: "%.2f px", overlay.meanResidualPx), accent: Darkroom.secondary)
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
                        VStack(alignment: .leading, spacing: 14) {
                            // Dual-Mask Picker & Disagreement Overlay
                            sectionCard(title: "Dual-Mask Comparison", icon: "square.on.square.dashed") {
                                if let sb = model.spatialBundle, !sb.maskDescriptors.isEmpty {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Mask A (Cyan Outline)")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.00))
                                    Picker("Mask A", selection: Binding(
                                        get: { model.spatialMaskAId ?? "" },
                                        set: { model.selectSpatialMaskA(id: $0.isEmpty ? nil : $0) }
                                    )) {
                                        Text("None").tag("")
                                        ForEach(sb.maskDescriptors) { desc in
                                            Text(verbatim: "\(desc.label) [\(desc.tool)] (\(Fmt.grouped(desc.cellCount)))").tag(desc.id)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Mask B (Gold Outline)")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(WorkbenchPalette.gold)
                                    Picker("Mask B", selection: Binding(
                                        get: { model.spatialMaskBId ?? "" },
                                        set: { model.selectSpatialMaskB(id: $0.isEmpty ? nil : $0) }
                                    )) {
                                        Text("None").tag("")
                                        ForEach(sb.maskDescriptors) { desc in
                                            Text(verbatim: "\(desc.label) [\(desc.tool)] (\(Fmt.grouped(desc.cellCount)))").tag(desc.id)
                                        }
                                    }
                                    .labelsHidden()
                                    .frame(maxWidth: .infinity)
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

                                legendDot(Color(red: 0.14, green: 0.92, blue: 1.00), "Mask A")
                                legendDot(WorkbenchPalette.gold, "Mask B")
                                legendDot(Color(red: 1.00, green: 0.28, blue: 0.52), "Disagreement")
                            }
                            .font(.system(size: 10, design: .monospaced))
                        } else {
                            Text("No spatial segmentation masks loaded. Open a .fgspatial bundle to compare vendor Zarr, Cellpose, Proseg, Baysor, StarDist, or InstanSeg masks.")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.tertiary)
                        }

                        if let diff = model.spatialBundle?.maskDiff {
                            HStack(spacing: 8) {
                                metricChip(
                                    "Reassigned",
                                    "\(Fmt.grouped(diff.reassignedTranscripts)) (\(String(format: "%.1f%%", diff.reassignedFraction * 100)))",
                                    accent: diff.reassignedTranscripts > 0 ? Darkroom.amber : Darkroom.text
                                )
                                metricChip("1:1 Match", Fmt.grouped(diff.matched1to1), accent: Darkroom.text)
                                metricChip("Splits", Fmt.grouped(diff.splitCount), accent: Darkroom.text)
                                metricChip("Merges", Fmt.grouped(diff.mergeCount), accent: Darkroom.text)
                                metricChip("Mean S_mc", diff.meanStability.map { String(format: "%.3f", $0) } ?? "—", accent: Darkroom.text)
                            }
                            .padding(.top, 4)
                        }
                    }

                    // Transcript Point Cloud Controls
                    sectionCard(title: "Transcript Point Cloud", icon: "sparkles") {
                        HStack(spacing: 8) {
                            DarkroomEyeToggle(
                                isVisible: model.showSpatialPoints && model.canShowSpatialPoints,
                                label: "Points",
                                helpText: "Show or hide spatial transcript points on the canvas"
                            ) {
                                model.toggleSpatialPoints()
                            }
                            .disabled(!model.canShowSpatialPoints)

                            HStack(spacing: 4) {
                                ForEach(SpatialPointColorMode.allCases) { mode in
                                    Button(mode.label) {
                                        model.spatialPointColorMode = mode
                                        model.requestRedraw()
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spatialPointColorMode == mode))
                                }
                            }
                            Spacer()
                        }

                        HStack(spacing: 14) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: String(format: "Min QV: %.1f", model.spatialMinQV))
                                    .font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                                Slider(value: Binding(
                                    get: { model.spatialMinQV },
                                    set: { model.spatialMinQV = $0; model.requestRedraw() }
                                ), in: 0...40, step: 0.5)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: String(format: "S_mc Min: %.2f", model.spatialMinStability))
                                    .font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                                Slider(value: Binding(
                                    get: { model.spatialMinStability },
                                    set: {
                                        model.spatialMinStability = min($0, model.spatialMaxStability)
                                        model.requestRedraw()
                                    }
                                ), in: 0...1, step: 0.02)
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(verbatim: String(format: "S_mc Max: %.2f", model.spatialMaxStability))
                                    .font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                                Slider(value: Binding(
                                    get: { model.spatialMaxStability },
                                    set: {
                                        model.spatialMaxStability = max($0, model.spatialMinStability)
                                        model.requestRedraw()
                                    }
                                ), in: 0...1, step: 0.02)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 14) {
                                Toggle("Only Reassigned (Mask A ≠ Mask B)", isOn: Binding(
                                    get: { model.spatialOnlyReassigned },
                                    set: { model.spatialOnlyReassigned = $0; model.requestRedraw() }
                                ))
                                .toggleStyle(.checkbox)

                                Toggle("Only Z-Conflict", isOn: Binding(
                                    get: { model.spatialOnlyZConflict },
                                    set: { model.spatialOnlyZConflict = $0; model.requestRedraw() }
                                ))
                                .toggleStyle(.checkbox)

                                Spacer(minLength: 0)
                            }

                            HStack(spacing: 10) {
                                Text("Size").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                                Slider(value: Binding(
                                    get: { Double(model.spatialPointRadiusPx) },
                                    set: { model.spatialPointRadiusPx = Float($0); model.requestRedraw() }
                                ), in: 1.5...8.0)
                                .frame(width: 96)
                                Text(verbatim: String(format: "%.1f px", model.spatialPointRadiusPx))
                                    .font(Darkroom.mono)
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.text)
                                    .frame(width: 42, alignment: .trailing)

                                Text("Alpha").font(.system(size: 10.5)).foregroundStyle(Darkroom.secondary)
                                Slider(value: Binding(
                                    get: { Double(model.spatialPointOpacity) },
                                    set: { model.spatialPointOpacity = Float($0); model.requestRedraw() }
                                ), in: 0.15...1.0)
                                .frame(width: 96)
                                Text(verbatim: "\(Int((model.spatialPointOpacity * 100).rounded()))%")
                                    .font(Darkroom.mono)
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.text)
                                    .frame(width: 36, alignment: .trailing)

                                Spacer(minLength: 0)
                            }
                        }
                        .font(.system(size: 11))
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
                            let fCols: [ScientificTableColumn] = [
                                ScientificTableColumn(id: "cell", title: "Cell", width: .fixed(92), alignment: .leading),
                                ScientificTableColumn(id: "class", title: "Class", width: .fixed(96), alignment: .leading),
                                ScientificTableColumn(id: "reass", title: "Reassigned", width: .fixed(84), alignment: .trailing),
                                ScientificTableColumn(id: "smc", title: "Mean S_mc", width: .fixed(80), alignment: .trailing),
                                ScientificTableColumn(id: "tx", title: "Transcripts", width: .flexible(min: 76, ideal: 90), alignment: .trailing),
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
                                            cell.matchClass,
                                            badge: ScientificCellBadge(cell.matchClass, color: WorkbenchPalette.amber),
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
                                            textColor: cell.meanStability < 0.5 ? WorkbenchPalette.red : Color(red: 0.14, green: 0.92, blue: 1.00),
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
                            let fHeight = min(300, max(120, CGFloat(fRows.count) * 25 + 32))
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
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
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
                .padding(14)
            }

            Rectangle().fill(Darkroom.hairline).frame(width: 1)

            // Right rail: GPU Gene Palette & Visibility Bitmask Filter
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Genes")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Spacer()
                    Button("All") { model.setAllSpatialGenesVisible(true) }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    Button("None") { model.setAllSpatialGenesVisible(false) }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                TextField("Filter genes…", text: $geneSearch)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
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
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(shownGenes) { gene in
                            let visible = !model.spatialHiddenGeneIDs.contains(gene.id)
                            let barFrac = min(1.0, max(0.0, CGFloat(gene.totalCount) / CGFloat(maxGeneCount)))
                            let geneColor = Color(hex: gene.colorHex)
                            Button {
                                model.toggleSpatialGene(id: gene.id)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: visible ? "eye" : "eye.slash")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(visible ? Darkroom.text : Darkroom.tertiary)
                                        .frame(width: 14)
                                    Circle()
                                        .fill(geneColor)
                                        .frame(width: 8, height: 8)
                                    Text(verbatim: gene.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(visible ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(verbatim: Fmt.grouped(gene.totalCount))
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(Darkroom.secondary)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 4)
                                .background {
                                    ZStack(alignment: .leading) {
                                        RoundedRectangle(cornerRadius: 5)
                                            .fill(visible ? Darkroom.card.opacity(0.65) : Color.clear)
                                        GeometryReader { barGeo in
                                            RoundedRectangle(cornerRadius: 5)
                                                .fill(geneColor.opacity(visible ? 0.18 : 0.05))
                                                .frame(width: max(2, barGeo.size.width * barFrac))
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 5))
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                HStack(spacing: 6) {
                    Text(verbatim: "\(Fmt.grouped(activeGenesCount)) / \(Fmt.grouped(allGenes.count)) genes")
                        .foregroundStyle(Darkroom.text)
                    Text("·")
                        .foregroundStyle(Darkroom.tertiary)
                    Text(verbatim: "\(Fmt.grouped(activeGeneTxCount)) tx active")
                        .foregroundStyle(WorkbenchPalette.emerald)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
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
                        var lines = ["rank\troi_id\tx_px\ty_px\tw_px\th_px\tu_score\tambiguity\treason"]
                        for r in rois {
                            let rc = r.rectPx
                            lines.append(String(format: "%d\t%@\t%.1f\t%.1f\t%.1f\t%.1f\t%.4f\t%.4f\t%@",
                                                r.rank, r.id, rc.x, rc.y, rc.width, rc.height,
                                                r.uScore, r.ambiguity ?? 0, r.reason))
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
                                    textColor: Color(red: 0.14, green: 0.92, blue: 1.00),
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
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))

                    HStack(spacing: 6) {
                        if let roi = selectedROI {
                            Button {
                                model.flyToPriorityROI(roi)
                            } label: {
                                Label("Fly to #\(roi.rank) \(roi.id)", systemImage: "scope")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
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
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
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
                                    .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.canvas.opacity(0.65)))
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

    private struct SpatialPointsAnalyticsCache: Equatable {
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

    private func refreshPointsAnalyticsIfNeeded() {
        let gen = model.spatialGeneration
        let url = model.spatialBundle?.bundleURL
        if pointsAnalytics.generation == gen && pointsAnalytics.bundleURL == url {
            return
        }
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
            return
        }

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
            var firstCellB: UInt32 = 0
            var multiCellB: Bool = false
        }

        let needDerivedFragile = (model.spatialBundle?.maskDiff?.topFragileCells.isEmpty ?? true)
        var cells: [UInt32: CellAccum] = [:]
        if needDerivedFragile {
            cells.reserveCapacity(min(8192, max(64, mapped.pointCount / 16)))
        }
        let cellStride = mapped.pointCount > 1_000_000 ? max(1, mapped.pointCount / 500_000) : 1

        mapped.withRawPointBytes { raw in
            guard let base = raw.baseAddress else { return }
            let n = min(mapped.pointCount, raw.count / SpatialMappedPoints.recordSize)
            for i in 0..<n {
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
                        if acc.firstCellB == 0 {
                            acc.firstCellB = cellB
                        } else if acc.firstCellB != cellB {
                            acc.multiCellB = true
                        }
                    }
                    cells[cellA] = acc
                }
            }
        }

        var derived: [SpatialFragileCell] = []
        if needDerivedFragile && !cells.isEmpty {
            derived.reserveCapacity(cells.count)
            for (cid, acc) in cells where acc.count > 0 {
                let cDouble = Double(acc.count)
                let rFrac = Double(acc.reassigned) / cDouble
                let mStab = acc.sumStab / cDouble
                let matchClass: String
                if acc.multiCellB {
                    matchClass = "Split"
                } else if rFrac >= 0.25 {
                    matchClass = "Reassigned"
                } else if mStab < 0.70 {
                    matchClass = "Fragile"
                } else {
                    matchClass = "1:1"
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
            let nonTrivial = derived.filter { $0.reassignedFraction > 0 || $0.meanStability < 0.98 }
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

        let total = mapped.pointCount
        pointsAnalytics = SpatialPointsAnalyticsCache(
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

    private func liveFilteredStabilityBins() -> (bins: [Int], activeCount: Int, totalCount: Int) {
        let binCount = 50
        let minS = model.spatialMinStability
        let maxS = model.spatialMaxStability
        let minQV = model.spatialMinQV
        let onlyReass = model.spatialOnlyReassigned
        let onlyZ = model.spatialOnlyZConflict
        let hiddenGenes = model.spatialHiddenGeneIDs

        let total = pointsAnalytics.totalPoints
        guard total > 0 else {
            return (Array(repeating: 0, count: binCount), 0, 0)
        }

        let baseBins: [Int]
        if minQV <= 0.001 && hiddenGenes.isEmpty {
            if onlyReass && onlyZ {
                baseBins = pointsAnalytics.reassignedZConflictBins
            } else if onlyReass {
                baseBins = pointsAnalytics.reassignedBins
            } else if onlyZ {
                baseBins = pointsAnalytics.zConflictBins
            } else {
                baseBins = pointsAnalytics.stabilityBins
            }
        } else if let mapped = model.spatialBundle?.points, mapped.pointCount > 0 {
            var filtered = [Int](repeating: 0, count: binCount)
            let qvMin100 = UInt16(clamping: Int((minQV * 100.0).rounded()))
            let strideStep = mapped.pointCount > 250_000 ? max(1, mapped.pointCount / 250_000) : 1
            mapped.withRawPointBytes { raw in
                guard let base = raw.baseAddress else { return }
                let n = min(mapped.pointCount, raw.count / SpatialMappedPoints.recordSize)
                var i = 0
                while i < n {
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
                }
            }
            baseBins = filtered
        } else {
            baseBins = pointsAnalytics.stabilityBins
        }

        var activeCount = 0
        for i in 0..<binCount {
            let center = (Double(i) + 0.5) / Double(binCount)
            let inside = (center >= minS - 1e-6 && center <= maxS + 1e-6)
                || (minS == 0 && maxS == 0 && i == 0)
            if inside {
                activeCount += baseBins[i]
            }
        }
        return (baseBins, min(total, activeCount), total)
    }

    private var transcriptStabilityBreakdownCard: some View {
        let diff = model.spatialBundle?.maskDiff
        let cyan = Color(red: 0.14, green: 0.92, blue: 1.00)
        let reassignedColor = Color(red: 1.00, green: 0.52, blue: 0.24)

        let match1to1 = diff?.matched1to1 ?? 0
        let splits = diff?.splitCount ?? 0
        let merges = diff?.mergeCount ?? 0
        let totalCells = match1to1 + splits + merges

        let totalTx = (diff?.totalTranscripts ?? 0) > 0 ? (diff?.totalTranscripts ?? 0) : pointsAnalytics.totalPoints
        let reassignedTx = (diff?.totalTranscripts ?? 0) > 0 ? (diff?.reassignedTranscripts ?? 0) : pointsAnalytics.reassignedCount
        let invariantTx = max(0, totalTx - reassignedTx)

        let liveHist = liveFilteredStabilityBins()
        let shownPct = liveHist.totalCount > 0
            ? (Double(liveHist.activeCount) / Double(liveHist.totalCount)) * 100.0
            : 0.0

        return sectionCard(title: "Transcript Stability & Assignment Breakdown", icon: "chart.bar.xaxis") {
            if totalCells > 0 {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("Cell Match")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer(minLength: 4)
                        HStack(spacing: 10) {
                            legendDot(WorkbenchPalette.emerald, "1:1 \(Fmt.grouped(match1to1)) (\(String(format: "%.0f%%", Double(match1to1) / Double(totalCells) * 100)))")
                            legendDot(cyan, "Splits \(Fmt.grouped(splits))")
                            legendDot(Darkroom.amber, "Merges \(Fmt.grouped(merges))")
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                    }
                    stackedProportionalBar(segments: [
                        (Double(match1to1), WorkbenchPalette.emerald),
                        (Double(splits), cyan),
                        (Double(merges), Darkroom.amber),
                    ])
                }
            }

            if totalTx > 0 {
                let invPct = Double(invariantTx) / Double(totalTx) * 100.0
                let reassPct = Double(reassignedTx) / Double(totalTx) * 100.0
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("Assignment")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer(minLength: 4)
                        HStack(spacing: 10) {
                            legendDot(WorkbenchPalette.emerald, "Invariant \(Fmt.grouped(invariantTx)) (\(String(format: "%.1f%%", invPct)))")
                            legendDot(reassignedColor, "Reassigned \(Fmt.grouped(reassignedTx)) (\(String(format: "%.1f%%", reassPct)))")
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                    }
                    stackedProportionalBar(segments: [
                        (Double(invariantTx), WorkbenchPalette.emerald),
                        (Double(reassignedTx), reassignedColor),
                    ])
                }
            }

            if pointsAnalytics.totalPoints > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("S_mc Stability Histogram")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer(minLength: 4)
                        Text(verbatim: String(
                            format: "Showing %@ / %@ tx (%.1f%%)",
                            Fmt.grouped(liveHist.activeCount),
                            Fmt.grouped(liveHist.totalCount),
                            shownPct
                        ))
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(cyan)
                    }

                    SpatialStabilityHistogramCanvas(
                        bins: liveHist.bins,
                        minStability: model.spatialMinStability,
                        maxStability: model.spatialMaxStability
                    )
                    .frame(height: 92)
                }
                .padding(.top, 2)
            } else {
                Text("No mapped transcript points in this bundle. Load a .fgspatial bundle containing points.fgpts to inspect the live S_mc stability distribution.")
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
            .background(Color.black.opacity(0.38))
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.7))
        }
        .frame(height: 10)
    }

    // MARK: - Small UI Helpers

    private func compareModeButton(_ title: String, mode: StageCompareMode) -> some View {
        Button(title) {
            model.setCompare(mode)
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == mode))
        .disabled(mode != .off && !model.canCompare)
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

    private func legendDot(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(verbatim: label).foregroundStyle(Darkroom.secondary)
        }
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
        VStack(alignment: .leading, spacing: 8) {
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
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Darkroom.card.opacity(0.85)))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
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
            ctx.fill(bgPath, with: .color(Color.black.opacity(0.45)))

            let padL: CGFloat = 40
            let padR: CGFloat = 10
            let padT: CGFloat = 10
            let padB: CGFloat = 20
            let plotW = max(1, size.width - padL - padR)
            let plotH = max(1, size.height - padT - padB)
            let binCount = max(1, bins.count)
            let maxCount = max(1, bins.max() ?? 1)
            let cyan = Color(red: 0.14, green: 0.92, blue: 1.00)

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
                    with: .color(cyan.opacity(0.11))
                )
            }

            // Histogram bars
            let barW = plotW / CGFloat(binCount)
            for i in 0..<binCount {
                let c = bins[i]
                guard c > 0 else { continue }
                let frac = CGFloat(c) / CGFloat(maxCount)
                let h = max(2, frac * plotH)
                let center = (Double(i) + 0.5) / Double(binCount)
                let inside = (center >= minStability - 1e-6 && center <= maxStability + 1e-6)
                    || (minStability == 0 && maxStability == 0 && i == 0)
                let activeColor: Color
                if center < 0.40 {
                    activeColor = Darkroom.amber
                } else if center < 0.75 {
                    activeColor = cyan
                } else {
                    activeColor = WorkbenchPalette.emerald
                }
                let rect = CGRect(
                    x: padL + CGFloat(i) * barW + 0.6,
                    y: padT + plotH - h,
                    width: max(1.2, barW - 1.2),
                    height: h
                )
                ctx.fill(
                    Path(roundedRect: rect, cornerRadius: 1.2),
                    with: .color(inside ? activeColor.opacity(0.86) : Color.white.opacity(0.16))
                )
            }

            // Baseline axis
            var basePath = Path()
            basePath.move(to: CGPoint(x: padL, y: padT + plotH))
            basePath.addLine(to: CGPoint(x: padL + plotW, y: padT + plotH))
            ctx.stroke(basePath, with: .color(Color.white.opacity(0.18)), lineWidth: 0.8)

            // Active S_mc min/max vertical markers
            var loLine = Path()
            loLine.move(to: CGPoint(x: xLo, y: padT - 2))
            loLine.addLine(to: CGPoint(x: xLo, y: padT + plotH))
            ctx.stroke(loLine, with: .color(cyan.opacity(0.92)), lineWidth: 1.5)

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
