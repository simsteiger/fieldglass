import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Masks Manager (⇧⌘M)
//
// Calm, zero-redundancy workbench for multi-layer segmentation masks (DIPS, Cellpose / SAM, Threshold,
// Imported *_mask.tif, and Spatial masks) with direct per-object quantification and 2-way canvas curation.

private enum MaskObjectSortKey: String, CaseIterable, Identifiable {
    case id = "ID ↑"
    case areaDesc = "Area ↓"
    case ch0Desc = "Ch1 Mean ↓"
    case spotsDesc = "Spots ↓"
    case circDesc = "Circ ↓"
    var id: String { rawValue }
}

private enum MaskCurationFilter: String, CaseIterable, Identifiable {
    case active = "Active"
    case flagged = "Flagged"
    case hidden = "Hidden"
    var id: String { rawValue }
}

struct MaskManagerView: View {
    let model: AppModel
    @ViewState private var editingLayerID: UUID?
    @ViewState private var renameDraft = ""
    @FocusState private var renameFieldFocused: Bool
    @ViewState private var colorPickerLayerID: UUID?
    @ViewState private var showExportPopover = false
    @ViewState private var objectFilterText = ""
    @ViewState private var sortKey: MaskObjectSortKey = .id
    @ViewState private var curationFilter: MaskCurationFilter = .active
    @ViewState private var selectedObjectID: UInt32?

    private var isLabelMask: Bool {
        model.bundle?.isLabelMask == true
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Darkroom.hairline)
            HStack(spacing: 0) {
                layersPane
                    .frame(width: 304)
                    .clipped()
                Divider().overlay(Darkroom.hairline)
                objectStatsPane
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .onAppear {
            model.syncMaskLayersFromBundle()
            selectedObjectID = model.selectedCellID.map(UInt32.init)
            if model.lastMaskStats == nil && !model.maskLayers.isEmpty && !model.isExtractingMaskStats {
                model.extractActiveMaskStats()
            }
        }
        .onChange(of: model.selectedCellID) { _, newID in
            selectedObjectID = newID.map(UInt32.init)
        }
        .onChange(of: model.activeMaskLayerID) { _, _ in
            selectedObjectID = nil
        }
        .onChange(of: model.imagePixelGeneration) { _, _ in
            selectedObjectID = model.selectedCellID.map(UInt32.init)
            if !model.maskLayers.isEmpty {
                model.extractActiveMaskStats()
            }
        }
        .onChange(of: model.showRaw) { _, _ in
            if !model.maskLayers.isEmpty {
                model.extractActiveMaskStats()
            }
        }
        .onChange(of: renameFieldFocused) { _, focused in
            if !focused {
                editingLayerID = nil
            }
        }
    }

