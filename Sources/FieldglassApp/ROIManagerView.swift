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
    var initialSummaryMode: Bool = false
    @ViewState private var editingROIID: UUID?
    @ViewState private var renameDraft: String = ""
    @ViewState private var renameDidCancel: Bool = false
    @FocusState private var focusedRenameROIID: UUID?
    @FocusState private var isROISearchFocused: Bool
    @FocusState private var isCounterClassFieldFocused: Bool
    @ViewState private var colorPickerROIID: UUID?
    @ViewState private var batchColorPopover = false
    @ViewState private var showFilterPopover = false
    @ViewState private var showHeaderOverflowPopover = false
    @ViewState private var showHeaderMorePopover = false
    @ViewState private var headerWidth: CGFloat = 1040
    @ViewState private var showBatchCoordinatesPopover = false
    @ViewState private var showBatchMasksPopover = false
    @ViewState private var showSelectedMorePopover = false
    @ViewState private var showMeasOverflowPopover = false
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
    @ViewState private var editingCounterClass: Int? = nil
    @ViewState private var counterClassNameDraft: String = ""
    @ViewState private var showCounterClearPopover = false

    private func beginRename(for roi: ImageJROI) {
        if let prevID = editingROIID, prevID != roi.id, !renameDidCancel {
            model.renameManagedROI(prevID, to: renameDraft)
        }
        renameDidCancel = false
        renameDraft = roi.name
        editingROIID = roi.id
        focusedRenameROIID = roi.id
    }

    private var effectiveSelectedOnly: Bool {
        showSelectedROIOnly && !model.effectiveSelectedROIIDs.isEmpty
    }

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
        if effectiveSelectedOnly { reasons.append("Selected Only") }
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
            if model.isCellCounterMode {
                Divider().overlay(Darkroom.hairline)
                cellCounterBar
            }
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
        .preferredColorScheme(.dark)
        .onAppear {
            if initialSummaryMode {
                showSummaryTable = true
            }
            if !model.effectiveExportROIs().isEmpty {
                model.measureManagedROIs()
            }
        }
        .onChange(of: model.loadToken) { _, _ in
            editingROIID = nil
            renameDraft = ""
            renameDidCancel = false
            focusedRenameROIID = nil
            isCounterClassFieldFocused = false
            colorPickerROIID = nil
            batchColorPopover = false
            showFilterPopover = false
            showHeaderOverflowPopover = false
            showHeaderMorePopover = false
            showBatchCoordinatesPopover = false
            showBatchMasksPopover = false
            showSelectedMorePopover = false
            showMeasOverflowPopover = false
            selectedTableRowID = nil
            editingCounterClass = nil
            counterClassNameDraft = ""
            showCounterClearPopover = false
        }
        .onChange(of: focusedRenameROIID) { oldID, newID in
            if let lostID = oldID, newID != lostID {
                if editingROIID == lostID {
                    if !renameDidCancel {
                        model.renameManagedROI(lostID, to: renameDraft)
                    }
                    editingROIID = nil
                }
                renameDidCancel = false
            }
        }
        .onChange(of: "\(model.compareGeneration)-\(hasPartnerMeasurements)") { _, _ in
            if (model.compareBundle == nil || !hasPartnerMeasurements) && channelFilter != 0 {
                channelFilter = 0
            }
        }
        .onChange(of: model.focusSearchSignal) { _, _ in
            if model.focusSearchTargetKind == .roiManager {
                isROISearchFocused = true
            }
        }
        .onChange(of: model.roiSelectAllSignal) { _, _ in
            let list = visibleROIs
            if !list.isEmpty {
                model.selectAllROIs(list)
            }
        }
        .onChange(of: model.selectedROIID) { _, newROIID in
            guard let explicit = selectedTableRowID else { return }
            let isSynthetic = explicit.hasPrefix("\(AppModel.syntheticCropROIID.uuidString)::")
            if let newROIID {
                if !explicit.hasPrefix("\(newROIID.uuidString)::") {
                    selectedTableRowID = nil
                }
            } else if !isSynthetic {
                selectedTableRowID = nil
            }
        }
        .onChange(of: model.effectiveSelectedROIIDs.isEmpty) { _, isEmpty in
            if isEmpty && showSelectedROIOnly {
                showSelectedROIOnly = false
            }
        }
    }

    private var headerBar: some View {
        let isCompactHeader = headerWidth <= 940
        let coordROIs = headerCoordinateROIs
        return HStack(spacing: isCompactHeader ? 6 : 8) {
            Image(systemName: "selection.pin.in.out")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("ROI Manager")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            Spacer(minLength: 6)

            Button { model.presentImportROIPanel() } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Import Fiji / ImageJ .roi or RoiSet.zip")

            Button {
                showHeaderMorePopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("More")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showHeaderMorePopover))
            .fixedSize()
            .help("Global ROI Manager actions: Save RoiSet.zip, export coordinates, open in Fiji, Auto-Save, or Clear All")
            .popover(isPresented: $showHeaderMorePopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    roiPopoverMenuRow(
                        title: "Save RoiSet.zip…",
                        symbol: "archivebox",
                        enabled: !model.effectiveExportROIs().isEmpty
                    ) {
                        showHeaderMorePopover = false
                        model.presentExportRoiSetPanel()
                    }
                    roiPopoverMenuRow(
                        title: "Save ROIs + Masks Bundle…",
                        symbol: "externaldrive.badge.plus",
                        enabled: model.bundle != nil
                    ) {
                        showHeaderMorePopover = false
                        model.presentSaveROIsAndMasksPackagePanel()
                    }
                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                    Text(verbatim: "Coordinates · \(coordROIs.count) ROI\(coordROIs.count == 1 ? "" : "s")")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.horizontal, 7)
                        .padding(.top, 2)
                        .padding(.bottom, 2)
                    roiPopoverMenuRow(
                        title: "Copy Coordinates (TSV)",
                        symbol: "doc.on.clipboard",
                        enabled: !coordROIs.isEmpty
                    ) {
                        showHeaderMorePopover = false
                        ROICoordinatesExportActions.copyTSV(rois: coordROIs, model: model)
                    }
                    roiPopoverMenuRow(
                        title: "Save Coordinates (CSV)…",
                        symbol: "tablecells",
                        enabled: !coordROIs.isEmpty
                    ) {
                        showHeaderMorePopover = false
                        ROICoordinatesExportActions.saveCSV(rois: coordROIs, slugOverride: nil, model: model)
                    }
                    roiPopoverMenuRow(
                        title: "Save Coordinates (GeoJSON)…",
                        symbol: "curlybraces",
                        enabled: !coordROIs.isEmpty
                    ) {
                        showHeaderMorePopover = false
                        ROICoordinatesExportActions.saveGeoJSON(rois: coordROIs, slugOverride: nil, model: model)
                    }
                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                    roiPopoverMenuRow(
                        title: "Open in Fiji ROI Manager",
                        symbol: "arrow.up.forward.app",
                        enabled: model.bundle != nil
                    ) {
                        showHeaderMorePopover = false
                        model.openActiveInFiji()
                    }
                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                    DarkroomSwitchToggle(
                        "Auto-Save Sidecar",
                        isOn: Binding(
                            get: { model.autoSaveROIsAndMasks },
                            set: { model.setAutoSaveROIsAndMasks($0) }
                        ),
                        helpText: "Automatically save ROI & mask edits to sidecar files next to the image",
                        fill: true
                    )
                    if !model.managedROIs.isEmpty {
                        roiPopoverMenuRow(
                            title: "Clear All ROIs",
                            symbol: "trash",
                            tint: Darkroom.clipRed
                        ) {
                            showHeaderMorePopover = false
                            model.clearAllManagedROIs()
                        }
                    }
                }
                .padding(8)
                .frame(width: 244)
                .background(Darkroom.card)
                .preferredColorScheme(.dark)
            }

            Button { ExportDataBridge.presentDataBundleFolderExport(model: model) } label: {
                Label(isCompactHeader ? "Export…" : "Export Data Bundle…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .fixedSize()
            .disabled(model.bundle == nil)
            .help("Export data bundle folder (ROI CSV, mask stats, spots, RoiSet.zip & manifest)")

            WorkbenchWindowTrailingControls(model: model, kind: .roiManager)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            GeometryReader { proxy in
                Color.clear
                    .onAppear { headerWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, w in headerWidth = w }
            }
        )
        .background(Darkroom.sidebar)
    }

    private var drawToolBar: some View {
        ViewThatFits(in: .horizontal) {
            drawToolBarContent(compact: false)
            drawToolBarContent(compact: true)
            ScrollView(.horizontal, showsIndicators: false) {
                drawToolBarContent(compact: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.72))
    }

    private func drawToolBarContent(compact: Bool) -> some View {
        HStack(spacing: compact ? 5 : 7) {
            DarkroomControlCluster {
                ForEach(ROIDrawTool.allCases) { tool in
                    let isSelected = (model.roiDrawTool == tool)
                    Button {
                        model.setROIDrawTool(tool)
                        model.window?.makeKeyAndOrderFront(nil)
                        model.window?.makeFirstResponder(model.canvas)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: tool.symbol)
                                .font(.system(size: 10.5, weight: .medium))
                            if !compact || isSelected {
                                Text(tool == .none ? "Select" : tool.rawValue)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            }
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: isSelected, ghost: !isSelected))
                    .fixedSize()
                    .disabled(model.bundle == nil)
                    .help(tool == .none
                          ? "Select, drag-to-move, drag corners/edges to resize, or Arrow-nudge ROIs"
                          : "Draw \(tool.rawValue) ROI directly on the canvas (hold ⇧ for square/circle)")
                }
            }
            .fixedSize()

            Divider().frame(height: 15).overlay(Darkroom.hairline)

            DarkroomSegmentedSwitch(
                options: [(false, "Single"), (true, "Multi")],
                selection: Binding(
                    get: { model.roiKeepDrawingAfterCreate },
                    set: { model.roiKeepDrawingAfterCreate = $0 }
                ),
                helpText: model.roiKeepDrawingAfterCreate
                    ? "Multi-Draw: stay in draw mode after creating each ROI"
                    : "Single Draw: automatically return to Select/Move after drawing one ROI"
            )
            .fixedSize()

            Divider().frame(height: 15).overlay(Darkroom.hairline)

            DarkroomTogglePill(
                "Counter",
                systemImage: "number.circle",
                isOn: model.isCellCounterMode,
                compact: true,
                helpText: model.isCellCounterMode
                    ? "Exit Multi-Class Cell Counter mode"
                    : "Multi-Class Cell Counter — classify segmented Cell Masks or place Points (1–8 switches class, ⌫ undoes)"
            ) {
                let next = !model.isCellCounterMode
                model.setCellCounterMode(next)
                if next {
                    model.window?.makeKeyAndOrderFront(nil)
                    model.window?.makeFirstResponder(model.canvas)
                }
            }
            .fixedSize()
            .disabled(model.bundle == nil)

            Spacer(minLength: 4)

            if model.spotROIRect != nil || model.ruler != nil {
                Button {
                    model.addCurrentSelectionToROIManager()
                } label: {
                    Label(compact ? "Keep (T)" : "Promote", systemImage: "plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Promote active Crop Box (X) or Ruler (R) into the ROI Manager (T)")
            }

            if let cid = model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init) {
                Button {
                    model.promoteMaskCellToROI(cellID: cid)
                } label: {
                    Label {
                        Text(verbatim: "Cell #\(cid) → ROI")
                    } icon: {
                        Image(systemName: "hexagon")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Convert selected mask Cell #\(cid) into a tight Polygon ROI")
            }
        }
    }

    private var cellCounterBar: some View {
        let summaries = model.activeCellCounterSummaries
        let byClass = Dictionary(uniqueKeysWithValues: summaries.map { ($0.classIndex, $0) })
        let total = summaries.reduce(0) { $0 + $1.count }
        let isMaskTarget = (model.cellCounterTarget == .masks)
        let activeMaskTotal = model.activeMaskLayer?.activeObjectCount ?? 0
        let totalLabel = isMaskTarget ? "Σ \(total)/\(activeMaskTotal)" : "Σ \(total)"

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("Cell Counter")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()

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

                let visibleClasses = Array(Set([1, 2, 3, 4] + summaries.map(\.classIndex) + [model.activeCounterClass])).sorted()
                ForEach(visibleClasses, id: \.self) { cls in
                    let isActive = (model.activeCounterClass == cls)
                    let argb = CellCounterClassSummary.defaultColorARGB(forClass: cls)
                    let col = Color(
                        red: Double((argb >> 16) & 0xFF) / 255.0,
                        green: Double((argb >> 8) & 0xFF) / 255.0,
                        blue: Double(argb & 0xFF) / 255.0
                    )
                    let name = model.counterClassName(for: cls)
                    let count = byClass[cls]?.count ?? 0
                    let pctStr: String = total > 0
                        ? String(format: " (%.1f%%)", Double(count) / Double(total) * 100.0)
                        : ""

                    HStack(spacing: 2) {
                        Button {
                            model.setActiveCounterClass(cls)
                            model.window?.makeKeyAndOrderFront(nil)
                            model.window?.makeFirstResponder(model.canvas)
                        } label: {
                            HStack(spacing: 5) {
                                Circle().fill(col).frame(width: 7, height: 7)
                                Text(verbatim: "\(cls) \(name)")
                                    .font(.system(size: 10.5, weight: isActive ? .semibold : .medium))
                                    .foregroundStyle(isActive ? Color.white.opacity(0.96) : Darkroom.text)
                                    .lineLimit(1)
                                Text(verbatim: "\(count)\(pctStr)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(isActive ? col : Darkroom.secondary)
                                    .lineLimit(1)
                            }
                            .padding(.leading, 7)
                            .padding(.trailing, 4)
                            .frame(height: 24)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Activate Class \(cls) (\(name)) for canvas counting")

                        Button {
                            counterClassNameDraft = name
                            editingCounterClass = cls
                        } label: {
                            Image(systemName: "pencil")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(Darkroom.tertiary)
                                .frame(width: 20, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Rename Class \(cls)")
                        .popover(
                            isPresented: Binding(
                                get: { editingCounterClass == cls },
                                set: { if !$0 { editingCounterClass = nil } }
                            ),
                            arrowEdge: .bottom
                        ) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(verbatim: "Rename Counter Class \(cls)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Darkroom.text)
                                TextField("Class name", text: $counterClassNameDraft)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Darkroom.text)
                                    .darkroomField(height: 26)
                                    .focused($isCounterClassFieldFocused)
                                    .onSubmit {
                                        model.setCounterClassName(counterClassNameDraft, for: cls)
                                        isCounterClassFieldFocused = false
                                        editingCounterClass = nil
                                    }
                                    .onExitCommand {
                                        isCounterClassFieldFocused = false
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                        editingCounterClass = nil
                                    }
                                HStack {
                                    Spacer()
                                    Button("Cancel") {
                                        isCounterClassFieldFocused = false
                                        editingCounterClass = nil
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    Button("Save") {
                                        model.setCounterClassName(counterClassNameDraft, for: cls)
                                        isCounterClassFieldFocused = false
                                        editingCounterClass = nil
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                                }
                            }
                            .padding(10)
                            .frame(width: 224)
                            .background(Darkroom.card)
                            .preferredColorScheme(.dark)
                            .onExitCommand {
                                isCounterClassFieldFocused = false
                                NSApp.keyWindow?.makeFirstResponder(nil)
                                editingCounterClass = nil
                            }
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .fill(isActive ? Color.white.opacity(0.14) : Color.white.opacity(0.04))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .strokeBorder(isActive ? col.opacity(0.68) : Darkroom.hairline, lineWidth: 0.8)
                    )
                    .fixedSize()
                }

                Divider().frame(height: 15).overlay(Darkroom.hairline)

                Text(verbatim: totalLabel)
                    .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()

                Button {
                    let tsv = ImageJROI.formatCellCounterTSV(summaries: summaries)
                    let unit = isMaskTarget ? "cells" : "marks"
                    ClipboardAndSaveHelper.copyText(
                        tsv,
                        status: "Copied cell counter TSV (\(total) \(unit))",
                        model: model
                    )
                } label: {
                    Label("Copy TSV", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(total == 0)
                .fixedSize()
                .help("Copy cell counter class counts & percentages as TSV")

                Button {
                    showCounterClearPopover.toggle()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showCounterClearPopover))
                .disabled(total == 0)
                .fixedSize()
                .help("Clear active class or all cell counter marks")
                .popover(isPresented: $showCounterClearPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        roiPopoverMenuRow(
                            title: "Clear Class \(model.activeCounterClass) (\(model.counterClassName(for: model.activeCounterClass)))",
                            symbol: "minus.circle"
                        ) {
                            showCounterClearPopover = false
                            model.clearCellCounter(forClass: model.activeCounterClass)
                        }
                        roiPopoverMenuRow(
                            title: "Clear All Classes (\(total))",
                            symbol: "trash",
                            tint: Darkroom.clipRed
                        ) {
                            showCounterClearPopover = false
                            model.clearCellCounter(forClass: nil)
                        }
                    }
                    .padding(8)
                    .frame(width: 230)
                    .background(Darkroom.card)
                    .preferredColorScheme(.dark)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .background(Darkroom.card.opacity(0.70))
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
            // Top controls: count + optional Auto-Save Off badge + Auto-Center + Show + Overflow menu
            VStack(spacing: 6) {
                HStack(spacing: 5) {
                    Text(verbatim: "ROIs (\(filtered.count)\(filtered.count == model.managedROIs.count ? "" : "/\(model.managedROIs.count)"))")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .fixedSize()
                    if !model.autoSaveROIsAndMasks {
                        Button {
                            model.setAutoSaveROIsAndMasks(true)
                        } label: {
                            Text("· Auto-Save Off")
                                .font(.system(size: 10, weight: .regular))
                                .foregroundStyle(Darkroom.secondary)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("Auto-Save ROI sidecar is OFF — click to enable automatic sidecar saving")
                    }
                    Spacer(minLength: 4)
                    DarkroomTogglePill(
                        nil,
                        systemImage: "scope",
                        isOn: model.roiFollowSelection,
                        helpText: model.roiFollowSelection
                            ? "Auto-Center canvas on clicked ROI: ON"
                            : "Auto-Center canvas when clicking an ROI"
                    ) {
                        model.roiFollowSelection.toggle()
                    }
                    .fixedSize()

                    DarkroomEyeToggle(
                        isVisible: model.showManagedROIs,
                        bordered: true,
                        helpText: model.showManagedROIs
                            ? "ROIs visible on canvas — click to hide"
                            : "ROIs hidden — click to show"
                    ) {
                        model.setShowManagedROIs(!model.showManagedROIs)
                    }
                    .fixedSize()

                    Button {
                        showHeaderOverflowPopover.toggle()
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showHeaderOverflowPopover))
                    .fixedSize()
                    .help("Auto-Save & bulk ROI actions")
                    .popover(isPresented: $showHeaderOverflowPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 3) {
                            DarkroomSwitchToggle(
                                "Auto-Save Sidecar",
                                isOn: Binding(
                                    get: { model.autoSaveROIsAndMasks },
                                    set: { model.setAutoSaveROIsAndMasks($0) }
                                ),
                                helpText: "Automatically save ROI & mask edits to sidecar files next to the image",
                                fill: true
                            )
                            if !model.managedROIs.isEmpty {
                                Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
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
                        }
                        .padding(8)
                        .frame(width: 214)
                        .background(Darkroom.card)
                        .preferredColorScheme(.dark)
                    }
                }

                // Search + unified Filter popover + Sort bar (no permanent extra filter row)
                let activeFacetFilterCount = (shapeFilter != .all ? 1 : 0) + (curationFilter != .all ? 1 : 0)
                HStack(spacing: 5) {
                    HStack(spacing: 5) {
                        Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                        TextField("Filter ROIs…", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.text)
                            .focused($isROISearchFocused)
                            .onSubmit {
                                isROISearchFocused = false
                                NSApp.keyWindow?.makeFirstResponder(nil)
                            }
                            .onExitCommand {
                                isROISearchFocused = false
                                NSApp.keyWindow?.makeFirstResponder(nil)
                            }
                        if !searchQuery.isEmpty {
                            Button { searchQuery = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .frame(width: 18, height: 18)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Color.white.opacity(isROISearchFocused ? 0.22 : 0.08), lineWidth: 0.5))

                    Button {
                        showFilterPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "line.3.horizontal.decrease")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Filter")
                                .font(.system(size: 11, weight: activeFacetFilterCount > 0 ? .semibold : .medium))
                            if activeFacetFilterCount > 0 {
                                Text(verbatim: "\(activeFacetFilterCount)")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.canvas)
                                    .padding(.horizontal, 4.5)
                                    .frame(minWidth: 15, minHeight: 15, maxHeight: 15)
                                    .background(Capsule().fill(Darkroom.amber))
                            }
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: activeFacetFilterCount > 0 || showFilterPopover))
                    .fixedSize()
                    .help(activeFacetFilterCount > 0
                          ? "Filter ROIs by shape or status (\(activeFacetFilterCount) active)"
                          : "Filter ROIs by shape or status")
                    .popover(isPresented: $showFilterPopover, arrowEdge: .bottom) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text("Filter ROIs")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.text)
                                Spacer(minLength: 4)
                                if activeFacetFilterCount > 0 {
                                    Button("Reset") {
                                        shapeFilter = .all
                                        curationFilter = .all
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                            }

                            Divider().overlay(Darkroom.hairline)

                            VStack(alignment: .leading, spacing: 5) {
                                Text("Shape")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                                LazyVGrid(
                                    columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3),
                                    spacing: 4
                                ) {
                                    ForEach(ROIShapeFilter.allCases) { f in
                                        Button {
                                            shapeFilter = f
                                        } label: {
                                            Text(verbatim: f.rawValue)
                                        }
                                        .buttonStyle(DarkroomButtonStyle(compact: true, active: shapeFilter == f, fill: true))
                                    }
                                }
                            }

                            if !model.managedROIs.isEmpty {
                                Divider().overlay(Darkroom.hairline)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Status")
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .padding(.bottom, 2)
                                    roiPopoverCheckRow(title: "All", checked: curationFilter == .all) {
                                        curationFilter = .all
                                    }
                                    roiPopoverCheckRow(title: "Visible", checked: curationFilter == .visible) {
                                        curationFilter = .visible
                                    }
                                    roiPopoverCheckRow(title: "Flagged\(flaggedROICount > 0 ? " (\(flaggedROICount))" : "")", checked: curationFilter == .flagged) {
                                        curationFilter = .flagged
                                    }
                                    roiPopoverCheckRow(title: "Hidden\(hiddenROICount > 0 ? " (\(hiddenROICount))" : "")", checked: curationFilter == .hidden) {
                                        curationFilter = .hidden
                                    }
                                }
                            }
                        }
                        .padding(10)
                        .frame(width: 224)
                        .background(Darkroom.card)
                        .preferredColorScheme(.dark)
                    }

                    DarkroomPopUp(
                        options: ROISortOrder.allCases.map { (value: $0, title: $0.rawValue) },
                        selection: $sortOrder,
                        compact: true
                    )
                    .fixedSize()
                }

                // Removable active-filter tokens — rendered ONLY when a shape or status filter is active
                if activeFacetFilterCount > 0 {
                    HStack(spacing: 5) {
                        if shapeFilter != .all {
                            activeFilterToken(shapeFilter.rawValue) { shapeFilter = .all }
                        }
                        if curationFilter != .all {
                            activeFilterToken(curationFilter.rawValue) { curationFilter = .all }
                        }
                        Spacer(minLength: 0)
                        if activeFacetFilterCount > 1 {
                            Button("Clear") {
                                shapeFilter = .all
                                curationFilter = .all
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Darkroom.secondary)
                            .buttonStyle(.plain)
                            .help("Clear all shape and status filters")
                        }
                    }
                }

                // Batch selection strip — shown ONLY when ≥ 1 ROI is selected!
                if multiCount >= 1 {
                    let anySelectedFlagged = model.managedROIs.contains { selIDs.contains($0.id) && $0.isFlagged }
                    let allSelectedFlagged = !model.managedROIs.contains { selIDs.contains($0.id) && !$0.isFlagged }
                    let anySelectedHidden = model.managedROIs.contains { selIDs.contains($0.id) && !$0.isVisible }
                    HStack(spacing: 3.5) {
                        Button("All") { model.selectAllROIs(filtered) }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .help("Select all \(filtered.count) visible ROIs (⌘A)")
                        Button("Clear") {
                            model.selectManagedROI(nil)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .help("Deselect all ROIs")
                        Button("Invert") { model.invertROISelection(filtered) }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .help("Invert selection")
                        Button {
                            batchColorPopover.toggle()
                        } label: {
                            Image(systemName: "paintpalette").font(.system(size: 10))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: batchColorPopover))
                        .fixedSize()
                        .help("Recolor \(multiCount) selected ROI(s)")
                        .popover(isPresented: $batchColorPopover, arrowEdge: .bottom) {
                            palettePopoverView(currentARGB: nil) { argb in
                                model.setSelectedROIsColor(argb)
                                batchColorPopover = false
                            }
                        }
                        Button {
                            model.flagSelectedManagedROIs(!allSelectedFlagged)
                        } label: {
                            Image(systemName: anySelectedFlagged ? "flag.fill" : "flag")
                                .font(.system(size: 10))
                                .foregroundStyle(anySelectedFlagged ? Darkroom.amber : Darkroom.text)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: anySelectedFlagged))
                        .fixedSize()
                        .help(allSelectedFlagged ? "Unflag \(multiCount) selected ROI(s)" : "Flag \(multiCount) selected ROI(s)")

                        DarkroomEyeToggle(
                            isVisible: !anySelectedHidden,
                            bordered: true,
                            helpText: anySelectedHidden
                                ? "Some selected ROIs are hidden — click to show \(multiCount) selected ROI(s)"
                                : "All selected ROIs visible — click to hide \(multiCount) selected ROI(s)"
                        ) {
                            model.setSelectedROIsVisible(anySelectedHidden)
                        }
                        .fixedSize()

                        Spacer(minLength: 0)

                        Button {
                            model.deleteSelectedROIs()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "trash").font(.system(size: 10))
                                Text(verbatim: "\(multiCount)").font(.system(size: 10, weight: .semibold, design: .monospaced))
                            }
                            .foregroundStyle(Darkroom.clipRed)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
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
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVStack(spacing: 5) {
                            ForEach(filtered) { roi in
                                ROIManagerRowView(
                                    model: model,
                                    roi: roi,
                                    ordered: filtered,
                                    editingROIID: $editingROIID,
                                    renameDraft: $renameDraft,
                                    renameDidCancel: $renameDidCancel,
                                    focusedRenameROIID: $focusedRenameROIID,
                                    colorPickerROIID: $colorPickerROIID,
                                    onStartRename: { beginRename(for: roi) }
                                )
                                .id(roi.id)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: model.roiStepRowSignal) { _, _ in
                        guard !showSummaryTable else { return }
                        let list = visibleROIs
                        guard !list.isEmpty else { return }
                        let delta = model.roiStepRowDelta == 0 ? 1 : model.roiStepRowDelta
                        let currentID = model.selectedROIID ?? model.effectiveSelectedROIIDs.first
                        let nextIdx: Int
                        if let cur = currentID, let idx = list.firstIndex(where: { $0.id == cur }) {
                            nextIdx = min(max(0, idx + delta), list.count - 1)
                        } else {
                            nextIdx = delta > 0 ? 0 : list.count - 1
                        }
                        let target = list[nextIdx]
                        model.selectROI(target.id, inOrderedList: list)
                        withAnimation(.easeOut(duration: 0.12)) {
                            scrollProxy.scrollTo(target.id, anchor: .center)
                        }
                    }
                }

                // Selected ROI(s) Direct Actions Footer — clean, symmetrical full-width actions
                if multiCount >= 2 {
                    let selectedBatchROIs = model.managedROIs.filter { selIDs.contains($0.id) }
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text(verbatim: "\(multiCount) Selected ROIs")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Button {
                                showBatchCoordinatesPopover.toggle()
                            } label: {
                                HStack(spacing: 3) {
                                    Text("Coordinates")
                                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                                }
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: showBatchCoordinatesPopover))
                            .help("Copy or save pixel coordinates for the \(multiCount) selected ROIs")
                            .popover(isPresented: $showBatchCoordinatesPopover, arrowEdge: .top) {
                                coordinatesExportPopover(
                                    rois: selectedBatchROIs,
                                    scopeCaption: "\(selectedBatchROIs.count) selected ROIs",
                                    slugOverride: nil
                                ) {
                                    showBatchCoordinatesPopover = false
                                }
                            }
                            let batchHasAreaROIs = selectedBatchROIs.contains(where: \.type.isClosedArea)
                            let canMergeIntoActiveMask = model.activeMaskLayer != nil && model.bundle?.isLabelMask != true
                            if model.bundle != nil && (batchHasAreaROIs || model.hasActiveSegmentationMask) {
                                Button {
                                    showBatchMasksPopover.toggle()
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "circle.hexagongrid")
                                            .font(.system(size: 10))
                                        Text("Masks…")
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: showBatchMasksPopover))
                                .help("Rasterize \(multiCount) selected ROIs into a mask or inspect mask stats")
                                .popover(isPresented: $showBatchMasksPopover, arrowEdge: .top) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(verbatim: "Masks · \(multiCount) selected ROIs")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(Darkroom.tertiary)
                                            .padding(.horizontal, 7)
                                            .padding(.top, 2)
                                            .padding(.bottom, 3)

                                        roiPopoverMenuRow(
                                            title: "Create Mask Layer from ROIs",
                                            symbol: "square.stack.3d.up",
                                            enabled: batchHasAreaROIs && model.bundle?.isLabelMask != true
                                        ) {
                                            showBatchMasksPopover = false
                                            model.rasterizeROIsToMaskLayer(selectedBatchROIs, mode: .addNewLayer)
                                        }
                                        roiPopoverMenuRow(
                                            title: "Add ROIs as Cells in Active Mask",
                                            symbol: "plus.circle",
                                            enabled: batchHasAreaROIs && canMergeIntoActiveMask
                                        ) {
                                            showBatchMasksPopover = false
                                            model.rasterizeROIsToMaskLayer(selectedBatchROIs, mode: .mergeIntoActive)
                                        }
                                        if model.hasActiveSegmentationMask {
                                            Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                            roiPopoverMenuRow(
                                                title: "Inspect Mask Stats in ROIs…",
                                                symbol: "circle.hexagongrid"
                                            ) {
                                                showBatchMasksPopover = false
                                                model.openMaskManager()
                                                model.extractActiveMaskStats(scope: .selectedROIs)
                                            }
                                        }
                                    }
                                    .padding(8)
                                    .frame(width: 248)
                                    .background(Darkroom.card)
                                    .preferredColorScheme(.dark)
                                }
                            }
                        }
                        if model.bundle?.isLabelMask != true {
                            HStack(spacing: 6) {
                                Button {
                                    model.openCellposeForActiveRegion(restrictToROI: true, scope: .selectedROIs)
                                } label: {
                                    Label {
                                        Text(verbatim: "CellposeSAM (\(multiCount))")
                                    } icon: {
                                        Image(systemName: "brain.head.profile")
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                                .help("Run CellposeSAM strictly across these \(multiCount) ROIs (MPS/GPU)")

                                Button {
                                    model.runner.spotiflowROIScope = .selectedROIs
                                    model.openRunner(.spots)
                                } label: {
                                    Label {
                                        Text(verbatim: "Spotiflow (\(multiCount))")
                                    } icon: {
                                        Image(systemName: "dot.scope")
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                            }
                        }
                        Button {
                            model.duplicateSelectedManagedROIs()
                        } label: {
                            Label {
                                Text(verbatim: "Duplicate (\(multiCount))")
                            } icon: {
                                Image(systemName: "plus.square.on.square")
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                        .help("Duplicate all \(multiCount) selected ROIs")
                    }
                    .padding(9)
                    .background(Darkroom.card.opacity(0.65))
                } else if multiCount == 1, let selID = selIDs.first, let sel = model.managedROIs.first(where: { $0.id == selID }) {
                    let isClosedArea = sel.type.isClosedArea
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 5) {
                            Text(verbatim: sel.name)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            if model.canUndo {
                                Button { model.performUndo() } label: {
                                    Image(systemName: "arrow.uturn.backward").font(.system(size: 10))
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Undo \(model.undoActionName ?? "") (⌘Z)")
                            }
                        }

                        HStack(spacing: 6) {
                            if isClosedArea {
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
                            } else {
                                Button { model.zoomToManagedROI(sel.id) } label: {
                                    Label("Zoom", systemImage: "scope")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                                Button { model.duplicateManagedROI(sel.id) } label: {
                                    Label("Duplicate", systemImage: "plus.square.on.square")
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                            }

                            Button {
                                showSelectedMorePopover.toggle()
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 10.5, weight: .semibold))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: showSelectedMorePopover))
                            .fixedSize()
                            .help("Secondary actions for \(sel.name)")
                            .popover(isPresented: $showSelectedMorePopover, arrowEdge: .top) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: sel.name)
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .padding(.horizontal, 7)
                                        .padding(.top, 2)
                                        .padding(.bottom, 2)
                                    roiPopoverMenuRow(title: "Zoom to ROI", symbol: "scope") {
                                        showSelectedMorePopover = false
                                        model.zoomToManagedROI(sel.id)
                                    }
                                    roiPopoverMenuRow(title: "Rename…", symbol: "pencil") {
                                        showSelectedMorePopover = false
                                        beginRename(for: sel)
                                    }
                                    roiPopoverMenuRow(title: "Duplicate", symbol: "plus.square.on.square") {
                                        showSelectedMorePopover = false
                                        model.duplicateManagedROI(sel.id)
                                    }
                                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                    roiPopoverMenuRow(title: "Copy Coordinates (TSV)", symbol: "doc.on.clipboard") {
                                        showSelectedMorePopover = false
                                        ROICoordinatesExportActions.copyTSV(rois: [sel], model: model)
                                    }
                                    roiPopoverMenuRow(title: "Save Coordinates (CSV)…", symbol: "tablecells") {
                                        showSelectedMorePopover = false
                                        ROICoordinatesExportActions.saveCSV(rois: [sel], slugOverride: sel.name, model: model)
                                    }
                                    roiPopoverMenuRow(title: "Save Coordinates (GeoJSON)…", symbol: "curlybraces") {
                                        showSelectedMorePopover = false
                                        ROICoordinatesExportActions.saveGeoJSON(rois: [sel], slugOverride: sel.name, model: model)
                                    }
                                    if isClosedArea {
                                        Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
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
                                        let canMergeIntoActiveMask = model.activeMaskLayer != nil && model.bundle?.isLabelMask != true
                                        Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                        roiPopoverMenuRow(
                                            title: "Create Mask Layer from ROI",
                                            symbol: "square.stack.3d.up",
                                            enabled: model.bundle?.isLabelMask != true
                                        ) {
                                            showSelectedMorePopover = false
                                            model.rasterizeROIsToMaskLayer([sel], mode: .addNewLayer)
                                        }
                                        roiPopoverMenuRow(
                                            title: "Add ROI as Cell in Active Mask",
                                            symbol: "plus.circle",
                                            enabled: canMergeIntoActiveMask
                                        ) {
                                            showSelectedMorePopover = false
                                            model.rasterizeROIsToMaskLayer([sel], mode: .mergeIntoActive)
                                        }
                                        if model.hasActiveSegmentationMask {
                                            roiPopoverMenuRow(title: "Masks…", symbol: "circle.hexagongrid") {
                                                showSelectedMorePopover = false
                                                model.extractMaskStatsForROI(sel.id)
                                            }
                                        }
                                    }
                                }
                                .padding(8)
                                .frame(width: 246)
                                .background(Darkroom.card)
                                .preferredColorScheme(.dark)
                            }
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Darkroom.card.opacity(0.65))
                }
            }

            Divider().overlay(Darkroom.hairline)
            Text("⌘/⇧-click multi-select · Arrows nudge")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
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
                    .font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(Darkroom.text)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 3)
            .background(Color.white.opacity(0.11), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("Clear \(label) filter")
    }

    private var headerCoordinateROIs: [ImageJROI] {
        var base: [ImageJROI] = effectiveSelectedOnly
            ? visibleROIs.filter { model.effectiveSelectedROIIDs.contains($0.id) }
            : visibleROIs
        if effectiveChannelFilter != 0 {
            let measIDs = Set(displayedMeasurements.map(\.roiID))
            base = base.filter { measIDs.contains($0.id) }
        }
        let visibleFiltered = base.filter(\.isVisible)
        if !visibleFiltered.isEmpty { return visibleFiltered }
        if !base.isEmpty { return base }
        if isROIListFilterActive || (effectiveChannelFilter != 0 && displayedMeasurements.isEmpty) {
            return []
        }
        return model.effectiveExportROIs()
    }

    private func coordinatesExportPopover(
        rois: [ImageJROI],
        scopeCaption: String,
        slugOverride: String?,
        onDismiss: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: "Pixel Coordinates · \(scopeCaption)")
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.horizontal, 7)
                .padding(.top, 2)
                .padding(.bottom, 3)

            roiPopoverMenuRow(title: "Copy Coordinates (TSV)", symbol: "doc.on.clipboard") {
                onDismiss()
                ROICoordinatesExportActions.copyTSV(rois: rois, model: model)
            }
            roiPopoverMenuRow(title: "Save Coordinates (CSV)…", symbol: "tablecells") {
                onDismiss()
                ROICoordinatesExportActions.saveCSV(rois: rois, slugOverride: slugOverride, model: model)
            }
            roiPopoverMenuRow(title: "Save Coordinates (GeoJSON)…", symbol: "curlybraces") {
                onDismiss()
                ROICoordinatesExportActions.saveGeoJSON(rois: rois, slugOverride: slugOverride, model: model)
            }
        }
        .padding(8)
        .frame(width: 232)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func roiPopoverMenuRow(
        title: String,
        symbol: String,
        tint: Color? = nil,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5))
                    .foregroundStyle(enabled ? (tint ?? Darkroom.secondary) : Darkroom.tertiary)
                    .frame(width: 15)
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(enabled ? (tint ?? Darkroom.text) : Darkroom.tertiary)
                Spacer()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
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
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(checked ? Color.white.opacity(0.10) : Color.clear))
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
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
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

    private var isROIListFilterActive: Bool {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return !q.isEmpty || shapeFilter != .all || curationFilter != .all || effectiveSelectedOnly
    }

    private var isMeasurementFilterActive: Bool {
        isROIListFilterActive || effectiveChannelFilter != 0
    }

    /// Exact measurements currently displayed in the table — respects search query, shape filter,
    /// sort order, selected-only toggle, and primary/partner channel filter.
    private var displayedMeasurements: [ROIMeasurementResult] {
        let measByID = Dictionary(uniqueKeysWithValues: model.roiMeasurements.map { ($0.roiID, $0) })
        if !model.managedROIs.isEmpty {
            let orderedROIs: [ImageJROI]
            if effectiveSelectedOnly {
                let ids = model.effectiveSelectedROIIDs
                orderedROIs = visibleROIs.filter { ids.contains($0.id) }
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
                    channels: chs,
                    isFlagged: res.isFlagged,
                    partnerTransformSummary: res.partnerTransformSummary,
                    isBackground: res.isBackground
                )
            }
        }
        guard !isROIListFilterActive else { return [] }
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
                channels: chs,
                isFlagged: res.isFlagged,
                partnerTransformSummary: res.partnerTransformSummary,
                isBackground: res.isBackground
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
        let hasCTCF = model.hasBackgroundROI || measurements.contains { $0.channels.contains { $0.ctcf != nil || $0.correctedMean != nil } }
        let spotsLoaded = (model.effectiveSpotiflow != nil)
            || measurements.contains { $0.spotCount != nil || $0.channels.contains { $0.spotCount != nil } }

        var columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "roi", title: "ROI", width: .flexible(min: 108, ideal: 136, max: 196), alignment: .leading),
            ScientificTableColumn(id: "type", title: "Type", width: .fixed(38), alignment: .leading),
            ScientificTableColumn(id: "channel", title: "Channel", width: .flexible(min: 116, ideal: 138, max: 184), alignment: .leading),
            ScientificTableColumn(
                id: "area",
                title: hasCalibratedArea ? "Area (µm²)" : "Area (px)",
                width: .fixed(70),
                alignment: .trailing
            ),
            ScientificTableColumn(id: "mean", title: "Mean", width: .fixed(74), alignment: .trailing),
            ScientificTableColumn(id: "median", title: "Median", width: .fixed(64), alignment: .trailing),
            ScientificTableColumn(id: "sd", title: "SD", width: .fixed(70), alignment: .trailing),
            ScientificTableColumn(id: "min", title: "Min", width: .fixed(84), alignment: .trailing),
            ScientificTableColumn(id: "max", title: "Max", width: .fixed(84), alignment: .trailing),
            ScientificTableColumn(id: "intDen", title: "IntDen", width: .flexible(min: 92, ideal: 108, max: 148), alignment: .trailing),
        ]
        if hasCTCF {
            columns.append(ScientificTableColumn(
                id: "corrMean",
                title: "Corr Mean",
                width: .fixed(76),
                alignment: .trailing,
                help: "Background-subtracted mean intensity (Mean − BG Mean)"
            ))
            columns.append(ScientificTableColumn(
                id: "ctcf",
                title: "CTCF",
                width: .flexible(min: 88, ideal: 104, max: 140),
                alignment: .trailing,
                help: "Corrected Total Cell Fluorescence (RawIntDen − Area × BG Mean)"
            ))
        }
        if hasCells {
            columns.append(ScientificTableColumn(
                id: "cells",
                title: "Cells",
                width: .fixed(46),
                alignment: .trailing,
                help: "Unique segmented mask cells intersecting this ROI"
            ))
        }
        columns.append(ScientificTableColumn(
            id: "chSpots",
            title: "Ch Spots",
            width: .fixed(62),
            alignment: .trailing,
            help: "Per-channel spots inside this ROI (ROI total exported as ROI_Total_Spots)"
        ))
        columns.append(ScientificTableColumn(
            id: "flag",
            title: "Flag",
            width: .fixed(50),
            alignment: .center,
            help: "ROI curation flag status"
        ))

        let selectedROIIDs = model.effectiveSelectedROIIDs
        var rows: [ScientificTableRow] = []
        var entryByRowID: [String: ROIMeasurementTableEntry] = [:]

        for res in measurements {
            let isSyntheticCrop = (res.roiID == AppModel.syntheticCropROIID)
            let managed = roiByID[res.roiID]
            let isFlagged = managed?.isFlagged ?? false
            let isVisible = managed?.isVisible ?? true
            let isSelROI = !isSyntheticCrop && selectedROIIDs.contains(res.roiID)
            let isSingleChannel = res.channels.count == 1

            for ch in res.channels {
                let rowID = "\(res.roiID.uuidString)::\(ch.id)"
                let dotColor = channelDotColor(for: ch)
                let isPartialOrEmptyPartner = ch.pixelCount != res.pixelCount
                let effAreaUm2: Double? = res.areaUm2.map { area in
                    guard isPartialOrEmptyPartner else { return area }
                    return res.pixelCount > 0 ? area * (Double(ch.pixelCount) / Double(res.pixelCount)) : 0.0
                }
                let areaText: String = {
                    if hasCalibratedArea {
                        if let a = effAreaUm2 { return Fmt.groupedDecimal(a, decimals: 2) }
                        return "\(Fmt.grouped(ch.pixelCount)) px"
                    }
                    return Fmt.grouped(ch.pixelCount)
                }()
                let areaSort = effAreaUm2 ?? Double(ch.pixelCount)
                let areaHelp: String? = isPartialOrEmptyPartner
                    ? "Valid partner pixels inside ROI: \(Fmt.grouped(ch.pixelCount)) / \(Fmt.grouped(res.pixelCount)) px"
                    : nil
                let hasSampledPixels = ch.pixelCount > 0

                // CRITICAL [P0 4.1]: Display strictly per-channel `ch.spotCount`, NEVER repeat ROI-total `res.spotCount` across channels!
                let chSpotsCell: ScientificCellContent = {
                    if let n = ch.spotCount {
                        let secondary: String? = (isSingleChannel && res.spotCount != nil && res.spotCount != n)
                            ? "(\(res.spotCount!))"
                            : nil
                        return ScientificCellContent(
                            "\(n)",
                            secondaryText: secondary,
                            textColor: n > 0 ? Darkroom.text : Darkroom.secondary,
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

                let partnerCyan = Color(hex: 0x56B4D3)
                let channelDisplayText = displayChannelName(for: ch)
                let roiSwatchColor: Color? = managed.map { roi in
                    Color(
                        red: Double((roi.strokeColorARGB >> 16) & 0xFF) / 255.0,
                        green: Double((roi.strokeColorARGB >> 8) & 0xFF) / 255.0,
                        blue: Double(roi.strokeColorARGB & 0xFF) / 255.0
                    )
                }

                var cells: [String: ScientificCellContent] = [
                    "roi": isSyntheticCrop
                        ? ScientificCellContent(
                            "Crop Box (unsaved)",
                            badge: ScientificCellBadge("Keep T", color: Darkroom.amber),
                            textColor: Darkroom.amber,
                            isBold: true,
                            sortText: "Crop Box (unsaved)",
                            help: "Temporary Crop Box — click Keep (T) to save as a Managed ROI"
                        )
                        : ScientificCellContent(
                            res.roiName,
                            dotColor: roiSwatchColor,
                            textColor: Darkroom.text,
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
                        textColor: isPartialOrEmptyPartner ? Darkroom.amber : Darkroom.secondary,
                        isMonospaced: true,
                        sortNumber: areaSort,
                        help: areaHelp
                    ),
                    "mean": hasSampledPixels
                        ? ScientificCellContent(
                            Fmt.groupedDecimal(ch.mean, decimals: 1),
                            textColor: Darkroom.text,
                            isMonospaced: true,
                            sortNumber: ch.mean
                        )
                        : .dash,
                    "median": hasSampledPixels
                        ? ScientificCellContent(
                            Fmt.groupedDecimal(ch.median, decimals: 0),
                            textColor: Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: ch.median
                        )
                        : .dash,
                    "sd": hasSampledPixels
                        ? ScientificCellContent(
                            Fmt.groupedDecimal(ch.stdDev, decimals: 1),
                            textColor: Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: ch.stdDev
                        )
                        : .dash,
                    "min": hasSampledPixels
                        ? ScientificCellContent(
                            formatCalibratedIntensity(ch.minPhysical, raw: ch.minValue),
                            textColor: Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: ch.minPhysical
                        )
                        : .dash,
                    "max": hasSampledPixels
                        ? ScientificCellContent(
                            formatCalibratedIntensity(ch.maxPhysical, raw: ch.maxValue),
                            textColor: Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: ch.maxPhysical
                        )
                        : .dash,
                    "intDen": hasSampledPixels
                        ? ScientificCellContent(
                            Fmt.grouped(Int(ch.intDen.rounded())),
                            textColor: Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: ch.intDen
                        )
                        : .dash,
                    "chSpots": chSpotsCell,
                    "flag": flagCell,
                ]
                if hasCTCF {
                    let isBGRow = managed?.isBackground ?? res.isBackground
                    if let cm = ch.correctedMean, cm.isFinite {
                        cells["corrMean"] = ScientificCellContent(
                            Fmt.groupedDecimal(cm, decimals: 1),
                            textColor: cm >= 0 ? Darkroom.text : Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: cm
                        )
                    } else {
                        cells["corrMean"] = .dash
                    }
                    if let ctcfVal = ch.ctcf, ctcfVal.isFinite {
                        let formattedCTCF = abs(ctcfVal) >= 100
                            ? Fmt.grouped(Int(ctcfVal.rounded()))
                            : String(format: "%.1f", ctcfVal)
                        cells["ctcf"] = ScientificCellContent(
                            formattedCTCF,
                            textColor: ctcfVal >= 0 ? WorkbenchPalette.emerald : Darkroom.secondary,
                            isMonospaced: true,
                            sortNumber: ctcfVal
                        )
                    } else if isBGRow {
                        cells["ctcf"] = ScientificCellContent(
                            "",
                            badge: ScientificCellBadge("Bg", color: Color(red: 0.58, green: 0.65, blue: 0.75)),
                            sortText: "Bg",
                            help: "Background ROI — multiple Bg ROIs are averaged per channel for CTCF subtraction"
                        )
                    } else {
                        cells["ctcf"] = .dash
                    }
                }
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

    private func formatCalibratedIntensity(_ physical: Double, raw: UInt16) -> String {
        guard physical.isFinite else { return Fmt.grouped(raw) }
        let nearest = physical.rounded()
        if abs(physical - nearest) < 1e-4 && abs(nearest) < Double(Int.max / 2) {
            return Fmt.grouped(Int(nearest))
        }
        return Fmt.groupedDecimal(physical, decimals: 2)
    }

    private func formatCalibratedIntensityCSV(_ physical: Double, raw: UInt16) -> String {
        guard physical.isFinite else { return String(raw) }
        if abs(physical - Double(raw)) > 1e-6 {
            let nearest = physical.rounded()
            if abs(physical - nearest) < 1e-6 && abs(nearest) < 1e12 {
                return String(Int64(nearest))
            }
            return String(format: "%.4f", physical)
        }
        return String(raw)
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
        let includeCTCF = entries.contains { $0.channel.ctcf != nil || $0.channel.correctedMean != nil }

        var headerCols = [
            "ROI", "Type", "Channel", "Pixels", "Area_um2", "Perim_px", "Perim_um",
            "Centroid_X", "Centroid_Y", "Mean", "StdDev", "Median", "Min", "Max", "IntDen", "RawIntDen",
        ]
        if includeCTCF {
            headerCols.append("CorrMean")
            headerCols.append("CTCF")
        }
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
            let effectiveAreaUm2: Double? = r.areaUm2.map { area in
                if ch.pixelCount == r.pixelCount { return area }
                return r.pixelCount > 0 ? area * (Double(ch.pixelCount) / Double(r.pixelCount)) : 0.0
            }
            let areaStr = effectiveAreaUm2.map { String(format: "%.4f", $0) } ?? ""
            let perimUmStr = r.perimeterUm.map { String(format: "%.4f", $0) } ?? ""
            let hasPixels = ch.pixelCount > 0
            var cols = [
                escape(r.roiName),
                escape(r.roiType.displayName),
                escape(ch.channelLabel),
                String(ch.pixelCount),
                areaStr,
                String(format: "%.2f", r.perimeterPx),
                perimUmStr,
                String(format: "%.2f", r.centroidX),
                String(format: "%.2f", r.centroidY),
                hasPixels ? String(format: "%.3f", ch.mean) : "",
                hasPixels ? String(format: "%.3f", ch.stdDev) : "",
                hasPixels ? String(format: "%.1f", ch.median) : "",
                hasPixels ? formatCalibratedIntensityCSV(ch.minPhysical, raw: ch.minValue) : "",
                hasPixels ? formatCalibratedIntensityCSV(ch.maxPhysical, raw: ch.maxValue) : "",
                hasPixels ? String(format: "%.2f", ch.intDen) : "",
                hasPixels ? String(format: "%.0f", ch.rawIntDen) : "",
            ]
            if includeCTCF {
                cols.append(ch.correctedMean.map { $0.isFinite ? String(format: "%.3f", $0) : "" } ?? "")
                cols.append(ch.ctcf.map { $0.isFinite ? String(format: "%.2f", $0) : "" } ?? "")
            }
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
        let rawSortedTableRows = ScientificDataTableSorter.sort(tableModel.rows, by: tableSortSpec)
        let sortedTableRows: [ScientificTableRow] = {
            var prevROIID: UUID? = nil
            return rawSortedTableRows.map { row in
                guard let entry = tableModel.entryByRowID[row.id] else {
                    prevROIID = nil
                    return row
                }
                let roiID = entry.result.roiID
                let isContinuation = (prevROIID == roiID)
                prevROIID = roiID
                guard isContinuation else { return row }
                var updatedCells = row.cells
                let roiDisplayName = (roiID == AppModel.syntheticCropROIID)
                    ? "Crop Box (unsaved)"
                    : entry.result.roiName
                updatedCells["roi"] = ScientificCellContent(
                    "  ↳",
                    textColor: Darkroom.tertiary,
                    isMonospaced: false,
                    isBold: false,
                    sortText: roiDisplayName,
                    help: roiDisplayName
                )
                return ScientificTableRow(
                    id: row.id,
                    cells: updatedCells,
                    isFlagged: row.isFlagged,
                    isDimmed: row.isDimmed,
                    rowTint: row.rowTint
                )
            }
        }()
        let sortedEntries = sortedTableRows.compactMap { tableModel.entryByRowID[$0.id] }
        let activeSelectedRowID: String? = {
            if let explicit = selectedTableRowID,
               let entry = tableModel.entryByRowID[explicit],
               entry.result.roiID == model.selectedROIID
                   || (model.selectedROIID == nil && entry.result.roiID == AppModel.syntheticCropROIID) {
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
        let hasSelection = !model.effectiveSelectedROIIDs.isEmpty
        let showingSummary = showSummaryTable && !rows.isEmpty
        let hasSyntheticCropRow = rows.contains { $0.roiID == AppModel.syntheticCropROIID }

        let copyTSVAction = {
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
        }

        let exportCSVAction = {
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

        let exportDisabled = showingSummary ? summaryResult.rows.isEmpty : sortedEntries.isEmpty
        let countBadgeText: String? = {
            guard totalCount > 0 else { return nil }
            let countLabel = isFiltered
                ? "\(rows.count)/\(totalCount)"
                : "\(rows.count) ROI\(rows.count == 1 ? "" : "s")"
            return totalAreaUm2.map { String(format: "%@ · %.1f µm²", countLabel, $0) } ?? countLabel
        }()

        return VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                measurementHeaderRow(
                    compact: false,
                    overflowMenu: false,
                    badgeText: countBadgeText,
                    isFiltered: isFiltered,
                    totalCount: totalCount,
                    hasPartner: hasPartner,
                    hasSelection: hasSelection,
                    showingSummary: showingSummary,
                    exportDisabled: exportDisabled,
                    sortedEntryCount: sortedEntries.count,
                    onCopyTSV: copyTSVAction,
                    onExportCSV: exportCSVAction
                )
                measurementHeaderRow(
                    compact: true,
                    overflowMenu: false,
                    badgeText: countBadgeText,
                    isFiltered: isFiltered,
                    totalCount: totalCount,
                    hasPartner: hasPartner,
                    hasSelection: hasSelection,
                    showingSummary: showingSummary,
                    exportDisabled: exportDisabled,
                    sortedEntryCount: sortedEntries.count,
                    onCopyTSV: copyTSVAction,
                    onExportCSV: exportCSVAction
                )
                measurementHeaderRow(
                    compact: true,
                    overflowMenu: true,
                    badgeText: countBadgeText,
                    isFiltered: isFiltered,
                    totalCount: totalCount,
                    hasPartner: hasPartner,
                    hasSelection: hasSelection,
                    showingSummary: showingSummary,
                    exportDisabled: exportDisabled,
                    sortedEntryCount: sortedEntries.count,
                    onCopyTSV: copyTSVAction,
                    onExportCSV: exportCSVAction
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            if hasSyntheticCropRow {
                Divider().overlay(Darkroom.hairline)
                HStack(spacing: 8) {
                    Image(systemName: "crop")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.amber)
                    Text("Crop Box (unsaved) — promote to a Managed ROI to save, organize, and compare multiple regions.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button("Keep (T)") {
                        model.addCurrentSelectionToROIManager()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                    .fixedSize()
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Darkroom.amber.opacity(0.10))
            }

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
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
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
                    availableGroupings: [.byChannel, .overall, .byROI, .byFlagStatus, .perROIPivot],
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
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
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
                            if entry.result.roiID != AppModel.syntheticCropROIID {
                                model.selectROI(entry.result.roiID, inOrderedList: visibleROIs)
                            } else if model.selectedROIID != nil {
                                model.selectManagedROI(nil)
                            }
                        }
                    },
                    onDoubleClickRow: { row in
                        if let entry = tableModel.entryByRowID[row.id] {
                            if entry.result.roiID == AppModel.syntheticCropROIID {
                                model.zoomToSpotROI()
                            } else {
                                model.zoomToManagedROI(entry.result.roiID)
                            }
                        }
                    },
                    emptyTitle: "No ROI measurements yet",
                    emptySubtitle: "Measurements update as you draw, move, resize, or import ROIs.",
                    preSorted: true,
                    rowContextMenu: { row in
                        if let entry = tableModel.entryByRowID[row.id] {
                            let roiID = entry.result.roiID
                            if roiID == AppModel.syntheticCropROIID {
                                Button("Keep as Managed ROI (T)") { model.addCurrentSelectionToROIManager() }
                                Button("Zoom to Crop Box") { model.zoomToSpotROI() }
                                Divider()
                                Button("Clear Crop Box", role: .destructive) { model.clearSpotROI(recordUndoHistory: true) }
                            } else {
                                let roiName = entry.result.roiName
                                Button("Zoom to \(roiName)") { model.zoomToManagedROI(roiID) }
                                Button(entry.isFlagged ? "Unflag \(roiName)" : "Flag \(roiName)") {
                                    model.toggleFlagManagedROI(roiID)
                                }
                                if entry.result.roiType.isClosedArea {
                                    let isBG = model.managedROIs.first(where: { $0.id == roiID })?.isBackground ?? entry.result.isBackground
                                    Button(isBG ? "Unset Background ROI (BG)" : "Set as Background ROI (BG)") {
                                        model.toggleROIBackground(roiID)
                                    }
                                }
                                if entry.result.roiType.isClosedArea,
                                   let managed = model.managedROIs.first(where: { $0.id == roiID }) {
                                    Divider()
                                    Button("Create Mask Layer from ROI") {
                                        model.rasterizeROIsToMaskLayer([managed], mode: .addNewLayer)
                                    }
                                    .disabled(model.bundle?.isLabelMask == true)
                                    Button("Add ROI as Cell in Active Mask") {
                                        model.rasterizeROIsToMaskLayer([managed], mode: .mergeIntoActive)
                                    }
                                    .disabled(model.activeMaskLayer == nil || model.bundle?.isLabelMask == true)
                                }
                                if model.hasActiveSegmentationMask && entry.result.roiType.isClosedArea {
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
                    }
                )
                .contentMargins(.bottom, 14, for: .scrollContent)
                .overlay(alignment: .bottom) {
                    LinearGradient(
                        colors: [.clear, Darkroom.canvas],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 14)
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private func measurementHeaderRow(
        compact: Bool,
        overflowMenu: Bool,
        badgeText: String?,
        isFiltered: Bool,
        totalCount: Int,
        hasPartner: Bool,
        hasSelection: Bool,
        showingSummary: Bool,
        exportDisabled: Bool,
        sortedEntryCount: Int,
        onCopyTSV: @escaping () -> Void,
        onExportCSV: @escaping () -> Void
    ) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            Text("Measurements")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            if let badgeText {
                if isFiltered {
                    Text(verbatim: badgeText)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .padding(.horizontal, 6.5).padding(.vertical, 2)
                        .foregroundStyle(Darkroom.amber)
                        .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                        .lineLimit(1)
                        .fixedSize()
                } else {
                    Text(verbatim: badgeText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            if !overflowMenu {
                if model.managedROIs.count > 1 {
                    DarkroomSegmentedSwitch(
                        options: [(false, "All"), (true, "Selected")],
                        selection: Binding(
                            get: { effectiveSelectedOnly },
                            set: { next in
                                showSelectedROIOnly = hasSelection ? next : false
                            }
                        ),
                        disabledValues: hasSelection ? Set<Bool>() : [true],
                        helpText: hasSelection
                            ? "Show measurements for all filtered ROIs or selected ROI(s) only"
                            : "Select an ROI first to filter measurements by selection"
                    )
                    .fixedSize()
                }

                if hasPartner {
                    DarkroomSegmentedSwitch(
                        options: [
                            (value: 0, title: compact ? "All" : "All Ch"),
                            (value: 1, title: compact ? "Pri" : "Primary"),
                            (value: 2, title: compact ? "Par" : "Partner"),
                        ],
                        selection: $channelFilter,
                        compact: true
                    )
                    .fixedSize()
                }
            }

            Spacer(minLength: 4)

            Button { model.measureManagedROIs() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Recompute measurements now")

            if overflowMenu {
                Button {
                    showMeasOverflowPopover.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "square.and.arrow.up").font(.system(size: 10))
                        Text("Table")
                        Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showMeasOverflowPopover || effectiveSelectedOnly || channelFilter != 0))
                .fixedSize()
                .popover(isPresented: $showMeasOverflowPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        if model.managedROIs.count > 1 {
                            DarkroomSwitchToggle(
                                "Selected ROIs Only",
                                isOn: Binding(
                                    get: { effectiveSelectedOnly },
                                    set: { next in
                                        showSelectedROIOnly = hasSelection ? next : false
                                    }
                                ),
                                helpText: hasSelection
                                    ? "Filter measurements table to selected ROI(s) only"
                                    : "Select an ROI first to filter by selection",
                                fill: true
                            )
                            .disabled(!hasSelection && !showSelectedROIOnly)
                        }
                        if hasPartner {
                            Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                            ForEach([(0, "All Channels"), (1, "Primary Channels"), (2, "Partner Channels")], id: \.0) { code, label in
                                roiPopoverCheckRow(title: label, checked: channelFilter == code) {
                                    channelFilter = code
                                    showMeasOverflowPopover = false
                                }
                            }
                        }
                        Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                        roiPopoverMenuRow(
                            title: showingSummary ? "Copy Summary TSV" : (isFiltered ? "Copy Filtered TSV" : "Copy TSV"),
                            symbol: "doc.on.clipboard",
                            enabled: !exportDisabled
                        ) {
                            showMeasOverflowPopover = false
                            if !exportDisabled { onCopyTSV() }
                        }
                        roiPopoverMenuRow(
                            title: showingSummary ? "Export Summary CSV…" : (isFiltered ? "Export Filtered CSV…" : "Export CSV…"),
                            symbol: "tablecells",
                            enabled: !exportDisabled
                        ) {
                            showMeasOverflowPopover = false
                            if !exportDisabled { onExportCSV() }
                        }
                        if !showingSummary && isFiltered && totalCount > 0 {
                            roiPopoverMenuRow(title: "Export All Unfiltered CSV…", symbol: "tablecells.badge.ellipsis") {
                                showMeasOverflowPopover = false
                                exportAllMeasurementsCSV(model.roiMeasurements)
                            }
                        }
                    }
                    .padding(8)
                    .frame(width: 226)
                    .background(Darkroom.card)
                    .preferredColorScheme(.dark)
                }
            } else {
                TableExportToolbarButtons(
                    showSummary: showingSummary,
                    isDisabled: exportDisabled,
                    detailCopyLabel: compact ? "TSV" : (isFiltered ? "Copy Filtered TSV" : "Copy TSV"),
                    detailCSVLabel: compact ? "CSV…" : (isFiltered ? "Filtered CSV…" : "CSV…"),
                    copyHelp: showingSummary
                        ? "Copy the displayed ROI summary table as TSV"
                        : (isFiltered
                           ? "Copy the \(sortedEntryCount) filtered & sorted ROI rows shown below as TSV"
                           : "Copy all ROI measurements shown below in current sort order as TSV"),
                    csvHelp: showingSummary
                        ? "Export the displayed ROI summary table as CSV"
                        : (isFiltered
                           ? "Export the \(sortedEntryCount) filtered & sorted ROI rows as CSV"
                           : "Export ROI measurements in current sort order as CSV"),
                    onCopyTSV: onCopyTSV,
                    onExportCSV: onExportCSV
                )

                if !showingSummary && isFiltered && totalCount > 0 {
                    Button("All CSV…") {
                        exportAllMeasurementsCSV(model.roiMeasurements)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Export all \(totalCount) unfiltered ROI measurements as CSV")
                }
            }
        }
    }

    private func channelDotColor(for ch: ChannelROIMeasurement) -> Color {
        if ch.isPartner {
            if let pb = model.compareBundle {
                let rawLabel = ch.channelLabel.hasPrefix("Partner: ")
                    ? String(ch.channelLabel.dropFirst("Partner: ".count))
                    : ch.channelLabel
                if let match = pb.channels.first(where: { $0.label == rawLabel || $0.label == ch.channelLabel }) {
                    return match.display.tint.color
                }
            }
            return Color(hex: 0x56B4D3)
        }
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
    @Binding var renameDidCancel: Bool
    var focusedRenameROIID: FocusState<UUID?>.Binding
    @Binding var colorPickerROIID: UUID?
    let onStartRename: () -> Void

    @ViewState private var isRowHovered = false
    @ViewState private var showRowActionsPopover = false

    var body: some View {
        let selIDs = model.effectiveSelectedROIIDs
        let isSelected = selIDs.contains(roi.id)
        let isPrimary = model.selectedROIID == roi.id
        let rowCoordinateTargets: [ImageJROI] = {
            if isSelected && selIDs.count > 1 {
                let batch = model.managedROIs.filter { selIDs.contains($0.id) }
                if !batch.isEmpty { return batch }
            }
            return [roi]
        }()
        let rowCoordinateSlug: String? = rowCoordinateTargets.count == 1 ? roi.name : nil
        let rowCoordinateSuffix: String = rowCoordinateTargets.count > 1 ? " (\(rowCoordinateTargets.count))" : ""
        let rowAreaTargets = rowCoordinateTargets.filter(\.type.isClosedArea)
        let rowRasterPlural = rowAreaTargets.count > 1
        let rowRasterSuffix = rowRasterPlural ? " (\(rowAreaTargets.count))" : ""
        let canMergeIntoActiveMask = model.activeMaskLayer != nil && model.bundle?.isLabelMask != true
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
                    .foregroundStyle(isSelected ? Darkroom.text : Darkroom.tertiary)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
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
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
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
                                .frame(width: 20, height: 20)
                                .contentShape(Rectangle())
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
                            .foregroundStyle(Darkroom.text)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.45)))
                            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(swatch.opacity(0.85), lineWidth: 1.0))
                            .focused(focusedRenameROIID, equals: roi.id)
                            .onAppear { focusedRenameROIID.wrappedValue = roi.id }
                            .onSubmit {
                                renameDidCancel = false
                                model.renameManagedROI(roi.id, to: renameDraft)
                                editingROIID = nil
                                focusedRenameROIID.wrappedValue = nil
                            }
                            .onExitCommand {
                                renameDidCancel = true
                                editingROIID = nil
                                focusedRenameROIID.wrappedValue = nil
                            }
                    } else {
                        Text(verbatim: roi.name)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                        if roi.isBackground {
                            let bgSlate = Color(red: 0.70, green: 0.78, blue: 0.88)
                            Text("Bg")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle(bgSlate)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(Color(red: 0.58, green: 0.65, blue: 0.75).opacity(0.20)))
                                .overlay(Capsule().strokeBorder(bgSlate.opacity(0.45), lineWidth: 0.7))
                                .fixedSize()
                                .help("Background ROI — multiple Bg ROIs are averaged per channel for CTCF subtraction")
                        }
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 3) {
                        if roi.type.isClosedArea && !roi.isCellCounter && (roi.isBackground || revealSecondary) {
                            let bgSlate = Color(red: 0.72, green: 0.80, blue: 0.90)
                            Button {
                                model.toggleROIBackground(roi.id)
                            } label: {
                                Text("Bg")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(roi.isBackground ? bgSlate : Darkroom.tertiary)
                                    .padding(.horizontal, 5)
                                    .frame(height: 20)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(roi.isBackground ? Color(red: 0.58, green: 0.65, blue: 0.75).opacity(0.24) : Color.white.opacity(0.06))
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(roi.isBackground
                                  ? "Background ROI — multiple Bg ROIs are averaged per channel for CTCF subtraction (click to unset)"
                                  : "Use \(roi.name) as Background ROI — multiple Bg ROIs are averaged per channel for CTCF subtraction")
                        }

                        if roi.isFlagged {
                            Button { model.toggleFlagManagedROI(roi.id) } label: {
                                Image(systemName: "flag.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.amber)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Unflag \(roi.name)")
                        }

                        DarkroomEyeToggle(
                            isVisible: roi.isVisible && model.showManagedROIs,
                            bordered: false,
                            helpText: (roi.isVisible && model.showManagedROIs)
                                ? "Hide \(roi.name) on canvas"
                                : (model.showManagedROIs ? "Show \(roi.name) on canvas" : "ROIs layer is hidden — click to toggle \(roi.name)")
                        ) {
                            model.toggleManagedROIVisibility(roi.id)
                        }

                        Button { showRowActionsPopover.toggle() } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(showRowActionsPopover ? Darkroom.text : Darkroom.secondary)
                                .frame(width: 22, height: 20)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .opacity((revealSecondary || showRowActionsPopover) ? 1.0 : 0.35)
                        .help("ROI actions for \(roi.name)")
                        .popover(isPresented: $showRowActionsPopover, arrowEdge: .trailing) {
                            VStack(alignment: .leading, spacing: 3) {
                                rowActionPopoverButton(title: "Zoom to ROI", symbol: "scope") {
                                    showRowActionsPopover = false
                                    model.zoomToManagedROI(roi.id)
                                }
                                rowActionPopoverButton(title: "Rename…", symbol: "pencil") {
                                    showRowActionsPopover = false
                                    onStartRename()
                                }
                                rowActionPopoverButton(
                                    title: roi.isFlagged ? "Unflag ROI" : "Flag ROI",
                                    symbol: roi.isFlagged ? "flag.slash" : "flag",
                                    tint: roi.isFlagged ? Darkroom.amber : nil
                                ) {
                                    showRowActionsPopover = false
                                    model.toggleFlagManagedROI(roi.id)
                                }
                                if roi.type.isClosedArea && !roi.isCellCounter {
                                    rowActionPopoverButton(
                                        title: roi.isBackground ? "Unset Background (Bg)" : "Set as Background (Bg)",
                                        symbol: "checkerboard.rectangle",
                                        tint: roi.isBackground ? Color(red: 0.72, green: 0.80, blue: 0.90) : nil
                                    ) {
                                        showRowActionsPopover = false
                                        model.toggleROIBackground(roi.id)
                                    }
                                }
                                if roi.type.isClosedArea {
                                    rowActionPopoverButton(title: "Open in New Window", symbol: "macwindow.badge.plus") {
                                        showRowActionsPopover = false
                                        model.openCropInNewWindow(roi.bounds, title: roi.name)
                                    }
                                }
                                rowActionPopoverButton(title: "Duplicate", symbol: "plus.square.on.square") {
                                    showRowActionsPopover = false
                                    model.duplicateManagedROI(roi.id)
                                }
                                Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                rowActionPopoverButton(title: "Copy Coordinates (TSV)\(rowCoordinateSuffix)", symbol: "doc.on.clipboard") {
                                    showRowActionsPopover = false
                                    ROICoordinatesExportActions.copyTSV(rois: rowCoordinateTargets, model: model)
                                }
                                rowActionPopoverButton(title: "Save Coordinates (CSV)…\(rowCoordinateSuffix)", symbol: "tablecells") {
                                    showRowActionsPopover = false
                                    ROICoordinatesExportActions.saveCSV(rois: rowCoordinateTargets, slugOverride: rowCoordinateSlug, model: model)
                                }
                                rowActionPopoverButton(title: "Save Coordinates (GeoJSON)…\(rowCoordinateSuffix)", symbol: "curlybraces") {
                                    showRowActionsPopover = false
                                    ROICoordinatesExportActions.saveGeoJSON(rois: rowCoordinateTargets, slugOverride: rowCoordinateSlug, model: model)
                                }
                                if !rowAreaTargets.isEmpty {
                                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                    rowActionPopoverButton(
                                        title: "Create Mask Layer from ROI\(rowRasterPlural ? "s" : "")\(rowRasterSuffix)",
                                        symbol: "square.stack.3d.up",
                                        enabled: model.bundle?.isLabelMask != true
                                    ) {
                                        showRowActionsPopover = false
                                        model.rasterizeROIsToMaskLayer(rowAreaTargets, mode: .addNewLayer)
                                    }
                                    rowActionPopoverButton(
                                        title: "Add ROI\(rowRasterPlural ? "s" : "") as Cell\(rowRasterPlural ? "s" : "") in Active Mask\(rowRasterSuffix)",
                                        symbol: "plus.circle",
                                        enabled: canMergeIntoActiveMask
                                    ) {
                                        showRowActionsPopover = false
                                        model.rasterizeROIsToMaskLayer(rowAreaTargets, mode: .mergeIntoActive)
                                    }
                                }
                                Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                                rowActionPopoverButton(title: "Delete ROI", symbol: "trash", tint: Darkroom.clipRed) {
                                    showRowActionsPopover = false
                                    model.removeManagedROI(roi.id)
                                }
                            }
                            .padding(7)
                            .frame(width: 252)
                            .background(Darkroom.card)
                            .preferredColorScheme(.dark)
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
                                    Text(verbatim: "\(Fmt.grouped(cc)) cell\(cc == 1 ? "" : "s")")
                                    Image(systemName: "arrow.up.forward")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .foregroundStyle(Darkroom.secondary)
                                .background(Capsule().fill(Color.white.opacity(0.07)))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Open Masks Manager scoped to \(roi.name)")
                        }
                        if let sc = roiMeas?.spotCount {
                            Button {
                                let r = roi.bounds
                                model.selectROI(roi.id, inOrderedList: ordered)
                                model.openSpotiflowInvestigator(
                                    scope: .region(minX: Double(r.minX), minY: Double(r.minY), maxX: Double(r.maxX), maxY: Double(r.maxY))
                                )
                            } label: {
                                HStack(spacing: 3) {
                                    Text(verbatim: "\(Fmt.grouped(sc)) spot\(sc == 1 ? "" : "s")")
                                    Image(systemName: "arrow.up.forward")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 1.5)
                                .foregroundStyle(Darkroom.secondary)
                                .background(Capsule().fill(Color.white.opacity(0.07)))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Open Spots Manager scoped to \(roi.name)")
                        }
                    }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(isSelected ? Color.white.opacity(isPrimary ? 0.10 : 0.06) : Darkroom.card)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle()
                    .fill(swatch.opacity(isPrimary ? 1.0 : 0.65))
                    .frame(width: 2)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .contentShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        .onHover { inside in
            isRowHovered = inside
            model.hoveredROIID = inside ? roi.id : (model.hoveredROIID == roi.id ? nil : model.hoveredROIID)
        }
        .onTapGesture(count: 2) {
            if editingROIID != roi.id {
                model.zoomToManagedROI(roi.id)
            }
        }
        .onTapGesture(count: 1) {
            if editingROIID != roi.id {
                let mods = NSEvent.modifierFlags
                model.selectROI(roi.id, toggleMulti: mods.contains(.command), rangeExtend: mods.contains(.shift), inOrderedList: ordered)
            }
        }
        .contextMenu {
            Button("Zoom to ROI") { model.zoomToManagedROI(roi.id) }
            Button("Rename…") { onStartRename() }
            Button("Duplicate") { model.duplicateManagedROI(roi.id) }
            Button(roi.isFlagged ? "Unflag ROI" : "Flag ROI") { model.toggleFlagManagedROI(roi.id) }
            if roi.type.isClosedArea && !roi.isCellCounter {
                Button(roi.isBackground ? "Unset Background ROI (BG)" : "Set as Background ROI (BG)") {
                    model.toggleROIBackground(roi.id)
                }
            }
            Button(roi.isVisible ? "Hide ROI" : "Show ROI") { model.toggleManagedROIVisibility(roi.id) }
            Divider()
            Button("Copy Coordinates (TSV)\(rowCoordinateSuffix)") {
                ROICoordinatesExportActions.copyTSV(rois: rowCoordinateTargets, model: model)
            }
            Button("Save Coordinates (CSV)…\(rowCoordinateSuffix)") {
                ROICoordinatesExportActions.saveCSV(rois: rowCoordinateTargets, slugOverride: rowCoordinateSlug, model: model)
            }
            Button("Save Coordinates (GeoJSON)…\(rowCoordinateSuffix)") {
                ROICoordinatesExportActions.saveGeoJSON(rois: rowCoordinateTargets, slugOverride: rowCoordinateSlug, model: model)
            }
            if roi.type.isClosedArea {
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
                if !rowAreaTargets.isEmpty {
                    Divider()
                    Button("Create Mask Layer from ROI\(rowRasterPlural ? "s" : "")\(rowRasterSuffix)") {
                        model.rasterizeROIsToMaskLayer(rowAreaTargets, mode: .addNewLayer)
                    }
                    .disabled(model.bundle?.isLabelMask == true)
                    Button("Add ROI\(rowRasterPlural ? "s" : "") as Cell\(rowRasterPlural ? "s" : "") in Active Mask\(rowRasterSuffix)") {
                        model.rasterizeROIsToMaskLayer(rowAreaTargets, mode: .mergeIntoActive)
                    }
                    .disabled(!canMergeIntoActiveMask)
                }
                if model.hasActiveSegmentationMask {
                    Button("Inspect Masks in ROI…") {
                        model.extractMaskStatsForROI(roi.id)
                    }
                }
                if model.effectiveSpotiflow != nil {
                    Button("Investigate Spots in ROI") {
                        let r = roi.bounds
                        model.selectROI(roi.id, inOrderedList: ordered)
                        model.openSpotiflowInvestigator(
                            scope: .region(minX: Double(r.minX), minY: Double(r.minY), maxX: Double(r.maxX), maxY: Double(r.maxY))
                        )
                    }
                }
            } else if !rowAreaTargets.isEmpty {
                Divider()
                Button("Create Mask Layer from ROI\(rowRasterPlural ? "s" : "")\(rowRasterSuffix)") {
                    model.rasterizeROIsToMaskLayer(rowAreaTargets, mode: .addNewLayer)
                }
                .disabled(model.bundle?.isLabelMask == true)
                Button("Add ROI\(rowRasterPlural ? "s" : "") as Cell\(rowRasterPlural ? "s" : "") in Active Mask\(rowRasterSuffix)") {
                    model.rasterizeROIsToMaskLayer(rowAreaTargets, mode: .mergeIntoActive)
                }
                .disabled(!canMergeIntoActiveMask)
            }
            Divider()
            Button("Delete ROI", role: .destructive) { model.removeManagedROI(roi.id) }
        }
    }

    private func rowActionPopoverButton(
        title: String,
        symbol: String,
        tint: Color? = nil,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5))
                    .foregroundStyle(enabled ? (tint ?? Darkroom.secondary) : Darkroom.tertiary)
                    .frame(width: 15)
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(enabled ? (tint ?? Darkroom.text) : Darkroom.tertiary)
                Spacer()
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

@MainActor
private enum ROICoordinatesExportActions {
    static func copyTSV(rois: [ImageJROI], model: AppModel) {
        guard !rois.isEmpty else {
            model.flashStatus("No ROIs to export coordinates for")
            return
        }
        let b = model.bundle
        let calX = b?.hasValidCalibration == true ? b?.physicalSizeXUm : nil
        let calY = b?.hasValidCalibration == true ? b?.effectivePhysicalSizeYUm : nil
        let tsv = ROICoordinateExporter.formatTable(
            rois: rois,
            physicalSizeXUm: calX,
            physicalSizeYUm: calY,
            delimiter: "\t"
        )
        ClipboardAndSaveHelper.copyText(
            tsv,
            status: "Copied pixel coordinates (TSV) for \(rois.count) ROI\(rois.count == 1 ? "" : "s")",
            model: model
        )
    }

    static func saveCSV(rois: [ImageJROI], slugOverride: String? = nil, model: AppModel) {
        guard !rois.isEmpty else {
            model.flashStatus("No ROIs to export coordinates for")
            return
        }
        let b = model.bundle
        let calX = b?.hasValidCalibration == true ? b?.physicalSizeXUm : nil
        let calY = b?.hasValidCalibration == true ? b?.effectivePhysicalSizeYUm : nil
        let stem = FilenameSlugifier.slug(from: slugOverride ?? b?.title ?? "fieldglass", fallback: "fieldglass")
        let csv = ROICoordinateExporter.formatTable(
            rois: rois,
            physicalSizeXUm: calX,
            physicalSizeYUm: calY,
            delimiter: ","
        )
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Save ROI Pixel Coordinates (CSV)",
            defaultFilename: "\(stem)_roi_coordinates.csv",
            allowedContentTypes: [.commaSeparatedText],
            content: csv,
            successStatus: { url in
                "Saved pixel coordinates for \(rois.count) ROI\(rois.count == 1 ? "" : "s") to \(url.lastPathComponent)"
            },
            model: model
        )
    }

    static func saveGeoJSON(rois: [ImageJROI], slugOverride: String? = nil, model: AppModel) {
        guard !rois.isEmpty else {
            model.flashStatus("No ROIs to export coordinates for")
            return
        }
        let b = model.bundle
        let calX = b?.hasValidCalibration == true ? b?.physicalSizeXUm : nil
        let calY = b?.hasValidCalibration == true ? b?.effectivePhysicalSizeYUm : nil
        let stem = FilenameSlugifier.slug(from: slugOverride ?? b?.title ?? "fieldglass", fallback: "fieldglass")
        let geoJSONType = UTType(filenameExtension: "geojson") ?? .json
        let json = ROICoordinateExporter.formatGeoJSON(
            rois: rois,
            imageWidth: b?.width ?? 0,
            imageHeight: b?.height ?? 0,
            physicalSizeXUm: calX,
            physicalSizeYUm: calY,
            ovalSamples: 64
        )
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Save ROI Coordinates (GeoJSON)",
            defaultFilename: "\(stem)_rois.geojson",
            allowedContentTypes: [geoJSONType, .json],
            content: json,
            successStatus: { url in
                "Saved GeoJSON coordinates for \(rois.count) ROI\(rois.count == 1 ? "" : "s") to \(url.lastPathComponent)"
            },
            model: model
        )
    }
}
