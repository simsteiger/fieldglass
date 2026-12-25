import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Native Floating Multi-ROI Manager & Live Multi-Channel Measure Workbench
//
// Features: Search + Shape Filters + Sort + Multi-Select & Batch Delete/Recolor/Visibility/CellposeSAM/MaskStats,
// Auto-Follow toggle, Auto-Save Sidecar toggle, Save ROIs+Masks, native Popover Color Swatches (zero broken Menu chevrons!),
// zero clipped labels, and full-width Multi-Channel Measurement Table with Channel Dots, Cells & Spots!

private enum ROIShapeFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case rect = "Rect"
    case oval = "Oval"
    case poly = "Poly"
    case line = "Line"
    case pts = "Pts"
    var id: String { rawValue }

    func matches(_ roi: ImageJROI) -> Bool {
        switch self {
        case .all: return true
        case .rect: return roi.type == .rect
        case .oval: return roi.type == .oval
        case .poly: return roi.type == .polygon || roi.type == .freehand || roi.type == .traced
        case .line: return roi.type == .line || roi.type == .polyline || roi.type == .freeline || roi.type == .angle
        case .pts: return roi.type == .point
        }
    }
}

private enum ROISortOrder: String, CaseIterable, Identifiable {
    case order = "Order"
    case name = "Name"
    case areaDesc = "Area ↓"
    case cellsDesc = "Cells ↓"
    case spotsDesc = "Spots ↓"
    var id: String { rawValue }
}

private enum ROICurationFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case visible = "Visible"
    case flagged = "Flagged"
    case hidden = "Hidden"
    var id: String { rawValue }

    func matches(_ roi: ImageJROI) -> Bool {
        switch self {
        case .all: return true
        case .visible: return roi.isVisible
        case .flagged: return roi.isFlagged
        case .hidden: return !roi.isVisible
        }
    }
}

struct ROIManagerView: View {
    let model: AppModel
    @ViewState private var editingROIID: UUID?
    @ViewState private var renameDraft: String = ""
    @FocusState private var renameFieldFocused: Bool
    @ViewState private var colorPickerROIID: UUID?
    @ViewState private var batchColorPopover = false
    @ViewState private var searchQuery = ""
    @ViewState private var shapeFilter: ROIShapeFilter = .all
    @ViewState private var curationFilter: ROICurationFilter = .all
    @ViewState private var sortOrder: ROISortOrder = .order
    @ViewState private var showSelectedROIOnly = false
    @ViewState private var channelFilter: Int = 0 // 0 = All, 1 = Primary, 2 = Partner

