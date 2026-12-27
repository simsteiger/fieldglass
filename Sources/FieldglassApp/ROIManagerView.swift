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
    @ViewState private var showShapeFilterPopover = false
    @ViewState private var showStatusFilterPopover = false
    @ViewState private var showHeaderOverflowPopover = false
    @ViewState private var showSelectedMorePopover = false
    @ViewState private var searchQuery = ""
    @ViewState private var shapeFilter: ROIShapeFilter = .all
    @ViewState private var curationFilter: ROICurationFilter = .all
    @ViewState private var sortOrder: ROISortOrder = .order
    @ViewState private var showSelectedROIOnly = false
    @ViewState private var channelFilter: Int = 0 // 0 = All, 1 = Primary, 2 = Partner
    @ViewState private var tableSortSpec: ScientificSortSpec? = nil
    @ViewState private var summarySortSpec: ScientificSortSpec? = nil
    @ViewState private var selectedTableRowID: String? = nil
    @ViewState private var showSummaryTable = false

    private var activeListFilterReasons: [String] {
        var reasons: [String] = []
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty { reasons.append("search “\(q)”") }
        if shapeFilter != .all { reasons.append("\(shapeFilter.rawValue) shape") }
        if curationFilter != .all { reasons.append("\(curationFilter.rawValue) filter") }
        return reasons
    }

    private var activeMeasurementFilterReasons: [String] {
        var reasons = activeListFilterReasons
        if showSelectedROIOnly { reasons.append("Selected Only") }
        if effectiveChannelFilter == 1 {
            reasons.append("Primary channel")
        } else if effectiveChannelFilter == 2 {
            reasons.append("Partner channel")
        }
        return reasons
    }

    private func resetROIFilters() {
        searchQuery = ""
        shapeFilter = .all
        curationFilter = .all
        showSelectedROIOnly = false
        channelFilter = 0
    }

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
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Export measurements folder (ROI CSV, mask stats, spots, RoiSet.zip & manifest)")

            Button { model.openActiveInFiji() } label: {
                Label("Fiji", systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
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
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Promote active Crop Box (X) or Ruler (R) into the ROI Manager (T)")
            }

            if let cid = model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init) {
                Button {
                    model.promoteMaskCellToROI(cellID: cid)
                } label: {
                    Label("Cell #\(cid)→ROI", systemImage: "hexagon")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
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
        let flaggedROICount = model.managedROIs.filter(\.isFlagged).count
        let visibleFlaggedCount = model.managedROIs.filter { $0.isFlagged && $0.isVisible }.count
        let hiddenROICount = model.managedROIs.filter { !$0.isVisible }.count

        return VStack(spacing: 0) {
            // Top controls: count + Auto-Center + Show + Auto-Save + Overflow menu
            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    Text(verbatim: "ROIs (\(filtered.count)\(filtered.count == model.managedROIs.count ? "" : "/\(model.managedROIs.count)"))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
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

                    if !model.managedROIs.isEmpty {
                        Button {
                            showHeaderOverflowPopover.toggle()
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showHeaderOverflowPopover))
                        .help("Selection & bulk ROI actions")
                        .popover(isPresented: $showHeaderOverflowPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 3) {
                                roiPopoverMenuRow(title: "Select All Visible (\(filtered.count))", symbol: "checkmark.square") {
                                    showHeaderOverflowPopover = false
                                    model.selectAllROIs(filtered)
                                }
                                roiPopoverMenuRow(title: "Invert Selection", symbol: "arrow.left.arrow.right") {
                                    showHeaderOverflowPopover = false
                                    model.invertROISelection(filtered)
                                }
                                if visibleFlaggedCount > 0 {
                                    roiPopoverMenuRow(title: "Hide Flagged (\(visibleFlaggedCount))", symbol: "eye.slash") {
                                        showHeaderOverflowPopover = false
                                        model.hideFlaggedManagedROIs()
                                    }
                                }
                                if hiddenROICount > 0 {
                                    roiPopoverMenuRow(title: "Delete Hidden (\(hiddenROICount))", symbol: "trash") {
                                        showHeaderOverflowPopover = false
                                        model.deleteHiddenManagedROIs()
                                    }
                                }
                                Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                roiPopoverMenuRow(title: "Clear All ROIs", symbol: "trash", tint: Darkroom.clipRed) {
                                    showHeaderOverflowPopover = false
                                    model.clearAllManagedROIs()
                                }
                            }
                            .padding(8)
                            .frame(width: 210)
                            .background(Darkroom.card)
                            .preferredColorScheme(.dark)
                        }
                    }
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

                // Compact single Filter row: Shape ▾ + Status ▾ (+ active removable tokens)
                HStack(spacing: 5) {
                    Button {
                        showShapeFilterPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Text(shapeFilter == .all ? "Shape" : shapeFilter.rawValue)
                            Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: shapeFilter != .all || showShapeFilterPopover))
                    .popover(isPresented: $showShapeFilterPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(ROIShapeFilter.allCases) { f in
                                roiPopoverCheckRow(title: f.rawValue, checked: shapeFilter == f) {
                                    shapeFilter = f
                                    showShapeFilterPopover = false
                                }
                            }
                        }
                        .padding(8)
                        .frame(width: 140)
                        .background(Darkroom.card)
                        .preferredColorScheme(.dark)
                    }

                    if !model.managedROIs.isEmpty {
                        Button {
                            showStatusFilterPopover.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Text(curationFilter == .all ? "Status" : curationFilter.rawValue)
                                Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter != .all || showStatusFilterPopover))
                        .popover(isPresented: $showStatusFilterPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 3) {
                                roiPopoverCheckRow(title: "All", checked: curationFilter == .all) {
                                    curationFilter = .all; showStatusFilterPopover = false
                                }
                                roiPopoverCheckRow(title: "Visible", checked: curationFilter == .visible) {
                                    curationFilter = .visible; showStatusFilterPopover = false
                                }
                                roiPopoverCheckRow(title: "Flagged\(flaggedROICount > 0 ? " (\(flaggedROICount))" : "")", checked: curationFilter == .flagged) {
                                    curationFilter = .flagged; showStatusFilterPopover = false
                                }
                                roiPopoverCheckRow(title: "Hidden\(hiddenROICount > 0 ? " (\(hiddenROICount))" : "")", checked: curationFilter == .hidden) {
                                    curationFilter = .hidden; showStatusFilterPopover = false
                                }
                            }
                            .padding(8)
                            .frame(width: 156)
                            .background(Darkroom.card)
                            .preferredColorScheme(.dark)
                        }
                    }

                    if shapeFilter != .all {
                        activeFilterToken(shapeFilter.rawValue) { shapeFilter = .all }
                    }
                    if curationFilter != .all {
                        activeFilterToken(curationFilter.rawValue) { curationFilter = .all }
                    }

                    Spacer(minLength: 0)
                }

                // Batch selection strip — shown ONLY when ≥ 1 ROI is selected!
                if multiCount >= 1 {
                    HStack(spacing: 4) {
                        Button("Invert") { model.invertROISelection(filtered) }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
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

                        Spacer(minLength: 0)

                        Button {
                            model.deleteSelectedROIs()
                        } label: {
                            Label("Del (\(multiCount))", systemImage: "trash")
                                .foregroundStyle(Darkroom.clipRed)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Delete \(multiCount) selected ROI(s) (⌘Z to undo)")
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
                    VStack(spacing: 6) {
                        Button {
                            model.setROIDrawTool(.rectangle)
                            model.window?.makeKeyAndOrderFront(nil)
                            model.window?.makeFirstResponder(model.canvas)
                        } label: {
                            Label("Draw Rectangle", systemImage: "rectangle")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                        .frame(maxWidth: 186)
                        .disabled(model.bundle == nil)

                        if model.spotROIRect != nil || model.ruler != nil {
                            Button {
                                model.addCurrentSelectionToROIManager()
                            } label: {
                                Label("Promote Active Selection", systemImage: "plus")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                            .frame(maxWidth: 186)
                        }

                        Button {
                            model.presentImportROIPanel()
                        } label: {
                            Label("Import .roi / RoiSet…", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                        .frame(maxWidth: 186)
                        .disabled(model.bundle == nil)
                    }
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if filtered.isEmpty {
                let reasons = activeListFilterReasons
                VStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Darkroom.amber)
                    Text(verbatim: "0 of \(model.managedROIs.count) ROI\(model.managedROIs.count == 1 ? "" : "s") match")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    if !reasons.isEmpty {
                        Text(verbatim: "Active filters: \(reasons.joined(separator: " · "))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 18)
                    }
                    Button("Reset Filters") {
                        resetROIFilters()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(filtered) { roi in
                            ROIManagerRowView(
                                model: model,
                                roi: roi,
                                ordered: filtered,
                                editingROIID: $editingROIID,
                                renameDraft: $renameDraft,
                                renameFieldFocused: $renameFieldFocused,
                                colorPickerROIID: $colorPickerROIID
                            )
                        }
                    }
                    .padding(8)
                }

                // Selected ROI(s) Direct Actions Footer — clean, symmetrical full-width actions
                if multiCount >= 2 {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(multiCount) Selected ROIs")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if model.hasActiveSegmentationMask {
                                Button {
                                    model.openMaskManager()
                                    model.extractActiveMaskStats(scope: .selectedROIs)
                                } label: {
                                    Label("Masks…", systemImage: "circle.hexagongrid")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Open Masks Manager scoped to these \(multiCount) selected ROIs")
                            }
                        }
                        if model.bundle?.isLabelMask != true {
                            HStack(spacing: 6) {
                                Button {
                                    model.openCellposeForActiveRegion(restrictToROI: true, scope: .selectedROIs)
                                } label: {
                                    Label("CellposeSAM (\(multiCount))", systemImage: "brain.head.profile")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                                .help("Run CellposeSAM strictly across these \(multiCount) ROIs (MPS/GPU)")

                                Button {
                                    model.runner.spotiflowROIScope = .selectedROIs
                                    model.openRunner(.spots)
                                } label: {
                                    Label("Spotiflow (\(multiCount))", systemImage: "sparkles")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                            }
                        }
                    }
                    .padding(9)
                    .background(Darkroom.card.opacity(0.65))
                } else if let selID = model.selectedROIID, let sel = model.managedROIs.first(where: { $0.id == selID }) {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 5) {
                            Text(verbatim: sel.name)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            if model.canUndo {
                                Button { model.performUndo() } label: {
                                    Image(systemName: "arrow.uturn.backward").font(.system(size: 9.5))
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Undo \(model.undoActionName ?? "") (⌘Z)")
                            }
                            Button {
                                showSelectedMorePopover.toggle()
                            } label: {
                                HStack(spacing: 3) {
                                    Text("More")
                                    Image(systemName: "chevron.down").font(.system(size: 7.5, weight: .semibold))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: showSelectedMorePopover))
                            .popover(isPresented: $showSelectedMorePopover, arrowEdge: .top) {
                                VStack(alignment: .leading, spacing: 3) {
                                    roiPopoverMenuRow(title: "Copy PNG", symbol: "doc.on.doc") {
                                        showSelectedMorePopover = false
                                        model.copyCroppedImageToClipboard(sel.bounds, title: sel.name)
                                    }
                                    roiPopoverMenuRow(title: "New Window", symbol: "macwindow.badge.plus") {
                                        showSelectedMorePopover = false
                                        model.openCropInNewWindow(sel.bounds, title: sel.name)
                                    }
                                    if model.canOpenZOrtho {
                                        roiPopoverMenuRow(title: "3D Z-View", symbol: "cube") {
                                            showSelectedMorePopover = false
                                            model.openZOrthoForRect(sel.bounds, title: sel.name)
                                        }
                                    }
                                    roiPopoverMenuRow(title: "Fiji Crop", symbol: "arrow.up.forward.app") {
                                        showSelectedMorePopover = false
                                        model.sendRectToFiji(sel.bounds, label: sel.name)
                                    }
                                    if model.bundle?.isLabelMask != true || model.hasActiveSegmentationMask {
                                        Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                    }
                                    if model.bundle?.isLabelMask != true {
                                        roiPopoverMenuRow(title: "Threshold ROI", symbol: "waveform.path.ecg") {
                                            showSelectedMorePopover = false
                                            model.openThresholdForROI(sel.id)
                                        }
                                        if (model.bundle?.channels.count ?? 0) >= 2 || model.compareBundle != nil {
                                            roiPopoverMenuRow(title: "Coloc ROI", symbol: "circle.lefthalf.filled.righthalf.striped.horizontal") {
                                                showSelectedMorePopover = false
                                                model.openColocalizationForROI(sel.id)
                                            }
                                        }
                                    }
                                    if model.hasActiveSegmentationMask {
                                        roiPopoverMenuRow(title: "Masks…", symbol: "circle.hexagongrid") {
                                            showSelectedMorePopover = false
                                            model.extractMaskStatsForROI(sel.id)
                                        }
                                    }
                                }
                                .padding(8)
                                .frame(width: 190)
                                .background(Darkroom.card)
                                .preferredColorScheme(.dark)
                            }
                        }

                        HStack(spacing: 6) {
                            if model.bundle?.isLabelMask != true {
                                Button { model.openCellposeForROI(sel.id) } label: {
                                    Label("CellposeSAM", systemImage: "brain.head.profile")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                                .help("Run CellposeSAM strictly inside \(sel.name) (adds new mask layer)")
                            } else {
                                Button { model.openCropInNewWindow(sel.bounds, title: sel.name) } label: {
                                    Label("New Window", systemImage: "macwindow.badge.plus")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                            }

                            Button { model.openExportForRect(sel.bounds) } label: {
                                Label("Export…", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                            .help("Crop & Export \(sel.name)")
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

    private func activeFilterToken(_ label: String, onClear: @escaping () -> Void) -> some View {
        Button(action: onClear) {
            HStack(spacing: 3) {
                Text(verbatim: label)
                    .font(.system(size: 10, weight: .medium))
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.11), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Clear \(label) filter")
    }

    private func roiPopoverMenuRow(title: String, symbol: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5))
                    .foregroundStyle(tint ?? Darkroom.secondary)
                    .frame(width: 15)
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(tint ?? Darkroom.text)
                Spacer()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func roiPopoverCheckRow(title: String, checked: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: checked ? "checkmark" : "")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .frame(width: 12)
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: checked ? .semibold : .regular))
                    .foregroundStyle(checked ? Darkroom.text : Darkroom.secondary)
                Spacer()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(checked ? Color.white.opacity(0.10) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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

    private struct ROIMeasurementTableEntry {
        let rowID: String
        let result: ROIMeasurementResult
        let channel: ChannelROIMeasurement
        let isFlagged: Bool
        let isVisible: Bool
    }

    private func shortROITypeName(_ type: ImageJROI.ShapeType) -> String {
        switch type {
        case .rect: return "Rect"
        case .oval: return "Oval"
        case .polygon: return "Poly"
        case .freehand: return "Free"
        case .traced: return "Trace"
        case .line: return "Line"
        case .polyline: return "PLine"
        case .freeline: return "FLine"
        case .angle: return "Angle"
        case .point: return "Pts"
        case .noRoi: return "Empty"
        }
    }

    private func displayChannelName(for ch: ChannelROIMeasurement) -> String {
        var clean = ch.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if ch.isPartner && clean.lowercased().hasPrefix("partner:") {
            let stripped = String(clean.dropFirst("partner:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty { clean = stripped }
        }
        if let range = clean.range(of: "·") {
            let after = clean[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !after.isEmpty { return after }
        }
        return clean
    }

    private func buildMeasurementTableModel(
        from measurements: [ROIMeasurementResult]
    ) -> (
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        entryByRowID: [String: ROIMeasurementTableEntry]
    ) {
        let roiByID = Dictionary(uniqueKeysWithValues: model.managedROIs.map { ($0.id, $0) })
        let hasCalibratedArea = measurements.contains { $0.areaUm2 != nil }
        let hasCells = measurements.contains { $0.cellCount != nil } || model.hasActiveSegmentationMask
        let spotsLoaded = (model.effectiveSpotiflow != nil)
            || measurements.contains { $0.spotCount != nil || $0.channels.contains { $0.spotCount != nil } }

        var columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "roi", title: "ROI", width: .flexible(min: 88, ideal: 112, max: 168), alignment: .leading),
            ScientificTableColumn(id: "type", title: "Type", width: .fixed(60), alignment: .leading),
            ScientificTableColumn(id: "channel", title: "Channel", width: .flexible(min: 96, ideal: 122, max: 180), alignment: .leading),
            ScientificTableColumn(
                id: "area",
                title: hasCalibratedArea ? "Area (µm²)" : "Area (px)",
                width: .fixed(82),
                alignment: .trailing
            ),
            ScientificTableColumn(id: "mean", title: "Mean", width: .fixed(64), alignment: .trailing),
            ScientificTableColumn(id: "median", title: "Median", width: .fixed(58), alignment: .trailing),
            ScientificTableColumn(id: "sd", title: "SD", width: .fixed(58), alignment: .trailing),
            ScientificTableColumn(id: "min", title: "Min", width: .fixed(52), alignment: .trailing),
            ScientificTableColumn(id: "max", title: "Max", width: .fixed(54), alignment: .trailing),
            ScientificTableColumn(id: "intDen", title: "IntDen", width: .fixed(84), alignment: .trailing),
        ]
        if hasCells {
            columns.append(ScientificTableColumn(
                id: "cells",
                title: "Cells",
                width: .fixed(50),
                alignment: .trailing,
                help: "Unique segmented mask cells intersecting this ROI"
            ))
        }
        columns.append(ScientificTableColumn(
            id: "chSpots",
            title: "Ch Spots",
            width: .fixed(66),
            alignment: .trailing,
            help: "Per-channel spots inside this ROI (ROI total exported as ROI_Total_Spots)"
        ))
        columns.append(ScientificTableColumn(
            id: "flag",
            title: "Flag",
            width: .fixed(56),
            alignment: .center,
            help: "ROI curation flag status"
        ))

        let selectedROIIDs = model.effectiveSelectedROIIDs
        var rows: [ScientificTableRow] = []
        var entryByRowID: [String: ROIMeasurementTableEntry] = [:]

        for res in measurements {
            let managed = roiByID[res.roiID]
            let isFlagged = managed?.isFlagged ?? false
            let isVisible = managed?.isVisible ?? true
            let isSelROI = selectedROIIDs.contains(res.roiID)
            let areaText: String = {
                if hasCalibratedArea {
                    if let a = res.areaUm2 { return String(format: "%.2f", a) }
                    return "\(Fmt.grouped(res.pixelCount)) px"
                }
                return Fmt.grouped(res.pixelCount)
            }()
            let areaSort = res.areaUm2 ?? Double(res.pixelCount)
            let isSingleChannel = res.channels.count == 1

            for ch in res.channels {
                let rowID = "\(res.roiID.uuidString)::\(ch.id)"
                let dotColor = channelDotColor(for: ch)

                // CRITICAL [P0 4.1]: Display strictly per-channel `ch.spotCount`, NEVER repeat ROI-total `res.spotCount` across channels!
                let chSpotsCell: ScientificCellContent = {
                    if let n = ch.spotCount {
                        let secondary: String? = (isSingleChannel && res.spotCount != nil && res.spotCount != n)
                            ? "(\(res.spotCount!))"
                            : nil
                        return ScientificCellContent(
                            "\(n)",
                            secondaryText: secondary,
                            textColor: n > 0 ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: Double(n)
                        )
                    }
                    if spotsLoaded && !ch.isPartner {
                        return ScientificCellContent(
                            "0",
                            textColor: Darkroom.tertiary,
                            isMonospaced: true,
                            sortNumber: 0
                        )
                    }
                    return .dash
                }()

                let cellsCell: ScientificCellContent = {
                    if let cc = res.cellCount {
                        return ScientificCellContent(
                            "\(cc)",
                            textColor: cc > 0 ? WorkbenchPalette.emerald : Darkroom.tertiary,
                            isMonospaced: true,
                            sortNumber: Double(cc)
                        )
                    }
                    return .dash
                }()

                let flagCell: ScientificCellContent = isFlagged
                    ? ScientificCellContent(
                        "",
                        badge: ScientificCellBadge("Flag", color: Darkroom.amber),
                        sortNumber: 1,
                        sortText: "Flagged"
                    )
                    : ScientificCellContent(
                        "—",
                        textColor: Darkroom.tertiary,
                        sortNumber: 0,
                        sortText: ""
                    )

                let partnerCyan = Color(red: 0.14, green: 0.92, blue: 1.0)
                let channelDisplayText = displayChannelName(for: ch)

                var cells: [String: ScientificCellContent] = [
                    "roi": ScientificCellContent(
                        res.roiName,
                        textColor: isSelROI ? WorkbenchPalette.emerald : Darkroom.text,
                        isBold: isSelROI
                    ),
                    "type": ScientificCellContent(
                        shortROITypeName(res.roiType),
                        textColor: Darkroom.secondary,
                        sortText: res.roiType.displayName,
                        help: res.roiType.displayName
                    ),
                    "channel": ScientificCellContent(
                        channelDisplayText,
                        dotColor: dotColor,
                        leadingBadge: ch.isPartner ? ScientificCellBadge("P", color: partnerCyan) : nil,
                        textColor: ch.isPartner ? partnerCyan : Darkroom.text,
                        sortText: ch.channelLabel,
                        help: ch.channelLabel
                    ),
                    "area": ScientificCellContent(
                        areaText,
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: areaSort
                    ),
                    "mean": ScientificCellContent(
                        String(format: "%.1f", ch.mean),
                        textColor: Darkroom.text,
                        isMonospaced: true,
                        sortNumber: ch.mean
                    ),
                    "median": ScientificCellContent(
                        String(format: "%.0f", ch.median),
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: ch.median
                    ),
                    "sd": ScientificCellContent(
                        String(format: "%.1f", ch.stdDev),
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: ch.stdDev
                    ),
                    "min": ScientificCellContent(
                        "\(ch.minValue)",
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: Double(ch.minValue)
                    ),
                    "max": ScientificCellContent(
                        "\(ch.maxValue)",
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: Double(ch.maxValue)
                    ),
                    "intDen": ScientificCellContent(
                        Fmt.grouped(Int(ch.intDen.rounded())),
                        textColor: Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: ch.intDen
                    ),
                    "chSpots": chSpotsCell,
                    "flag": flagCell,
                ]
                if hasCells {
                    cells["cells"] = cellsCell
                }

                let entry = ROIMeasurementTableEntry(
                    rowID: rowID,
                    result: res,
                    channel: ch,
                    isFlagged: isFlagged,
                    isVisible: isVisible
                )
                entryByRowID[rowID] = entry
                rows.append(ScientificTableRow(
                    id: rowID,
                    cells: cells,
                    isFlagged: isFlagged,
                    isDimmed: !isVisible,
                    rowTint: isSelROI ? Color.white.opacity(0.035) : nil
                ))
            }
        }
        return (columns, rows, entryByRowID)
    }

    private func formatSortedROIMeasurementRows(
        _ entries: [ROIMeasurementTableEntry],
        delimiter: String
    ) -> String {
        func escape(_ value: String) -> String {
            if delimiter == "," {
                if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                    return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return value
            }
            return value
                .replacingOccurrences(of: delimiter, with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
        }
        let includeCells = entries.contains { $0.result.cellCount != nil }
        let includeSpots = entries.contains { $0.result.spotCount != nil || $0.channel.spotCount != nil }
        let includeFlag = entries.contains { $0.isFlagged }

        var headerCols = [
            "ROI", "Type", "Channel", "Pixels", "Area_um2", "Perim_px", "Perim_um",
            "Centroid_X", "Centroid_Y", "Mean", "StdDev", "Median", "Min", "Max", "IntDen", "RawIntDen",
        ]
        if includeCells { headerCols.append("Mask_Cells") }
        if includeSpots {
            headerCols.append("Channel_Spots")
            headerCols.append("ROI_Total_Spots")
        }
        if includeFlag { headerCols.append("Flagged") }

        var lines = [headerCols.joined(separator: delimiter)]
        lines.reserveCapacity(entries.count + 1)
        for entry in entries {
            let r = entry.result
            let ch = entry.channel
            let areaStr = r.areaUm2.map { String(format: "%.4f", $0) } ?? ""
            let perimUmStr = r.perimeterUm.map { String(format: "%.4f", $0) } ?? ""
            var cols = [
                escape(r.roiName),
                escape(r.roiType.displayName),
                escape(ch.channelLabel),
                String(r.pixelCount),
                areaStr,
                String(format: "%.2f", r.perimeterPx),
                perimUmStr,
                String(format: "%.2f", r.centroidX),
                String(format: "%.2f", r.centroidY),
                String(format: "%.3f", ch.mean),
                String(format: "%.3f", ch.stdDev),
                String(format: "%.1f", ch.median),
                String(ch.minValue),
                String(ch.maxValue),
                String(format: "%.2f", ch.intDen),
                String(format: "%.0f", ch.rawIntDen),
            ]
            if includeCells { cols.append(r.cellCount.map(String.init) ?? "") }
            if includeSpots {
                cols.append(ch.spotCount.map(String.init) ?? "")
                cols.append(r.spotCount.map(String.init) ?? "")
            }
            if includeFlag { cols.append(entry.isFlagged ? "1" : "0") }
            lines.append(cols.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func exportAllMeasurementsCSV(_ measurements: [ROIMeasurementResult]) {
        guard !measurements.isEmpty else {
            model.flashStatus("No ROI measurements to export")
            return
        }
        let stem = model.bundle?.title ?? "Fieldglass"
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Export All ROI Measurements (CSV)",
            defaultFilename: "\(stem)_measurements.csv",
            allowedContentTypes: [.commaSeparatedText],
            content: ROIMeasurementEngine.formatTable(measurements, delimiter: ","),
            successStatus: { dest in
                "Exported \(measurements.count) ROI measurement\(measurements.count == 1 ? "" : "s") to \(dest.lastPathComponent)"
            },
            model: model
        )
    }

    private var measurementTablePane: some View {
        let rows = displayedMeasurements
        let totalCount = model.roiMeasurements.count
        let hasPartner = hasPartnerMeasurements
        let isFiltered = rows.count < totalCount || effectiveChannelFilter != 0
        let totalAreaUm2: Double? = {
            let areas = rows.compactMap(\.areaUm2)
            return areas.isEmpty ? nil : areas.reduce(0, +)
        }()

        let tableModel = buildMeasurementTableModel(from: rows)
        let sortedTableRows = ScientificDataTableSorter.sort(tableModel.rows, by: tableSortSpec)
        let sortedEntries = sortedTableRows.compactMap { tableModel.entryByRowID[$0.id] }
        let activeSelectedRowID: String? = {
            if let explicit = selectedTableRowID, tableModel.entryByRowID[explicit] != nil {
                return explicit
            }
            if let selROI = model.selectedROIID {
                return sortedTableRows.first(where: { tableModel.entryByRowID[$0.id]?.result.roiID == selROI })?.id
            }
            return nil
        }()

        var availableChannels: [String] = []
        var seenCh = Set<String>()
        for r in rows {
            for ch in r.channels where seenCh.insert(ch.channelLabel).inserted {
                availableChannels.append(ch.channelLabel)
            }
        }
        let flaggedROIIDs = Set(model.managedROIs.filter(\.isFlagged).map(\.id))
        let summaryResult = SummaryTableEngine.summarizeROIs(
            rows,
            config: model.sharedSummaryConfig,
            flaggedROIIDs: flaggedROIIDs
        )
        let stem = model.bundle?.title ?? "Fieldglass"

        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Measurements")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .fixedSize()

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
                        .fixedSize()
                }

                if model.managedROIs.count > 1 {
                    Button(showSelectedROIOnly ? "Selected Only" : "All Filtered") {
                        showSelectedROIOnly.toggle()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showSelectedROIOnly))
                    .fixedSize()
                }

                if hasPartner {
                    HStack(spacing: 2) {
                        ForEach([(0, "All Ch"), (1, "Primary"), (2, "Partner")], id: \.0) { code, label in
                            Button(label) { channelFilter = code }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: channelFilter == code))
                        }
                    }
                    .fixedSize()
                }

                Spacer(minLength: 4)

                Button { model.measureManagedROIs() } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Recompute measurements now")

                let showingSummary = showSummaryTable && !rows.isEmpty
                TableExportToolbarButtons(
                    showSummary: showingSummary,
                    isDisabled: showingSummary ? summaryResult.rows.isEmpty : sortedEntries.isEmpty,
                    detailCopyLabel: isFiltered ? "Copy Filtered TSV" : "Copy TSV",
                    detailCSVLabel: isFiltered ? "Filtered CSV…" : "CSV…",
                    copyHelp: showingSummary
                        ? "Copy the displayed ROI summary table as TSV"
                        : (isFiltered
                           ? "Copy the \(sortedEntries.count) filtered & sorted ROI rows shown below as TSV"
                           : "Copy all ROI measurements shown below in current sort order as TSV"),
                    csvHelp: showingSummary
                        ? "Export the displayed ROI summary table as CSV"
                        : (isFiltered
                           ? "Export the \(sortedEntries.count) filtered & sorted ROI rows as CSV"
                           : "Export ROI measurements in current sort order as CSV"),
                    onCopyTSV: {
                        let prefix = isFiltered ? "Copied \(rows.count) filtered" : "Copied \(rows.count)"
                        ClipboardAndSaveHelper.exportSummaryOrDetailTSV(
                            showSummary: showingSummary,
                            summary: summaryResult,
                            summarySortSpec: summarySortSpec,
                            detailTSV: { formatSortedROIMeasurementRows(sortedEntries, delimiter: "\t") },
                            summaryStatus: "Copied ROI summary TSV (\(summaryResult.rows.count) rows)",
                            detailStatus: "\(prefix) ROI measurement\(rows.count == 1 ? "" : "s") (\(sortedEntries.count) rows, TSV)",
                            model: model
                        )
                    },
                    onExportCSV: {
                        ClipboardAndSaveHelper.exportSummaryOrDetailCSV(
                            showSummary: showingSummary,
                            summary: summaryResult,
                            summarySortSpec: summarySortSpec,
                            detailCSV: { formatSortedROIMeasurementRows(sortedEntries, delimiter: ",") },
                            summaryFilename: "\(stem)_roi_summary.csv",
                            detailFilename: isFiltered ? "\(stem)_filtered_measurements.csv" : "\(stem)_measurements.csv",
                            summaryTitle: "Export ROI Summary (CSV)",
                            detailTitle: isFiltered ? "Export Filtered ROI Measurements (CSV)" : "Export ROI Measurements (CSV)",
                            summarySuccessStatus: { dest, count in
                                "Exported ROI summary (\(count) rows) to \(dest.lastPathComponent)"
                            },
                            detailSuccessStatus: { dest in
                                "Exported \(rows.count) ROI measurement\(rows.count == 1 ? "" : "s") (\(sortedEntries.count) rows) to \(dest.lastPathComponent)"
                            },
                            model: model
                        )
                    }
                )

                if !showingSummary && isFiltered && totalCount > 0 {
                    Button("All CSV…") {
                        exportAllMeasurementsCSV(model.roiMeasurements)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Export all \(totalCount) unfiltered ROI measurements as CSV")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            if model.isDepthColorProjectionActive {
                Divider().overlay(Darkroom.hairline)
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.amber)
                    Text("Depth-Color Z-projection is visual-only — switch to Max Intensity (MIP) to measure fluorescence intensities.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("Switch to Max (MIP)") {
                        model.setZProjectionMode(.max)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Darkroom.amber.opacity(0.11))
            }

            if !rows.isEmpty {
                Divider().overlay(Darkroom.hairline)
                ScientificSummaryBar(
                    summary: summaryResult,
                    config: Binding(
                        get: { model.sharedSummaryConfig },
                        set: { model.sharedSummaryConfig = $0 }
                    ),
                    availableGroupings: [.byChannel, .overall, .byROI, .byFlagStatus],
                    availableChannels: availableChannels,
                    effectiveGrouping: summaryResult.effectiveGrouping,
                    showCategoryToggles: true,
                    showSummaryTable: $showSummaryTable,
                    summarySortSpec: summarySortSpec,
                    hideDuplicateTSVCSV: showSummaryTable,
                    suggestedCSVFilename: "\(stem)_roi_summary.csv",
                    exportDirectoryURL: model.bundle?.sourceDirectory,
                    onFeedback: { model.flashStatus($0) }
                )
            }

            Divider().overlay(Darkroom.hairline)

            if showSummaryTable && !rows.isEmpty {
                ScientificSummaryTableView(result: summaryResult, sortSpec: $summarySortSpec)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if sortedTableRows.isEmpty && isFiltered && totalCount > 0 {
                let reasons = activeMeasurementFilterReasons
                VStack(spacing: 10) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Darkroom.amber)
                    Text("No ROI measurements match the active filter")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: reasons.isEmpty
                         ? "Broaden your search, shape, or curation filter to view measurements."
                         : "Active filters: \(reasons.joined(separator: " · "))")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Button("Reset Filters") {
                        resetROIFilters()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Darkroom.canvas)
            } else {
                ScientificDataTable(
                    columns: tableModel.columns,
                    rows: sortedTableRows,
                    sortSpec: $tableSortSpec,
                    selectedRowID: activeSelectedRowID,
                    onSelectRow: { row in
                        selectedTableRowID = row.id
                        if let entry = tableModel.entryByRowID[row.id] {
                            model.selectROI(entry.result.roiID, inOrderedList: visibleROIs)
                        }
                    },
                    onDoubleClickRow: { row in
                        if let entry = tableModel.entryByRowID[row.id] {
                            model.zoomToManagedROI(entry.result.roiID)
                        }
                    },
                    emptyTitle: "No ROI measurements yet",
                    emptySubtitle: "Measurements update as you draw, move, resize, or import ROIs.",
                    preSorted: true,
                    rowContextMenu: { row in
                        if let entry = tableModel.entryByRowID[row.id] {
                            let roiID = entry.result.roiID
                            let roiName = entry.result.roiName
                            Button("Zoom to \(roiName)") { model.zoomToManagedROI(roiID) }
                            Button(entry.isFlagged ? "Unflag \(roiName)" : "Flag \(roiName)") {
                                model.toggleFlagManagedROI(roiID)
                            }
                            if model.hasActiveSegmentationMask {
                                Button("Inspect Masks in \(roiName)…") {
                                    model.extractMaskStatsForROI(roiID)
                                }
                            }
                            Divider()
                            Button("Delete \(roiName)", role: .destructive) {
                                model.removeManagedROI(roiID)
                            }
                        }
                    }
                )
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
}

private struct ROIManagerRowView: View {
    let model: AppModel
    let roi: ImageJROI
    let ordered: [ImageJROI]
    @Binding var editingROIID: UUID?
    @Binding var renameDraft: String
    var renameFieldFocused: FocusState<Bool>.Binding
    @Binding var colorPickerROIID: UUID?

    @ViewState private var isRowHovered = false
    @ViewState private var showRowActionsPopover = false

    var body: some View {
        let selIDs = model.effectiveSelectedROIIDs
        let isSelected = selIDs.contains(roi.id)
        let isPrimary = model.selectedROIID == roi.id
        let revealSecondary = isRowHovered || isSelected
        let r = Double((roi.strokeColorARGB >> 16) & 0xFF) / 255.0
        let g = Double((roi.strokeColorARGB >> 8) & 0xFF) / 255.0
        let b = Double(roi.strokeColorARGB & 0xFF) / 255.0
        let swatch = Color(red: r, green: g, blue: b)
        let roiMeas = model.roiMeasurements.first(where: { $0.roiID == roi.id })
        let umArea: String? = {
            guard let pxUm = model.bundle?.physicalSizeXUm, pxUm > 0,
                  let a = roiMeas?.areaUm2 else { return nil }
            return String(format: "%.2f µm²", a)
        }()

        HStack(spacing: 6) {
            Button {
                model.selectROI(roi.id, toggleMulti: true, inOrderedList: ordered)
            } label: {
                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                    .font(.system(size: 11))
                    .foregroundStyle(isSelected ? swatch : Darkroom.tertiary)
            }
            .buttonStyle(.plain)
            .help("Toggle selection for batch actions")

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
                HStack(spacing: 6) {
                    ForEach(AppModel.roiPaletteNamed, id: \.argb) { sw in
                        let c = Color(
                            red: Double((sw.argb >> 16) & 0xFF) / 255.0,
                            green: Double((sw.argb >> 8) & 0xFF) / 255.0,
                            blue: Double(sw.argb & 0xFF) / 255.0
                        )
                        Button {
                            model.setManagedROIColor(roi.id, argb: sw.argb)
                            colorPickerROIID = nil
                        } label: {
                            Circle().fill(c).frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(roi.strokeColorARGB == sw.argb ? Color.white : Color.white.opacity(0.25),
                                                               lineWidth: roi.strokeColorARGB == sw.argb ? 2 : 0.8))
                        }
                        .buttonStyle(.plain)
                        .help(sw.name)
                    }
                }
                .padding(8)
                .background(Darkroom.card)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if editingROIID == roi.id {
                        TextField("ROI name", text: $renameDraft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5, weight: .semibold))
                            .focused(renameFieldFocused)
                            .onAppear { renameFieldFocused.wrappedValue = true }
                            .onSubmit {
                                model.renameManagedROI(roi.id, to: renameDraft)
                                editingROIID = nil
                                renameFieldFocused.wrappedValue = false
                            }
                            .onExitCommand {
                                editingROIID = nil
                                renameFieldFocused.wrappedValue = false
                            }
                    } else {
                        Text(verbatim: roi.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .onTapGesture(count: 2) {
                                renameDraft = roi.name
                                editingROIID = roi.id
                                renameFieldFocused.wrappedValue = true
                            }
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 6) {
                        if roi.isFlagged {
                            Button { model.toggleFlagManagedROI(roi.id) } label: {
                                Image(systemName: "flag.fill").font(.system(size: 9.5))
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Darkroom.amber)
                            .help("Unflag \(roi.name)")
                        }

                        Button { model.toggleManagedROIVisibility(roi.id) } label: {
                            Image(systemName: roi.isVisible ? "eye" : "eye.slash").font(.system(size: 10.5))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(roi.isVisible ? Darkroom.secondary : Darkroom.tertiary)
                        .help("Toggle ROI visibility on canvas")

                        if revealSecondary || showRowActionsPopover {
                            Button { showRowActionsPopover.toggle() } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .frame(width: 16, height: 14)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(showRowActionsPopover ? Darkroom.text : Darkroom.secondary)
                            .help("ROI actions for \(roi.name)")
                            .popover(isPresented: $showRowActionsPopover, arrowEdge: .trailing) {
                                VStack(alignment: .leading, spacing: 3) {
                                    rowActionPopoverButton(
                                        title: roi.isFlagged ? "Unflag ROI" : "Flag ROI",
                                        symbol: roi.isFlagged ? "flag.slash" : "flag",
                                        tint: roi.isFlagged ? Darkroom.amber : nil
                                    ) {
                                        showRowActionsPopover = false
                                        model.toggleFlagManagedROI(roi.id)
                                    }
                                    rowActionPopoverButton(title: "Open in New Window", symbol: "macwindow.badge.plus") {
                                        showRowActionsPopover = false
                                        model.openCropInNewWindow(roi.bounds, title: roi.name)
                                    }
                                    rowActionPopoverButton(title: "Duplicate", symbol: "plus.square.on.square") {
                                        showRowActionsPopover = false
                                        model.duplicateManagedROI(roi.id)
                                    }
                                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                    rowActionPopoverButton(title: "Delete ROI", symbol: "trash", tint: Darkroom.clipRed) {
                                        showRowActionsPopover = false
                                        model.removeManagedROI(roi.id)
                                    }
                                }
                                .padding(7)
                                .frame(width: 176)
                                .background(Darkroom.card)
                                .preferredColorScheme(.dark)
                            }
                        }
                    }
                    .fixedSize()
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
                            Button {
                                model.extractMaskStatsForROI(roi.id)
                            } label: {
                                HStack(spacing: 3) {
                                    Text(verbatim: "\(cc) cell\(cc == 1 ? "" : "s")")
                                    Image(systemName: "arrow.up.forward")
                                        .font(.system(size: 7, weight: .bold))
                                }
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 1.5)
                                .foregroundStyle(WorkbenchPalette.emerald)
                                .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                            }
                            .buttonStyle(.plain)
                            .help("Open Masks Manager scoped to \(roi.name)")
                        }
                        if let sc = roiMeas?.spotCount {
                            Text(verbatim: "\(sc) spot\(sc == 1 ? "" : "s")")
                                .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                                .padding(.horizontal, 5).padding(.vertical, 1.5)
                                .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                                .background(Capsule().fill(Color(red: 0.14, green: 0.92, blue: 1.0).opacity(0.14)))
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(isSelected ? Color.white.opacity(isPrimary ? 0.12 : 0.08) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isSelected ? swatch.opacity(isPrimary ? 0.80 : 0.45) : Darkroom.hairline))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onHover { inside in
            isRowHovered = inside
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
                renameFieldFocused.wrappedValue = true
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
                Button("Inspect Masks in ROI…") {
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

    private func rowActionPopoverButton(title: String, symbol: String, tint: Color? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5))
                    .foregroundStyle(tint ?? Darkroom.secondary)
                    .frame(width: 15)
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(tint ?? Darkroom.text)
                Spacer()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