    // MARK: Header Bar

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.maskManager)
        return ViewThatFits(in: .horizontal) {
            maskHeaderRow(compact: false, isPinned: isPinned)
            maskHeaderRow(compact: true, isPinned: isPinned)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func maskHeaderRow(compact: Bool, isPinned: Bool) -> some View {
        HStack(spacing: compact ? 6 : 8) {
            Image(systemName: "circle.hexagongrid.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text("Masks")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()

            Divider().frame(height: 16).overlay(Darkroom.hairline)

            if !isLabelMask {
                Button {
                    model.openCellposeForActiveRegion(
                        restrictToROI: false,
                        scope: model.managedROIs.isEmpty ? .fullImage : .allManagedROIs
                    )
                } label: {
                    Label("Segment…", systemImage: "brain.head.profile")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(model.bundle == nil)
                .help("Run Cellpose / SAM on Full Image or ROIs")

                Button {
                    model.presentImportMaskLayerPanel()
                } label: {
                    Label("Import…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(model.bundle == nil)
                .help("Import a label mask TIFF (*_mask.tif)")
            }

            Spacer(minLength: 6)

            Button {
                showExportPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.and.arrow.up").font(.system(size: 10.5))
                    Text("Export")
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showExportPopover))
            .fixedSize()
            .disabled(model.bundle == nil)
            .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 3) {
                    exportMenuRow(
                        title: "Save Active Mask .tif…",
                        symbol: "square.and.arrow.down",
                        enabled: model.activeMaskLayer != nil
                    ) {
                        showExportPopover = false
                        if let active = model.activeMaskLayer {
                            model.saveMaskLayer(active.id)
                        }
                    }
                    exportMenuRow(
                        title: "Save ROIs + Masks Bundle…",
                        symbol: "externaldrive.badge.plus",
                        enabled: model.bundle != nil
                    ) {
                        showExportPopover = false
                        model.presentSaveROIsAndMasksPackagePanel()
                    }
                    exportMenuRow(
                        title: "Export Measurements…",
                        symbol: "folder.badge.plus",
                        enabled: model.bundle != nil
                    ) {
                        showExportPopover = false
                        ExportDataBridge.presentDataBundleFolderExport(model: model)
                    }
                    Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                    exportMenuRow(
                        title: "Export Image…",
                        symbol: "photo",
                        enabled: model.bundle != nil
                    ) {
                        showExportPopover = false
                        if let active = model.activeMaskLayer {
                            model.selectMaskLayer(active.id)
                        }
                        model.presentExportPanel(mode: .imageFigure)
                    }
                }
                .padding(8)
                .frame(width: 236)
                .background(Darkroom.card)
            }

            Button {
                model.toggleSubwindowFloating(.maskManager)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .fixedSize()
            .help(isPinned ? "Unpin Masks window" : "Pin Masks window above canvas")

            Button("Done") { model.closeSubwindow(.maskManager) }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .keyboardShortcut(.cancelAction)
                .help("Close Masks (Esc)")
        }
    }

    private func exportMenuRow(title: String, symbol: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(enabled ? Darkroom.secondary : Darkroom.tertiary)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(.system(size: 12))
                    .foregroundStyle(enabled ? Darkroom.text : Darkroom.tertiary)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: Left Pane — Layer Stack & Overlay Style

    private var layersPane: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 5) {
                    Text(verbatim: "LAYERS (\(model.maskLayers.count))")
                        .font(.system(size: 10.5, weight: .bold, design: .rounded))
                        .tracking(0.5)
                        .foregroundStyle(Darkroom.secondary)
                    Spacer(minLength: 4)
                    Button {
                        model.setAutoSaveROIsAndMasks(!model.autoSaveROIsAndMasks)
                    } label: {
                        Label("Auto-Save", systemImage: model.autoSaveROIsAndMasks ? "checkmark.circle.fill" : "circle")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.autoSaveROIsAndMasks))
                    .help("Save ROIs and modified mask layers beside the image automatically")

                    if !isLabelMask {
                        Button(model.showMasks ? "Show" : "Hidden") {
                            model.toggleMasks()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMasks))
                        .disabled(model.maskLayers.isEmpty)
                        .help("Toggle mask overlay on canvas (M)")
                    }
                }

                if !isLabelMask {
                    HStack(spacing: 4) {
                        Text("Style")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                        ForEach([(0, "Outline + Fill"), (1, "Outlines"), (2, "Solid")], id: \.0) { code, label in
                            Button(label) {
                                model.maskRenderStyle = code
                                UserDefaults.standard.set(code, forKey: "FGExportMaskStyle")
                                if !model.showMasks && !model.maskLayers.isEmpty { model.toggleMasks() }
                                model.bumpMaskLayerVersion()
                                model.requestRedraw()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.maskRenderStyle == code))
                        }
                        Spacer(minLength: 0)
                    }

                    HStack(spacing: 6) {
                        Text("Opacity")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                        Slider(
                            value: Binding(
                                get: { Double(model.maskOpacity) },
                                set: {
                                    model.maskOpacity = Float($0)
                                    model.requestRedraw()
                                }
                            ),
                            in: 0.15...1.0
                        )
                        .controlSize(.mini)
                        Text(verbatim: "\(Int((model.maskOpacity * 100).rounded()))%")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .monospacedDigit()
                            .frame(width: 36, alignment: .trailing)
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            Divider().overlay(Darkroom.hairline)

            if model.maskLayers.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "circle.hexagongrid")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("No segmentation masks")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Run Cellpose / SAM, create a mask from Threshold, or import a *_mask.tif.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                    if !isLabelMask && model.bundle != nil {
                        Button {
                            model.openCellposeForActiveRegion(restrictToROI: false)
                        } label: {
                            Label("Segment…", systemImage: "brain.head.profile")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(model.maskLayers) { layer in
                            layerRow(layer)
                        }
                    }
                    .padding(8)
                }

                if !isLabelMask, let active = model.activeMaskLayer {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "ACTIVE: \(active.name.uppercased())")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .tracking(0.5)
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Button {
                            model.openCellposeForActiveRegion(restrictToROI: true, outputMode: .mergeIntoActive)
                        } label: {
                            Label("Segment ROI & Merge…", systemImage: "plus.circle")
                                .font(.system(size: 11.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: false))
                        .help("Run Cellpose / SAM on a region and merge unique labels into \(active.name)")
                        Button {
                            model.openCellposeForActiveRegion(restrictToROI: false, outputMode: .addNewLayer)
                        } label: {
                            Label("New Cellpose Layer…", systemImage: "square.stack.3d.up")
                                .font(.system(size: 11.5, weight: .medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: false))
                        .help("Run Cellpose / SAM into a separate mask layer")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(9)
                    .background(Darkroom.card.opacity(0.65))
                }
            }

            Divider().overlay(Darkroom.hairline)
            Text("Double-click name to rename · Right-click for layer actions")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Darkroom.sidebar.opacity(0.5))
        }
        .background(Darkroom.sidebar.opacity(0.35))
    }

    private func layerRow(_ layer: SegmentationMaskLayer) -> some View {
        let isActive = model.activeMaskLayer?.id == layer.id
        let col = Color(
            red: Double((layer.colorARGB >> 16) & 0xFF) / 255.0,
            green: Double((layer.colorARGB >> 8) & 0xFF) / 255.0,
            blue: Double(layer.colorARGB & 0xFF) / 255.0
        )
        return HStack(spacing: 7) {
            Button {
                colorPickerLayerID = (colorPickerLayerID == layer.id) ? nil : layer.id
            } label: {
                Circle()
                    .fill(col)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.white.opacity(0.4), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .popover(isPresented: Binding(
                get: { colorPickerLayerID == layer.id },
                set: { if !$0 { colorPickerLayerID = nil } }
            ), arrowEdge: .trailing) {
                HStack(spacing: 6) {
                    ForEach(AppModel.roiPaletteNamed, id: \.argb) { sw in
                        let c = Color(
                            red: Double((sw.argb >> 16) & 0xFF) / 255.0,
                            green: Double((sw.argb >> 8) & 0xFF) / 255.0,
                            blue: Double(sw.argb & 0xFF) / 255.0
                        )
                        Button {
                            model.setMaskLayerColor(layer.id, argb: sw.argb)
                            colorPickerLayerID = nil
                        } label: {
                            Circle().fill(c).frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(
                                    layer.colorARGB == sw.argb ? Color.white : Color.white.opacity(0.2),
                                    lineWidth: layer.colorARGB == sw.argb ? 2 : 0.8
                                ))
                        }
                        .buttonStyle(.plain)
                        .help(sw.name)
                    }
                }
                .padding(8)
                .background(Darkroom.card)
            }

            VStack(alignment: .leading, spacing: 2) {
                if editingLayerID == layer.id {
                    TextField("Layer name", text: $renameDraft)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .focused($renameFieldFocused)
                        .onAppear { renameFieldFocused = true }
                        .onSubmit {
                            model.renameMaskLayer(layer.id, to: renameDraft)
                            editingLayerID = nil
                            renameFieldFocused = false
                        }
                        .onExitCommand {
                            editingLayerID = nil
                            renameFieldFocused = false
                        }
                } else {
                    HStack(spacing: 5) {
                        Text(verbatim: layer.name)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                        Text(verbatim: layer.source.rawValue)
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .padding(.horizontal, 4.5).padding(.vertical, 1)
                            .foregroundStyle(col)
                            .background(Capsule().fill(col.opacity(0.15)))
                    }
                    .onTapGesture(count: 2) {
                        renameDraft = layer.name
                        editingLayerID = layer.id
                        renameFieldFocused = true
                    }
                }

                HStack(spacing: 5) {
                    Text(verbatim: "\(Fmt.grouped(layer.activeObjectCount)) object\(layer.activeObjectCount == 1 ? "" : "s")")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                    if let scope = layer.roiScopeLabel, !scope.isEmpty {
                        Text(verbatim: scope)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.horizontal, 5).padding(.vertical, 0.5)
                            .background(Capsule().fill(Color.white.opacity(0.06)))
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            if !isActive && !isLabelMask && model.activeMaskLayer != nil {
                Button { model.mergeMaskLayerIntoActive(layer.id) } label: {
                    Image(systemName: "square.stack.3d.down.right").font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Darkroom.secondary)
                .help("Merge \(layer.name) into active layer")
            }

            if !isLabelMask {
                Button { model.toggleMaskLayerVisibility(layer.id) } label: {
                    Image(systemName: (layer.isVisible && model.showMasks) ? "eye" : "eye.slash")
                        .font(.system(size: 11))
                }
                .buttonStyle(.plain)
                .foregroundStyle((layer.isVisible && model.showMasks) ? Darkroom.secondary : Darkroom.tertiary)
                .help("Toggle mask visibility")

                Button { model.removeMaskLayer(layer.id) } label: {
                    Image(systemName: "trash").font(.system(size: 10.5))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Darkroom.tertiary)
                .help("Remove mask layer from session")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(isActive ? Color.white.opacity(0.11) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isActive ? col.opacity(0.75) : Darkroom.hairline))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            model.selectMaskLayer(layer.id)
            model.extractActiveMaskStats()
        }
        .contextMenu {
            Button("Rename…") {
                renameDraft = layer.name
                editingLayerID = layer.id
                renameFieldFocused = true
            }
            Button("Save Mask .tif…") {
                model.saveMaskLayer(layer.id)
            }
            if !isActive && !isLabelMask && model.activeMaskLayer != nil {
                Button("Merge into Active") {
                    model.mergeMaskLayerIntoActive(layer.id)
                }
            }
            if !isLabelMask {
                Button(layer.excludedCellIDs.isEmpty ? "Duplicate Layer" : "Duplicate Clean Layer") {
                    let eff = layer.effectivePlane()
                    let newName = layer.excludedCellIDs.isEmpty ? "\(layer.name) Copy" : "\(layer.name) (Cleaned)"
                    model.addMaskLayer(
                        plane: eff,
                        name: newName,
                        source: layer.source,
                        url: nil,
                        objectCount: layer.activeObjectCount,
                        roiScopeLabel: layer.roiScopeLabel,
                        modelLabel: layer.modelLabel,
                        mode: .addNewLayer
                    )
                }
                Divider()
                Button("Remove Layer", role: .destructive) {
                    model.removeMaskLayer(layer.id)
                }
            }
        }
    }

    // MARK: Right Pane — Direct Mask Object Quantification & Curation

    private var filteredObjects: [MaskObjectStat] {
        guard let stats = model.lastMaskStats else { return [] }
        let q = objectFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = stats.objects.filter { obj in
            if curationFilter == .flagged && !obj.isFlagged { return false }
            guard !q.isEmpty else { return true }
            return "\(obj.id)".contains(q) || (obj.roiName?.lowercased().contains(q) == true)
        }
        switch sortKey {
        case .id: return base.sorted { $0.id < $1.id }
        case .areaDesc: return base.sorted { $0.areaPx > $1.areaPx }
        case .ch0Desc: return base.sorted { ($0.channels.first?.mean ?? 0) > ($1.channels.first?.mean ?? 0) }
        case .spotsDesc: return base.sorted { ($0.spotCount ?? 0) > ($1.spotCount ?? 0) }
        case .circDesc: return base.sorted { $0.circularity > $1.circularity }
        }
    }

    private func confirmEraseMaskCell(_ cellID: UInt32) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Erase Cell #\(cellID)?"
        alert.informativeText = "This permanently removes Cell #\(cellID) pixels from the active mask layer. Use Hide instead if you want to exclude it non-destructively."
        alert.addButton(withTitle: "Erase")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            if selectedObjectID == cellID { selectedObjectID = nil }
            model.eraseMaskCellPermanently(cellID)
        }
    }

    private var objectStatsPane: some View {
        let stats = model.lastMaskStats
        let objects = filteredObjects
        let chLabels = stats?.channelLabels ?? (model.bundle?.channels.map(\.label) ?? [])
        let hasROI = objects.contains { $0.roiName != nil }
        let hasSpots = objects.contains { $0.spotCount != nil }
        let flaggedCount = model.activeMaskFlaggedCount
        let hiddenIDs = (model.activeMaskLayer?.excludedCellIDs ?? []).sorted()
        let selectedObject: MaskObjectStat? = {
            guard curationFilter != .hidden,
                  let sid = selectedObjectID ?? model.selectedCellID.map(UInt32.init) else { return nil }
            return stats?.objects.first(where: { $0.id == sid })
        }()

        return VStack(spacing: 0) {
            // Row 1: Adaptive header with Objects count, curation shortcuts, refresh & filtered export
            let titleAndBadge = HStack(spacing: 6) {
                Text("Objects")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .fixedSize()
                if let s = stats {
                    let countText = (objects.count < s.objectCount && curationFilter != .hidden)
                        ? "\(Fmt.grouped(objects.count))/\(Fmt.grouped(s.objectCount)) · \(String(format: "%.0f ms", s.elapsedMs))"
                        : "\(Fmt.grouped(s.objectCount)) active · \(String(format: "%.0f ms", s.elapsedMs))"
                    Text(verbatim: countText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6.5).padding(.vertical, 2)
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                        .lineLimit(1)
                        .fixedSize()
                }
            }

            let curationAndExportButtons = HStack(spacing: 5) {
                if flaggedCount > 0 {
                    Button {
                        model.hideFlaggedMaskCells()
                    } label: {
                        Label("Hide Flagged (\(flaggedCount))", systemImage: "eye.slash")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Exclude all visible flagged objects from overlay, stats, and exports")
                }

                if !hiddenIDs.isEmpty {
                    Button {
                        model.bakeCleanMaskLayer()
                    } label: {
                        Label("Bake Clean Layer", systemImage: "square.stack.3d.up")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Create a new mask layer with hidden objects permanently removed")
                }

                Button {
                    model.extractActiveMaskStats()
                } label: {
                    if model.isExtractingMaskStats {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(model.maskLayers.isEmpty || model.isExtractingMaskStats)
                .help("Refresh object stats")

                Button {
                    model.copyMaskStatsTSV(objects: objects)
                } label: {
                    Label("Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(objects.isEmpty)
                .help("Copy visible table rows as tab-separated values")

                Button {
                    model.exportMaskStatsCSV(objects: objects)
                } label: {
                    Label("CSV…", systemImage: "tablecells")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(objects.isEmpty)
                .help("Export visible table rows as CSV")
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    titleAndBadge
                    Spacer(minLength: 4)
                    curationAndExportButtons
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        titleAndBadge
                        Spacer(minLength: 4)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        curationAndExportButtons
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Adaptive Curation Filter Pills + Scope + Search + Sort
            let curationPills = HStack(spacing: 3) {
                Button("Active") { curationFilter = .active }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .active))
                Button("Flagged\(flaggedCount > 0 ? " (\(flaggedCount))" : "")") { curationFilter = .flagged }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .flagged))
                Button("Hidden\(hiddenIDs.isEmpty ? "" : " (\(hiddenIDs.count))")") { curationFilter = .hidden }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .hidden))
            }.fixedSize()

            let scopePicker = Picker("", selection: Binding(
                get: { model.maskStatsScope },
                set: { model.extractActiveMaskStats(scope: $0) }
            )) {
                ForEach(ROIRunScope.allCases) { sc in
                    Text(sc.rawValue).tag(sc)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 112)

            let searchBox = HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                TextField("Filter #ID or ROI…", text: $objectFilterText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.text)
                if !objectFilterText.isEmpty {
                    Button { objectFilterText = "" } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 10)).foregroundStyle(Darkroom.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 7).padding(.vertical, 3.5)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))

            let sortPicker = Picker("", selection: $sortKey) {
                ForEach(MaskObjectSortKey.allCases) { sk in
                    Text(sk.rawValue).tag(sk)
                }
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 100)
            .help("Sort mask objects")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    curationPills
                    scopePicker
                    searchBox.frame(minWidth: 110, maxWidth: 200)
                    Spacer(minLength: 4)
                    sortPicker
                }
                VStack(spacing: 5) {
                    HStack(spacing: 6) {
                        curationPills
                        Spacer(minLength: 4)
                        scopePicker
                    }
                    HStack(spacing: 6) {
                        searchBox.frame(minWidth: 0, maxWidth: .infinity)
                        sortPicker
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.35))

            // 2-Way Synced Selected-Object Action Strip
            if let sel = selectedObject {
                Divider().overlay(Darkroom.hairline)
                selectedObjectActionStrip(sel)
            }

            Divider().overlay(Darkroom.hairline)

            if curationFilter == .hidden {
                hiddenObjectsPane(hiddenIDs: hiddenIDs)
            } else if objects.isEmpty {
                VStack(spacing: 8) {
                    Text(stats == nil
                         ? "Select a mask layer or click refresh to measure segmented objects."
                         : "No objects match the current scope or filter.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { tableGeo in
                    let minTableW = CGFloat(266 + (hasROI ? 90 : 0) + (hasSpots ? 56 : 0) + chLabels.count * 88)
                    ScrollView([.vertical, .horizontal]) {
                        LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                ForEach(objects.prefix(500)) { obj in
                                    objectRow(obj, hasROI: hasROI, hasSpots: hasSpots)
                                    Divider().overlay(Darkroom.hairline.opacity(0.35))
                                }
                                if objects.count > 500 {
                                    Text(verbatim: "Showing top 500 of \(Fmt.grouped(objects.count)) objects (Copy TSV / CSV exports all \(Fmt.grouped(objects.count)) rows)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .padding(10)
                                }
                            } header: {
                                objectTableHeader(chLabels: chLabels, hasROI: hasROI, hasSpots: hasSpots)
                            }
                        }
                        .frame(minWidth: max(minTableW, tableGeo.size.width), alignment: .leading)
                    }
                }
            }
        }
    }

    private func selectedObjectActionStrip(_ obj: MaskObjectStat) -> some View {
        let areaStr = obj.areaUm2.map { String(format: "%.1f µm²", $0) } ?? "\(Fmt.grouped(obj.areaPx)) px"
        let info = HStack(spacing: 6) {
            Text(verbatim: "Cell #\(obj.id)")
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text(verbatim: "· \(areaStr) · Circ \(String(format: "%.2f", obj.circularity))")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
        }.fixedSize()

        let actions = HStack(spacing: 5) {
            Button {
                model.promoteMaskCellToROI(cellID: obj.id)
            } label: {
                Label("Contour → ROI", systemImage: "selection.pin.in.out")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()

            Button {
                model.openCropInNewWindow(obj.bbox.insetBy(dx: -24, dy: -24), title: "Cell-\(obj.id)")
            } label: {
                Label("New Window", systemImage: "macwindow.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()

            if model.canOpenZOrtho {
                Button {
                    model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Cell #\(obj.id)")
                } label: {
                    Label("3D Z", systemImage: "cube")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
            }

            Button {
                model.toggleFlagMaskCell(obj.id)
            } label: {
                Label(obj.isFlagged ? "Unflag" : "Flag", systemImage: obj.isFlagged ? "flag.fill" : "flag")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: obj.isFlagged))
            .fixedSize()

            Button {
                model.toggleExcludeMaskCell(obj.id)
            } label: {
                Label("Hide", systemImage: "eye.slash")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()

            Button {
                confirmEraseMaskCell(obj.id)
            } label: {
                Label("Erase", systemImage: "trash")
                    .foregroundStyle(Darkroom.clipRed)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Permanently erase Cell #\(obj.id) from mask")
        }

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                info
                Spacer(minLength: 4)
                actions
            }
            VStack(alignment: .leading, spacing: 5) {
                info
                actions
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(WorkbenchPalette.emerald.opacity(0.08))
    }

    private func hiddenObjectsPane(hiddenIDs: [UInt32]) -> some View {
        Group {
            if hiddenIDs.isEmpty {
                VStack(spacing: 8) {
                    Text("No hidden objects in the active mask layer.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Hide an object from the table or canvas to exclude it non-destructively from overlays, stats, and exports.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 0) {
                    HStack {
                        Text(verbatim: "\(hiddenIDs.count) hidden object\(hiddenIDs.count == 1 ? "" : "s") excluded from overlay, stats, and exports")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        Button("Restore All") {
                            model.unhideAllMaskCells()
                            curationFilter = .active
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    Divider().overlay(Darkroom.hairline)
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(hiddenIDs, id: \.self) { cid in
                                HStack(spacing: 8) {
                                    Text(verbatim: "Cell #\(cid)")
                                        .font(Darkroom.mono)
                                        .foregroundStyle(Darkroom.text)
                                    if model.isMaskCellFlagged(cid) {
                                        Image(systemName: "flag.fill")
                                            .font(.system(size: 10))
                                            .foregroundStyle(Darkroom.amber)
                                    }
                                    Spacer()
                                    Button("Restore") { model.toggleExcludeMaskCell(cid) }
                                        .buttonStyle(DarkroomButtonStyle(compact: true))
                                    Button {
                                        confirmEraseMaskCell(cid)
                                    } label: {
                                        Image(systemName: "trash").foregroundStyle(Darkroom.clipRed)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    .help("Permanently erase Cell #\(cid) from mask")
                                }
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.card))
                            }
                        }
                        .padding(10)
                    }
                }
            }
        }
    }

    private func objectTableHeader(chLabels: [String], hasROI: Bool, hasSpots: Bool) -> some View {
        HStack(spacing: 8) {
            Text("QC").frame(width: 44, alignment: .leading)
            Text("Object").frame(width: 64, alignment: .leading)
            if hasROI { Text("ROI").frame(width: 82, alignment: .leading) }
            Text("Area").frame(width: 74, alignment: .trailing)
            Text("Circ").frame(width: 44, alignment: .trailing)
            if hasSpots { Text("Spots").frame(width: 48, alignment: .trailing) }
            ForEach(Array(chLabels.enumerated()), id: \.offset) { idx, lbl in
                HStack(spacing: 3) {
                    if let ch = model.bundle?.channels, ch.indices.contains(idx) {
                        Circle().fill(ch[idx].display.tint.color).frame(width: 6, height: 6)
                    }
                    Text(verbatim: lbl).lineLimit(1)
                }
                .frame(width: 80, alignment: .trailing)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Darkroom.sidebar)
        .overlay(alignment: .bottom) { Divider().overlay(Darkroom.hairline) }
    }

    private func objectRow(_ obj: MaskObjectStat, hasROI: Bool, hasSpots: Bool) -> some View {
        let isSel = (selectedObjectID == obj.id) || (model.selectedCellID.map(UInt32.init) == obj.id)
        let areaStr = obj.areaUm2.map { String(format: "%.1f µm²", $0) } ?? "\(obj.areaPx) px"
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                Button { model.toggleFlagMaskCell(obj.id) } label: {
                    Image(systemName: obj.isFlagged ? "flag.fill" : "flag")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(obj.isFlagged ? Darkroom.amber : Darkroom.secondary)
                }
                .buttonStyle(.plain)
                .help(obj.isFlagged ? "Unflag Object #\(obj.id)" : "Flag Object #\(obj.id)")

                Button { model.toggleExcludeMaskCell(obj.id) } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                }
                .buttonStyle(.plain)
                .help("Hide & exclude Object #\(obj.id) from overlay, stats, and exports")
            }
            .frame(width: 44, alignment: .leading)

            Text(verbatim: "#\(obj.id)")
                .foregroundStyle(isSel ? WorkbenchPalette.emerald : (obj.isFlagged ? Darkroom.amber : Darkroom.text))
                .fontWeight(isSel || obj.isFlagged ? .bold : .medium)
                .frame(width: 64, alignment: .leading)
            if hasROI {
                Text(verbatim: obj.roiName ?? "—")
                    .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                    .lineLimit(1)
                    .frame(width: 82, alignment: .leading)
            }
            Text(verbatim: areaStr).frame(width: 74, alignment: .trailing)
            Text(verbatim: String(format: "%.2f", obj.circularity)).frame(width: 44, alignment: .trailing)
            if hasSpots {
                Text(verbatim: obj.spotCount.map(String.init) ?? "0")
                    .foregroundStyle((obj.spotCount ?? 0) > 0 ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.tertiary)
                    .frame(width: 48, alignment: .trailing)
            }
            ForEach(obj.channels) { ch in
                Text(verbatim: String(format: "%.1f", ch.mean))
                    .foregroundStyle(Darkroom.text)
                    .frame(width: 80, alignment: .trailing)
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 11, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(isSel ? Color.white.opacity(0.08) : (obj.isFlagged ? Darkroom.amber.opacity(0.06) : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture {
            selectedObjectID = obj.id
            model.zoomToMaskObject(obj)
        }
        .contextMenu {
            Button("Zoom to Object #\(obj.id)") { selectedObjectID = obj.id; model.zoomToMaskObject(obj) }
            Button(obj.isFlagged ? "Unflag Object #\(obj.id)" : "Flag Object #\(obj.id)") { model.toggleFlagMaskCell(obj.id) }
            Button("Hide / Exclude Object #\(obj.id)") { model.toggleExcludeMaskCell(obj.id) }
            Divider()
            Button("Open Object #\(obj.id) in New Window") {
                model.openCropInNewWindow(obj.bbox.insetBy(dx: -24, dy: -24), title: "Cell-\(obj.id)")
            }
            if model.canOpenZOrtho {
                Button("3D Orthogonal Z-View of Object #\(obj.id)") {
                    model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Object #\(obj.id)")
                }
            }
            Button("Promote Object #\(obj.id) → Contour ROI") { model.promoteMaskCellToROI(cellID: obj.id) }
            Button("Copy Cropped PNG") { model.copyCroppedImageToClipboard(obj.bbox.insetBy(dx: -20, dy: -20), title: "Obj-\(obj.id)") }
            Divider()
            Button("Erase Object #\(obj.id) from Mask…", role: .destructive) { confirmEraseMaskCell(obj.id) }
        }
    }
}
