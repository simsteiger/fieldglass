import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Spatial Imaging (Native Resizable Subwindow · 3 Tabs)

struct SpatialWorkbenchView: View {
    let model: AppModel
    @ViewState private var geneSearch: String = ""
    @ViewState private var verdictNote: String = ""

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
        .onChange(of: model.selectedPriorityROIID) { _, _ in
            verdictNote = ""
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

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.spatialCompanion)
        return HStack(spacing: 8) {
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

            HStack(spacing: 4) {
                ForEach(SpatialWorkbenchTab.allCases) { tab in
                    Button {
                        model.activeSpatialTab = tab
                    } label: {
                        Label(shortTabTitle(tab), systemImage: tab.systemImage)
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeSpatialTab == tab))
                    .help(tab.rawValue)
                }
            }

            Divider().frame(height: 18).overlay(Darkroom.hairline)

            Button {
                model.presentOpenSpatialBundlePanel()
            } label: {
                Label("Open…", systemImage: "folder")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Open a .fgspatial bundle (⇧⌘B)")

            Button {
                model.toggleSubwindowFloating(.spatialCompanion)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 11))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .help(isPinned ? "Pinned above canvas" : "Pin Spatial Imaging above canvas")

            Button("Done") {
                model.closeSubwindow(.spatialCompanion)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .keyboardShortcut(.cancelAction)
            .help("Close Spatial Imaging (Esc)")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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
                            Label("Compare with… ⌘D", systemImage: "doc.badge.plus")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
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
                                    Button {
                                        model.setPartnerChannelVisible(ch.id, !ch.isVisible)
                                    } label: {
                                        Image(systemName: ch.isVisible ? "eye.fill" : "eye.slash")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(ch.isVisible ? Color.black.opacity(0.85) : Darkroom.tertiary)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: ch.isVisible))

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
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                .disabled(model.spatialBundle == nil)
                            }
                        }
                    }
                }

                // BigWarp Interactive Landmark Editor (2 clean grouped rows — zero overflow at 900w!)
                sectionCard(title: "BigWarp Landmarks (Fiji CSV)", icon: "mappin.and.ellipse") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Button {
                                model.toggleBigWarpLandmarks()
                            } label: {
                                Label(
                                    model.showBigWarpLandmarks ? "Hide on Canvas" : "Show on Canvas",
                                    systemImage: model.showBigWarpLandmarks ? "eye" : "eye.slash"
                                )
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showBigWarpLandmarks))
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
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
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

                            Spacer(minLength: 0)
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
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(model.bigWarpLandmarks) { lm in
                                let resUm = model.lastAffineFit?.residualUmByID[lm.id]
                                HStack(spacing: 8) {
                                    Button {
                                        model.toggleLandmark(id: lm.id)
                                    } label: {
                                        Image(systemName: lm.active ? "checkmark.square.fill" : "square")
                                            .font(.system(size: 11))
                                            .foregroundStyle(lm.active ? WorkbenchPalette.emerald : Darkroom.tertiary)
                                    }
                                    .buttonStyle(.plain)

                                    Text(verbatim: lm.name)
                                        .font(Darkroom.mono)
                                        .foregroundStyle(lm.active ? Darkroom.text : Darkroom.tertiary)
                                        .frame(width: 58, alignment: .leading)

                                    Text(verbatim: String(format: "Fix (%.1f, %.1f) ↔ Mov (%.1f, %.1f)", lm.fixedX, lm.fixedY, lm.movingX, lm.movingY))
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)

                                    Spacer()

                                    if let resUm {
                                        Text(verbatim: String(format: "%.3f µm", resUm))
                                            .font(Darkroom.mono)
                                            .foregroundStyle(resUm <= 1.0 ? WorkbenchPalette.emerald : (resUm <= 2.5 ? Darkroom.amber : WorkbenchPalette.red))
                                    }

                                    Button("Fly") {
                                        model.flyToSpatialPoint(x: lm.fixedX, y: lm.fixedY, scale: 3.0)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))

                                    Button {
                                        model.removeLandmark(id: lm.id)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .bold))
                                    }
                                    .buttonStyle(.plain)
                                    .foregroundStyle(Darkroom.tertiary)
                                }
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.canvas.opacity(0.55)))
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

                // Registration Error Heatmap card
                sectionCard(title: "Registration Error Heatmap", icon: "flame") {
                    if let em = model.spatialBundle?.errorMap {
                        HStack(spacing: 10) {
                            Button {
                                model.toggleRegistrationErrorHeatmap()
                            } label: {
                                Label(
                                    model.showRegistrationErrorHeatmap ? "Heatmap On" : "Show Error Heatmap",
                                    systemImage: "thermometer.medium"
                                )
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showRegistrationErrorHeatmap))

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
                            if model.canOpenZOrtho {
                                Button {
                                    model.openZOrthoForSelectedCell()
                                } label: {
                                    Label("3D Z-View ⌥⌘Z", systemImage: "cube")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                        }

                        HStack(spacing: 8) {
                            Text("0 µm").font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.secondary)
                            LUTSwatch(lut: .fire).frame(height: 8)
                            Text(verbatim: String(format: "≥ %.2f µm", model.registrationErrorMaxUm))
                                .font(.system(size: 9.5, design: .monospaced)).foregroundStyle(Darkroom.amber)
                            Text(verbatim: "· Grid \(em.width)×\(em.height) · P95 \(String(format: "%.2f", em.p95ErrorUm)) µm · Max \(String(format: "%.2f", em.maxErrorUm)) µm")
                                .font(.system(size: 9.5, design: .monospaced))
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
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: "Held-Out Validation Landmarks (\(reg.landmarks.count))")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                ForEach(reg.landmarks.prefix(12)) { lm in
                                    HStack(spacing: 8) {
                                        Text(verbatim: lm.id)
                                            .font(Darkroom.mono)
                                            .foregroundStyle(Darkroom.text)
                                            .frame(width: 64, alignment: .leading)
                                        Text(verbatim: String(format: "(%.0f, %.0f) px", lm.xPx, lm.yPx))
                                            .font(Darkroom.mono)
                                            .foregroundStyle(Darkroom.secondary)
                                        Spacer()
                                        Text(verbatim: String(format: "%.3f µm", lm.residualUm))
                                            .font(Darkroom.mono)
                                            .foregroundStyle(lm.residualUm > 1.0 ? WorkbenchPalette.red : WorkbenchPalette.emerald)
                                        Text(verbatim: lm.status)
                                            .font(.system(size: 9.5, design: .monospaced))
                                            .foregroundStyle(Darkroom.tertiary)
                                            .frame(width: 72, alignment: .trailing)
                                        Button("Fly") {
                                            model.flyToSpatialPoint(x: lm.xPx, y: lm.yPx, scale: 3.0)
                                        }
                                        .buttonStyle(DarkroomButtonStyle(compact: true))
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                            .padding(.top, 4)
                        }
                    }
                }

                // Pixel Provenance & Stitch Audit card
                sectionCard(title: "Pixel Provenance & Stitch Audit", icon: "map") {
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
                            Text("Hover over the stitched mosaic canvas to inspect deterministic tile ID, local (x, y), physical µm, and source channel URLs.")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                    } else {
                        Text("No DIPS stitching_metadata.json attached to the current image. Open a DIPS stitched mosaic to inspect dips-coords/v2 pixel provenance.")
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
                    subtitle: "Open a fieldglass-spatial/v1 companion bundle to inspect dual-mask disagreement, GPU-instanced transcript clouds, and per-gene visibility filters."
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
                                }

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
                                }
                            }

                            HStack(spacing: 10) {
                                Button {
                                    model.toggleDualMaskOverlay()
                                } label: {
                                    Label(
                                        model.showDualMaskOverlay ? "Dual-Mask Overlay On" : "Show Dual-Mask Disagreement",
                                        systemImage: "square.2.layers.3d"
                                    )
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showDualMaskOverlay))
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
                                metricChip("Reassigned", "\(Fmt.grouped(diff.reassignedTranscripts)) (\(String(format: "%.1f%%", diff.reassignedFraction * 100)))", accent: Darkroom.amber)
                                metricChip("1:1 Match", Fmt.grouped(diff.matched1to1), accent: WorkbenchPalette.emerald)
                                metricChip("Splits", Fmt.grouped(diff.splitCount), accent: WorkbenchPalette.orange)
                                metricChip("Merges", Fmt.grouped(diff.mergeCount), accent: WorkbenchPalette.red)
                                metricChip("Mean S_mc", diff.meanStability.map { String(format: "%.3f", $0) } ?? "—", accent: Color(red: 0.14, green: 0.92, blue: 1.00))
                            }
                            .padding(.top, 4)
                        }
                    }

                    // Transcript Point Cloud Controls
                    sectionCard(title: "Transcript Point Cloud", icon: "sparkles") {
                        HStack(spacing: 8) {
                            Button {
                                model.toggleSpatialPoints()
                            } label: {
                                Label(model.showSpatialPoints ? "Points On" : "Show Points", systemImage: "circle.dotted")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpatialPoints && model.canShowSpatialPoints))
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
                                Text("Size").font(.system(size: 10)).foregroundStyle(Darkroom.secondary)
                                Slider(value: Binding(
                                    get: { Double(model.spatialPointRadiusPx) },
                                    set: { model.spatialPointRadiusPx = Float($0); model.requestRedraw() }
                                ), in: 1.5...8.0)
                                .frame(width: 96)

                                Text("Alpha").font(.system(size: 10)).foregroundStyle(Darkroom.secondary)
                                Slider(value: Binding(
                                    get: { Double(model.spatialPointOpacity) },
                                    set: { model.spatialPointOpacity = Float($0); model.requestRedraw() }
                                ), in: 0.15...1.0)
                                .frame(width: 96)

                                Spacer(minLength: 0)
                            }
                        }
                        .font(.system(size: 11))
                    }

                    // Top Fragile / Mixed-State Cells
                    if let fragile = model.spatialBundle?.maskDiff?.topFragileCells, !fragile.isEmpty {
                        sectionCard(title: "High-Fragility & Mixed-State Cells", icon: "exclamationmark.triangle") {
                            ForEach(fragile.prefix(15)) { cell in
                                HStack(spacing: 8) {
                                    Text(verbatim: "Cell #\(cell.cellId)")
                                        .font(Darkroom.mono)
                                        .foregroundStyle(Darkroom.text)
                                        .frame(width: 96, alignment: .leading)
                                    Text(verbatim: cell.matchClass)
                                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                        .padding(.horizontal, 5).padding(.vertical, 2)
                                        .background(Capsule().fill(WorkbenchPalette.amber.opacity(0.18)))
                                        .foregroundStyle(WorkbenchPalette.amber)
                                    Text(verbatim: String(format: "%.0f%% reass · S_mc %.2f · %d tx", cell.reassignedFraction * 100, cell.meanStability, cell.transcriptCount))
                                        .font(Darkroom.mono)
                                        .foregroundStyle(Darkroom.secondary)
                                    Spacer()
                                    Button("Inspect") {
                                        model.flyToSpatialPoint(x: cell.xPx, y: cell.yPx, cellID: cell.cellId, scale: 3.5)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                                .padding(.vertical, 2)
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

                let allGenes = model.spatialBundle?.genes ?? []
                let needle = geneSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let shownGenes = needle.isEmpty ? allGenes : allGenes.filter { $0.name.lowercased().contains(needle) }

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(shownGenes) { gene in
                            let visible = !model.spatialHiddenGeneIDs.contains(gene.id)
                            Button {
                                model.toggleSpatialGene(id: gene.id)
                            } label: {
                                HStack(spacing: 7) {
                                    Image(systemName: visible ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 11))
                                        .foregroundStyle(visible ? WorkbenchPalette.emerald : Darkroom.tertiary)
                                    Circle()
                                        .fill(Color(hex: gene.colorHex))
                                        .frame(width: 8, height: 8)
                                    Text(verbatim: gene.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(visible ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(verbatim: Fmt.grouped(gene.totalCount))
                                        .font(.system(size: 9.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 5).fill(visible ? Darkroom.card.opacity(0.65) : Color.clear))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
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
        let selectedROI = rois.first { $0.id == model.selectedPriorityROIID } ?? rois.first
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
                    Text("No priority_rois.json entries loaded. Run `dips-spatial prioritize` and `export-view` to generate a ranked native-only acquisition queue.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.vertical, 20)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(rois) { roi in
                                let isSelected = selectedROI?.id == roi.id
                                let latest = model.latestAdjudication(forROI: roi.id)
                                HStack(spacing: 8) {
                                    Text(verbatim: "#\(roi.rank)")
                                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                                        .foregroundStyle(Darkroom.amber)
                                        .frame(width: 30, alignment: .leading)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(verbatim: roi.id)
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundStyle(Darkroom.text)
                                            Text(verbatim: String(format: "U = %.3f", roi.uScore))
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.00))
                                            if let latest {
                                                Text(verbatim: latest.verdict.label)
                                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                                    .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.20)))
                                                    .foregroundStyle(WorkbenchPalette.emerald)
                                            }
                                        }
                                        Text(verbatim: roi.reason.isEmpty ? "High ambiguity candidate" : roi.reason)
                                            .font(.system(size: 10))
                                            .foregroundStyle(Darkroom.secondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                    Button("Fly") {
                                        model.flyToPriorityROI(roi)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: isSelected))
                                }
                                .padding(8)
                                .background(RoundedRectangle(cornerRadius: 7).fill(isSelected ? Color.white.opacity(0.08) : Darkroom.card.opacity(0.7)))
                                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isSelected ? Color(red: 0.14, green: 0.92, blue: 1.00).opacity(0.55) : Darkroom.hairline))
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    model.selectedPriorityROIID = roi.id
                                }
                            }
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
                    } else {
                        Text("Record a verdict for the active canvas location or cell.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                    }

                    TextField("Optional note (e.g. stacked nuclei in Z)…", text: $verdictNote)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        ForEach(SpatialAdjudicationVerdict.allCases, id: \.self) { verdict in
                            Button {
                                let forensics = model.selectedSpatialCellForensics
                                let center = selectedROI?.centerPx
                                let cellIdA: UInt32? = {
                                    if let f = forensics { return f.cellA > 0 ? f.cellA : nil }
                                    return model.selectedCellID32.flatMap { $0 > 0 ? $0 : nil }
                                }()
                                let cellIdB: UInt32? = forensics.flatMap { $0.cellB > 0 ? $0.cellB : nil }
                                model.recordSpatialAdjudication(
                                    roiID: selectedROI?.id,
                                    cellIdA: cellIdA,
                                    cellIdB: cellIdB,
                                    xPx: center?.x ?? forensics?.clickX,
                                    yPx: center?.y ?? forensics?.clickY,
                                    verdict: verdict,
                                    note: verdictNote
                                )
                                verdictNote = ""
                            } label: {
                                Text(verbatim: verdict.label)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: verdict == .genuineCoexpression))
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
                                            }
                                            Spacer()
                                            Text(verbatim: String(rec.timestamp.prefix(19)))
                                                .font(.system(size: 9, design: .monospaced))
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
                .foregroundStyle(accent)
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.canvas.opacity(0.75)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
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
