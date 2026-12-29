import AppKit
import SwiftUI
import FieldglassCore

// Canvas overlays drawn in SwiftUI above the Metal canvas: split-grid labels, ruler + line profile,
// calibrated scale bar. All geometry comes from AppModel so it matches the shader to the pixel.

struct CanvasOverlays: View {
    let model: AppModel
    /// Cell inspector + seam QC belong to the full darkroom window; QuickView keeps only compare overlays.
    var showWorkbench = true
    /// Main window embeds ErrorBanner / FijiRoundTripBanner / StatusToast / StageHUDPill inside the canvas overlay stack.
    var showBanners = false

    var body: some View {
        GeometryReader { geo in
            let canvasW = max(1, geo.size.width)
            let canvasH = max(1, geo.size.height)
            let maxRibbonW = max(280, canvasW - 24)
            let showClipLegend = model.showClipOverlay && (model.activeCompare == .off || model.activeCompare == .wipe || model.activeCompare == .partnerOverlay)
            let hasCompareLegend = model.activeCompare != .off && model.activeCompare != .wipe
            let hasBottomLegend = showClipLegend || hasCompareLegend
            let bothBottomLegends = showClipLegend && hasCompareLegend
            let bottomLegendHeight: CGFloat = bothBottomLegends ? 76 : (hasBottomLegend ? 40 : 0)
            let hasBottomCounterHUD = showWorkbench && model.isCellCounterMode
            let hasBottomRegionBar = hasBottomCounterHUD || (showWorkbench && !model.spotROIMode && model.roiDrawTool == .none && model.activeRegionContext != nil)
            let partnerLegendWide = model.activeCompare == .partnerOverlay
            let ribbonCrowdsCorners = hasBottomRegionBar && canvasW < 1040
            let safeCornerBottomPad: CGFloat = (ribbonCrowdsCorners ? 58 : 0) + bottomLegendHeight + 12
            let scaleBarLiftedForLegend = hasBottomLegend && (canvasW < 860 || partnerLegendWide)
            let scaleBarBottomPad: CGFloat = ribbonCrowdsCorners
                ? safeCornerBottomPad
                : (scaleBarLiftedForLegend ? safeCornerBottomPad : 14)
            let hasActiveScaleBar = model.showScaleBar && model.canShowScaleBar
            let pmBottom: CGFloat = max(hasActiveScaleBar ? (scaleBarBottomPad + 42) : 12, safeCornerBottomPad)
            let hasModalDrawBar = showWorkbench && (model.isPlacingLandmark || model.spotROIMode || model.roiDrawTool != .none)
            let activeTopRibbonCount: Int = {
                guard showWorkbench else { return 0 }
                if hasModalDrawBar {
                    var n = 0
                    if model.isPlacingLandmark { n += 1 }
                    if model.roiDrawTool != .none && !model.isCellCounterMode { n += 1 }
                    if model.spotROIMode { n += 1 }
                    return n
                }
                var n = 0
                if model.isUnsavedCropWorkspace && model.bundle != nil { n += 1 }
                if model.spatialBundle != nil || (model.compareSource == .externalPartner && model.compareBundle != nil) { n += 1 }
                if model.showRegistrationErrorHeatmap && model.spatialBundle?.errorMap != nil { n += 1 }
                if model.showStitchSeams && model.bundle?.stitchOverlay != nil { n += 1 }
                if model.showSpotiflowOverlay && model.effectiveSpotiflow != nil { n += 1 }
                if model.gatedCellHighlightIDs != nil { n += 1 }
                if !model.spotCompartmentHighlightIDs.isEmpty { n += 1 }
                if model.thresholdEnabled && !model.isDepthColorProjectionActive, let b = model.bundle, !b.isLabelMask { n += 1 }
                return n
            }()
            let topBasePad: CGFloat = model.activeCompare == .wipe ? 74 : (model.gridLayout != nil ? 58 : 36)
            let activeTopRibbonsPad: CGFloat = CGFloat(activeTopRibbonCount) * 44
            let cellTopPad: CGFloat = topBasePad + max(CGFloat(44), activeTopRibbonsPad)
            let cellBottomDockedTopPad: CGFloat = topBasePad + activeTopRibbonsPad

            ZStack(alignment: .topLeading) {
                if model.gridLayout != nil {
                    SplitGridSyncedCrosshairHost(model: model)
                    SplitGridOverlay(model: model)
                }
                if model.activeCompare == .wipe {
                    StageWipeOverlay(model: model)
                } else if model.activeCompare == .difference {
                    DiffLegendOverlay(model: model)
                } else if model.activeCompare == .anaglyph {
                    AnaglyphLegendOverlay(model: model, maxWidth: maxRibbonW)
                } else if model.activeCompare == .partnerOverlay {
                    PartnerOverlayLegendOverlay(model: model, maxWidth: maxRibbonW)
                }
                if showWorkbench, model.showStitchSeams, let overlay = model.bundle?.stitchOverlay {
                    StitchSeamOverlay(model: model, overlay: overlay)
                }
                if showWorkbench, model.showSpotiflowOverlay, let ds = model.effectiveSpotiflow {
                    SpotiflowCanvasOverlay(model: model, dataset: ds)
                    SpotHoverSelectionOverlay(model: model)
                }
                if showWorkbench, !model.spotCompartmentHighlightIDs.isEmpty {
                    SpotCompartmentHighlightOverlay(model: model)
                }
                if showWorkbench, (model.showBigWarpLandmarks || model.isPlacingLandmark || model.pendingFixedPoint != nil),
                   (!model.bigWarpLandmarks.isEmpty || model.pendingFixedPoint != nil) {
                    BigWarpLandmarkOverlay(model: model)
                }
                if showWorkbench, let roi = model.spotROIRect, roi.width >= AppModel.minROISizePx, roi.height >= AppModel.minROISizePx {
                    CanvasROIOverlay(model: model, roi: roi)
                }
                if showWorkbench,
                   (model.showManagedROIs && !model.managedROIs.isEmpty)
                    || model.activeROIDragStart != nil
                    || !model.activePolygonPoints.isEmpty
                    || !model.activeMultiPoints.isEmpty {
                    ManagedROIsCanvasOverlay(model: model)
                }
                if showWorkbench, model.showMasks,
                   let activeMask = model.activeMaskLayer,
                   activeMask.isVisible,
                   !activeMask.cellClasses.isEmpty {
                    ClassifiedMaskCellsBadgeOverlay(model: model, layer: activeMask)
                }
                // Live 9×9 Pixel Matrix highlight reticle & chosen center pixel box directly on the image!
                if showWorkbench, model.showPixelMatrix {
                    PixelMatrixCanvasHighlightHost(model: model)
                }
                // Synced multi-window remote cursor reticle (visible in sibling windows when Window Sync is ON).
                if model.syncWindowsEnabled {
                    SyncedCursorCrosshairHost(model: model)
                }

                let showLineProfile = model.lineProfile != nil && model.gridLayout == nil
                let dockCellForNarrowMatrix = canvasW < 640 && model.showPixelMatrix
                let dockCellTop = showLineProfile || dockCellForNarrowMatrix
                let hasManagedROIRibbon = showWorkbench
                    && !model.spotROIMode
                    && model.roiDrawTool == .none
                    && model.activeRegionContext != nil
                    && !model.effectiveSelectedROIIDs.isEmpty
                if showWorkbench, !hasManagedROIRibbon, let forensics = model.selectedSpatialCellForensics, model.spatialBundle != nil {
                    let dockTopRight = showLineProfile && canvasH < 720
                    let alignment: Alignment = dockCellTop ? (dockTopRight ? .topTrailing : .topLeading) : .bottomLeading
                    let topPad: CGFloat = dockCellTop ? cellTopPad : cellBottomDockedTopPad
                    let maxCardH = max(CGFloat(160), canvasH - topPad - safeCornerBottomPad - 12)
                    let card = SpatialCellInspectorCard(model: model, forensics: forensics)
                    ViewThatFits(in: .vertical) {
                        card
                        ScrollView {
                            card
                        }
                        .scrollIndicators(.never)
                        .fixedSize(horizontal: true, vertical: false)
                        .frame(maxHeight: maxCardH)
                    }
                    .padding(.top, topPad)
                    .padding(.horizontal, 12)
                    .padding(.bottom, safeCornerBottomPad)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                } else if showWorkbench, !hasManagedROIRibbon, let id32 = model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init), let b = model.bundle {
                    let dockTopRight = showLineProfile && canvasH < 720
                    let alignment: Alignment = dockCellTop ? (dockTopRight ? .topTrailing : .topLeading) : .bottomLeading
                    let topPad: CGFloat = dockCellTop ? cellTopPad : cellBottomDockedTopPad
                    CellInspectorCard(model: model, bundle: b, id32: id32)
                        .padding(.top, topPad)
                        .padding(.horizontal, 12)
                        .padding(.bottom, safeCornerBottomPad)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: alignment)
                }
                if model.ruler != nil && model.gridLayout == nil {
                    RulerOverlay(model: model)
                }
                if model.showScaleBar, let b = model.bundle, b.hasValidCalibration {
                    let bottomRibbonWidth: CGFloat = hasBottomRegionBar
                        ? min(maxRibbonW, 760)
                        : (partnerLegendWide ? maxRibbonW : (hasBottomLegend ? min(maxRibbonW, 660) : 0))
                    let bottomRibbonHeight: CGFloat = (hasBottomRegionBar ? 58 : 0) + bottomLegendHeight
                    ScaleBarOverlay(
                        model: model,
                        physicalSizeXUm: b.physicalSizeXUm,
                        canvasSize: CGSize(width: canvasW, height: canvasH),
                        bottomRibbonWidth: bottomRibbonWidth,
                        bottomRibbonHeight: bottomRibbonHeight
                    )
                }
                if showLineProfile {
                    LineProfilePanel(
                        model: model,
                        showWorkbench: showWorkbench,
                        maxWidth: min(410, max(290, canvasW - 24))
                    )
                    .padding(.leading, 12)
                    .padding(.bottom, safeCornerBottomPad)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                }

                // Unified top-center stack: banners, HUD pill & floating tool ribbons (zero collisions!)
                VStack(spacing: 8) {
                    if showBanners {
                        if let message = model.errorMessage {
                            ErrorBanner(
                                message: message,
                                actionTitle: model.errorActionTitle,
                                onAction: model.errorAction
                            ) { model.dismissError() }
                            .frame(maxWidth: min(620, maxRibbonW))
                        }
                        if let notice = model.fijiRoundTripNotice {
                            FijiRoundTripBanner(notice: notice) { action in
                                model.performFijiRoundTripAction(action)
                            }
                            .frame(maxWidth: maxRibbonW)
                        }
                        if let status = model.statusMessage {
                            StatusToast(text: status)
                        }
                        if let stage = model.stageHUD {
                            StageHUDPill(text: stage)
                        }
                    }

                    if showWorkbench {
                        if !hasModalDrawBar, model.isUnsavedCropWorkspace, let b = model.bundle {
                            let cropTag: String? = {
                                let parts = b.title.components(separatedBy: " · ")
                                guard parts.count >= 2 else { return nil }
                                let suffix = parts.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                if suffix.isEmpty
                                    || suffix.caseInsensitiveCompare("Crop") == .orderedSame
                                    || suffix.caseInsensitiveCompare("Crop Region") == .orderedSame {
                                    return nil
                                }
                                return suffix
                            }()
                            let cropPillTitle = cropTag.map { "Unsaved Crop · \($0) · \(b.width)×\(b.height)" }
                                ?? "Unsaved Crop · \(b.width)×\(b.height)"
                            let isCropPinned = model.isCropoutWindowPinned
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(Darkroom.amber)
                                    .frame(width: 6, height: 6)
                                Text(verbatim: cropPillTitle)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: min(320, max(120, maxRibbonW - 140)))
                                Button {
                                    model.toggleCropoutWindowPinned()
                                } label: {
                                    Image(systemName: isCropPinned ? "pin.fill" : "pin")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(isCropPinned ? Darkroom.text : Darkroom.secondary)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: isCropPinned, ghost: !isCropPinned))
                                .fixedSize()
                                .help(isCropPinned ? "Unpin crop window from floating above main image" : "Pin crop window above main image")
                                Button("Save… ⌘S") {
                                    model.presentSaveDatasetPanel()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                .fixedSize()
                                .help("Save cropped dataset as lossless 16-bit OME-TIFF (⌘S)")
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .canvasHUDShell(cornerRadius: 10)
                            .fixedSize()
                        }
                        if !hasModalDrawBar,
                           (model.spatialBundle != nil || (model.compareSource == .externalPartner && model.compareBundle != nil)) {
                            SpatialCanvasTopRibbon(model: model, spatial: model.spatialBundle, maxWidth: maxRibbonW)
                        }
                        if !hasModalDrawBar, model.showRegistrationErrorHeatmap, let em = model.spatialBundle?.errorMap {
                            RegistrationErrorLegendPill(model: model, errorMap: em)
                        }
                        if !hasModalDrawBar, model.showStitchSeams, let overlay = model.bundle?.stitchOverlay {
                            StitchSeamTopRibbon(model: model, overlay: overlay)
                        }
                        if !hasModalDrawBar, model.showSpotiflowOverlay, let ds = model.effectiveSpotiflow {
                            SpotiflowTopRibbon(model: model, dataset: ds, maxWidth: maxRibbonW)
                        }
                        if !hasModalDrawBar, let highlightedCells = model.gatedCellHighlightIDs {
                            let hlSource = model.cellHighlightSource ?? .gate("Gated")
                            let (hlAccent, hlTitle): (Color, String) = {
                                switch hlSource {
                                case .flagged:
                                    return (Darkroom.amber, hlSource.badgeTitle(count: highlightedCells.count))
                                case .gate, .profile:
                                    return (WorkbenchPalette.emerald, hlSource.badgeTitle(count: highlightedCells.count))
                                case .compare:
                                    return (Darkroom.amber, hlSource.badgeTitle(count: highlightedCells.count))
                                }
                            }()
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(hlAccent)
                                    .frame(width: 7, height: 7)
                                Text(verbatim: hlTitle)
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                DarkroomSegmentedSwitch(
                                    options: AppModel.CellHighlightEmphasis.allCases.map { (value: $0, title: $0.title) },
                                    selection: Binding(
                                        get: { model.cellHighlightEmphasis },
                                        set: { model.setCellHighlightEmphasis($0) }
                                    ),
                                    compact: true,
                                    helpText: "Switch highlight intensity: Subtle outline, Vivid luminous border, or Spotlight (dims background)"
                                )
                                .fixedSize()
                                Button("Clear") {
                                    model.clearCellHighlight()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                                .fixedSize()
                                .help("Clear cell highlight from canvas")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .canvasHUDShell(cornerRadius: 10)
                            .frame(maxWidth: maxRibbonW)
                        }
                        if !hasModalDrawBar, !model.spotCompartmentHighlightIDs.isEmpty {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Darkroom.amber)
                                    .frame(width: 6, height: 6)
                                Text(verbatim: "Compartment Highlight · \(Fmt.grouped(model.spotCompartmentHighlightIDs.count)) spot\(model.spotCompartmentHighlightIDs.count == 1 ? "" : "s")")
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                Button("Clear") {
                                    model.clearSpotCompartmentHighlight()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                                .fixedSize()
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .canvasHUDShell(cornerRadius: 10)
                            .frame(maxWidth: maxRibbonW)
                        }
                        if model.isPlacingLandmark {
                            HStack(spacing: 6) {
                                Image(systemName: "plus.viewfinder")
                                    .foregroundStyle(Darkroom.amber)
                                Text(verbatim: model.pendingFixedPoint == nil
                                     ? "BigWarp Landmark Mode: click Fixed nucleus on Primary · Esc cancels"
                                     : "Fixed Pt-\(model.bigWarpLandmarks.count) set — click Moving nucleus on Partner · Esc cancels")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button { model.cancelLandmarkPlacement() } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Darkroom.secondary)
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Cancel landmark placement (Esc)")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .canvasHUDShell(cornerRadius: 10)
                            .frame(maxWidth: maxRibbonW)
                        }
                        if model.roiDrawTool != .none && !model.isCellCounterMode {
                            let drawRow = HStack(spacing: 4) {
                                ForEach([ROIDrawTool.rectangle, .oval, .polygon, .line, .multiPoint], id: \.self) { t in
                                    Button {
                                        model.setROIDrawTool(t)
                                    } label: {
                                        HStack(spacing: 4) {
                                            Image(systemName: t.symbol).font(.system(size: 10))
                                            Text(t.rawValue).font(.system(size: 10.5, weight: .semibold))
                                        }
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.roiDrawTool == t, ghost: model.roiDrawTool != t))
                                    .fixedSize()
                                }
                                Divider().frame(height: 14).overlay(Darkroom.hairline)
                                DarkroomSegmentedSwitch(
                                    options: [(value: false, title: "1×"), (value: true, title: "Multi")],
                                    selection: model.roiKeepDrawingAfterCreate,
                                    compact: true,
                                    helpText: "Draw one ROI then return to Select/Move, or keep drawing multiple ROIs"
                                ) { keepDrawing in
                                    model.roiKeepDrawingAfterCreate = keepDrawing
                                }
                                .fixedSize()
                                if model.roiDrawTool == .polygon {
                                    let vCount = model.activePolygonPoints.count
                                    Divider().frame(height: 14).overlay(Darkroom.hairline)
                                    Text(verbatim: vCount > 0 ? "\(vCount) vtx · ↩ finish · ⌫ undo · Esc cancel" : "Click vertices · ↩ finish · ⌫ undo · Esc cancel")
                                        .font(.system(size: 10, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                        .fixedSize()
                                    if vCount >= 3 {
                                        Button("Close") { model.commitActivePolygonROI() }
                                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                            .fixedSize()
                                    }
                                } else if model.roiDrawTool == .multiPoint {
                                    let pCount = model.activeMultiPoints.count
                                    Divider().frame(height: 14).overlay(Darkroom.hairline)
                                    Text(verbatim: pCount > 0 ? "\(pCount) pt\(pCount == 1 ? "" : "s") · ↩ finish · ⌫ undo · Esc cancel" : "Click points · ↩ finish · ⌫ undo · Esc cancel")
                                        .font(.system(size: 10, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                        .fixedSize()
                                    if pCount > 0 {
                                        Button("Finish") { model.commitActiveMultiPointROI() }
                                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                            .fixedSize()
                                    }
                                }
                                Button("Done") {
                                    if model.roiDrawTool == .polygon && model.activePolygonPoints.count >= 3 {
                                        model.commitActivePolygonROI()
                                    } else if model.roiDrawTool == .multiPoint && !model.activeMultiPoints.isEmpty {
                                        model.commitActiveMultiPointROI()
                                    }
                                    model.setROIDrawTool(.none)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                                .fixedSize()
                            }
                            ViewThatFits(in: .horizontal) {
                                drawRow
                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                    .canvasHUDShell(cornerRadius: 10)
                                ScrollView(.horizontal, showsIndicators: false) {
                                    drawRow.padding(.horizontal, 10).padding(.vertical, 5)
                                }
                                .frame(maxWidth: maxRibbonW)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .canvasHUDShell(cornerRadius: 10)
                            }
                        }
                        if !hasModalDrawBar, model.thresholdEnabled, !model.isDepthColorProjectionActive, let b = model.bundle, !b.isLabelMask {
                            let cov = model.liveThresholdCoverage()
                            let chLabel = b.channels.indices.contains(model.thresholdChannelIndex) ? b.channels[model.thresholdChannelIndex].label : "Ch 1"
                            let scopeTag = model.analysisScope == .fullImage ? "" : " · \(model.analysisScopeDisplayLabel)"
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(model.thresholdOverlayMode == 2 ? Color(hex: 0x56B4D3) : Color(red: 1.0, green: 0.28, blue: 0.28))
                                    .frame(width: 6, height: 6)
                                Text(verbatim: "Threshold · \(chLabel) [\(Fmt.grouped(model.thresholdLower))–\(Fmt.grouped(model.thresholdUpper))] · \(String(format: "%.1f%%", cov.percent))\(scopeTag)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button("Studio…") {
                                    model.analysisStudioTab = .threshold
                                    model.openAnalysisStudio()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                                .fixedSize()
                                Button {
                                    if model.thresholdEnabled {
                                        model.toggleThresholdOverlay()
                                        model.bumpDisplayRevision()
                                    }
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Darkroom.secondary)
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .fixedSize()
                                .help("Hide live threshold overlay")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .canvasHUDShell(cornerRadius: 10)
                            .frame(maxWidth: maxRibbonW)
                        }
                        if model.spotROIMode {
                            HStack(spacing: 6) {
                                Image(systemName: "crop")
                                    .foregroundStyle(WorkbenchPalette.emerald)
                                Text("Drag a Crop / Region box on image (Export · 3D Z · Fiji · Analysis · Add ROI) · Esc cancels")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Button { model.toggleSpotROIMode(autoOpenInvestigator: false) } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Darkroom.secondary)
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Cancel crop box mode (Esc)")
                            }
                            .padding(.horizontal, 10).padding(.vertical, 5)
                            .canvasHUDShell(cornerRadius: 10)
                            .frame(maxWidth: maxRibbonW)
                        }
                    }
                }
                .padding(.top, topBasePad)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .animation(.easeOut(duration: 0.16), value: model.errorMessage)
                .animation(.easeOut(duration: 0.16), value: model.fijiRoundTripNotice)
                .animation(.easeOut(duration: 0.16), value: model.statusMessage)
                .animation(.easeOut(duration: 0.15), value: model.stageHUD)

                // Unified bottom-center Region / Selected-ROI action bar (adaptive & non-overflowing!)
                if showWorkbench, !model.spotROIMode, model.roiDrawTool == .none, let region = model.activeRegionContext {
                    CanvasROIActionRibbon(model: model, region: region, maxWidth: maxRibbonW)
                        .padding(.horizontal, 12)
                        .padding(.bottom, bothBottomLegends ? 86 : (hasBottomLegend ? 50 : 12))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }

                // Bottom-center Multi-Class Cell Counter HUD (active when Counter mode is enabled)
                if showWorkbench, model.isCellCounterMode {
                    CellCounterCanvasHUD(model: model, maxWidth: maxRibbonW)
                        .padding(.horizontal, 12)
                        .padding(.bottom, bothBottomLegends ? 86 : (hasBottomLegend ? 50 : 12))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }

                if showClipLegend {
                    ClipLegendPill(model: model, maxWidth: maxRibbonW)
                        .padding(.bottom, hasCompareLegend ? 48 : 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                }

                if showWorkbench, model.showPixelMatrix {
                    PixelMatrixInspectorCard(model: model, compact: canvasW < 760)
                        .padding(.bottom, pmBottom)
                        .padding(.trailing, 14)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
            }
            .frame(width: canvasW, height: canvasH, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clipped()
    }
}

// MARK: - Unified Canvas Crop / ROI Box Overlay & Floating Action Ribbon (X)

struct CanvasROIOverlay: View {
    let model: AppModel
    let roi: CGRect

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        Canvas { ctx, _ in
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            for tile in tiles {
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                let vr = CGRect(
                    x: ox + CGFloat(roi.minX) * pxScale,
                    y: oy + CGFloat(roi.minY) * pxScale,
                    width: CGFloat(roi.width) * pxScale,
                    height: CGFloat(roi.height) * pxScale
                )
                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))
                    layerCtx.fill(Path(vr), with: .color(WorkbenchPalette.emerald.opacity(0.10)))
                    layerCtx.stroke(Path(vr), with: .color(Color.black.opacity(0.75)), lineWidth: 3.0)
                    layerCtx.stroke(Path(vr), with: .color(WorkbenchPalette.emerald.opacity(0.95)),
                                    style: StrokeStyle(lineWidth: 1.6, dash: [6, 4]))

                    if !model.spotROIMode {
                        let cornerHandles = [
                            CGPoint(x: vr.minX, y: vr.minY), CGPoint(x: vr.maxX, y: vr.minY),
                            CGPoint(x: vr.minX, y: vr.maxY), CGPoint(x: vr.maxX, y: vr.maxY),
                        ]
                        for c in cornerHandles {
                            let hr = CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)
                            layerCtx.fill(Path(hr), with: .color(.white))
                            layerCtx.stroke(Path(hr), with: .color(WorkbenchPalette.emerald), lineWidth: 1.6)
                        }
                        if vr.width >= 26 && vr.height >= 26 {
                            let edgeHandles = [
                                CGPoint(x: vr.midX, y: vr.minY), CGPoint(x: vr.midX, y: vr.maxY),
                                CGPoint(x: vr.minX, y: vr.midY), CGPoint(x: vr.maxX, y: vr.midY),
                            ]
                            for e in edgeHandles {
                                let hr = CGRect(x: e.x - 3, y: e.y - 3, width: 6, height: 6)
                                layerCtx.fill(Path(ellipseIn: hr), with: .color(.white.opacity(0.95)))
                                layerCtx.stroke(Path(ellipseIn: hr), with: .color(WorkbenchPalette.emerald), lineWidth: 1.4)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

struct CanvasROIActionRibbon: View {
    let model: AppModel
    let region: ActiveRegionContext
    var maxWidth: CGFloat = 760
    @ViewState private var showAnalyzeActions = false
    @ViewState private var showMoreActions = false

    var body: some View {
        let accent: Color = region.isManagedROI ? Darkroom.amber : WorkbenchPalette.emerald
        ViewThatFits(in: .horizontal) {
            ribbonRow(compact: false, accent: accent)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .canvasHUDShell(cornerRadius: 10)

            ribbonRow(compact: true, accent: accent)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .canvasHUDShell(cornerRadius: 10)

            ScrollView(.horizontal, showsIndicators: false) {
                ribbonRow(compact: true, accent: accent)
                    .padding(.horizontal, 9).padding(.vertical, 5)
            }
            .frame(maxWidth: max(260, maxWidth))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .canvasHUDShell(cornerRadius: 10)
        }
    }

    @ViewBuilder
    private func ribbonRow(compact: Bool, accent: Color) -> some View {
        let multiCount = region.isManagedROI ? model.effectiveSelectedROIIDs.count : 0
        if region.isManagedROI && multiCount >= 2 {
            multiSelectedRibbonRow(compact: compact, accent: accent, multiCount: multiCount)
        } else {
            singleRegionRibbonRow(compact: compact, accent: accent)
        }
    }

    private func multiSelectedRibbonRow(compact: Bool, accent: Color, multiCount: Int) -> some View {
        HStack(spacing: compact ? 4 : 5) {
            Image(systemName: "selection.pin.in.out")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(accent)
            Text(verbatim: "\(multiCount) ROIs selected")
                .font(.system(size: 11, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            Button {
                showMoreActions = false
                showAnalyzeActions.toggle()
            } label: {
                HStack(spacing: 3) {
                    Text("Analyze").font(.system(size: 11, weight: .medium))
                    Image(systemName: "chevron.up").font(.system(size: 10, weight: .bold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showAnalyzeActions, ghost: !showAnalyzeActions))
            .fixedSize()
            .popover(isPresented: $showAnalyzeActions, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "Analyze \(multiCount) Selected ROIs")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                    if model.bundle?.isLabelMask != true {
                        Button { showAnalyzeActions = false; model.openCellposeForActiveRegion(restrictToROI: true, scope: .selectedROIs) } label: {
                            Label("Run Cellpose / SAM on \(multiCount) ROIs…", systemImage: "brain.head.profile").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                        Button { showAnalyzeActions = false; model.runner.spotiflowROIScope = .selectedROIs; model.openRunner(.spots) } label: {
                            Label("Run Spotiflow / RS-FISH on \(multiCount) ROIs…", systemImage: "dot.scope").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                    }
                    if model.hasActiveSegmentationMask {
                        Button {
                            showAnalyzeActions = false
                            model.openMaskManager()
                            model.extractActiveMaskStats(scope: .selectedROIs)
                        } label: {
                            Label("Extract Mask Object Stats in \(multiCount) ROIs", systemImage: "circle.hexagongrid").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                    }
                    Button {
                        showAnalyzeActions = false
                        model.measureManagedROIs()
                        model.openROIManager()
                    } label: {
                        Label("Measure in ROI Manager", systemImage: "tablecells").frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                }
                .padding(10)
                .frame(width: 256)
                .background(Darkroom.card)
            }

            Button { model.duplicateSelectedManagedROIs() } label: {
                if compact {
                    Image(systemName: "plus.square.on.square")
                } else {
                    Label("Duplicate", systemImage: "plus.square.on.square")
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Duplicate \(multiCount) selected ROIs")

            Button { model.deleteSelectedROIs() } label: {
                if compact {
                    Image(systemName: "trash").foregroundStyle(Darkroom.clipRed)
                } else {
                    Label("Delete", systemImage: "trash").foregroundStyle(Darkroom.clipRed)
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Delete \(multiCount) selected ROIs (⌘Z to undo)")

            Button {
                model.selectManagedROI(nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Deselect ROIs (Esc)")
        }
    }

    private func singleRegionRibbonRow(compact: Bool, accent: Color) -> some View {
        let roi = region.rect
        let managedROI = region.roiID.flatMap { id in model.managedROIs.first(where: { $0.id == id }) }
        let isClosedArea = managedROI?.type.isClosedArea ?? true
        return HStack(spacing: compact ? 4 : 5) {
            Image(systemName: region.isManagedROI ? "selection.pin.in.out" : "crop")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(accent)
            HStack(spacing: 4) {
                Text(verbatim: region.title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "· \(Int(roi.width.rounded()))×\(Int(roi.height.rounded()))")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()
            }
            .frame(maxWidth: compact ? 145 : 200, alignment: .leading)

            if !region.isManagedROI {
                Button { model.addCurrentSelectionToROIManager() } label: {
                    Label(compact ? "Add ROI" : "Add ROI (T)", systemImage: "plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .help("Add Crop Box to the ROI Manager (T)")
            }

            if isClosedArea {
                Button { model.copyCroppedImageToClipboard(region.rect, title: region.title) } label: {
                    if compact {
                        Image(systemName: "doc.on.doc")
                    } else {
                        Label("Copy", systemImage: "doc.on.doc")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Copy cropped publication PNG to clipboard")

                Button { model.openExportForActiveRegion() } label: {
                    if compact {
                        Image(systemName: "square.and.arrow.up")
                    } else {
                        Label("Export ROI", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Open Export cropped to this region")

                Button {
                    showMoreActions = false
                    showAnalyzeActions.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text("Analyze").font(.system(size: 11, weight: .medium))
                        Image(systemName: "chevron.up").font(.system(size: 10, weight: .bold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showAnalyzeActions, ghost: !showAnalyzeActions))
                .fixedSize()
                .popover(isPresented: $showAnalyzeActions, arrowEdge: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: "Analyze \(region.title)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                        if model.bundle?.isLabelMask != true {
                            Button {
                                showAnalyzeActions = false
                                if let rid = region.roiID {
                                    model.openCellposeForROI(rid)
                                } else {
                                    model.openCellposeForActiveRegion(restrictToROI: true, scope: .activeRegion)
                                }
                            } label: {
                                Label("Run Cellpose / SAM on Region…", systemImage: "brain.head.profile").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                            Button { showAnalyzeActions = false; model.runner.spotiflowROIScope = .activeRegion; model.openRunner(.spots) } label: {
                                Label("Run Spotiflow / RS-FISH on Region…", systemImage: "dot.scope").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                            Button {
                                showAnalyzeActions = false
                                if let rid = region.roiID {
                                    model.openThresholdForROI(rid)
                                } else {
                                    model.openThresholdForActiveRegion()
                                }
                            } label: {
                                Label("GPU Threshold inside Region", systemImage: "slider.horizontal.3").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                            if (model.bundle?.channels.count ?? 0) >= 2 || model.compareBundle != nil {
                                Button {
                                    showAnalyzeActions = false
                                    if let rid = region.roiID {
                                        model.openColocalizationForROI(rid)
                                    } else {
                                        model.openColocalizationForActiveRegion()
                                    }
                                } label: {
                                    Label("2D Colocalization inside Region", systemImage: "circle.grid.cross").frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                            }
                        }
                        if model.hasActiveSegmentationMask {
                            Button {
                                showAnalyzeActions = false
                                if let rid = region.roiID {
                                    model.extractMaskStatsForROI(rid)
                                } else {
                                    model.openMaskManager()
                                    model.extractActiveMaskStats(scope: .activeRegion)
                                }
                            } label: {
                                Label("Extract Mask Object Stats in Region", systemImage: "circle.hexagongrid").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                        }
                        if model.effectiveSpotiflow != nil {
                            Button { showAnalyzeActions = false; model.openSpotsForActiveRegion() } label: {
                                Label("Investigate Existing Spots in Region", systemImage: "scope").frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                        }
                    }
                    .padding(10)
                    .frame(width: 248)
                    .background(Darkroom.card)
                }
            }

            Button {
                showAnalyzeActions = false
                showMoreActions.toggle()
            } label: {
                HStack(spacing: 3) {
                    Text("More").font(.system(size: 11, weight: .medium))
                    Image(systemName: "chevron.up").font(.system(size: 10, weight: .bold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showMoreActions, ghost: !showMoreActions))
            .fixedSize()
            .help("ROI management, 3D Z-View, New Window, Save 16-bit Dataset, or Send to Fiji")
            .popover(isPresented: $showMoreActions, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: region.isManagedROI ? "ROI Actions" : "Region Actions")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)

                    if let rid = region.roiID, let mROI = managedROI {
                        Button { showMoreActions = false; model.zoomToManagedROI(rid) } label: {
                            Label("Zoom to ROI", systemImage: "scope").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                        Button { showMoreActions = false; model.promptRenameManagedROI(rid) } label: {
                            Label("Rename…", systemImage: "pencil").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                        Button { showMoreActions = false; model.toggleFlagManagedROI(rid) } label: {
                            Label(mROI.isFlagged ? "Unflag ROI" : "Flag ROI", systemImage: mROI.isFlagged ? "flag.slash" : "flag")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                        Button { showMoreActions = false; model.duplicateManagedROI(rid) } label: {
                            Label("Duplicate", systemImage: "plus.square.on.square").frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                        if isClosedArea {
                            Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                        }
                    }

                    if isClosedArea {
                        if model.canOpenZOrtho {
                            Button { showMoreActions = false; model.openZOrthoForActiveRegion() } label: {
                                Label("Inspect in 3D Z-View", systemImage: "cube")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                        }

                        Button { showMoreActions = false; model.openActiveRegionInNewWindow() } label: {
                            HStack {
                                Label("New Window", systemImage: "macwindow.badge.plus")
                                Spacer(minLength: 8)
                                Text("⇧⌘N").font(.system(size: 11)).foregroundStyle(Darkroom.tertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                        Button { showMoreActions = false; model.presentSaveDatasetPanel(cropRect: region.rect, suggestedTitle: region.title) } label: {
                            Label("Save 16-bit Dataset…", systemImage: "square.and.arrow.down")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))

                        Button { showMoreActions = false; model.sendActiveRegionToFiji() } label: {
                            Label("Send to Fiji", systemImage: "arrow.up.forward.app")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                    }

                    if let rid = region.roiID {
                        Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                        Button { showMoreActions = false; model.removeManagedROI(rid) } label: {
                            Label("Delete ROI", systemImage: "trash")
                                .foregroundStyle(Darkroom.clipRed)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true, ghost: true))
                    }
                }
                .padding(10)
                .frame(width: 224)
                .background(Darkroom.card)
            }

            Button {
                if region.isManagedROI {
                    model.selectManagedROI(nil)
                } else {
                    model.clearSpotROI(recordUndoHistory: true)
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(region.isManagedROI ? "Deselect ROI (Esc)" : "Clear crop box (Esc)")
        }
    }
}

// MARK: - Anaglyph & Registration Error Heatmap Legend Pills (hidden unless active)

private struct AnaglyphLegendOverlay: View {
    let model: AppModel
    var maxWidth: CGFloat = 520

    var body: some View {
        let labels = model.compareLabels
        let content = HStack(spacing: 10) {
            Text("Anaglyph")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            HStack(spacing: 4) {
                Circle().fill(Color(hex: 0x56B4D3)).frame(width: 6, height: 6)
                Text(verbatim: labels.current).foregroundStyle(Darkroom.text)
            }
            HStack(spacing: 4) {
                Circle().fill(Color(red: 1.00, green: 0.22, blue: 0.88)).frame(width: 6, height: 6)
                Text(verbatim: labels.partner).foregroundStyle(Darkroom.text)
            }
            Text("· White = Aligned")
                .foregroundStyle(Darkroom.secondary)
            Button { model.setCompare(.off) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Exit anaglyph compare (Esc)")
        }
        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
        .fixedSize()

        VStack {
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                content
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .canvasHUDShell(cornerRadius: 10)

                ScrollView(.horizontal, showsIndicators: false) {
                    content.padding(.horizontal, 12).padding(.vertical, 6)
                }
                .frame(maxWidth: max(220, maxWidth))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .canvasHUDShell(cornerRadius: 10)
            }
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PartnerOverlayLegendOverlay: View {
    let model: AppModel
    var maxWidth: CGFloat = 520

    var body: some View {
        let visibleChannels = model.partnerChannelStates.filter(\.isVisible)
        let content = HStack(spacing: 9) {
            Circle()
                .fill(Darkroom.secondary)
                .frame(width: 6, height: 6)
            Text("Partner Overlay")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            ForEach(visibleChannels.prefix(4)) { ch in
                HStack(spacing: 4) {
                    Circle().fill(ch.tint.color).frame(width: 6, height: 6)
                    Text(verbatim: ch.label).foregroundStyle(Darkroom.text)
                }
            }
            if !model.partnerNudge.isIdentity {
                Text(verbatim: String(format: "· Δ(%+.1f,%+.1f) %+.1f°", model.partnerNudge.dxPx, model.partnerNudge.dyPx, model.partnerNudge.dthetaDeg))
                    .foregroundStyle(Darkroom.amber)
            }
            Button { model.setCompare(.off) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Exit partner overlay (Esc)")
        }
        .font(.system(size: 10, weight: .semibold, design: .monospaced))
        .fixedSize()

        VStack {
            Spacer(minLength: 0)
            ViewThatFits(in: .horizontal) {
                content
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .canvasHUDShell(cornerRadius: 10)

                ScrollView(.horizontal, showsIndicators: false) {
                    content.padding(.horizontal, 12).padding(.vertical, 6)
                }
                .frame(maxWidth: max(220, maxWidth))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .canvasHUDShell(cornerRadius: 10)
            }
            .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Numbered Fixed/Moving BigWarp landmark markers, µm residual vectors, and pending Fixed crosshair.
private struct BigWarpLandmarkOverlay: View {
    let model: AppModel

    var body: some View {
        let landmarks = model.bigWarpLandmarks
        let pending = model.pendingFixedPoint
        let fit = model.lastAffineFit
        let pxUm = model.spatialBundle?.manifest.pixelSizeUm ?? model.bundle?.physicalSizeXUm ?? 1.0
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles

        Canvas { ctx, _ in
            let cyan = Color(hex: 0x56B4D3)
            let magenta = Color(red: 1.00, green: 0.24, blue: 0.86)
            let muted = Color.white.opacity(0.38)
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            let showLabels = landmarks.count <= 16 || model.scale >= 1.25
            let hoveredIdx = model.hoveredGridTileIndex

            for (tileIdx, tile) in tiles.enumerated() {
                let showTileLabels = showLabels && (tile.channelIndex == -1 || tiles.count == 1 || hoveredIdx == tileIdx)
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                func pt(_ img: CGPoint) -> CGPoint {
                    CGPoint(x: ox + img.x * pxScale, y: oy + img.y * pxScale)
                }

                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))

                    let isSideBySidePrimary = (model.splitGrid && tile.source == .primary && model.splitGridScope == .sideBySide)
                    let isSideBySidePartner = (model.splitGrid && tile.source == .partner && model.splitGridScope == .sideBySide)

                    for lm in landmarks {
                        let fixPt = pt(CGPoint(x: lm.fixedX, y: lm.fixedY))
                        // Map raw Moving coordinates into the active canvas frame:
                        // - Side-by-Side Partner pane: uses active GPU partner transform so markers sit right on the rendered nucleus.
                        // - Single/Overlay pane: uses fitted 2D affine when present, else active GPU partner transform.
                        let mappedMovImg: CGPoint
                        if isSideBySidePartner {
                            mappedMovImg = model.partnerMovingToCanvasPoint(movingX: lm.movingX, movingY: lm.movingY)
                        } else if let fit {
                            let t = fit.transform(movingX: lm.movingX, movingY: lm.movingY)
                            mappedMovImg = CGPoint(x: t.x, y: t.y)
                        } else {
                            mappedMovImg = model.partnerMovingToCanvasPoint(movingX: lm.movingX, movingY: lm.movingY)
                        }
                        let movPt = pt(mappedMovImg)
                        let fixColor = lm.active ? cyan : muted
                        let movColor = lm.active ? magenta : muted

                        if !isSideBySidePrimary && !isSideBySidePartner {
                            // Residual arrow from Affine-Mapped Moving -> Fixed
                            let dx = fixPt.x - movPt.x
                            let dy = fixPt.y - movPt.y
                            let dist = hypot(dx, dy)
                            if dist >= 1.5 {
                                var arrow = Path()
                                arrow.move(to: movPt)
                                arrow.addLine(to: fixPt)
                                layerCtx.stroke(arrow, with: .color(Color.black.opacity(0.75)), lineWidth: 3.0)
                                layerCtx.stroke(arrow, with: .color(lm.active ? Darkroom.amber : muted), lineWidth: 1.4)

                                // Arrowhead at Fixed tip
                                let ux = dx / dist
                                let uy = dy / dist
                                let headLen: CGFloat = min(8.0, dist * 0.45)
                                let headW: CGFloat = 3.5
                                let base = CGPoint(x: fixPt.x - ux * headLen, y: fixPt.y - uy * headLen)
                                var head = Path()
                                head.move(to: fixPt)
                                head.addLine(to: CGPoint(x: base.x - uy * headW, y: base.y + ux * headW))
                                head.addLine(to: CGPoint(x: base.x + uy * headW, y: base.y - ux * headW))
                                head.closeSubpath()
                                layerCtx.fill(head, with: .color(lm.active ? Darkroom.amber : muted))
                            }
                        }

                        // Moving marker (magenta diamond)
                        if !isSideBySidePrimary {
                            var diamond = Path()
                            let dr: CGFloat = 4.0
                            diamond.move(to: CGPoint(x: movPt.x, y: movPt.y - dr))
                            diamond.addLine(to: CGPoint(x: movPt.x + dr, y: movPt.y))
                            diamond.addLine(to: CGPoint(x: movPt.x, y: movPt.y + dr))
                            diamond.addLine(to: CGPoint(x: movPt.x - dr, y: movPt.y))
                            diamond.closeSubpath()
                            layerCtx.fill(diamond, with: .color(movColor.opacity(0.28)))
                            layerCtx.stroke(diamond, with: .color(Color.black.opacity(0.8)), lineWidth: 2.0)
                            layerCtx.stroke(diamond, with: .color(movColor), lineWidth: 1.2)
                        }

                        // Fixed marker (cyan circle + crosshair)
                        if !isSideBySidePartner {
                            let cr: CGFloat = 4.5
                            let circle = Path(ellipseIn: CGRect(x: fixPt.x - cr, y: fixPt.y - cr, width: cr * 2, height: cr * 2))
                            layerCtx.stroke(circle, with: .color(Color.black.opacity(0.85)), lineWidth: 2.4)
                            layerCtx.stroke(circle, with: .color(fixColor), lineWidth: 1.3)

                            var cross = Path()
                            cross.move(to: CGPoint(x: fixPt.x - 7, y: fixPt.y))
                            cross.addLine(to: CGPoint(x: fixPt.x + 7, y: fixPt.y))
                            cross.move(to: CGPoint(x: fixPt.x, y: fixPt.y - 7))
                            cross.addLine(to: CGPoint(x: fixPt.x, y: fixPt.y + 7))
                            layerCtx.stroke(cross, with: .color(fixColor.opacity(0.85)), lineWidth: 0.9)
                        }

                        // Label pill: "Pt-0 · 0.42 µm" (shown on Composite, single view, Side-by-Side panes, or hovered grid tile)
                        if showTileLabels {
                            let anchorPt = isSideBySidePartner ? movPt : fixPt
                            let accentCol = isSideBySidePartner ? movColor : fixColor
                            let labelStr: String = {
                                if isSideBySidePrimary || isSideBySidePartner {
                                    return lm.name
                                }
                                let resUm = fit?.residualUmByID[lm.id] ?? (lm.displacementPx * pxUm)
                                return String(format: "%@ · %.2f µm", lm.name, resUm)
                            }()
                            let resolved = layerCtx.resolve(
                                Text(verbatim: labelStr)
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(lm.active ? Color.white : muted)
                            )
                            let textSize = resolved.measure(in: CGSize(width: 220, height: 24))
                            let pillRect = CGRect(
                                x: anchorPt.x + 9,
                                y: anchorPt.y - textSize.height * 0.5 - 2,
                                width: textSize.width + 8,
                                height: textSize.height + 4
                            )
                            let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
                            layerCtx.fill(pillPath, with: .color(Color.black.opacity(0.76)))
                            layerCtx.stroke(pillPath, with: .color(accentCol.opacity(0.65)), lineWidth: 0.8)
                            layerCtx.draw(resolved, at: CGPoint(x: pillRect.minX + 4, y: pillRect.minY + 2), anchor: .topLeading)
                        }
                    }

                    // Pending Fixed crosshair while waiting for Moving click (shown on Primary / single canvas)
                    if let pending, !isSideBySidePartner {
                        let p = pt(pending)
                        let ring = Path(ellipseIn: CGRect(x: p.x - 7, y: p.y - 7, width: 14, height: 14))
                        layerCtx.stroke(ring, with: .color(Color.black.opacity(0.85)), lineWidth: 3.0)
                        layerCtx.stroke(ring, with: .color(Darkroom.amber), lineWidth: 1.6)

                        var cross = Path()
                        cross.move(to: CGPoint(x: p.x - 13, y: p.y))
                        cross.addLine(to: CGPoint(x: p.x + 13, y: p.y))
                        cross.move(to: CGPoint(x: p.x, y: p.y - 13))
                        cross.addLine(to: CGPoint(x: p.x, y: p.y + 13))
                        layerCtx.stroke(cross, with: .color(Darkroom.amber), lineWidth: 1.2)

                        let resolved = layerCtx.resolve(
                            Text(verbatim: "Fixed Pt-\(landmarks.count) — click Moving")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(Darkroom.amber)
                        )
                        let textSize = resolved.measure(in: CGSize(width: 240, height: 24))
                        let pillRect = CGRect(x: p.x + 11, y: p.y - textSize.height * 0.5 - 2, width: textSize.width + 8, height: textSize.height + 4)
                        let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
                        layerCtx.fill(pillPath, with: .color(Color.black.opacity(0.82)))
                        layerCtx.stroke(pillPath, with: .color(Darkroom.amber.opacity(0.75)), lineWidth: 0.9)
                        layerCtx.draw(resolved, at: CGPoint(x: pillRect.minX + 4, y: pillRect.minY + 2), anchor: .topLeading)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

private struct RegistrationErrorLegendPill: View {
    let model: AppModel
    let errorMap: SpatialErrorMap

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(Darkroom.amber)
                .frame(width: 6, height: 6)
            Text("Reg Error")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("0")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
            LUTSwatch(lut: .fire)
                .frame(width: 64, height: 6)
            Text(verbatim: String(format: "%.1f µm", model.registrationErrorMaxUm))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
            Button { model.toggleRegistrationErrorHeatmap() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide registration error heatmap")
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .canvasHUDShell(cornerRadius: 10)
        .fixedSize()
    }
}

// MARK: - Clip (HiLo + 65535 saturation) legend pill

private struct ClipLegendPill: View {
    let model: AppModel
    var maxWidth: CGFloat = 520

    var body: some View {
        let content = HStack(spacing: 10) {
            Text("Clip")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            swatch(Color(red: 0.10, green: 0.44, blue: 1.0), "≤ B crushed")
            swatch(Color(red: 1.0, green: 0.24, blue: 0.10), "≥ W clipped")
            swatch(Color(red: 1.0, green: 0.08, blue: 0.72), "65535 sat")
            Button { model.toggleClipOverlay() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Hide clipping overlay (C)")
        }
        .font(.system(size: 10, weight: .semibold, design: .monospaced))
        .fixedSize()

        ViewThatFits(in: .horizontal) {
            content
                .padding(.horizontal, 10).padding(.vertical, 5)
                .canvasHUDShell(cornerRadius: 10)

            ScrollView(.horizontal, showsIndicators: false) {
                content.padding(.horizontal, 10).padding(.vertical, 5)
            }
            .frame(maxWidth: max(220, maxWidth))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .canvasHUDShell(cornerRadius: 10)
        }
    }

    private func swatch(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 4) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 8, height: 8)
            Text(verbatim: label).foregroundStyle(Darkroom.text)
        }
    }
}

// MARK: - Split grid synchronized crosshair + active tile highlight (isolated from sibling overlays)

/// Observes ONLY `model.cursor` & `model.hoveredGridTileIndex` so 120 Hz mouse motion across Split Grid tiles
/// never invalidates sibling canvas overlays or interactive tile header buttons.
private struct SplitGridSyncedCrosshairHost: View {
    let model: AppModel

    var body: some View {
        let hoveredIdx = model.hoveredGridTileIndex
        let cursor = model.cursor
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        Canvas { ctx, _ in
            guard tiles.count > 1 else { return }
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            let reticleColor = Color.white.opacity(0.92)

            if let hoveredIdx, tiles.indices.contains(hoveredIdx) {
                let t = tiles[hoveredIdx]
                let hr = CGRect(
                    x: t.rect.minX / s + 0.75,
                    y: t.rect.minY / s + 0.75,
                    width: max(0, t.rect.width / s - 1.5),
                    height: max(0, t.rect.height / s - 1.5)
                )
                ctx.stroke(Path(hr), with: .color(Color.white.opacity(0.32)), lineWidth: 1.25)
            }

            guard let cursor else { return }
            for (idx, tile) in tiles.enumerated() where idx != hoveredIdx {
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                let cx = ox + (CGFloat(cursor.x) + 0.5) * pxScale
                let cy = oy + (CGFloat(cursor.y) + 0.5) * pxScale
                guard tileRectPt.insetBy(dx: -10, dy: -10).contains(CGPoint(x: cx, y: cy)) else { continue }
                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))
                    // Crisp dark-cased 14-pt open reticle (7 pt arms with 2.5 pt open center so the pixel itself stays unobstructed).
                    var ticks = Path()
                    ticks.move(to: CGPoint(x: cx - 7.0, y: cy)); ticks.addLine(to: CGPoint(x: cx - 2.5, y: cy))
                    ticks.move(to: CGPoint(x: cx + 2.5, y: cy)); ticks.addLine(to: CGPoint(x: cx + 7.0, y: cy))
                    ticks.move(to: CGPoint(x: cx, y: cy - 7.0)); ticks.addLine(to: CGPoint(x: cx, y: cy - 2.5))
                    ticks.move(to: CGPoint(x: cx, y: cy + 2.5)); ticks.addLine(to: CGPoint(x: cx, y: cy + 7.0))
                    layerCtx.stroke(ticks, with: .color(Color.black.opacity(0.82)), style: StrokeStyle(lineWidth: 2.8, lineCap: .round))
                    layerCtx.stroke(ticks, with: .color(reticleColor), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

// MARK: - Split grid labels, interactive tile controls & dividers

private struct SplitGridTileMetricBadge: View {
    let model: AppModel
    let tile: RenderTile
    let tileWidth: CGFloat

    var body: some View {
        if tile.channelIndex >= 0 {
            if let cursor = model.cursor {
                if let val = liveValue(at: cursor) {
                    Text(verbatim: "· \(Fmt.grouped(val))")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(val == 65535 ? Darkroom.amber : Darkroom.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            } else if tileWidth >= 260, let range = displayRangeText() {
                Text(verbatim: range)
                    .font(.system(size: 10, weight: .regular, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
    }

    private func liveValue(at p: PixelCoord) -> UInt16? {
        switch tile.source {
        case .primary:
            guard let b = model.bundle, b.channels.indices.contains(tile.channelIndex) else { return nil }
            let ch = b.channels[tile.channelIndex]
            let plane = (model.showRaw ? ch.rawPlane : nil) ?? ch.plane
            return plane.sample(x: p.x, y: p.y)
        case .partner:
            guard let pb = model.compareBundle, pb.channels.indices.contains(tile.channelIndex) else { return nil }
            let mapped = model.partnerCanvasToMovingPoint(CGPoint(x: Double(p.x) + 0.5, y: Double(p.y) + 0.5))
            return pb.channels[tile.channelIndex].plane.sample(
                x: Int(mapped.x.rounded(.down)),
                y: Int(mapped.y.rounded(.down))
            )
        case .mergedComposite:
            return nil
        }
    }

    private func displayRangeText() -> String? {
        switch tile.source {
        case .primary:
            guard let b = model.bundle, b.channels.indices.contains(tile.channelIndex) else { return nil }
            let d = b.channels[tile.channelIndex].display
            return "\(Fmt.grouped(d.blackPoint))–\(Fmt.grouped(d.whitePoint))"
        case .partner:
            guard model.partnerChannelStates.indices.contains(tile.channelIndex) else { return nil }
            let st = model.partnerChannelStates[tile.channelIndex]
            return "\(Fmt.grouped(st.blackPoint))–\(Fmt.grouped(st.whitePoint))"
        case .mergedComposite:
            return nil
        }
    }
}

private struct SplitGridTileHeaderPill: View {
    let model: AppModel
    let tile: RenderTile
    let tileIndex: Int
    let tileWidth: CGFloat
    let maxPillWidth: CGFloat
    @ViewState private var isHeaderHovered = false

    var body: some View {
        let isMerged = tile.source == .mergedComposite
        let isChannelTile = tile.channelIndex >= 0
        let isVisibleInComposite: Bool = {
            switch tile.source {
            case .primary:
                guard tile.channelIndex >= 0, let b = model.bundle, b.channels.indices.contains(tile.channelIndex) else { return true }
                return b.channels[tile.channelIndex].display.isVisible
            case .partner:
                guard tile.channelIndex >= 0, model.partnerChannelStates.indices.contains(tile.channelIndex) else { return true }
                return model.partnerChannelStates[tile.channelIndex].isVisible
            case .mergedComposite:
                return true
            }
        }()
        let isSoloed: Bool = {
            switch tile.source {
            case .primary:
                return tile.channelIndex >= 0 && model.isSoloed(tile.channelIndex)
            case .partner:
                return tile.channelIndex >= 0 && model.isPartnerChannelSoloed(tile.channelIndex)
            case .mergedComposite:
                return false
            }
        }()
        let dotColor: Color? = {
            switch tile.source {
            case .primary:
                guard tile.channelIndex >= 0, let b = model.bundle, b.channels.indices.contains(tile.channelIndex) else { return nil }
                let rgb = b.channels[tile.channelIndex].display.representativeRGB()
                return Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
            case .partner:
                return model.tileTint(for: tile)?.color
            case .mergedComposite:
                return nil
            }
        }()
        let showActions = isHeaderHovered || (model.hoveredGridTileIndex == tileIndex)

        HStack(spacing: 5) {
            HStack(spacing: 5) {
                if let dotColor {
                    Circle().fill(dotColor).frame(width: 6.5, height: 6.5)
                } else if isMerged {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Darkroom.amber)
                }
                if isChannelTile && !isVisibleInComposite {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                }
                let displayTileLabel: String = {
                    let raw = model.tileLabel(for: tile)
                    if maxPillWidth < CGFloat(195), let sep = raw.range(of: " · ") {
                        let tail = String(raw[sep.upperBound...])
                        if !tail.isEmpty { return tail }
                    }
                    return raw
                }()
                Text(verbatim: displayTileLabel)
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                SplitGridTileMetricBadge(model: model, tile: tile, tileWidth: tileWidth)
            }
            .opacity(isVisibleInComposite ? 1.0 : 0.45)

            if showActions {
                Divider().frame(height: 11).overlay(Color.white.opacity(0.18))
                if tile.source == .primary && tile.channelIndex >= 0 {
                    Button {
                        model.toggleVisibility(tile.channelIndex)
                    } label: {
                        Image(systemName: isVisibleInComposite ? "eye" : "eye.slash")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isVisibleInComposite ? Darkroom.text : Darkroom.tertiary)
                            .frame(width: 20, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.white.opacity(isVisibleInComposite ? 0.12 : 0.04))
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isVisibleInComposite ? "Hide channel in Composite" : "Show channel in Composite")

                    Button {
                        model.solo(tile.channelIndex)
                    } label: {
                        Text("S")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(isSoloed ? Darkroom.amber : Darkroom.secondary)
                            .frame(width: 18, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(isSoloed ? Darkroom.amber.opacity(0.22) : Color.white.opacity(0.08))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(isSoloed ? Darkroom.amber.opacity(0.70) : Color.white.opacity(0.14), lineWidth: 0.8)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Solo channel in Composite")
                } else if tile.source == .partner && tile.channelIndex >= 0 {
                    Button {
                        model.setPartnerChannelVisible(tile.channelIndex, !isVisibleInComposite)
                    } label: {
                        Image(systemName: isVisibleInComposite ? "eye" : "eye.slash")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isVisibleInComposite ? Darkroom.text : Darkroom.tertiary)
                            .frame(width: 20, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color.white.opacity(isVisibleInComposite ? 0.12 : 0.04))
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isVisibleInComposite ? "Hide partner channel" : "Show partner channel")

                    Button {
                        model.soloPartnerChannel(tile.channelIndex)
                    } label: {
                        Text("S")
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(isSoloed ? Darkroom.amber : Darkroom.secondary)
                            .frame(width: 18, height: 18)
                            .background(
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(isSoloed ? Darkroom.amber.opacity(0.22) : Color.white.opacity(0.08))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .strokeBorder(isSoloed ? Darkroom.amber.opacity(0.70) : Color.white.opacity(0.14), lineWidth: 0.8)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Solo partner channel")
                }

                Button {
                    model.exitSplitGridToTile(tile)
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .frame(width: 20, height: 18)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.08)))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isChannelTile ? "Exit Split Grid to this channel (or double-click tile)" : "Exit Split Grid to Composite (or double-click tile)")
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(hex: 0x1A1A1C).opacity(showActions ? 0.93 : 0.80))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.white.opacity(showActions ? 0.18 : 0.11), lineWidth: 0.5)
        )
        .fixedSize(horizontal: false, vertical: true)
        .onHover { isHeaderHovered = $0 }
        .frame(maxWidth: max(CGFloat(76), maxPillWidth), alignment: .leading)
    }
}

private struct SplitGridOverlay: View {
    let model: AppModel

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        let canvasW = max(1, model.viewportPixelSize.width / s)
        ZStack(alignment: .topLeading) {
            // Non-interactive tile dividers
            ForEach(Array(tiles.enumerated()), id: \.offset) { _, tile in
                let r = CGRect(x: tile.rect.minX / s, y: tile.rect.minY / s,
                               width: tile.rect.width / s, height: tile.rect.height / s)
                let borderColor: Color = tile.source == .mergedComposite
                    ? Color.white.opacity(0.28)
                    : Color.white.opacity(0.12)
                Rectangle()
                    .strokeBorder(borderColor, lineWidth: tile.source == .mergedComposite ? 1.0 : 0.5)
                    .frame(width: r.width, height: r.height)
                    .offset(x: r.minX, y: r.minY)
            }
            .allowsHitTesting(false)

            // Interactive tile headers on a uniform Row-0 baseline (`y = 32` across ALL top-row tiles, safely clearing the 28-pt titlebar drag zone)
            ForEach(Array(tiles.enumerated()), id: \.offset) { idx, tile in
                let r = CGRect(x: tile.rect.minX / s, y: tile.rect.minY / s,
                               width: tile.rect.width / s, height: tile.rect.height / s)
                let topClear: CGFloat = r.minY < 32 ? 32 : (r.minY + 8)
                let isTwoUpPartner = model.isSideBySideCompareActive && tile.source == .partner
                if isTwoUpPartner {
                    TwoUpPartnerHeaderHUD(
                        model: model,
                        maxWidth: max(180, r.width - 16)
                    )
                    .offset(x: r.minX + 8, y: topClear)
                } else {
                    let isTopRightTile = (r.minY < 32) && (r.maxX >= canvasW - 24)
                    let reservedRight: CGFloat = (isTopRightTile && !model.isSideBySideCompareActive) ? 108 : 16
                    SplitGridTileHeaderPill(
                        model: model,
                        tile: tile,
                        tileIndex: idx,
                        tileWidth: r.width,
                        maxPillWidth: r.width - reservedRight
                    )
                    .offset(x: r.minX + 8, y: topClear)
                }
            }

            // Compact All | Visible channel filter toggle on the same uniform y = 32 top-right baseline
            if model.gridLayout != nil && !model.isSideBySideCompareActive {
                DarkroomSegmentedSwitch(
                    options: [(value: false, title: "All"), (value: true, title: "Visible")],
                    selection: model.splitGridVisibleOnly,
                    compact: true,
                    helpText: "Show all channels or only channels currently enabled in Composite"
                ) { visibleOnly in
                    model.setSplitGridVisibleOnly(visibleOnly)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                )
                .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                .fixedSize()
                .padding(.top, model.cleanView ? 42 : 30)
                .padding(.trailing, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
    }
}

/// Right-pane HUD pill for synced 2-Up Folder Compare (`◀ filename ▶ | Lock B/W | Swap | ×`).
private struct TwoUpPartnerHeaderHUD: View {
    let model: AppModel
    let maxWidth: CGFloat

    private var partnerFilename: String {
        if let idx = model.comparePartnerFolderIndex, model.folderTIFFs.indices.contains(idx) {
            return model.folderTIFFs[idx].lastPathComponent
        }
        if let url = model.arbitraryPartnerURL {
            return url.lastPathComponent
        }
        return model.compareLabels.partner
    }

    var body: some View {
        let canStepFolder = model.folderTIFFs.count > 1
        ViewThatFits(in: .horizontal) {
            hudRow(canStepFolder: canStepFolder, compact: false)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .canvasHUDShell(cornerRadius: 8)
                .frame(maxWidth: maxWidth, alignment: .leading)

            hudRow(canStepFolder: canStepFolder, compact: true)
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .canvasHUDShell(cornerRadius: 8)
                .frame(maxWidth: maxWidth, alignment: .leading)

            ScrollView(.horizontal, showsIndicators: false) {
                hudRow(canStepFolder: canStepFolder, compact: true)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
            }
            .frame(maxWidth: maxWidth, alignment: .leading)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .canvasHUDShell(cornerRadius: 8)
        }
    }

    private func hudRow(canStepFolder: Bool, compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 5) {
            if canStepFolder {
                Button {
                    model.stepComparePartnerInFolder(by: -1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Previous partner image in folder")
            }

            Text(verbatim: partnerFilename)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: compact ? 130 : 210, alignment: .leading)

            if canStepFolder {
                Button {
                    model.stepComparePartnerInFolder(by: 1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .frame(width: 20, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Next partner image in folder")
            }

            Divider().frame(height: 14).overlay(Darkroom.hairlineStrong)

            DarkroomTogglePill(
                "Lock B/W",
                isOn: model.syncPartnerContrastWithPrimary,
                compact: true,
                helpText: "Mirror primary B/W/γ & channel visibility at 60 fps"
            ) {
                model.syncPartnerContrastWithPrimary.toggle()
            }
            .fixedSize()

            Button {
                model.swapTwoUpPrimaryAndPartner()
            } label: {
                if compact {
                    Image(systemName: "arrow.left.arrow.right")
                } else {
                    Label("Swap", systemImage: "arrow.left.arrow.right")
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .fixedSize()
            .help("Swap Left (Primary) and Right (Partner) images")

            Button {
                model.closeFolderTwoUpCompare()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Close 2-Up Compare")
        }
    }
}

// MARK: - Calibrated scale bar (bottom-right of rendered image inside Composite tile)

private struct ScaleBarOverlay: View {
    let model: AppModel
    let physicalSizeXUm: Double?
    var canvasSize: CGSize = .zero
    var bottomRibbonWidth: CGFloat = 0
    var bottomRibbonHeight: CGFloat = 0

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        if let targetTile = tiles.last(where: { $0.channelIndex == -1 }) ?? tiles.last {
            let tileRectPt = CGRect(
                x: targetTile.rect.minX / s, y: targetTile.rect.minY / s,
                width: targetTile.rect.width / s, height: targetTile.rect.height / s
            )
            let pxScale = CGFloat(model.scale / s)
            let ox = (targetTile.rect.minX + model.viewOrigin.x) / s
            let oy = (targetTile.rect.minY + model.viewOrigin.y) / s
            let imgSz = model.spotOverlayImageSize
            let imgRectPt = CGRect(x: ox, y: oy, width: imgSz.width * pxScale, height: imgSz.height * pxScale)
            let rawIntersection = tileRectPt.intersection(imgRectPt)
            let anchor = (!rawIntersection.isNull && rawIntersection.width >= 48 && rawIntersection.height >= 28)
                ? rawIntersection
                : tileRectPt

            let maxBarWidth = max(20.0, Double(anchor.width) - 24.0)
            let spec: ScaleBarSpec? = {
                if let primary = ScaleBarMath.compute(
                    viewportWidthPx: Double(anchor.width),
                    scalePxPerImagePx: Double(pxScale),
                    physicalSizeXUm: physicalSizeXUm
                ), primary.lengthDisplayPixels <= maxBarWidth {
                    return primary
                }
                let tightFrac = min(0.18, maxBarWidth / max(1.0, Double(anchor.width)))
                if let clamped = ScaleBarMath.compute(
                    viewportWidthPx: Double(anchor.width),
                    scalePxPerImagePx: Double(pxScale),
                    physicalSizeXUm: physicalSizeXUm,
                    maxFraction: tightFrac,
                    minDisplayPx: min(32.0, maxBarWidth)
                ), clamped.lengthDisplayPixels <= maxBarWidth {
                    return clamped
                }
                return nil
            }()

            if let spec {
                let barPillW = max(CGFloat(spec.lengthDisplayPixels) + 12, 48)
                let effectiveBottomPad: CGFloat = {
                    let basePad: CGFloat = 10
                    guard bottomRibbonHeight > 0, bottomRibbonWidth > 0, canvasSize.width > 0, canvasSize.height > 0 else {
                        return basePad
                    }
                    let ribbonMinX = (canvasSize.width - bottomRibbonWidth) * 0.5
                    let ribbonMaxX = ribbonMinX + bottomRibbonWidth
                    let ribbonMinY = canvasSize.height - bottomRibbonHeight - 12
                    let barMinX = anchor.maxX - 10 - barPillW
                    let barMaxX = anchor.maxX - 10
                    let barBottomY = anchor.maxY - basePad
                    let overlapsX = barMinX < ribbonMaxX + 8 && barMaxX > ribbonMinX - 8
                    let overlapsY = barBottomY > ribbonMinY - 4
                    if overlapsX && overlapsY {
                        let liftNeeded = anchor.maxY - ribbonMinY + 8
                        return min(max(basePad, liftNeeded), max(basePad, anchor.height - 34))
                    }
                    return basePad
                }()

                VStack(alignment: .center, spacing: 3) {
                    Text(verbatim: spec.label)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.9), radius: 1.5)
                    RoundedRectangle(cornerRadius: 1)
                        .fill(Color.white)
                        .frame(width: spec.lengthDisplayPixels, height: 4)
                        .overlay(RoundedRectangle(cornerRadius: 1).strokeBorder(Color.black.opacity(0.55), lineWidth: 0.5))
                }
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.66)))
                .fixedSize()
                .padding(.trailing, 10)
                .padding(.bottom, effectiveBottomPad)
                .frame(width: anchor.width, height: anchor.height, alignment: .bottomTrailing)
                .offset(x: anchor.minX, y: anchor.minY)
                .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Ruler line + perpendicular width band + clamped badge (supports drag & click-2-points)

private struct RulerOverlay: View {
    let model: AppModel

    var body: some View {
        if let r = model.ruler {
            let s = max(model.backingScale, 0.5)
            let viewW = max(1, model.viewportPixelSize.width / s)
            let viewH = max(1, model.viewportPixelSize.height / s)
            let a = model.viewPoint(fromImage: r.start)
            let b = model.viewPoint(fromImage: r.end)
            let dx = b.x - a.x
            let dy = b.y - a.y
            let len = (dx * dx + dy * dy).squareRoot()
            let awaiting = model.rulerAwaitingSecondClick

            ZStack(alignment: .topLeading) {
                if len >= 1.0 {
                    let ux = dx / len, uy = dy / len
                    let nx = -uy, ny = ux
                    let tickN = CGPoint(x: nx * 6, y: ny * 6)
                    // Translucent perpendicular width corridor rails when width > 1 px
                    if model.rulerLineWidthPx > 1 {
                        let halfBandPt = CGFloat(Double(model.rulerLineWidthPx) * 0.5 * model.scale / s)
                        let bx = nx * halfBandPt, by = ny * halfBandPt
                        Path { p in
                            p.move(to: CGPoint(x: a.x - bx, y: a.y - by))
                            p.addLine(to: CGPoint(x: b.x - bx, y: b.y - by))
                            p.addLine(to: CGPoint(x: b.x + bx, y: b.y + by))
                            p.addLine(to: CGPoint(x: a.x + bx, y: a.y + by))
                            p.closeSubpath()
                        }
                        .fill(Darkroom.amber.opacity(0.12))
                        Path { p in
                            p.move(to: CGPoint(x: a.x - bx, y: a.y - by))
                            p.addLine(to: CGPoint(x: b.x - bx, y: b.y - by))
                            p.move(to: CGPoint(x: a.x + bx, y: a.y + by))
                            p.addLine(to: CGPoint(x: b.x + bx, y: b.y + by))
                        }
                        .stroke(Darkroom.amber.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    }

                    Path { p in
                        p.move(to: a); p.addLine(to: b)
                        p.move(to: CGPoint(x: a.x - tickN.x, y: a.y - tickN.y)); p.addLine(to: CGPoint(x: a.x + tickN.x, y: a.y + tickN.y))
                        p.move(to: CGPoint(x: b.x - tickN.x, y: b.y - tickN.y)); p.addLine(to: CGPoint(x: b.x + tickN.x, y: b.y + tickN.y))
                    }
                    .stroke(Color.black.opacity(0.7), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))

                    Path { p in
                        p.move(to: a); p.addLine(to: b)
                        p.move(to: CGPoint(x: a.x - tickN.x, y: a.y - tickN.y)); p.addLine(to: CGPoint(x: a.x + tickN.x, y: a.y + tickN.y))
                        p.move(to: CGPoint(x: b.x - tickN.x, y: b.y - tickN.y)); p.addLine(to: CGPoint(x: b.x + tickN.x, y: b.y + tickN.y))
                    }
                    .stroke(Darkroom.amber, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: awaiting ? [5, 3] : []))
                }

                // Crisp start pin when awaiting second click
                if awaiting {
                    Circle().fill(Darkroom.amber).frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.85), lineWidth: 1.2))
                        .offset(x: a.x - 3.5, y: a.y - 3.5)
                }

                if let i = model.profileHoverIndex, let profile = model.lineProfile, profile.points.indices.contains(i) {
                    let pt = profile.points[i]
                    let v = model.viewPoint(fromImage: CGPoint(x: Double(pt.x) + 0.5, y: Double(pt.y) + 0.5))
                    Circle().fill(Color.white).frame(width: 7, height: 7)
                        .overlay(Circle().strokeBorder(Color.black.opacity(0.8), lineWidth: 1))
                        .offset(x: v.x - 3.5, y: v.y - 3.5)
                }

                if let m = model.rulerMeasurement {
                    let badgeText = Self.badge(m, widthPx: model.rulerLineWidthPx)
                    let rawX: CGFloat = max(b.x, a.x) + 10.0
                    let clampedX: CGFloat = min(max(rawX, 12.0), max(12.0, viewW - 190.0))
                    let midY: CGFloat = (a.y + b.y) * 0.5 - 10.0
                    let clampedY: CGFloat = min(max(midY, 42.0), max(42.0, viewH - 36.0))
                    Text(verbatim: badgeText)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .padding(.horizontal, 8).padding(.vertical, 3.5)
                        .canvasHUDShell(cornerRadius: 8)
                        .fixedSize()
                        .offset(x: clampedX, y: clampedY)
                } else if awaiting {
                    let clampedX = min(max(a.x + 12, 12), max(12, viewW - 170))
                    let clampedY = min(max(a.y - 12, 42), max(42, viewH - 36))
                    Text("Click 2nd point · Esc")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 8).padding(.vertical, 3.5)
                        .canvasHUDShell(cornerRadius: 8)
                        .fixedSize()
                        .offset(x: clampedX, y: clampedY)
                }
            }
            .allowsHitTesting(false)
        }
    }

    static func badge(_ m: (px: Double, um: Double?, angle: Double), widthPx: Int = 1) -> String {
        var parts: [String] = []
        if let um = m.um { parts.append(um >= 100 ? String(format: "%.1f µm", um) : String(format: "%.2f µm", um)) }
        parts.append(String(format: "%.1f px", m.px))
        if widthPx > 1 { parts.append("w=\(widthPx)") }
        parts.append(String(format: "%.1f°", m.angle))
        return parts.joined(separator: " · ")
    }
}

// MARK: - Live multi-channel 1D + 2D Straightened Line Profile + Line Width + 3D Line-Z

@MainActor
private final class LineProfileStripCache {
    struct Key: Equatable {
        let loadToken: Int
        let textureGeneration: Int
        let displayRevision: Int
        let showRaw: Bool
        let ruler: RulerLine?
        let widthPx: Int
        let pointsCount: Int
        let channelIndex: Int
        let display: ChannelDisplaySettings
    }

    private var entries: [Int: (key: Key, image: NSImage)] = [:]

    nonisolated init() {}

    func image(for key: Key, render: () -> CGImage?) -> NSImage? {
        if let cached = entries[key.channelIndex], cached.key == key {
            return cached.image
        }
        guard let cg = render() else {
            entries.removeValue(forKey: key.channelIndex)
            return nil
        }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        entries[key.channelIndex] = (key, img)
        return img
    }
}

private struct LineProfilePanel: View {
    let model: AppModel
    var showWorkbench = true
    var maxWidth: CGFloat = 410
    @ViewState private var stripCache = LineProfileStripCache()
    @ViewState private var showFWHM: Bool = true

    var body: some View {
        if let profile = model.lineProfile, let b = model.bundle {
            let visible = b.channels.indices.filter { b.channels[$0].display.isVisible && $0 < profile.values.count }
            let bounds = valueBounds(profile: profile, channels: visible)
            let lo = bounds.lo
            let hi = bounds.hi
            let mode = model.rulerProfileMode
            let hasTimeSeries = showWorkbench && (b.stackDimensions?.hasT == true)
            let hasZStack = showWorkbench && model.canOpenZOrtho
            let pixelStepUm: Double? = {
                guard let lenUm = profile.lengthUm, profile.points.count > 1, lenUm.isFinite, lenUm > 0 else { return nil }
                return lenUm / Double(profile.points.count - 1)
            }()
            let fwhmAnalyses: [(channelIndex: Int, analysis: ChannelLineProfileAnalysis)] = {
                guard showFWHM else { return [] }
                return visible.compactMap { c in
                    let vals = profile.values[c].map(Double.init)
                    let res = LineProfileMath.analyze(values: vals, channelIndex: c, pixelStepUm: pixelStepUm, maxPeaks: 5)
                    guard !res.peaks.isEmpty else { return nil }
                    return (c, res)
                }
            }()

            VStack(alignment: .leading, spacing: 6) {
                // Header: Title, FWHM toggle pill, 3D Z, Kymograph, Copy CSV, Close
                HStack(spacing: 4) {
                    Text(hasZStack && hasTimeSeries ? "Profile" : "Line Profile")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .fixedSize()
                    if !(hasZStack && hasTimeSeries) {
                        Text(verbatim: String(format: "%.1f px", profile.lengthPx))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .fixedSize()
                    }
                    Spacer(minLength: 2)
                    DarkroomTogglePill(
                        "FWHM",
                        isOn: showFWHM,
                        activeTint: Darkroom.amber,
                        compact: true,
                        helpText: "Detect intensity peaks and measure half-maximum FWHM along the ruler"
                    ) {
                        showFWHM.toggle()
                    }
                    .fixedSize()
                    if hasZStack {
                        Button { model.openZOrthoForRuler() } label: {
                            Label("3D Z", systemImage: "cube")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .fixedSize()
                        .help("Extract oblique 3D Line-Z cross-section across all Z slices of the original .ims or Z-stack")
                    }
                    if hasTimeSeries {
                        Button { model.openKymographForRuler() } label: {
                            Label("Kymograph", systemImage: "waveform.path.ecg")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .fixedSize()
                        .help("Open interactive Line × T Kymograph & velocity studio along this ruler")
                    }
                    Button { model.copyProfileCSV() } label: {
                        Label("CSV", systemImage: "tablecells")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .fixedSize()
                    .help("Copy calibrated distance, x, y, and width-averaged raw uint16 values of every channel along the line")
                    Button { model.clearRuler(recordUndoHistory: true) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Clear ruler line (Esc)")
                }

                // Static compact channel legend (always readable without hovering!)
                if !visible.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(visible, id: \.self) { c in
                                let ch = b.channels[c]
                                HStack(spacing: 3.5) {
                                    Circle().fill(channelColor(ch)).frame(width: 6, height: 6)
                                    Text(verbatim: ch.wavelengthNm.map { "\($0) nm" } ?? ch.label)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                }
                                .fixedSize()
                            }
                        }
                    }
                }

                // Line width selector (`1 · 3 · 5 · 11 · 21 px`) + View mode (`1D / 2D / 1D+2D`)
                HStack(spacing: 6) {
                    Text("W")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                    DarkroomSegmentedSwitch(
                        options: [1, 3, 5, 11, 21].map { (value: $0, title: "\($0)") },
                        selection: model.rulerLineWidthPx,
                        compact: true,
                        helpText: "Average intensity perpendicular to the ruler line (px)"
                    ) { w in
                        model.rulerLineWidthPx = w
                    }
                    .fixedSize()
                    Spacer(minLength: 4)
                    DarkroomSegmentedSwitch(
                        options: LineProfileViewMode.allCases.map { (value: $0, title: $0.rawValue) },
                        selection: mode,
                        compact: true
                    ) { m in
                        model.rulerProfileMode = m
                    }
                    .fixedSize()
                }

                // 2D Straightened Channel Strip View (when `strip2D` or `both`)
                if mode == .strip2D || mode == .both {
                    strip2DView(profile: profile, channels: visible, bundle: b)
                }

                // 1D Multi-Channel Curve Plot (when `curve1D` or `both`)
                if mode == .curve1D || mode == .both {
                    let mid = UInt16((Int(lo) + Int(hi)) / 2)
                    let plotH: CGFloat = (mode == .curve1D) ? 96 : 78
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .top, spacing: 4) {
                            VStack(alignment: .trailing, spacing: 0) {
                                Text(verbatim: Fmt.grouped(hi))
                                Spacer(minLength: 0)
                                Text(verbatim: Fmt.grouped(mid))
                                    .foregroundStyle(Darkroom.tertiary.opacity(0.8))
                                Spacer(minLength: 0)
                                Text(verbatim: Fmt.grouped(lo))
                            }
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 44, height: plotH)
                            plot(
                                profile: profile,
                                channels: visible,
                                bundle: b,
                                lo: lo,
                                hi: hi,
                                analyses: fwhmAnalyses
                            )
                            .frame(height: plotH)
                        }
                        HStack(spacing: 0) {
                            Color.clear.frame(width: 48, height: 1)
                            Text("0")
                            Spacer(minLength: 4)
                            Text(verbatim: formatDistanceTick(profile: profile, fraction: 0.5))
                            Spacer(minLength: 4)
                            Text(verbatim: formatDistanceTick(profile: profile, fraction: 1.0))
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.tertiary)
                    }
                }

                if showFWHM && !fwhmAnalyses.isEmpty {
                    fwhmReadoutView(analyses: fwhmAnalyses, bundle: b)
                }

                hoverReadout(profile: profile, channels: visible, bundle: b)
            }
            .padding(10)
            .frame(minWidth: 290, idealWidth: maxWidth, maxWidth: maxWidth)
            .canvasHUDShell(cornerRadius: 10)
        }
    }

    private func fwhmReadoutView(
        analyses: [(channelIndex: Int, analysis: ChannelLineProfileAnalysis)],
        bundle b: ChannelBundle
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(analyses.prefix(4)), id: \.channelIndex) { item in
                let ch = b.channels[item.channelIndex]
                let a = item.analysis
                let chTitle = ch.wavelengthNm.map { "\($0) nm" } ?? (ch.label.isEmpty ? "Ch \(item.channelIndex + 1)" : ch.label)
                let summary: String = {
                    var parts: [String] = []
                    if let fwhmUm = a.fwhmUm, let fwhmPx = a.primaryPeak?.fwhmPx {
                        parts.append(String(format: "FWHM %.2f µm (%.1f px)", fwhmUm, fwhmPx))
                    } else if let fwhmPx = a.primaryPeak?.fwhmPx {
                        parts.append(String(format: "FWHM %.1f px", fwhmPx))
                    } else if let pk = a.primaryPeak {
                        parts.append(String(format: "Peak @ %.1f px", pk.index))
                    }
                    if let p2pUm = a.peakToPeakUm {
                        parts.append(String(format: "ΔPeak %.2f µm", p2pUm))
                    } else if let p2pPx = a.peakToPeakPx {
                        parts.append(String(format: "ΔPeak %.1f px", p2pPx))
                    }
                    return parts.joined(separator: " · ")
                }()

                HStack(spacing: 4) {
                    Circle().fill(channelColor(ch)).frame(width: 5.5, height: 5.5)
                    Text(verbatim: "\(chTitle): \(summary)")
                        .font(.system(size: 10, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well.opacity(0.85)))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairline, lineWidth: 0.6))
    }

    private func channelColor(_ ch: LoadedChannel) -> Color {
        let rgb = ch.display.representativeRGB()
        return Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
    }

    private func formatDistanceTick(profile: LineProfile, fraction: Double) -> String {
        if let um = profile.lengthUm {
            let v = um * fraction
            return um >= 100 ? String(format: "%.0f µm", v) : String(format: "%.1f µm", v)
        }
        let v = profile.lengthPx * fraction
        return String(format: "%.0f px", v)
    }

    private func valueBounds(profile: LineProfile, channels: [Int]) -> (lo: UInt16, hi: UInt16) {
        var lo: UInt16 = .max
        var hi: UInt16 = 0
        for c in channels {
            for v in profile.values[c] {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
        }
        if lo == .max { return (0, 1) }
        let safe = AppModel.safeWindow(lo, hi)
        return (safe.black, safe.white)
    }

    private func strip2DView(profile: LineProfile, channels: [Int], bundle b: ChannelBundle) -> some View {
        let count = profile.points.count
        let hover = model.profileHoverIndex
        let bandH: CGFloat = profile.widthPx > 1 ? min(26, max(12, CGFloat(profile.widthPx) * 1.4)) : 12
        let naturalH = CGFloat(channels.count) * (bandH + 3)

        return ScrollView {
            VStack(spacing: 3) {
                ForEach(channels, id: \.self) { c in
                    let ch = b.channels[c]
                    HStack(spacing: 4) {
                        Text(verbatim: ch.wavelengthNm.map { "\($0)" } ?? "C\(c + 1)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(channelColor(ch))
                            .frame(width: 44, alignment: .trailing)
                        GeometryReader { geo in
                            let stripKey = LineProfileStripCache.Key(
                                loadToken: model.loadToken,
                                textureGeneration: model.textureGeneration,
                                displayRevision: model.displayRevision,
                                showRaw: model.showRaw,
                                ruler: model.ruler,
                                widthPx: profile.widthPx,
                                pointsCount: count,
                                channelIndex: c,
                                display: ch.display
                            )
                            ZStack(alignment: .leading) {
                                if let nsImg = stripCache.image(for: stripKey, render: {
                                    renderStripCGImage(profile: profile, channelIndex: c, display: ch.display)
                                }) {
                                    Image(nsImage: nsImg)
                                        .resizable()
                                        .interpolation(.none)
                                }
                                if let hover, hover < count {
                                    let hx = count > 1 ? CGFloat(hover) / CGFloat(count - 1) * geo.size.width : geo.size.width * 0.5
                                    Rectangle()
                                        .fill(Color.white.opacity(0.55))
                                        .frame(width: 1, height: geo.size.height)
                                        .offset(x: hx)
                                        .allowsHitTesting(false)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                            .overlay(RoundedRectangle(cornerRadius: 3).strokeBorder(Color.white.opacity(0.10)))
                            .onContinuousHover { phase in
                                switch phase {
                                case .active(let loc):
                                    guard count > 0, geo.size.width > 1 else { return }
                                    let idx = Int((loc.x / geo.size.width * Double(max(count - 1, 0))).rounded())
                                    model.profileHoverIndex = min(max(idx, 0), count - 1)
                                case .ended:
                                    model.profileHoverIndex = nil
                                }
                            }
                        }
                        .frame(height: bandH)
                    }
                }
            }
        }
        .scrollIndicators(.automatic)
        .frame(height: min(naturalH, 140))
    }

    private func renderStripCGImage(profile: LineProfile, channelIndex c: Int, display d: ChannelDisplaySettings) -> CGImage? {
        let cols = profile.points.count
        let rows = profile.widthPx
        guard cols > 0, rows > 0, c < profile.stripValues.count else { return nil }
        let raw = profile.stripValues[c]
        guard raw.count >= rows * cols else { return nil }
        var rgba = [UInt8](repeating: 0, count: rows * cols * 4)
        let lo = Float(d.blackPoint)
        let invSpan = 1.0 / Float(max(1, Int(d.whitePoint) - Int(d.blackPoint)))
        let g = max(0.05, d.gamma)
        let customLUT = FijiLUTLibrary.lookup(name: d.customLUTName, path: d.customLUTPath)
        for i in 0..<(rows * cols) {
            let t = pow(min(max((Float(raw[i]) - lo) * invSpan, 0), 1), g)
            let rgb: SIMD3<Float>
            if let customLUT {
                rgb = customLUT.sample(t)
            } else {
                rgb = switch d.lut {
                case .tint: SIMD3(d.tint.r * t, d.tint.g * t, d.tint.b * t)
                case .grayscale: SIMD3(t, t, t)
                case .invertedGray: SIMD3(1 - t, 1 - t, 1 - t)
                case .fire: ChannelLUT.evaluateFire(t)
                case .viridis: ChannelLUT.evaluateViridis(t)
                case .cyanHot: ChannelLUT.evaluateCyanHot(t)
                }
            }
            let p = i * 4
            rgba[p] = UInt8(min(255, max(0, Int((rgb.x * 255).rounded()))))
            rgba[p + 1] = UInt8(min(255, max(0, Int((rgb.y * 255).rounded()))))
            rgba[p + 2] = UInt8(min(255, max(0, Int((rgb.z * 255).rounded()))))
            rgba[p + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGImage(
            width: cols, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: cols * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    private func plot(
        profile: LineProfile,
        channels: [Int],
        bundle b: ChannelBundle,
        lo: UInt16,
        hi: UInt16,
        analyses: [(channelIndex: Int, analysis: ChannelLineProfileAnalysis)]
    ) -> some View {
        let count = profile.points.count
        let hover = model.profileHoverIndex
        return GeometryReader { geo in
            Canvas { ctx, size in
                let span = Double(hi) - Double(lo)
                let step = max(1, count / max(1, Int(size.width * 2)))
                func x(_ i: Int) -> Double { count > 1 ? Double(i) / Double(count - 1) * size.width : size.width / 2 }
                func xSub(_ pos: Double) -> Double { count > 1 ? pos / Double(count - 1) * size.width : size.width / 2 }
                func y(_ v: UInt16) -> Double { size.height - (Double(v) - Double(lo)) / span * size.height }
                func yVal(_ v: Double) -> Double {
                    let frac = (v - Double(lo)) / max(1e-9, span)
                    return size.height - min(1.0, max(0.0, frac)) * size.height
                }
                // 25 / 50 / 75% subtle horizontal reference gridlines
                var grid = Path()
                for frac in [0.25, 0.5, 0.75] {
                    let gy = size.height * frac
                    grid.move(to: CGPoint(x: 0, y: gy))
                    grid.addLine(to: CGPoint(x: size.width, y: gy))
                }
                ctx.stroke(grid, with: .color(Color.white.opacity(0.08)), lineWidth: 0.5)

                for c in channels {
                    let vals = profile.values[c]
                    var path = Path()
                    var first = true
                    var i = 0
                    while i < count {
                        let p = CGPoint(x: x(i), y: y(vals[i]))
                        if first { path.move(to: p); first = false } else { path.addLine(to: p) }
                        i += step
                    }
                    if count > 1 && (count - 1) % step != 0 {
                        path.addLine(to: CGPoint(x: x(count - 1), y: y(vals[count - 1])))
                    }
                    ctx.stroke(path, with: .color(channelColor(b.channels[c])), lineWidth: 1.25)
                }

                // Vertical peak ticks + horizontal half-max FWHM bars
                for item in analyses {
                    let col = channelColor(b.channels[item.channelIndex])
                    for (rank, peak) in item.analysis.peaks.enumerated() {
                        let isPrimary = (rank == 0)
                        let px = xSub(peak.index)
                        let py = yVal(peak.peakValue)
                        let halfVal = peak.baselineValue + 0.5 * (peak.peakValue - peak.baselineValue)
                        let hy = yVal(halfVal)
                        let alpha: Double = isPrimary ? 0.92 : 0.48

                        // Crisp vertical peak tick at top of peak + subtle stem to half-max
                        var tick = Path()
                        tick.move(to: CGPoint(x: px, y: max(1.0, py - 6.0)))
                        tick.addLine(to: CGPoint(x: px, y: py))
                        ctx.stroke(tick, with: .color(col.opacity(alpha)), style: StrokeStyle(lineWidth: isPrimary ? 1.4 : 1.0, lineCap: .round))

                        var stem = Path()
                        stem.move(to: CGPoint(x: px, y: py))
                        stem.addLine(to: CGPoint(x: px, y: hy))
                        ctx.stroke(stem, with: .color(col.opacity(alpha * 0.45)), style: StrokeStyle(lineWidth: 0.85, dash: [2, 2]))

                        let capRect = CGRect(x: px - 2.0, y: py - 2.0, width: 4.0, height: 4.0)
                        ctx.fill(Path(ellipseIn: capRect), with: .color(col.opacity(alpha)))

                        // Horizontal half-max FWHM bar with end-caps
                        if let lPx = peak.leftHalfMaxPx, let rPx = peak.rightHalfMaxPx, rPx > lPx {
                            let lx = xSub(lPx)
                            let rx = xSub(rPx)
                            var bar = Path()
                            bar.move(to: CGPoint(x: lx, y: hy))
                            bar.addLine(to: CGPoint(x: rx, y: hy))
                            bar.move(to: CGPoint(x: lx, y: max(0, hy - 3.0)))
                            bar.addLine(to: CGPoint(x: lx, y: min(size.height, hy + 3.0)))
                            bar.move(to: CGPoint(x: rx, y: max(0, hy - 3.0)))
                            bar.addLine(to: CGPoint(x: rx, y: min(size.height, hy + 3.0)))
                            ctx.stroke(bar, with: .color(Color.black.opacity(0.70)), lineWidth: isPrimary ? 2.6 : 1.8)
                            ctx.stroke(bar, with: .color(col.opacity(alpha)), lineWidth: isPrimary ? 1.35 : 0.95)
                        }
                    }
                }

                if let hover, hover < count {
                    let hx = x(hover)
                    var line = Path()
                    line.move(to: CGPoint(x: hx, y: 0))
                    line.addLine(to: CGPoint(x: hx, y: size.height))
                    ctx.stroke(line, with: .color(.white.opacity(0.4)), lineWidth: 0.75)
                    for c in channels {
                        let hy = y(profile.values[c][hover])
                        let dotRect = CGRect(x: hx - 2.75, y: hy - 2.75, width: 5.5, height: 5.5)
                        ctx.stroke(Path(ellipseIn: dotRect), with: .color(Color.black.opacity(0.85)), lineWidth: 2.0)
                        ctx.fill(Path(ellipseIn: dotRect), with: .color(channelColor(b.channels[c])))
                    }
                }
            }
            .background(RoundedRectangle(cornerRadius: 4).fill(Darkroom.well))
            .onContinuousHover { phase in
                switch phase {
                case .active(let loc):
                    guard count > 0, geo.size.width > 1 else { return }
                    let idx = Int((loc.x / geo.size.width * Double(max(count - 1, 0))).rounded())
                    model.profileHoverIndex = min(max(idx, 0), count - 1)
                case .ended:
                    model.profileHoverIndex = nil
                }
            }
        }
    }

    @ViewBuilder
    private func hoverReadout(profile: LineProfile, channels: [Int], bundle b: ChannelBundle) -> some View {
        if let i = model.profileHoverIndex, profile.points.indices.contains(i) {
            let distPx = profile.distancePx(at: i)
            let distPrefix: String = {
                if let um = profile.distanceUm(at: i) {
                    return String(format: "d %.1f px (%.2f µm)  ", distPx, um)
                }
                return String(format: "d %.1f px  ", distPx)
            }()
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "\(distPrefix)x \(profile.points[i].x)  y \(profile.points[i].y)" + (profile.widthPx > 1 ? "  (\(profile.widthPx)-px avg)" : ""))
                    .foregroundStyle(Darkroom.tertiary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 68), spacing: 6)], alignment: .leading, spacing: 2) {
                    ForEach(channels, id: \.self) { c in
                        HStack(spacing: 3) {
                            Circle().fill(channelColor(b.channels[c])).frame(width: 5, height: 5)
                            Text(verbatim: Fmt.grouped(profile.values[c][i])).foregroundStyle(Darkroom.text)
                        }
                    }
                }
            }
            .font(.system(size: 10, design: .monospaced))
        } else {
            Text("Hover strip or plot to inspect raw uint16 values · drag or click 2 points")
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.tertiary)
        }
    }
}

// MARK: - Inspector toggles (scale bar · split grid · ruler · crop/ROI)

struct OverlayToggleButtons: View {
    let model: AppModel
    var allowWorkbenchTools = true
    var collapseManagersToPopover = false
    var compactToolsLabel = false
    @ViewState private var showToolsPopover = false

    private var anyManagerActive: Bool {
        model.showROIManager || model.showMaskManager || model.showSpotManager || model.showSpotiflowOverlay || model.showAnalysisStudio
    }

    private var totalManagerItems: Int {
        model.managedROIs.count + model.maskLayers.count + model.allSpotiflowRuns.count
    }

    var body: some View {
        let barWidthPt = model.viewportPixelSize.width / max(model.backingScale, CGFloat(0.5))
        let showCoreLabels = allowWorkbenchTools && !collapseManagersToPopover && barWidthPt >= CGFloat(960)
        let gridActive = model.splitGrid
        let rulerActive = model.rulerMode || model.ruler != nil
        let cropActive = model.spotROIMode || model.spotROIRect != nil

        HStack(spacing: 6) {
            DarkroomControlCluster {
                Button {
                    if model.canShowScaleBar {
                        model.toggleScaleBar()
                    } else if model.bundle != nil {
                        model.openCalibrationPopover()
                    }
                } label: {
                    Text("µm").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showScaleBar && model.canShowScaleBar, ghost: !(model.showScaleBar && model.canShowScaleBar)))
                .disabled(model.bundle == nil)
                .help(model.canShowScaleBar ? "Calibrated scale bar (B)" : "No pixel size in metadata — click to Set Scale…")
                Button { model.toggleSplitGrid() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2")
                        if showCoreLabels {
                            Text("Grid").font(.system(size: 10.5, weight: gridActive ? .semibold : .medium))
                        }
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: gridActive, ghost: !gridActive))
                .disabled(!model.canSplitGrid)
                .help("Split channel grid: every channel + composite, synchronized (G)")
                Button { model.toggleRulerMode() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "ruler")
                        if showCoreLabels {
                            Text("Ruler").font(.system(size: 10.5, weight: rulerActive ? .semibold : .medium))
                        }
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: rulerActive, ghost: !rulerActive))
                .disabled(model.bundle == nil || model.splitGrid)
                .help("Ruler & 1D/2D line profile: drag or click 2 points · click again or Esc to clear (R)")
            }
            if allowWorkbenchTools {
                DarkroomControlCluster {
                    Button { model.toggleSpotROIMode(autoOpenInvestigator: false) } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "crop")
                            if showCoreLabels {
                                Text("Crop").font(.system(size: 10.5, weight: cropActive ? .semibold : .medium))
                            }
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: cropActive, ghost: !cropActive))
                    .disabled(model.bundle == nil)
                    .help("Crop / ROI box (X)")

                    if collapseManagersToPopover {
                        Button {
                            showToolsPopover.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "square.stack.3d.up")
                                if !compactToolsLabel {
                                    Text("Analyze")
                                }
                                if totalManagerItems > 0 {
                                    Text(verbatim: "\(totalManagerItems)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(anyManagerActive ? Darkroom.secondary : Darkroom.tertiary)
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: anyManagerActive || showToolsPopover, ghost: !(anyManagerActive || showToolsPopover)))
                        .disabled(model.bundle == nil)
                        .help("ROIs, Masks, Spots & Analysis Studio")
                        .popover(isPresented: $showToolsPopover, arrowEdge: .top) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Workbench Managers")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .padding(.bottom, 1)
                                Button { showToolsPopover = false; model.toggleROIManager() } label: {
                                    HStack {
                                        Label("ROI Manager", systemImage: "selection.pin.in.out")
                                        Spacer(minLength: 8)
                                        if !model.managedROIs.isEmpty {
                                            Text(verbatim: "\(model.managedROIs.count)").font(.system(size: 10, design: .monospaced))
                                        }
                                        Text("⇧⌘R").font(.system(size: 11)).foregroundStyle(model.showROIManager ? Darkroom.secondary : Darkroom.tertiary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showROIManager, fill: true, ghost: !model.showROIManager))

                                Button { showToolsPopover = false; model.toggleMaskManager() } label: {
                                    HStack {
                                        Label("Masks Manager", systemImage: "circle.hexagongrid")
                                        Spacer(minLength: 8)
                                        if !model.maskLayers.isEmpty {
                                            Text(verbatim: "\(model.maskLayers.count)").font(.system(size: 10, design: .monospaced))
                                        }
                                        Text("⇧⌘M").font(.system(size: 11)).foregroundStyle(model.showMaskManager ? Darkroom.secondary : Darkroom.tertiary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMaskManager, fill: true, ghost: !model.showMaskManager))

                                Button { showToolsPopover = false; model.toggleSpotManager() } label: {
                                    HStack {
                                        Label("Spots", systemImage: "dot.scope")
                                        Spacer(minLength: 8)
                                        if !model.allSpotiflowRuns.isEmpty {
                                            Text(verbatim: "\(model.allSpotiflowRuns.count)").font(.system(size: 10, design: .monospaced))
                                        }
                                        Text("⇧⌘O").font(.system(size: 11)).foregroundStyle((model.showSpotManager || model.showSpotiflowOverlay) ? Darkroom.secondary : Darkroom.tertiary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager || model.showSpotiflowOverlay, fill: true, ghost: !(model.showSpotManager || model.showSpotiflowOverlay)))
                                .disabled(model.bundle?.isLabelMask == true)

                                Button { showToolsPopover = false; model.toggleAnalysisStudio() } label: {
                                    HStack {
                                        Label("Analysis Studio", systemImage: "waveform.path.ecg")
                                        Spacer(minLength: 8)
                                        Text("⇧⌘T").font(.system(size: 11)).foregroundStyle(model.showAnalysisStudio ? Darkroom.secondary : Darkroom.tertiary)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showAnalysisStudio, fill: true, ghost: !model.showAnalysisStudio))
                                .disabled(model.bundle?.isLabelMask == true)
                            }
                            .padding(9)
                            .frame(width: 224)
                            .background(Darkroom.card)
                        }
                    } else {
                        Button { model.toggleROIManager() } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "selection.pin.in.out")
                                if !model.managedROIs.isEmpty {
                                    Text(verbatim: "\(model.managedROIs.count)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showROIManager, ghost: !model.showROIManager))
                        .disabled(model.bundle == nil)
                        .help("Toggle ROI Manager (⇧⌘R)")

                        Button { model.toggleMaskManager() } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "circle.hexagongrid")
                                if !model.maskLayers.isEmpty {
                                    Text(verbatim: "\(model.maskLayers.count)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMaskManager, ghost: !model.showMaskManager))
                        .disabled(model.bundle == nil)
                        .help("Toggle Masks & Cellpose Manager (⇧⌘M)")

                        Button { model.toggleSpotManager() } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "dot.scope")
                                if !model.allSpotiflowRuns.isEmpty {
                                    Text(verbatim: "\(model.allSpotiflowRuns.count)")
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                }
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager || model.showSpotiflowOverlay, ghost: !(model.showSpotManager || model.showSpotiflowOverlay)))
                        .disabled(model.bundle == nil || model.bundle?.isLabelMask == true)
                        .help("Spots — Layers, Detection, PSF & Overlap (⇧⌘O)")

                        Button { model.toggleAnalysisStudio() } label: {
                            Image(systemName: "waveform.path.ecg")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showAnalysisStudio, ghost: !model.showAnalysisStudio))
                        .disabled(model.bundle == nil || model.bundle?.isLabelMask == true)
                        .help("Toggle Analysis Studio — GPU Threshold & 2D Colocalization (⇧⌘T)")
                    }
                }
            }
        }
    }
}

// MARK: - Managed Multi-ROI Overlay & Live 9×9 Raw Pixel Matrix Inspector

struct ManagedROIsCanvasOverlay: View {
    let model: AppModel

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        let hoveredTileIdx = model.hoveredGridTileIndex
        Canvas { ctx, _ in
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            for (tileIdx, tile) in tiles.enumerated() {
                let showTileNamePills = (tile.channelIndex == -1 || tiles.count == 1 || hoveredTileIdx == tileIdx)
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                func pt(_ p: CGPoint) -> CGPoint { CGPoint(x: ox + p.x * pxScale, y: oy + p.y * pxScale) }
                func rect(_ r: CGRect) -> CGRect {
                    CGRect(x: ox + r.minX * pxScale, y: oy + r.minY * pxScale,
                           width: r.width * pxScale, height: r.height * pxScale)
                }

                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))

                    // Committed ROIs — high-contrast dual halo + pill label backdrop + 8 interactive resize handles!
                    if model.showManagedROIs {
                        let selSet = model.effectiveSelectedROIIDs
                        let primaryROIID = model.selectedROIID ?? (selSet.count == 1 ? selSet.first : nil)
                        let manyROIs = model.managedROIs.count > 25
                        let ultraManyROIs = model.managedROIs.count > 80
                        for roi in model.managedROIs where roi.isVisible {
                            let isSel = selSet.contains(roi.id)
                            let isPrimary = (roi.id == primaryROIID)
                            let isHover = (roi.id == model.hoveredROIID)
                            let bgSlate = Color(red: 0.58, green: 0.65, blue: 0.75)
                            let rComp = Double((roi.strokeColorARGB >> 16) & 0xFF) / 255.0
                            let gComp = Double((roi.strokeColorARGB >> 8) & 0xFF) / 255.0
                            let bComp = Double(roi.strokeColorARGB & 0xFF) / 255.0
                            let baseCol = Color(red: rComp, green: gComp, blue: bComp)
                            let col = roi.isBackground ? bgSlate : baseCol
                            let lw: CGFloat = isPrimary ? 2.6 : (isSel || isHover ? 2.2 : 1.6)
                            let fillAlpha: Double = isPrimary ? 0.16 : (isHover ? 0.14 : (isSel ? 0.11 : 0.05))
                            let drawHalo = !ultraManyROIs || isSel || isHover
                            let strokeStyle = roi.isBackground
                                ? StrokeStyle(lineWidth: lw, lineCap: .round, dash: [6, 4])
                                : StrokeStyle(lineWidth: lw)

                            if roi.isCellCounter {
                                let pts = roi.points
                                let luminance = 0.299 * rComp + 0.587 * gComp + 0.114 * bComp
                                let labelColor: Color = luminance > 0.58 ? Color.black.opacity(0.92) : Color.white
                                for (ptIdx, rawP) in pts.enumerated() {
                                    let p = pt(rawP)
                                    let numberText = "\(ptIdx + 1)"
                                    let radius: CGFloat = numberText.count >= 3 ? 9.5 : 8.0
                                    let pinRect = CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2.0, height: radius * 2.0)
                                    let pinPath = Path(ellipseIn: pinRect)
                                    layerCtx.stroke(pinPath, with: .color(.black.opacity(0.88)), lineWidth: 2.8)
                                    layerCtx.fill(pinPath, with: .color(baseCol))
                                    if isSel || isPrimary {
                                        layerCtx.stroke(pinPath, with: .color(.white.opacity(0.90)), lineWidth: 1.2)
                                    }
                                    let resolvedNum = layerCtx.resolve(
                                        Text(verbatim: numberText)
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(labelColor)
                                    )
                                    layerCtx.draw(resolvedNum, at: p, anchor: .center)
                                }
                                continue
                            }

                            switch roi.type {
                            case .rect:
                                let vr = rect(roi.bounds)
                                layerCtx.fill(Path(vr), with: .color(col.opacity(fillAlpha)))
                                if drawHalo { layerCtx.stroke(Path(vr), with: .color(.black.opacity(0.82)), lineWidth: lw + 2.0) }
                                layerCtx.stroke(Path(vr), with: .color(col), style: strokeStyle)
                            case .oval:
                                let vr = rect(roi.bounds)
                                layerCtx.fill(Path(ellipseIn: vr), with: .color(col.opacity(fillAlpha)))
                                if drawHalo { layerCtx.stroke(Path(ellipseIn: vr), with: .color(.black.opacity(0.82)), lineWidth: lw + 2.0) }
                                layerCtx.stroke(Path(ellipseIn: vr), with: .color(col), style: strokeStyle)
                            case .polygon, .freehand, .traced:
                                if roi.points.count >= 2 {
                                    var path = Path()
                                    path.move(to: pt(roi.points[0]))
                                    for p in roi.points.dropFirst() { path.addLine(to: pt(p)) }
                                    path.closeSubpath()
                                    layerCtx.fill(path, with: .color(col.opacity(fillAlpha)))
                                    if drawHalo { layerCtx.stroke(path, with: .color(.black.opacity(0.82)), lineWidth: lw + 2.0) }
                                    layerCtx.stroke(path, with: .color(col), style: strokeStyle)
                                }
                            case .line:
                                let a = pt(roi.lineStart ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY))
                                let b = pt(roi.lineEnd ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY))
                                var path = Path(); path.move(to: a); path.addLine(to: b)
                                if drawHalo { layerCtx.stroke(path, with: .color(.black.opacity(0.82)), lineWidth: lw + 2.0) }
                                layerCtx.stroke(path, with: .color(col), style: strokeStyle)
                            case .polyline, .freeline, .angle:
                                if roi.points.count >= 2 {
                                    var path = Path()
                                    path.move(to: pt(roi.points[0]))
                                    for p in roi.points.dropFirst() { path.addLine(to: pt(p)) }
                                    if drawHalo { layerCtx.stroke(path, with: .color(.black.opacity(0.82)), lineWidth: lw + 2.0) }
                                    layerCtx.stroke(path, with: .color(col), style: strokeStyle)
                                }
                            case .point:
                                let pts = roi.points.isEmpty ? [CGPoint(x: roi.bounds.midX, y: roi.bounds.midY)] : roi.points
                                for rawP in pts {
                                    let p = pt(rawP)
                                    let dot = CGRect(x: p.x - 4.5, y: p.y - 4.5, width: 9, height: 9)
                                    layerCtx.fill(Path(ellipseIn: dot), with: .color(col))
                                    layerCtx.stroke(Path(ellipseIn: dot), with: .color(.black), lineWidth: 1.4)
                                }
                            case .noRoi:
                                break
                            }
                            if showTileNamePills && (!manyROIs || isSel || isHover || roi.isBackground) {
                                let labelString = roi.isBackground ? "BG · \(roi.name)" : roi.name
                                let resolved = layerCtx.resolve(
                                    Text(verbatim: labelString)
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .foregroundStyle(isPrimary ? Color.white : col)
                                )
                                let sz = resolved.measure(in: CGSize(width: 220, height: 20))
                                let pillRect = AppModel.roiNamePillRect(
                                    for: roi,
                                    pillSize: CGSize(width: sz.width + 8.0, height: sz.height + 3.0),
                                    ox: ox, oy: oy, pxScale: pxScale, tileRectPt: tileRectPt
                                )
                                let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
                                layerCtx.fill(pillPath, with: .color(roi.isBackground ? Darkroom.card.opacity(0.92) : Color.black.opacity(0.80)))
                                layerCtx.stroke(pillPath, with: .color(col.opacity(isPrimary ? 0.9 : 0.65)), lineWidth: 0.9)
                                layerCtx.draw(resolved, at: CGPoint(x: pillRect.minX + 4, y: pillRect.minY + 1.5), anchor: .topLeading)
                            }
                            if isPrimary && (roi.type == .rect || roi.type == .oval) {
                                let vr = rect(roi.bounds)
                                let cornerHandles = [
                                    CGPoint(x: vr.minX, y: vr.minY), CGPoint(x: vr.maxX, y: vr.minY),
                                    CGPoint(x: vr.minX, y: vr.maxY), CGPoint(x: vr.maxX, y: vr.maxY),
                                ]
                                for c in cornerHandles {
                                    let hr = CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)
                                    layerCtx.fill(Path(hr), with: .color(.white))
                                    layerCtx.stroke(Path(hr), with: .color(col), lineWidth: 1.6)
                                }
                                if vr.width >= 26 && vr.height >= 26 {
                                    let edgeHandles = [
                                        CGPoint(x: vr.midX, y: vr.minY), CGPoint(x: vr.midX, y: vr.maxY),
                                        CGPoint(x: vr.minX, y: vr.midY), CGPoint(x: vr.maxX, y: vr.midY),
                                    ]
                                    for e in edgeHandles {
                                        let hr = CGRect(x: e.x - 3, y: e.y - 3, width: 6, height: 6)
                                        layerCtx.fill(Path(ellipseIn: hr), with: .color(.white.opacity(0.95)))
                                        layerCtx.stroke(Path(ellipseIn: hr), with: .color(col), lineWidth: 1.4)
                                    }
                                }
                            } else if isPrimary && roi.type == .line {
                                let a = pt(roi.lineStart ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY))
                                let b = pt(roi.lineEnd ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY))
                                for ep in [a, b] {
                                    let hr = CGRect(x: ep.x - 4.5, y: ep.y - 4.5, width: 9, height: 9)
                                    layerCtx.stroke(Path(ellipseIn: hr), with: .color(.black.opacity(0.8)), lineWidth: 3.2)
                                    layerCtx.fill(Path(ellipseIn: hr), with: .color(.white))
                                    layerCtx.stroke(Path(ellipseIn: hr), with: .color(col), lineWidth: 1.8)
                                }
                            }
                        }
                    }

                    // Active live drawing preview
                    let cyan = Color(hex: 0x56B4D3)
                    if let a = model.activeROIDragStart, let b = model.activeROIDragCurrent {
                        let r = CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
                        if model.roiDrawTool == .rectangle {
                            layerCtx.stroke(Path(rect(r)), with: .color(cyan), style: StrokeStyle(lineWidth: 1.8, dash: [5, 3]))
                        } else if model.roiDrawTool == .oval {
                            layerCtx.stroke(Path(ellipseIn: rect(r)), with: .color(cyan), style: StrokeStyle(lineWidth: 1.8, dash: [5, 3]))
                        } else if model.roiDrawTool == .line {
                            var p = Path(); p.move(to: pt(a)); p.addLine(to: pt(b))
                            layerCtx.stroke(p, with: .color(cyan), style: StrokeStyle(lineWidth: 1.8, dash: [5, 3]))
                        }
                    }
                    if !model.activePolygonPoints.isEmpty {
                        let firstVP = pt(model.activePolygonPoints[0])
                        let cursorVP: CGPoint? = model.cursor.map { pt(CGPoint(x: Double($0.x) + 0.5, y: Double($0.y) + 0.5)) }
                        let canClose = model.activePolygonPoints.count >= 3
                        let hoveringClose = canClose && (cursorVP.map { hypot($0.x - firstVP.x, $0.y - firstVP.y) <= 12.0 } ?? false)

                        var path = Path()
                        path.move(to: firstVP)
                        for p in model.activePolygonPoints.dropFirst() { path.addLine(to: pt(p)) }
                        layerCtx.stroke(path, with: .color(cyan), lineWidth: 1.8)
                        if let last = model.activePolygonPoints.last, let curVP = cursorVP {
                            var rubber = Path()
                            rubber.move(to: pt(last))
                            rubber.addLine(to: hoveringClose ? firstVP : curVP)
                            layerCtx.stroke(
                                rubber,
                                with: .color(hoveringClose ? WorkbenchPalette.emerald : cyan.opacity(0.75)),
                                style: StrokeStyle(lineWidth: hoveringClose ? 1.8 : 1.3, dash: hoveringClose ? [] : [5, 3])
                            )
                        }
                        if canClose {
                            let haloR: CGFloat = hoveringClose ? 12.0 : 8.5
                            let haloRect = CGRect(x: firstVP.x - haloR, y: firstVP.y - haloR, width: haloR * 2, height: haloR * 2)
                            let targetColor = hoveringClose ? WorkbenchPalette.emerald : cyan
                            layerCtx.fill(Path(ellipseIn: haloRect), with: .color(targetColor.opacity(hoveringClose ? 0.28 : 0.16)))
                            layerCtx.stroke(Path(ellipseIn: haloRect), with: .color(targetColor.opacity(hoveringClose ? 0.95 : 0.72)), lineWidth: hoveringClose ? 1.8 : 1.2)
                        }
                        for (idx, p) in model.activePolygonPoints.enumerated() {
                            let vp = pt(p)
                            let r: CGFloat = (idx == 0 && canClose) ? 4.0 : 3.0
                            layerCtx.fill(Path(ellipseIn: CGRect(x: vp.x - r, y: vp.y - r, width: r * 2, height: r * 2)),
                                          with: .color((idx == 0 && canClose) ? .white : cyan))
                            if idx == 0 && canClose {
                                layerCtx.stroke(Path(ellipseIn: CGRect(x: vp.x - r, y: vp.y - r, width: r * 2, height: r * 2)),
                                                with: .color(hoveringClose ? WorkbenchPalette.emerald : cyan), lineWidth: 1.4)
                            }
                        }
                    }
                    if !model.activeMultiPoints.isEmpty {
                        for p in model.activeMultiPoints {
                            let vp = pt(p)
                            layerCtx.fill(Path(ellipseIn: CGRect(x: vp.x - 3.5, y: vp.y - 3.5, width: 7, height: 7)), with: .color(cyan))
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// Fast cached centroid lookup for classified segmented mask cells (keyed by layer ID & mask version token).
@MainActor
private enum MaskClassCentroidCache {
    struct Key: Equatable {
        let layerID: UUID
        let versionToken: Int
        let width: Int
        let height: Int
        let classCount: Int
        let statsObjectCount: Int
    }

    struct Entry {
        let cellID: UInt32
        let classIndex: Int
        let centroid: CGPoint
    }

    private static var lastKey: Key?
    private static var lastEntries: [Entry] = []

    static func entries(for model: AppModel, layer: SegmentationMaskLayer) -> [Entry] {
        let activeClasses = layer.cellClasses.filter {
            !layer.excludedCellIDs.contains($0.key) && (1...8).contains($0.value)
        }
        guard !activeClasses.isEmpty else { return [] }
        let w = layer.plane.width
        let h = layer.plane.height
        let matchingStats: MaskStatsSummary? = {
            guard let stats = model.lastMaskStats,
                  stats.layerName == layer.name,
                  stats.scopeLabel == "Full Image" else { return nil }
            return stats
        }()
        let key = Key(
            layerID: layer.id,
            versionToken: model.maskLayerVersionToken,
            width: w,
            height: h,
            classCount: activeClasses.count,
            statsObjectCount: matchingStats?.objects.count ?? -1
        )
        if lastKey == key {
            return lastEntries
        }

        var result: [Entry] = []
        result.reserveCapacity(activeClasses.count)

        if let stats = matchingStats {
            var remaining = activeClasses
            for obj in stats.objects {
                if let cls = remaining.removeValue(forKey: obj.id) {
                    result.append(Entry(
                        cellID: obj.id,
                        classIndex: cls,
                        centroid: CGPoint(x: obj.centroidX, y: obj.centroidY)
                    ))
                    if remaining.isEmpty { break }
                }
            }
            if remaining.isEmpty {
                lastKey = key
                lastEntries = result
                return result
            }
            result.removeAll(keepingCapacity: true)
        }

        var minX: [UInt32: Int] = [:]
        var maxX: [UInt32: Int] = [:]
        var minY: [UInt32: Int] = [:]
        var maxY: [UInt32: Int] = [:]
        minX.reserveCapacity(activeClasses.count)
        maxX.reserveCapacity(activeClasses.count)
        minY.reserveCapacity(activeClasses.count)
        maxY.reserveCapacity(activeClasses.count)

        let maxTargetID = activeClasses.keys.max() ?? 0
        let useFlatLUT = maxTargetID <= 262_144
        var targetMask = [UInt8](repeating: 0, count: useFlatLUT ? (Int(maxTargetID) + 1) : 1)
        if useFlatLUT {
            for cid in activeClasses.keys {
                targetMask[Int(cid)] = 1
            }
        }

        if let eff32 = model.effectiveMask32Plane(for: layer), eff32.labels.count >= w * h {
            eff32.labels.withUnsafeBufferPointer { buf in
                targetMask.withUnsafeBufferPointer { lutBuf in
                    guard let ptr = buf.baseAddress, let lut = lutBuf.baseAddress else { return }
                    for y in 0..<h {
                        let row = y * w
                        for x in 0..<w {
                            let id = ptr[row + x]
                            guard id > 0 else { continue }
                            if useFlatLUT {
                                guard id <= maxTargetID, lut[Int(id)] != 0 else { continue }
                            } else if activeClasses[id] == nil {
                                continue
                            }
                            if let curMinX = minX[id] {
                                if x < curMinX { minX[id] = x }
                                if x > (maxX[id] ?? x) { maxX[id] = x }
                                if y < (minY[id] ?? y) { minY[id] = y }
                                if y > (maxY[id] ?? y) { maxY[id] = y }
                            } else {
                                minX[id] = x; maxX[id] = x; minY[id] = y; maxY[id] = y
                            }
                        }
                    }
                }
            }
        } else {
            let eff16 = model.cachedEffectiveMask16Plane(for: layer)
            if eff16.pixels.count >= w * h {
                eff16.pixels.withUnsafeBufferPointer { buf in
                    targetMask.withUnsafeBufferPointer { lutBuf in
                        guard let ptr = buf.baseAddress, let lut = lutBuf.baseAddress else { return }
                        for y in 0..<h {
                            let row = y * w
                            for x in 0..<w {
                                let raw = ptr[row + x]
                                guard raw > 0 else { continue }
                                let id = UInt32(raw)
                                if useFlatLUT {
                                    guard id <= maxTargetID, lut[Int(id)] != 0 else { continue }
                                } else if activeClasses[id] == nil {
                                    continue
                                }
                                if let curMinX = minX[id] {
                                    if x < curMinX { minX[id] = x }
                                    if x > (maxX[id] ?? x) { maxX[id] = x }
                                    if y < (minY[id] ?? y) { minY[id] = y }
                                    if y > (maxY[id] ?? y) { maxY[id] = y }
                                } else {
                                    minX[id] = x; maxX[id] = x; minY[id] = y; maxY[id] = y
                                }
                            }
                        }
                    }
                }
            }
        }

        for (cid, cls) in activeClasses.sorted(by: { $0.key < $1.key }) {
            guard let x0 = minX[cid], let x1 = maxX[cid], let y0 = minY[cid], let y1 = maxY[cid] else { continue }
            let cx = CGFloat(x0 + x1) * 0.5 + 0.5
            let cy = CGFloat(y0 + y1) * 0.5 + 0.5
            result.append(Entry(cellID: cid, classIndex: cls, centroid: CGPoint(x: cx, y: cy)))
        }

        lastKey = key
        lastEntries = result
        return result
    }
}

/// Lightweight canvas badge overlay showing class numbers (`1`–`8`) at classified segmented cell centroids.
private struct ClassifiedMaskCellsBadgeOverlay: View {
    let model: AppModel
    let layer: SegmentationMaskLayer

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        let entries = MaskClassCentroidCache.entries(for: model, layer: layer)
        let predictedCount = model.predictedCellCountOnActiveLayer
        let predictedIDs: Set<UInt32> = predictedCount > 0
            ? Set(entries.compactMap { model.isPredictedCellClass($0.cellID) ? $0.cellID : nil })
            : []
        Canvas { ctx, _ in
            guard !entries.isEmpty else { return }
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            let radius: CGFloat = 7.5

            var classColors: [Color] = Array(repeating: .clear, count: 9)
            var resolvedDigits: [GraphicsContext.ResolvedText?] = Array(repeating: nil, count: 9)
            var resolvedPredictedDigits: [GraphicsContext.ResolvedText?] = Array(repeating: nil, count: 9)
            for cls in 1...8 {
                let argb = CellCounterClassSummary.defaultColorARGB(forClass: cls)
                let rComp = Double((argb >> 16) & 0xFF) / 255.0
                let gComp = Double((argb >> 8) & 0xFF) / 255.0
                let bComp = Double(argb & 0xFF) / 255.0
                classColors[cls] = Color(red: rComp, green: gComp, blue: bComp)
                let luminance = 0.299 * rComp + 0.587 * gComp + 0.114 * bComp
                let fg: Color = luminance > 0.58 ? Color.black.opacity(0.92) : Color.white
                resolvedDigits[cls] = ctx.resolve(
                    Text(verbatim: "\(cls)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(fg)
                )
                resolvedPredictedDigits[cls] = ctx.resolve(
                    Text(verbatim: "\(cls)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.90))
                )
            }

            let predictedCenterFill = Color(red: 0.08, green: 0.08, blue: 0.10, opacity: 0.85)

            for tile in tiles {
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                let cullRect = tileRectPt.insetBy(dx: -14, dy: -14)
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))
                    for entry in entries {
                        let px = ox + entry.centroid.x * pxScale
                        let py = oy + entry.centroid.y * pxScale
                        let pt = CGPoint(x: px, y: py)
                        guard cullRect.contains(pt) else { continue }
                        let badgeRect = CGRect(
                            x: px - radius, y: py - radius,
                            width: radius * 2.0, height: radius * 2.0
                        )
                        let badgePath = Path(ellipseIn: badgeRect)
                        if predictedIDs.contains(entry.cellID) {
                            layerCtx.stroke(badgePath, with: .color(.black.opacity(0.82)), lineWidth: 3.4)
                            layerCtx.fill(badgePath, with: .color(predictedCenterFill))
                            layerCtx.stroke(badgePath, with: .color(classColors[entry.classIndex].opacity(0.85)), lineWidth: 2.0)
                            if let digit = resolvedPredictedDigits[entry.classIndex] {
                                layerCtx.draw(digit, at: pt, anchor: .center)
                            }
                        } else {
                            layerCtx.stroke(badgePath, with: .color(.black.opacity(0.86)), lineWidth: 2.4)
                            layerCtx.fill(badgePath, with: .color(classColors[entry.classIndex]))
                            layerCtx.stroke(badgePath, with: .color(.white.opacity(0.32)), lineWidth: 0.7)
                            if let digit = resolvedDigits[entry.classIndex] {
                                layerCtx.draw(digit, at: pt, anchor: .center)
                            }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// Bottom-center floating Multi-Class Cell Counter HUD with Masks|Points switcher, class pills 1–8, live `%`, Undo, TSV, and Done.
private struct CellCounterCanvasHUD: View {
    let model: AppModel
    var maxWidth: CGFloat = 760

    private func argbColor(_ argb: UInt32) -> Color {
        Color(
            red: Double((argb >> 16) & 0xFF) / 255.0,
            green: Double((argb >> 8) & 0xFF) / 255.0,
            blue: Double(argb & 0xFF) / 255.0
        )
    }

    var body: some View {
        let summaries = model.activeCellCounterSummaries
        let byClass = Dictionary(uniqueKeysWithValues: summaries.map { ($0.classIndex, $0) })
        let total = summaries.reduce(0) { $0 + $1.count }
        let activeMaskTotal = model.activeMaskLayer?.activeObjectCount ?? 0
        let extraClasses = Set(summaries.map(\.classIndex))
            .union(model.activeCounterClass > 4 ? [model.activeCounterClass] : [])
            .filter { $0 > 4 }
            .sorted()
        let displayedClasses = [1, 2, 3, 4] + extraClasses
        let activeCount = byClass[model.activeCounterClass]?.count ?? 0
        let isMaskTarget = (model.cellCounterTarget == .masks)
        let canUndo = isMaskTarget
            ? model.canUndoCellCounterMaskAction
            : (activeCount > 0)
        let totalLabel = isMaskTarget ? "Σ \(total)/\(activeMaskTotal)" : "Σ \(total)"

        let row = HStack(spacing: 5) {
            DarkroomSegmentedSwitch(
                options: [(CellCounterTarget.masks, "Masks"), (CellCounterTarget.points, "Points")],
                selection: model.cellCounterTarget,
                compact: true,
                helpText: model.canClassifyMaskCells
                    ? "Classify segmented Cell Masks or place freehand Points"
                    : "Load or generate a segmentation mask to classify Cell Masks"
            ) { target in
                model.setCellCounterTarget(target)
            }
            .fixedSize()

            Divider().frame(height: 14).overlay(Darkroom.hairlineStrong)

            ForEach(displayedClasses, id: \.self) { cls in
                let isActive = (model.activeCounterClass == cls)
                let col = argbColor(CellCounterClassSummary.defaultColorARGB(forClass: cls))
                let name = model.counterClassName(for: cls)
                let count = byClass[cls]?.count ?? 0
                let pctText: String = {
                    guard total > 0 else { return "" }
                    let pct = Double(count) / Double(total) * 100.0
                    return String(format: " (%.1f%%)", pct)
                }()

                Button {
                    model.setActiveCounterClass(cls)
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(col)
                            .frame(width: 7, height: 7)
                        Text(verbatim: "\(cls) \(name) · \(count)\(pctText)")
                            .font(.system(size: 10.5, weight: isActive ? .semibold : .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(isActive ? Color.white.opacity(0.96) : Darkroom.secondary)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .fill(isActive ? Color.white.opacity(0.16) : Color.white.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .strokeBorder(isActive ? col.opacity(0.75) : Color.clear, lineWidth: 0.9)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
                .help("Select Counter Class \(cls): \(name) (key \(cls))")
            }

            Divider().frame(height: 14).overlay(Darkroom.hairlineStrong)

            Text(verbatim: totalLabel)
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .fixedSize()

            if isMaskTarget && (model.manualCellLabelCountOnActiveLayer >= 2 || model.predictedCellCountOnActiveLayer > 0) {
                let canPredict = model.canRunCellPhenotypePrediction
                let isPredicting = model.isRunningPhenotypePrediction
                Divider().frame(height: 14).overlay(Darkroom.hairlineStrong)

                Button {
                    model.predictCellPhenotypes()
                } label: {
                    if isPredicting {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.72)
                                .frame(width: 10, height: 10)
                            Text("Predict")
                        }
                    } else {
                        Label("Predict", systemImage: "cpu")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: canPredict && !isPredicting))
                .disabled(!canPredict || isPredicting)
                .fixedSize()
                .help(model.cellPhenotypeTrainingHint)

                if model.predictedCellCountOnActiveLayer > 0 {
                    Button {
                        model.jumpToNextUncertainCell()
                    } label: {
                        Label("Uncertain", systemImage: "scope")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                    .fixedSize()
                    .help("Jump to the most ambiguous predicted cell to verify or relabel it")

                    let manualCount = model.manualCellLabelCountOnActiveLayer
                    Button {
                        model.clearPredictedCellClasses()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .help("Clear predicted classes (keeps your \(manualCount) manual training label\(manualCount == 1 ? "" : "s"))")
                }
            }

            Button {
                model.removeLastCellCounterPoint()
            } label: {
                Label("Undo", systemImage: "arrow.uturn.backward")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .disabled(!canUndo)
            .fixedSize()
            .help(isMaskTarget
                ? "Undo last classified cell (⌫)"
                : "Remove last point from Class \(model.activeCounterClass) (⌫)")

            Button {
                let tsv = ImageJROI.formatCellCounterTSV(summaries: summaries)
                let unit = isMaskTarget ? "cells" : "marks"
                ClipboardAndSaveHelper.copyText(
                    tsv,
                    status: "Copied cell counter summary (\(total) \(unit), TSV)",
                    model: model
                )
            } label: {
                Label("Copy TSV", systemImage: "tablecells")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            .disabled(total == 0)
            .fixedSize()
            .help("Copy cell counter summary counts & percentages (TSV)")

            Button("Done") {
                model.setCellCounterMode(false)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Exit Multi-Class Cell Counter mode (Esc)")
        }

        ViewThatFits(in: .horizontal) {
            row
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .canvasHUDShell(cornerRadius: 10)

            ScrollView(.horizontal, showsIndicators: false) {
                row
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
            }
            .frame(maxWidth: max(260, maxWidth))
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .canvasHUDShell(cornerRadius: 10)
        }
    }
}

/// Isolates live `model.cursor` observation out of `CanvasOverlays.body` so 120 Hz pointer motion never invalidates sibling overlays.
private struct PixelMatrixCanvasHighlightHost: View {
    let model: AppModel

    var body: some View {
        if let targetCoord = model.pinnedPixelMatrixCoord ?? model.cursor {
            PixelMatrixCanvasHighlight(model: model, centerCoord: targetCoord, isPinned: model.pinnedPixelMatrixCoord != nil)
        }
    }
}

/// Isolates live `model.cursor` and `model.remoteSyncedCursor` observation out of `CanvasOverlays.body`.
private struct SyncedCursorCrosshairHost: View {
    let model: AppModel

    var body: some View {
        if model.cursor == nil, let remote = model.remoteSyncedCursor {
            let sz = model.spotOverlayImageSize
            if remote.x >= 0, remote.y >= 0, CGFloat(remote.x) < sz.width, CGFloat(remote.y) < sz.height {
                SyncedCursorCrosshairOverlay(model: model, coord: remote)
            }
        }
    }
}

/// Crisp 18-pt synced remote cursor reticle rendered in sibling windows when Window Sync is enabled.
struct SyncedCursorCrosshairOverlay: View {
    let model: AppModel
    let coord: PixelCoord

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        Canvas { ctx, _ in
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            let reticleColor = Darkroom.amber
            for tile in tiles {
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                let cx = ox + (CGFloat(coord.x) + 0.5) * pxScale
                let cy = oy + (CGFloat(coord.y) + 0.5) * pxScale
                guard tileRectPt.insetBy(dx: -12, dy: -12).contains(CGPoint(x: cx, y: cy)) else { continue }
                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(tileRectPt))
                    var ticks = Path()
                    ticks.move(to: CGPoint(x: cx - 9, y: cy)); ticks.addLine(to: CGPoint(x: cx - 3.5, y: cy))
                    ticks.move(to: CGPoint(x: cx + 3.5, y: cy)); ticks.addLine(to: CGPoint(x: cx + 9, y: cy))
                    ticks.move(to: CGPoint(x: cx, y: cy - 9)); ticks.addLine(to: CGPoint(x: cx, y: cy - 3.5))
                    ticks.move(to: CGPoint(x: cx, y: cy + 3.5)); ticks.addLine(to: CGPoint(x: cx, y: cy + 9))
                    layerCtx.stroke(ticks, with: .color(.black.opacity(0.75)), style: StrokeStyle(lineWidth: 2.6, lineCap: .round))
                    layerCtx.stroke(ticks, with: .color(reticleColor.opacity(0.92)), style: StrokeStyle(lineWidth: 1.15, lineCap: .round))

                    let dotRect = CGRect(x: cx - 1.5, y: cy - 1.5, width: 3, height: 3)
                    layerCtx.fill(Path(ellipseIn: dotRect), with: .color(Color.white.opacity(0.88)))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// Crisp on-image highlight of the exact 9×9 neighborhood box & chosen center pixel!
struct PixelMatrixCanvasHighlight: View {
    let model: AppModel
    let centerCoord: PixelCoord
    let isPinned: Bool

    var body: some View {
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        let showingPartner: Bool = isPinned
            ? (model.pinnedPixelMatrixIsPartner && model.compareBundle != nil)
            : (model.hoveredCursorIsPartner && model.compareBundle != nil && model.hoveredPartnerImagePoint != nil)
        let showingRawWipe: Bool = isPinned
            ? (model.pinnedPixelMatrixIsRawWipe && !showingPartner)
            : (model.hoveredCursorIsPartner && model.compareBundle == nil && model.compareSource == .rawSibling)
        let partnerIs1To1: Bool = {
            guard let b = model.bundle, let pb = model.compareBundle else { return false }
            if model.compareSource == .stage {
                return pb.width == b.width && pb.height == b.height
            }
            return !model.isPartnerWarpFieldActive
                && model.partnerLiveWarpMode == .manualNudge
                && model.partnerNudge.isIdentity
                && pb.width == b.width && pb.height == b.height
        }()
        let gpuCompare = model.gpuCompareCode
        let wipeXPt = CGFloat(((model.wipePosition * Double(model.viewportPixelSize.width)).rounded(.down) + 0.5) / s)
        let canvasCenter: CGPoint = {
            if isPinned && showingPartner && model.compareSource == .externalPartner {
                return model.partnerMovingToCanvasPoint(
                    movingX: Double(centerCoord.x) + 0.5,
                    movingY: Double(centerCoord.y) + 0.5
                )
            }
            return CGPoint(x: CGFloat(centerCoord.x) + 0.5, y: CGFloat(centerCoord.y) + 0.5)
        }()
        Canvas { ctx, _ in
            if !showingPartner && gpuCompare == 5 { return }
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            let boxAccent = Darkroom.amber
            for tile in tiles {
                if showingPartner {
                    if model.gridLayout != nil && tile.source != .partner { continue }
                } else {
                    if tile.source == .partner { continue }
                }
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s, y: tile.rect.minY / s,
                    width: tile.rect.width / s, height: tile.rect.height / s
                )
                var clipRect = tileRectPt
                if gpuCompare == 1 {
                    if showingPartner || showingRawWipe {
                        clipRect = tileRectPt.intersection(
                            CGRect(x: tileRectPt.minX, y: tileRectPt.minY,
                                   width: max(0, wipeXPt - tileRectPt.minX), height: tileRectPt.height)
                        )
                    } else {
                        let startX = max(tileRectPt.minX, wipeXPt)
                        clipRect = tileRectPt.intersection(
                            CGRect(x: startX, y: tileRectPt.minY,
                                   width: max(0, tileRectPt.maxX - startX), height: tileRectPt.height)
                        )
                    }
                    guard !clipRect.isNull, clipRect.width > 0.5, clipRect.height > 0.5 else { continue }
                }
                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                let cx = ox + canvasCenter.x * pxScale
                let cy = oy + canvasCenter.y * pxScale
                let boxRect = CGRect(
                    x: cx - 4.5 * pxScale,
                    y: cy - 4.5 * pxScale,
                    width: 9 * pxScale,
                    height: 9 * pxScale
                )
                let centerRect = CGRect(
                    x: cx - 0.5 * pxScale,
                    y: cy - 0.5 * pxScale,
                    width: max(4, pxScale),
                    height: max(4, pxScale)
                )
                ctx.drawLayer { layerCtx in
                    layerCtx.clip(to: Path(clipRect))
                    if showingPartner && !partnerIs1To1 {
                        // Partner pixel grid is scaled/warped relative to primary canvas; draw a crisp crosshair reticle.
                        let reticle = CGRect(x: cx - 4.5, y: cy - 4.5, width: 9, height: 9)
                        layerCtx.stroke(Path(ellipseIn: reticle), with: .color(.black.opacity(0.85)), lineWidth: 2.8)
                        layerCtx.stroke(Path(ellipseIn: reticle), with: .color(boxAccent), lineWidth: 1.4)
                        var ticks = Path()
                        ticks.move(to: CGPoint(x: cx - 12, y: cy)); ticks.addLine(to: CGPoint(x: cx - 6, y: cy))
                        ticks.move(to: CGPoint(x: cx + 6, y: cy)); ticks.addLine(to: CGPoint(x: cx + 12, y: cy))
                        ticks.move(to: CGPoint(x: cx, y: cy - 12)); ticks.addLine(to: CGPoint(x: cx, y: cy - 6))
                        ticks.move(to: CGPoint(x: cx, y: cy + 6)); ticks.addLine(to: CGPoint(x: cx, y: cy + 12))
                        layerCtx.stroke(ticks, with: .color(.black.opacity(0.8)), lineWidth: 2.4)
                        layerCtx.stroke(ticks, with: .color(boxAccent), lineWidth: 1.2)
                        return
                    }
                    // Subtle 9×9 grid lines when zoomed in enough to see individual pixels
                    if pxScale >= 5.0 {
                        var grid = Path()
                        for k in 1...8 {
                            let gx = boxRect.minX + CGFloat(k) * pxScale
                            let gy = boxRect.minY + CGFloat(k) * pxScale
                            grid.move(to: CGPoint(x: gx, y: boxRect.minY))
                            grid.addLine(to: CGPoint(x: gx, y: boxRect.maxY))
                            grid.move(to: CGPoint(x: boxRect.minX, y: gy))
                            grid.addLine(to: CGPoint(x: boxRect.maxX, y: gy))
                        }
                        layerCtx.stroke(grid, with: .color(boxAccent.opacity(0.28)), lineWidth: 0.6)
                    }
                    // Outer 9×9 neighborhood outline
                    layerCtx.stroke(Path(boxRect), with: .color(.black.opacity(0.82)), lineWidth: 3.0)
                    layerCtx.stroke(Path(boxRect), with: .color(boxAccent.opacity(0.95)), lineWidth: 1.4)
                    // Center pixel highlight (exact pixel square when zoomed in, crisp reticle when zoomed out!)
                    let drawCenter = pxScale >= 4.0
                        ? centerRect
                        : CGRect(x: cx - 4.5, y: cy - 4.5, width: 9, height: 9)
                    layerCtx.fill(Path(drawCenter), with: .color(Darkroom.amber.opacity(0.25)))
                    layerCtx.stroke(Path(drawCenter), with: .color(.black.opacity(0.9)), lineWidth: 3.0)
                    layerCtx.stroke(Path(drawCenter), with: .color(Darkroom.amber), lineWidth: 1.7)
                    // Crosshair ticks pointing directly to the chosen center pixel
                    var ticks = Path()
                    let rIn: CGFloat = max(drawCenter.width * 0.5 + 3, 7)
                    let rOut: CGFloat = rIn + 7
                    ticks.move(to: CGPoint(x: cx - rOut, y: cy)); ticks.addLine(to: CGPoint(x: cx - rIn, y: cy))
                    ticks.move(to: CGPoint(x: cx + rIn, y: cy)); ticks.addLine(to: CGPoint(x: cx + rOut, y: cy))
                    ticks.move(to: CGPoint(x: cx, y: cy - rOut)); ticks.addLine(to: CGPoint(x: cx, y: cy - rIn))
                    ticks.move(to: CGPoint(x: cx, y: cy + rIn)); ticks.addLine(to: CGPoint(x: cx, y: cy + rOut))
                    layerCtx.stroke(ticks, with: .color(.black.opacity(0.8)), lineWidth: 2.6)
                    layerCtx.stroke(ticks, with: .color(Darkroom.amber), lineWidth: 1.2)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

struct PixelMatrixInspectorCard: View {
    let model: AppModel
    var compact: Bool = false
    @ViewState private var channelIndex: Int = 0

    var body: some View {
        let isPinned = model.pinnedPixelMatrixCoord != nil
        let showingPartner: Bool = isPinned
            ? (model.pinnedPixelMatrixIsPartner && model.compareBundle != nil)
            : (model.hoveredCursorIsPartner && model.compareBundle != nil && model.hoveredPartnerImagePoint != nil)
        let showingRawWipe: Bool = isPinned
            ? (model.pinnedPixelMatrixIsRawWipe && !showingPartner)
            : (model.hoveredCursorIsPartner && model.compareBundle == nil && model.compareSource == .rawSibling)
        let channels = showingPartner ? (model.compareBundle?.channels ?? []) : (model.bundle?.channels ?? [])
        let safeIdx = channels.indices.contains(channelIndex) ? channelIndex : 0
        let ch = channels.indices.contains(safeIdx) ? channels[safeIdx] : nil
        let mat = model.pixelMatrixAroundCursor(channelIndex: safeIdx, radius: 4)
        let sourceBadge: String? = {
            if showingPartner { return model.spatialBundle != nil ? "Confocal" : "Partner" }
            if showingRawWipe { return "Raw" }
            if model.hasExternalPartnerChannels { return "Primary" }
            return nil
        }()

        let chDotColor: Color? = {
            if showingPartner,
               model.compareSource == .externalPartner,
               model.partnerChannelStates.indices.contains(safeIdx) {
                return model.partnerChannelStates[safeIdx].tint.color
            }
            return ch.map {
                let rgb = $0.display.representativeRGB()
                return Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
            }
        }()

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("9×9 Raw uint16")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                if let sourceBadge {
                    let isPartnerBadge = showingPartner || showingRawWipe
                    Text(verbatim: sourceBadge)
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill((isPartnerBadge ? Darkroom.amber : Color.white).opacity(0.16)))
                        .foregroundStyle(isPartnerBadge ? Darkroom.amber : Darkroom.secondary)
                        .fixedSize()
                }
                if let chDotColor {
                    Circle().fill(chDotColor).frame(width: 6, height: 6)
                }
                if channels.count > 1 {
                    DarkroomPopUp(
                        options: channels.enumerated().map { (value: $0.offset, title: "C\($0.offset + 1)") },
                        selection: Binding(get: { safeIdx }, set: { channelIndex = $0 }),
                        compact: true,
                        helpText: "Select channel for 9×9 raw pixel matrix"
                    )
                } else if let ch {
                    Text(verbatim: ch.label).font(.system(size: 10, design: .monospaced)).foregroundStyle(Darkroom.text)
                }
                Spacer()
                if let c = mat?.center {
                    Text(verbatim: "(\(c.x), \(c.y))")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.amber)
                }
                Button { model.togglePinPixelMatrix() } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: isPinned ? .semibold : .regular))
                        .foregroundStyle(isPinned ? Darkroom.text : Darkroom.secondary)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                .fill(isPinned ? Color.white.opacity(0.16) : Color.clear)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(isPinned ? "Unpin matrix to follow cursor live" : "Freeze / pin current 9×9 pixel coordinates")
                if let activeMat = mat {
                    Button {
                        if showingRawWipe {
                            let tsv = activeMat.rows.map { row in
                                row.map { $0.map(String.init) ?? "" }.joined(separator: "\t")
                            }.joined(separator: "\n") + "\n"
                            ClipboardAndSaveHelper.copyText(
                                tsv,
                                status: "Copied raw 9×9 uint16 matrix at (\(activeMat.center.x), \(activeMat.center.y))",
                                model: model
                            )
                        } else {
                            model.copyPixelMatrixTSV(channelIndex: safeIdx)
                        }
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Copy 9×9 raw uint16 matrix as TSV")
                }
                Button { model.showPixelMatrix = false; model.pinnedPixelMatrixCoord = nil } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close 9×9 raw pixel matrix")
            }

            if let rows = mat?.rows {
                let flatVals = rows.flatMap { $0.compactMap { $0 } }
                let minVal = flatVals.min() ?? 0
                let maxVal = flatVals.max() ?? 0
                let meanVal: Double = flatVals.isEmpty ? 0 : (Double(flatVals.reduce(0) { $0 + Int($1) }) / Double(flatVals.count))
                let lo = Double(minVal)
                let hi = Double(max(Int(lo) + 1, Int(maxVal)))
                VStack(spacing: 1) {
                    ForEach(rows.indices, id: \.self) { ry in
                        HStack(spacing: 1) {
                            ForEach(rows[ry].indices, id: \.self) { rx in
                                let isCenter = (ry == 4 && rx == 4)
                                let val = rows[ry][rx]
                                let frac = val.map { min(1.0, max(0.0, (Double($0) - lo) / (hi - lo))) } ?? 0
                                let cellBG: Color = isCenter
                                    ? Darkroom.amber
                                    : (val == 65535
                                       ? Darkroom.clipRed.opacity(0.65)
                                       : Color(red: 0.12 + frac * 0.18, green: 0.24 + frac * 0.44, blue: 0.34 + frac * 0.48).opacity(0.18 + frac * 0.48))
                                Text(verbatim: val.map(String.init) ?? "·")
                                    .font(.system(size: 10, weight: isCenter ? .bold : .regular, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(isCenter ? Color.black : Darkroom.text)
                                    .frame(width: compact ? 34 : 38, height: 16)
                                    .background(cellBG)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        if let c = mat?.center {
                                            if showingPartner, let pb = model.compareBundle {
                                                let nx = min(max(0, c.x + (rx - 4)), pb.width - 1)
                                                let ny = min(max(0, c.y + (ry - 4)), pb.height - 1)
                                                model.pinPixelMatrix(at: PixelCoord(x: nx, y: ny), isPartner: true, isRawWipe: false)
                                            } else if let b = model.bundle {
                                                let nx = min(max(0, c.x + (rx - 4)), b.width - 1)
                                                let ny = min(max(0, c.y + (ry - 4)), b.height - 1)
                                                model.pinPixelMatrix(at: PixelCoord(x: nx, y: ny), isPartner: false, isRawWipe: showingRawWipe)
                                            }
                                        }
                                    }
                            }
                        }
                    }
                }
                if !flatVals.isEmpty {
                    HStack(spacing: 6) {
                        Text(verbatim: "min \(Fmt.grouped(minVal)) · mean \(String(format: "%.1f", meanVal)) · max \(Fmt.grouped(maxVal))")
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                        Spacer(minLength: 0)
                    }
                }
            } else {
                Text("Hover over image (or click Pin) to inspect raw 9×9 uint16 counts")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
                    .padding(.vertical, 10)
            }
        }
        .padding(10)
        .canvasHUDShell(cornerRadius: 10)
        .fixedSize()
    }
}

// MARK: - LUT helpers

/// Tiny gradient preview of a LUT.
struct LUTSwatch: View {
    let lut: ChannelLUT
    var tint: Color? = nil

    var body: some View {
        RoundedRectangle(cornerRadius: 1.5)
            .fill(LinearGradient(colors: Self.colors(lut, tint: tint), startPoint: .leading, endPoint: .trailing))
            .overlay(RoundedRectangle(cornerRadius: 1.5).strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
    }

    static func colors(_ lut: ChannelLUT, tint: Color? = nil) -> [Color] {
        let ts: [Float] = [0, 0.25, 0.5, 0.75, 1]
        func c(_ v: SIMD3<Float>) -> Color { Color(red: Double(v.x), green: Double(v.y), blue: Double(v.z)) }
        switch lut {
        case .tint:
            if let tint { return [.black, tint.opacity(0.65), tint] }
            return [ChannelTint.green.color, ChannelTint.magenta.color, ChannelTint.cyan.color]
        case .grayscale: return [.black, .white]
        case .invertedGray: return [.white, .black]
        case .fire: return ts.map { c(ChannelLUT.evaluateFire($0)) }
        case .viridis: return ts.map { c(ChannelLUT.evaluateViridis($0)) }
        case .cyanHot: return ts.map { c(ChannelLUT.evaluateCyanHot($0)) }
        }
    }

    static func help(for lut: ChannelLUT) -> String {
        switch lut {
        case .tint: return "Additive wavelength tint"
        case .grayscale: return "Grayscale luminance"
        case .fire: return "Inferno/Fire heatmap: faint signal and background gradients"
        case .viridis: return "Viridis: perceptually uniform, colour-blind safe"
        case .cyanHot: return "Cyan Hot: teal → cyan → white peaks"
        case .invertedGray: return "Inverted gray: black ink on white (solo for publication checks)"
        }
    }
}

/// Compact LUT picker for the QuickView HUD (all 6 LUTs via Button + Popover, never borderless Menu).
struct LUTMenu: View {
    let selection: ChannelLUT?
    let onPick: (ChannelLUT) -> Void
    @ViewState private var isOpen = false

    var body: some View {
        Button {
            isOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                LUTSwatch(lut: selection ?? .tint).frame(width: 16, height: 6)
                Text(verbatim: "LUT \(selection?.shortLabel ?? "Mixed")")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.white.opacity(isOpen ? 0.14 : 0.06)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $isOpen, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Display LUT (All Channels)")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                    .padding(.bottom, 2)
                ForEach(ChannelLUT.allCases, id: \.self) { lut in
                    let isSelected = (lut == selection)
                    Button {
                        onPick(lut)
                        isOpen = false
                    } label: {
                        HStack(spacing: 8) {
                            LUTSwatch(lut: lut)
                                .frame(width: 40, height: 8)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(verbatim: lut.shortLabel)
                                    .font(.system(size: 11, weight: isSelected ? .bold : .medium))
                                    .foregroundStyle(Darkroom.text)
                                Text(verbatim: LUTSwatch.help(for: lut))
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(WorkbenchPalette.emerald)
                            }
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(isSelected ? Color.white.opacity(0.10) : Color.clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
            .frame(width: 310)
            .background(Darkroom.card)
        }
    }
}

/// Distinct canvas highlight overlay for compartment-filtered spot subsets (`model.spotCompartmentHighlightIDs`).
/// Kept completely separate from `spotColocHighlightIDs` so compartment highlighting never triggers an "Overlap" ribbon.
struct SpotCompartmentHighlightOverlay: View {
    let model: AppModel

    var body: some View {
        let spots = model.resolvedCompartmentHighlightSpots()
        let s = max(model.backingScale, 0.5)
        let tiles = model.renderTiles
        let channelMeta = model.spotOverlayChannelMeta

        Canvas { ctx, _ in
            guard !spots.isEmpty else { return }
            let pxScale = CGFloat(model.scale / s)
            let origin = model.viewOrigin
            let haloRadius: CGFloat = min(11.0, max(4.5, pxScale * 2.4))
            let innerRadius: CGFloat = max(2.2, haloRadius * 0.58)
            let accent = Darkroom.amber
            let gridCell: CGFloat = 3.0
            let useThinning = pxScale < 1.25 && spots.count > 2000

            for tile in tiles {
                guard tile.source == .primary || tile.source == .mergedComposite else { continue }
                let tileRectPt = CGRect(
                    x: tile.rect.minX / s,
                    y: tile.rect.minY / s,
                    width: tile.rect.width / s,
                    height: tile.rect.height / s
                )
                guard tileRectPt.width > 2, tileRectPt.height > 2 else { continue }

                let ox = (tile.rect.minX + origin.x) / s
                let oy = (tile.rect.minY + origin.y) / s
                let padImg = Double(16.0 / max(pxScale, 0.01))
                let minImgX = Double((tileRectPt.minX - ox) / max(pxScale, 0.001)) - padImg
                let maxImgX = Double((tileRectPt.maxX - ox) / max(pxScale, 0.001)) + padImg
                let minImgY = Double((tileRectPt.minY - oy) / max(pxScale, 0.001)) - padImg
                let maxImgY = Double((tileRectPt.maxY - oy) / max(pxScale, 0.001)) + padImg

                let tileChannel: SpotOverlayChannelInfo? = (tile.source == .primary && tile.channelIndex >= 0 && tile.channelIndex < channelMeta.count)
                    ? channelMeta[tile.channelIndex]
                    : nil

                let gridCols = max(1, Int(ceil(tileRectPt.width / gridCell)))
                let gridRows = max(1, Int(ceil(tileRectPt.height / gridCell)))
                var occ = useThinning ? [UInt8](repeating: 0, count: gridCols * gridRows) : []

                var outerPath = Path()
                var innerPath = Path()
                var drawnCount = 0

                for spot in spots {
                    let sx = spot.xPx + 0.5
                    let sy = spot.yPx + 0.5
                    guard sx >= minImgX && sx <= maxImgX && sy >= minImgY && sy <= maxImgY else { continue }
                    if let tileChannel, !tileChannel.matches(spot) { continue }
                    let vx = ox + CGFloat(sx) * pxScale
                    let vy = oy + CGFloat(sy) * pxScale
                    if useThinning {
                        let cx = Int((vx - tileRectPt.minX) / gridCell)
                        let cy = Int((vy - tileRectPt.minY) / gridCell)
                        guard cx >= 0 && cx < gridCols && cy >= 0 && cy < gridRows else { continue }
                        let idx = cy * gridCols + cx
                        if occ[idx] != 0 { continue }
                        occ[idx] = 1
                    }
                    outerPath.addEllipse(in: CGRect(x: vx - haloRadius, y: vy - haloRadius, width: haloRadius * 2, height: haloRadius * 2))
                    innerPath.addEllipse(in: CGRect(x: vx - innerRadius, y: vy - innerRadius, width: innerRadius * 2, height: innerRadius * 2))
                    drawnCount += 1
                }
                guard drawnCount > 0 else { continue }

                var tileCtx = ctx
                tileCtx.clip(to: Path(tileRectPt))
                tileCtx.stroke(outerPath, with: .color(accent.opacity(0.32)), style: StrokeStyle(lineWidth: 3.0))
                tileCtx.stroke(outerPath, with: .color(accent.opacity(0.95)), style: StrokeStyle(lineWidth: 1.35))
                tileCtx.stroke(innerPath, with: .color(Color.white.opacity(0.85)), style: StrokeStyle(lineWidth: 0.85))
            }
        }
        .allowsHitTesting(false)
    }
}