    private var visibleROIs: [ImageJROI] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = model.managedROIs.filter { roi in
            shapeFilter.matches(roi)
                && curationFilter.matches(roi)
                && (q.isEmpty || roi.name.lowercased().contains(q) || roi.type.displayName.lowercased().contains(q))
        }
        let measByID = Dictionary(uniqueKeysWithValues: model.roiMeasurements.map { ($0.roiID, $0) })
        switch sortOrder {
        case .order: return filtered
        case .name: return filtered.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .areaDesc: return filtered.sorted { (measByID[$0.id]?.pixelCount ?? Int($0.bounds.width * $0.bounds.height)) > (measByID[$1.id]?.pixelCount ?? Int($1.bounds.width * $1.bounds.height)) }
        case .cellsDesc: return filtered.sorted { (measByID[$0.id]?.cellCount ?? -1) > (measByID[$1.id]?.cellCount ?? -1) }
        case .spotsDesc: return filtered.sorted { (measByID[$0.id]?.spotCount ?? -1) > (measByID[$1.id]?.spotCount ?? -1) }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Darkroom.hairline)
            drawToolBar
            Divider().overlay(Darkroom.hairline)
            HStack(spacing: 0) {
                roiListPane
                    .frame(width: 320)
                    .clipped()
                Divider().overlay(Darkroom.hairline)
                measurementTablePane
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .onAppear {
            if !model.effectiveExportROIs().isEmpty {
                model.measureManagedROIs()
            }
        }
        .onChange(of: renameFieldFocused) { _, focused in
            if !focused {
                editingROIID = nil
            }
        }
        .onChange(of: model.compareGeneration) { _, _ in
            if model.compareBundle == nil {
                channelFilter = 0
            }
        }
        .onChange(of: hasPartnerMeasurements) { _, active in
            if !active && channelFilter != 0 {
                channelFilter = 0
            }
        }
    }

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.roiManager)
        return ViewThatFits(in: .horizontal) {
            roiHeaderRow(compact: false, isPinned: isPinned)
            roiHeaderRow(compact: true, isPinned: isPinned)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func roiHeaderRow(compact: Bool, isPinned: Bool) -> some View {
        HStack(spacing: compact ? 5 : 7) {
            Image(systemName: "selection.pin.in.out")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text("ROI Manager")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 4)

            Button { model.presentImportROIPanel() } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Import Fiji / ImageJ .roi or RoiSet.zip")

            Button { model.presentExportRoiSetPanel() } label: {
                Label("RoiSet", systemImage: "archivebox")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.effectiveExportROIs().isEmpty)
            .help("Export ROIs as lossless ImageJ RoiSet.zip")

            Button { model.presentSaveROIsAndMasksPackagePanel() } label: {
                Label("Save All…", systemImage: "externaldrive.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Save RoiSet.zip + all Mask Layers + Stats CSVs together")

            Button { ExportDataBridge.presentDataBundleFolderExport(model: model) } label: {
                Label(compact ? "Export…" : "Export Measurements…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Export measurements folder (ROI CSV, mask stats, spots, RoiSet.zip & manifest)")

            Button { model.openActiveInFiji() } label: {
                Label("Fiji", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .fixedSize()
            .help("Open image + all ROIs directly inside Fiji's ROI Manager")

            Button {
                model.toggleSubwindowFloating(.roiManager)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .fixedSize()
            .help(isPinned ? "Pinned above canvas" : "Pin ROI Manager above canvas")

            Button("Done") { model.closeSubwindow(.roiManager) }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .help("Close ROI Manager (Esc)")
        }
    }

    private var drawToolBar: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                ForEach(ROIDrawTool.allCases) { tool in
                    Button {
                        model.setROIDrawTool(tool)
                        model.window?.makeKeyAndOrderFront(nil)
                        model.window?.makeFirstResponder(model.canvas)
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: tool.symbol).font(.system(size: 9.5))
                            Text(tool == .none ? "Select" : tool.rawValue).font(.system(size: 10.5, weight: .medium))
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.roiDrawTool == tool))
                    .help(tool == .none
                          ? "Select, drag-to-move, drag corners/edges to resize, or Arrow-nudge ROIs"
                          : "Draw \(tool.rawValue) ROI directly on the canvas (hold ⇧ for square/circle)")
                }
            }

            Divider().frame(height: 15).overlay(Darkroom.hairline)

            Button {
                model.roiKeepDrawingAfterCreate.toggle()
            } label: {
                Text(model.roiKeepDrawingAfterCreate ? "Multi-Draw" : "Draw 1×")
                    .font(.system(size: 10, weight: .medium))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.roiKeepDrawingAfterCreate))
            .help(model.roiKeepDrawingAfterCreate
                  ? "Stay in draw mode after creating each ROI"
                  : "Automatically return to Select/Move after drawing one ROI")

            Spacer(minLength: 4)

            if model.spotROIRect != nil || model.ruler != nil {
                Button {
                    model.addCurrentSelectionToROIManager()
                } label: {
                    Label("Promote", systemImage: "plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .help("Promote active Crop Box (X) or Ruler (R) into the ROI Manager (T)")
            }

            if let cid = model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init) {
                Button {
                    model.promoteMaskCellToROI(cellID: cid)
                } label: {
                    Label("Cell #\(cid)→ROI", systemImage: "hexagon")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .help("Convert selected mask Cell #\(cid) into a tight Polygon ROI")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.72))
    }

    // MARK: Left Pane — Filterable, Multi-Selectable ROI List & Clean 2-Column Action Footer

    private var roiListPane: some View {
        let filtered = visibleROIs
        let selIDs = model.effectiveSelectedROIIDs
        let multiCount = selIDs.count

        return VStack(spacing: 0) {
            // Top controls: count + Auto-Save + Follow + Show All + Clear
            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    Text(verbatim: "ROIS (\(filtered.count)\(filtered.count == model.managedROIs.count ? "" : "/\(model.managedROIs.count)"))")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .tracking(0.5)
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    Button {
                        model.roiFollowSelection.toggle()
                    } label: {
                        Image(systemName: "scope").font(.system(size: 9.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.roiFollowSelection))
                    .help(model.roiFollowSelection ? "Auto-Center canvas on clicked ROI: ON" : "Auto-Center canvas when clicking an ROI")

                    Button(model.showManagedROIs ? "Show" : "Hidden") {
                        model.showManagedROIs.toggle()
                        model.requestRedraw()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showManagedROIs))

                    Button {
                        model.setAutoSaveROIsAndMasks(!model.autoSaveROIsAndMasks)
                    } label: {
                        Label("Auto-Save", systemImage: model.autoSaveROIsAndMasks ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.autoSaveROIsAndMasks))
                    .help("Automatically save <image>.fieldglass_rois.zip beside the image and restore on next open")
                }

                // Search + Sort bar
                HStack(spacing: 5) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                        TextField("Filter ROIs…", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.text)
                        if !searchQuery.isEmpty {
                            Button { searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 7).padding(.vertical, 3.5)
                    .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))

                    Picker("", selection: $sortOrder) {
                        ForEach(ROISortOrder.allCases) { s in
                            Text(s.rawValue).tag(s)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 78)
                }

                // Shape filter pills
                HStack(spacing: 3) {
                    ForEach(ROIShapeFilter.allCases) { f in
                        Button(f.rawValue) { shapeFilter = f }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: shapeFilter == f))
                    }
                    Spacer(minLength: 0)
                }

                // Curation status filter pills (All | Visible | Flagged | Hidden)
                let flaggedROICount = model.managedROIs.filter(\.isFlagged).count
                let visibleFlaggedCount = model.managedROIs.filter { $0.isFlagged && $0.isVisible }.count
                let hiddenROICount = model.managedROIs.filter { !$0.isVisible }.count
                if !model.managedROIs.isEmpty {
                    HStack(spacing: 3) {
                        Button("All") { curationFilter = .all }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .all))
                        Button("Visible") { curationFilter = .visible }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .visible))
                        Button("Flagged\(flaggedROICount > 0 ? " (\(flaggedROICount))" : "")") { curationFilter = .flagged }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .flagged))
                        Button("Hidden\(hiddenROICount > 0 ? " (\(hiddenROICount))" : "")") { curationFilter = .hidden }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .hidden))
                        Spacer(minLength: 0)
                    }
                }

                // Multi-selection & batch curation strip (shown when ≥ 1 ROI exists)
                if !model.managedROIs.isEmpty {
                    HStack(spacing: 4) {
                        Button("All") { model.selectAllROIs(filtered) }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        Button("Invert") { model.invertROISelection(filtered) }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        if multiCount >= 1 {
                            Button {
                                batchColorPopover.toggle()
                            } label: {
                                Image(systemName: "paintpalette").font(.system(size: 9.5))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Recolor \(multiCount) selected ROI(s)")
                            .popover(isPresented: $batchColorPopover, arrowEdge: .bottom) {
                                palettePopoverView(currentARGB: nil) { argb in
                                    model.setSelectedROIsColor(argb)
                                    batchColorPopover = false
                                }
                            }
                            Button {
                                let anyUnflagged = model.managedROIs.contains { selIDs.contains($0.id) && !$0.isFlagged }
                                model.flagSelectedManagedROIs(anyUnflagged)
                            } label: {
                                Image(systemName: "flag").font(.system(size: 9.5))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Flag / unflag \(multiCount) selected ROI(s)")

                            Button {
                                let anyHidden = model.managedROIs.contains { selIDs.contains($0.id) && !$0.isVisible }
                                model.setSelectedROIsVisible(anyHidden)
                            } label: {
                                Image(systemName: "eye").font(.system(size: 9.5))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Toggle visibility of \(multiCount) selected ROI(s)")

                            Button {
                                model.deleteSelectedROIs()
                            } label: {
                                Label("Del (\(multiCount))", systemImage: "trash")
                                    .foregroundStyle(Darkroom.clipRed)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Delete \(multiCount) selected ROI(s) (⌘Z to undo)")
                        }
                        Spacer(minLength: 0)
                        Button("Clear") { model.clearAllManagedROIs() }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Clear all ROIs (⌘Z to undo)")
                    }

                    if visibleFlaggedCount > 0 || hiddenROICount > 0 {
                        HStack(spacing: 4) {
                            if visibleFlaggedCount > 0 {
                                Button("Hide Flagged (\(visibleFlaggedCount))") {
                                    model.hideFlaggedManagedROIs()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                            if hiddenROICount > 0 {
                                Button("Del Hidden (\(hiddenROICount))") {
                                    model.deleteHiddenManagedROIs()
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            Divider().overlay(Darkroom.hairline)

            if model.managedROIs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "rectangle.dashed")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No ROIs yet")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Pick a shape above to draw on the canvas, or promote a Crop Box (X) with T.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(filtered) { roi in
                            roiRow(roi, ordered: filtered)
                        }
                    }
                    .padding(8)
                }

                // Selected ROI(s) Direct Actions Footer — crisp 2-column LazyVGrid, ZERO clipping!
                if multiCount >= 2 {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "\(multiCount) SELECTED ROIS · BATCH ACTIONS")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .tracking(0.5)
                            .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                            if model.bundle?.isLabelMask != true {
                                Button {
                                    model.openCellposeForActiveRegion(restrictToROI: true, scope: .selectedROIs)
                                } label: {
                                    Label("CellposeSAM (\(multiCount))", systemImage: "brain.head.profile")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                .help("Run CellposeSAM strictly across these \(multiCount) ROIs (MPS/GPU)")

                                Button {
                                    model.runner.spotiflowROIScope = .selectedROIs
                                    model.openRunner(.spots)
                                } label: {
                                    Label("Spotiflow (\(multiCount))", systemImage: "sparkles")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                            if model.hasActiveSegmentationMask {
                                Button {
                                    model.openMaskManager()
                                    model.extractActiveMaskStats(scope: .selectedROIs)
                                } label: {
                                    Label("Mask Stats (\(multiCount))", systemImage: "circle.hexagongrid")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                            Button {
                                model.deleteSelectedROIs()
                            } label: {
                                Label("Delete \(multiCount) ROIs", systemImage: "trash")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                    .padding(9)
                    .background(Darkroom.card.opacity(0.65))
                } else if let selID = model.selectedROIID, let sel = model.managedROIs.first(where: { $0.id == selID }) {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(verbatim: "SELECTED: \(sel.name.uppercased())")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                                .tracking(0.5)
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            if model.canUndo {
                                Button { model.performUndo() } label: {
                                    Image(systemName: "arrow.uturn.backward").font(.system(size: 9.5))
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Undo \(model.undoActionName ?? "") (⌘Z)")
                            }
                        }
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                            Button { model.copyCroppedImageToClipboard(sel.bounds, title: sel.name) } label: {
                                Label("Copy PNG", systemImage: "doc.on.doc").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            Button { model.openExportForRect(sel.bounds) } label: {
                                Label("Export…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            Button { model.openCropInNewWindow(sel.bounds, title: sel.name) } label: {
                                Label("New Window", systemImage: "macwindow.badge.plus").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            if model.canOpenZOrtho {
                                Button { model.openZOrthoForRect(sel.bounds, title: sel.name) } label: {
                                    Label("3D Z-View", systemImage: "cube").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }

                            Button { model.sendRectToFiji(sel.bounds, label: sel.name) } label: {
                                Label("Fiji Crop", systemImage: "arrow.up.forward.app").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            if model.bundle?.isLabelMask != true {
                                Button { model.openThresholdForROI(sel.id) } label: {
                                    Text("Threshold ROI").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))

                                if (model.bundle?.channels.count ?? 0) >= 2 || model.compareBundle != nil {
                                    Button { model.openColocalizationForROI(sel.id) } label: {
                                        Text("Coloc ROI").frame(maxWidth: .infinity)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                }

                                Button { model.openCellposeForROI(sel.id) } label: {
                                    Label("CellposeSAM", systemImage: "brain.head.profile").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                .help("Run CellposeSAM strictly inside \(sel.name) (adds new mask layer)")
                            }

                            if model.hasActiveSegmentationMask {
                                Button {
                                    model.extractMaskStatsForROI(sel.id)
                                } label: {
                                    Label("Mask Stats", systemImage: "circle.hexagongrid").frame(maxWidth: .infinity)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Extract direct per-object stats for all mask cells inside \(sel.name) without creating ROIs")
                            }
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Darkroom.card.opacity(0.65))
                }
            }

            Divider().overlay(Darkroom.hairline)
            Text("⌘/⇧-click multi-select · Arrows nudge · Drag handles to resize")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Darkroom.sidebar.opacity(0.5))
        }
        .background(Darkroom.sidebar.opacity(0.35))
    }

    private func palettePopoverView(currentARGB: UInt32?, onPick: @escaping (UInt32) -> Void) -> some View {
        HStack(spacing: 6) {
            ForEach(AppModel.roiPaletteNamed, id: \.argb) { sw in
                let c = Color(
                    red: Double((sw.argb >> 16) & 0xFF) / 255.0,
                    green: Double((sw.argb >> 8) & 0xFF) / 255.0,
                    blue: Double(sw.argb & 0xFF) / 255.0
                )
                Button {
                    onPick(sw.argb)
                } label: {
                    Circle().fill(c).frame(width: 16, height: 16)
                        .overlay(Circle().strokeBorder(currentARGB == sw.argb ? Color.white : Color.white.opacity(0.25),
                                                       lineWidth: currentARGB == sw.argb ? 2 : 0.8))
                }
                .buttonStyle(.plain)
                .help(sw.name)
            }
        }
        .padding(8)
        .background(Darkroom.card)
    }

    private func roiRow(_ roi: ImageJROI, ordered: [ImageJROI]) -> some View {
        let selIDs = model.effectiveSelectedROIIDs
        let isSelected = selIDs.contains(roi.id)
        let isPrimary = model.selectedROIID == roi.id
        let r = Double((roi.strokeColorARGB >> 16) & 0xFF) / 255.0
        let g = Double((roi.strokeColorARGB >> 8) & 0xFF) / 255.0
        let b = Double(roi.strokeColorARGB & 0xFF) / 255.0
        let swatch = Color(red: r, green: g, blue: b)
        let roiMeas = model.roiMeasurements.first(where: { $0.roiID == roi.id })
        let umArea: String? = {
            guard let pxUm = model.bundle?.physicalSizeXUm, pxUm > 0,
                  let a = roiMeas?.areaUm2 else { return nil }
            return String(format: "%.1f µm²", a)
        }()

        return HStack(spacing: 6) {
            // Multi-select checkbox
            Button {
                model.selectROI(roi.id, toggleMulti: true, inOrderedList: ordered)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? swatch : Darkroom.tertiary)
            }
            .buttonStyle(.plain)
            .help("Toggle selection for batch actions")

            // Real Color Swatch Button + Popover (NEVER .borderlessButton Menu!)
            Button {
                colorPickerROIID = (colorPickerROIID == roi.id) ? nil : roi.id
            } label: {
                Circle()
                    .fill(swatch)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.7))
                    .opacity(roi.isVisible ? 1 : 0.35)
            }
            .buttonStyle(.plain)
            .help("Change ROI color")
            .popover(isPresented: Binding(
                get: { colorPickerROIID == roi.id },
                set: { if !$0 { colorPickerROIID = nil } }
            ), arrowEdge: .trailing) {
                palettePopoverView(currentARGB: roi.strokeColorARGB) { argb in
                    model.setManagedROIColor(roi.id, argb: argb)
                    colorPickerROIID = nil
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                if editingROIID == roi.id {
                    TextField("ROI name", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .focused($renameFieldFocused)
                        .onAppear { renameFieldFocused = true }
                        .onSubmit {
                            model.renameManagedROI(roi.id, to: renameDraft)
                            editingROIID = nil
                            renameFieldFocused = false
                        }
                        .onExitCommand {
                            editingROIID = nil
                            renameFieldFocused = false
                        }
                } else {
                    Text(verbatim: roi.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .onTapGesture(count: 2) {
                            renameDraft = roi.name
                            editingROIID = roi.id
                            renameFieldFocused = true
                        }
                }
                let dimText = "\(roi.type.displayName) · \(Int(roi.bounds.width.rounded()))×\(Int(roi.bounds.height.rounded())) px"
                Text(verbatim: umArea.map { "\(dimText) · \($0)" } ?? dimText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                if roiMeas?.cellCount != nil || roiMeas?.spotCount != nil {
                    HStack(spacing: 5) {
                        if let cc = roiMeas?.cellCount {
                            Text(verbatim: "\(cc) cell\(cc == 1 ? "" : "s")")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .foregroundStyle(WorkbenchPalette.emerald)
                                .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                        }
                        if let sc = roiMeas?.spotCount {
                            Text(verbatim: "\(sc) spot\(sc == 1 ? "" : "s")")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                                .background(Capsule().fill(Color(red: 0.14, green: 0.92, blue: 1.0).opacity(0.14)))
                        }
                    }
                }
            }

            Spacer(minLength: 4)

            Button { model.toggleFlagManagedROI(roi.id) } label: {
                Image(systemName: roi.isFlagged ? "flag.fill" : "flag").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(roi.isFlagged ? Darkroom.amber : Darkroom.tertiary)
            .help(roi.isFlagged ? "Unflag \(roi.name)" : "Flag \(roi.name)")

            Button { model.openCropInNewWindow(roi.bounds, title: roi.name) } label: {
                Image(systemName: "macwindow.badge.plus").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .help("Open \(roi.name) in a new darkroom window")

            Button { model.duplicateManagedROI(roi.id) } label: {
                Image(systemName: "plus.square.on.square").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .help("Duplicate \(roi.name)")

            Button { model.toggleManagedROIVisibility(roi.id) } label: {
                Image(systemName: roi.isVisible ? "eye" : "eye.slash").font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(roi.isVisible ? Darkroom.secondary : Darkroom.tertiary)
            .help("Toggle ROI visibility on canvas")

            Button { model.removeManagedROI(roi.id) } label: {
                Image(systemName: "trash").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.tertiary)
            .help("Delete ROI (⌘Z to undo)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(isSelected ? Color.white.opacity(isPrimary ? 0.12 : 0.08) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isSelected ? swatch.opacity(isPrimary ? 0.80 : 0.45) : Darkroom.hairline))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onHover { inside in
            model.hoveredROIID = inside ? roi.id : (model.hoveredROIID == roi.id ? nil : model.hoveredROIID)
        }
        .onTapGesture {
            let mods = NSEvent.modifierFlags
            model.selectROI(roi.id, toggleMulti: mods.contains(.command), rangeExtend: mods.contains(.shift), inOrderedList: ordered)
        }
        .contextMenu {
            Button("Zoom to ROI") { model.zoomToManagedROI(roi.id) }
            Button("Rename…") {
                renameDraft = roi.name
                editingROIID = roi.id
                renameFieldFocused = true
            }
            Button("Duplicate") { model.duplicateManagedROI(roi.id) }
            Button(roi.isFlagged ? "Unflag ROI" : "Flag ROI") { model.toggleFlagManagedROI(roi.id) }
            Button(roi.isVisible ? "Hide ROI" : "Show ROI") { model.toggleManagedROIVisibility(roi.id) }
            Divider()
            Button("Open in New Window") { model.openCropInNewWindow(roi.bounds, title: roi.name) }
            Button("Copy Cropped PNG") { model.copyCroppedImageToClipboard(roi.bounds, title: roi.name) }
            Button("Crop & Export…") { model.openExportForRect(roi.bounds) }
            if model.canOpenZOrtho {
                Button("3D Orthogonal Z-View") { model.openZOrthoForRect(roi.bounds, title: roi.name) }
            }
            Button("Send 16-bit Crop to Fiji") { model.sendRectToFiji(roi.bounds, label: roi.name) }
            Divider()
            if model.bundle?.isLabelMask != true {
                Button("Run CellposeSAM inside ROI…") {
                    model.openCellposeForROI(roi.id)
                }
                Button("GPU Threshold inside ROI") { model.openThresholdForROI(roi.id) }
                if (model.bundle?.channels.count ?? 0) >= 2 || model.compareBundle != nil {
                    Button("2D Colocalization inside ROI") { model.openColocalizationForROI(roi.id) }
                }
            }
            if model.hasActiveSegmentationMask {
                Button("Extract Mask Stats in ROI") {
                    model.extractMaskStatsForROI(roi.id)
                }
            }
            if model.effectiveSpotiflow != nil {
                Button("Investigate Spots in ROI") { model.selectROI(roi.id); model.openSpotsForActiveRegion() }
            }
            Divider()
            Button("Delete ROI", role: .destructive) { model.removeManagedROI(roi.id) }
        }
    }

    // MARK: Right Pane — Full-Width Multi-Channel Measurement Table (with Channel Color Dots, Cells & Spots!)

    private var hasPartnerMeasurements: Bool {
        model.roiMeasurements.contains { $0.channels.contains(where: \.isPartner) }
    }

    private var effectiveChannelFilter: Int {
        hasPartnerMeasurements ? channelFilter : 0
    }

    private var isMeasurementFilterActive: Bool {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return !q.isEmpty || shapeFilter != .all || curationFilter != .all || showSelectedROIOnly || effectiveChannelFilter != 0
    }

    /// Exact measurements currently displayed in the table — respects search query, shape filter,
    /// sort order, selected-only toggle, and primary/partner channel filter.
    private var displayedMeasurements: [ROIMeasurementResult] {
        let measByID = Dictionary(uniqueKeysWithValues: model.roiMeasurements.map { ($0.roiID, $0) })
        if !model.managedROIs.isEmpty {
            let orderedROIs: [ImageJROI]
            if showSelectedROIOnly {
                let ids = model.effectiveSelectedROIIDs
                orderedROIs = ids.isEmpty ? visibleROIs : visibleROIs.filter { ids.contains($0.id) }
            } else {
                orderedROIs = visibleROIs
            }
            return orderedROIs.compactMap { roi in
                guard let res = measByID[roi.id] else { return nil }
                let chs = filteredChannels(for: res)
                guard !chs.isEmpty else { return nil }
                return ROIMeasurementResult(
                    id: res.id,
                    roiID: res.roiID,
                    roiName: res.roiName,
                    roiType: res.roiType,
                    pixelCount: res.pixelCount,
                    areaUm2: res.areaUm2,
                    perimeterPx: res.perimeterPx,
                    perimeterUm: res.perimeterUm,
                    centroidX: res.centroidX,
                    centroidY: res.centroidY,
                    cellCount: res.cellCount,
                    spotCount: res.spotCount,
                    channels: chs
                )
            }
        }
        guard !isMeasurementFilterActive else { return [] }
        return model.roiMeasurements.compactMap { res in
            let chs = filteredChannels(for: res)
            guard !chs.isEmpty else { return nil }
            return ROIMeasurementResult(
                id: res.id,
                roiID: res.roiID,
                roiName: res.roiName,
                roiType: res.roiType,
                pixelCount: res.pixelCount,
                areaUm2: res.areaUm2,
                perimeterPx: res.perimeterPx,
                perimeterUm: res.perimeterUm,
                centroidX: res.centroidX,
                centroidY: res.centroidY,
                cellCount: res.cellCount,
                spotCount: res.spotCount,
                channels: chs
            )
        }
    }

    private func filteredChannels(for res: ROIMeasurementResult) -> [ChannelROIMeasurement] {
        switch effectiveChannelFilter {
        case 1: return res.channels.filter { !$0.isPartner }
        case 2: return res.channels.filter { $0.isPartner }
        default: return res.channels
        }
    }

    private func copyDisplayedMeasurementsTSV(_ measurements: [ROIMeasurementResult], isFiltered: Bool) {
        guard !measurements.isEmpty else {
            model.flashStatus("No visible ROI measurements to copy")
            return
        }
        let tsv = ROIMeasurementEngine.formatTable(measurements, delimiter: "\t")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(tsv, forType: .string)
        let prefix = isFiltered ? "Copied \(measurements.count) filtered" : "Copied \(measurements.count)"
        model.flashStatus("\(prefix) ROI measurement\(measurements.count == 1 ? "" : "s") (TSV)")
    }

    private func exportMeasurementsCSV(_ measurements: [ROIMeasurementResult], isFiltered: Bool) {
        guard !measurements.isEmpty else {
            model.flashStatus("No ROI measurements to export")
            return
        }
        let panel = NSSavePanel()
        panel.title = isFiltered ? "Export Filtered ROI Measurements (CSV)" : "Export ROI Measurements (CSV)"
        let stem = model.bundle?.title ?? "Fieldglass"
        panel.nameFieldStringValue = isFiltered ? "\(stem)_filtered_measurements.csv" : "\(stem)_measurements.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        let csv = ROIMeasurementEngine.formatTable(measurements, delimiter: ",")
        do {
            try csv.write(to: dest, atomically: true, encoding: .utf8)
            model.flashStatus("Exported \(measurements.count) ROI measurement\(measurements.count == 1 ? "" : "s") to \(dest.lastPathComponent)")
        } catch {
            model.errorMessage = "CSV export failed: \(error.localizedDescription)"
        }
    }

    private var measurementTablePane: some View {
        let rows = displayedMeasurements
        let totalCount = model.roiMeasurements.count
        let hasPartner = hasPartnerMeasurements
        let isFiltered = rows.count < totalCount || effectiveChannelFilter != 0
        let hasCells = rows.contains { $0.cellCount != nil }
        let hasSpots = rows.contains { $0.spotCount != nil }
        let totalAreaUm2: Double? = {
            let areas = rows.compactMap(\.areaUm2)
            return areas.isEmpty ? nil : areas.reduce(0, +)
        }()

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("MEASUREMENTS (16-BIT)")
                    .font(.system(size: 10.5, weight: .bold, design: .rounded))
                    .tracking(0.5)
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)

                if totalCount > 0 {
                    let countLabel = isFiltered
                        ? "\(rows.count)/\(totalCount)"
                        : "\(rows.count) ROI\(rows.count == 1 ? "" : "s")"
                    let badgeText = totalAreaUm2.map { String(format: "%@ · %.1f µm²", countLabel, $0) } ?? countLabel
                    Text(verbatim: badgeText)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6.5).padding(.vertical, 2)
                        .foregroundStyle(isFiltered ? Darkroom.amber : WorkbenchPalette.emerald)
                        .background(Capsule().fill((isFiltered ? Darkroom.amber : WorkbenchPalette.emerald).opacity(0.14)))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Button { model.measureManagedROIs() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Recompute measurements now")

                Button {
                    copyDisplayedMeasurementsTSV(rows, isFiltered: isFiltered)
                } label: {
                    Label(isFiltered ? "Copy Filtered TSV" : "Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .disabled(rows.isEmpty)
                .help(isFiltered
                      ? "Copy the \(rows.count) filtered ROI measurement row\(rows.count == 1 ? "" : "s") shown below as TSV"
                      : "Copy all ROI measurements shown below as TSV")

                Button {
                    exportMeasurementsCSV(rows, isFiltered: isFiltered)
                } label: {
                    Label(isFiltered ? "Filtered CSV…" : "CSV…", systemImage: "tablecells")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(rows.isEmpty)
                .help(isFiltered
                      ? "Export the \(rows.count) filtered ROI measurement row\(rows.count == 1 ? "" : "s") as CSV"
                      : "Export ROI measurements as CSV")

                if isFiltered && totalCount > 0 {
                    Button("All CSV…") {
                        exportMeasurementsCSV(model.roiMeasurements, isFiltered: false)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Export all \(totalCount) unfiltered ROI measurements as CSV")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            if model.managedROIs.count > 1 || hasPartner {
                HStack(spacing: 6) {
                    if model.managedROIs.count > 1 {
                        Button(showSelectedROIOnly ? "Selected Only" : "All Filtered") {
                            showSelectedROIOnly.toggle()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showSelectedROIOnly))
                    }

                    if hasPartner {
                        HStack(spacing: 2) {
                            ForEach([(0, "All Ch"), (1, "Primary"), (2, "Partner")], id: \.0) { code, label in
                                Button(label) { channelFilter = code }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: channelFilter == code))
                            }
                        }
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 7)
                .background(Darkroom.sidebar.opacity(0.6))
            }

            Divider().overlay(Darkroom.hairline)

            if rows.isEmpty {
                VStack(spacing: 8) {
                    Text(isFiltered && totalCount > 0
                         ? "No ROI measurements match the active filter."
                         : "Measurements update as you draw, move, resize, or import ROIs.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { tableGeo in
                    ScrollView([.vertical, .horizontal]) {
                        VStack(alignment: .leading, spacing: 0) {
                            tableHeader(hasCells: hasCells, hasSpots: hasSpots)
                            Divider().overlay(Darkroom.hairline)
                            ForEach(rows) { res in
                                ForEach(res.channels) { ch in
                                    measurementRow(res, ch, hasCells: hasCells, hasSpots: hasSpots)
                                    Divider().overlay(Darkroom.hairline.opacity(0.42))
                                }
                            }
                        }
                        .frame(minWidth: max(680, tableGeo.size.width), alignment: .leading)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
    }

    private func channelDotColor(for ch: ChannelROIMeasurement) -> Color {
        if ch.isPartner { return Color(red: 0.14, green: 0.92, blue: 1.0) }
        if let bundle = model.bundle,
           let match = bundle.channels.first(where: { $0.label == ch.channelLabel }) {
            return match.display.tint.color
        }
        return Darkroom.secondary
    }

    private func tableHeader(hasCells: Bool, hasSpots: Bool) -> some View {
        HStack(spacing: 8) {
            Text("ROI").frame(minWidth: 88, maxWidth: 120, alignment: .leading)
            Text("Channel").frame(minWidth: 112, maxWidth: 150, alignment: .leading)
            Text("Area").frame(width: 78, alignment: .trailing)
            Text("Mean").frame(width: 66, alignment: .trailing)
            Text("StdDev").frame(width: 64, alignment: .trailing)
            Text("Median").frame(width: 58, alignment: .trailing)
            Text("Min–Max").frame(width: 92, alignment: .trailing)
            Text("IntDen").frame(width: 92, alignment: .trailing)
            if hasCells { Text("Cells").frame(width: 48, alignment: .trailing) }
            if hasSpots { Text("Spots").frame(width: 52, alignment: .trailing) }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.03))
    }

    private func measurementRow(_ res: ROIMeasurementResult, _ ch: ChannelROIMeasurement, hasCells: Bool, hasSpots: Bool) -> some View {
        let areaLabel = res.areaUm2.map { String(format: "%.2f µm²", $0) } ?? "\(Fmt.grouped(res.pixelCount)) px"
        let isSel = model.effectiveSelectedROIIDs.contains(res.roiID)
        return HStack(spacing: 8) {
            Text(verbatim: res.roiName)
                .foregroundStyle(isSel ? WorkbenchPalette.emerald : Darkroom.text)
                .fontWeight(isSel ? .semibold : .regular)
                .lineLimit(1)
                .frame(minWidth: 88, maxWidth: 120, alignment: .leading)
            HStack(spacing: 5) {
                Circle().fill(channelDotColor(for: ch)).frame(width: 6, height: 6)
                Text(verbatim: ch.channelLabel)
                    .foregroundStyle(ch.isPartner ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.text)
                    .lineLimit(1)
            }
            .frame(minWidth: 112, maxWidth: 150, alignment: .leading)
            Text(verbatim: areaLabel).frame(width: 78, alignment: .trailing)
            Text(verbatim: String(format: "%.1f", ch.mean))
                .foregroundStyle(Darkroom.text)
                .frame(width: 66, alignment: .trailing)
            Text(verbatim: String(format: "%.1f", ch.stdDev)).frame(width: 64, alignment: .trailing)
            Text(verbatim: String(format: "%.0f", ch.median)).frame(width: 58, alignment: .trailing)
            Text(verbatim: "\(ch.minValue)–\(ch.maxValue)").frame(width: 92, alignment: .trailing)
            Text(verbatim: Fmt.grouped(Int(ch.intDen.rounded()))).frame(width: 92, alignment: .trailing)
            if hasCells {
                Text(verbatim: res.cellCount.map(String.init) ?? "—")
                    .foregroundStyle(WorkbenchPalette.emerald)
                    .frame(width: 48, alignment: .trailing)
            }
            if hasSpots {
                Text(verbatim: res.spotCount.map(String.init) ?? "—")
                    .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                    .frame(width: 52, alignment: .trailing)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(isSel ? Color.white.opacity(0.04) : Color.clear)
    }
}
