import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Masks Manager (⇧⌘M)
//
// Calm, zero-redundancy workbench for multi-layer segmentation masks (DIPS, Cellpose / SAM, Threshold,
// Imported *_mask.tif, and Spatial masks) with direct per-object quantification and 2-way canvas curation.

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
    @ViewState private var curationFilter: MaskCurationFilter = .active
    @ViewState private var selectedObjectID: UInt32?
    @ViewState private var selectedHiddenID: UInt32?
    @ViewState private var tableSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "id", direction: .ascending)
    @ViewState private var hiddenSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "id", direction: .ascending)
    @ViewState private var showSummaryTable = false
    @ViewState private var additionalLayerStatsCache: [MaskStatsSummary] = []
    @ViewState private var additionalLayerStatsKey: String = ""
    @ViewState private var additionalLayerStatsToken: Int = 0
    @ViewState private var multiLayerSummaryTask: Task<Void, Never>?

    private var multiLayerSummaryKey: String {
        let activeID = model.activeMaskLayer?.id
        let others = model.maskLayers.filter { $0.id != activeID && $0.isVisible }
        let sig = others.map {
            "\($0.id.uuidString):\($0.name):\($0.objectCount):\($0.excludedCellIDs.count):\($0.flaggedCellIDs.count)"
        }.joined(separator: "|")
        return "\(model.sharedSummaryConfig.grouping.rawValue)|\(model.maskStatsScope.rawValue)|\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(model.maskLayerVersionToken)|\(sig)"
    }

    private var isLabelMask: Bool {
        model.bundle?.isLabelMask == true
    }

    private var modelSelectedCellID32: UInt32? {
        model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init)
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
            selectedObjectID = modelSelectedCellID32
            if model.lastMaskStats == nil && !model.maskLayers.isEmpty && !model.isExtractingMaskStats {
                model.extractActiveMaskStats()
            }
            refreshMultiLayerSummaryIfNeeded()
        }
        .onDisappear {
            multiLayerSummaryTask?.cancel()
            multiLayerSummaryTask = nil
        }
        .onChange(of: modelSelectedCellID32) { _, newID in
            selectedObjectID = newID
        }
        .onChange(of: model.activeMaskLayerID) { _, _ in
            selectedObjectID = nil
            selectedHiddenID = nil
            model.setSelectedCell(id32: nil)
            refreshMultiLayerSummaryIfNeeded()
        }
        .onChange(of: model.imagePixelGeneration) { _, _ in
            selectedObjectID = modelSelectedCellID32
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
        .onChange(of: multiLayerSummaryKey) { _, _ in
            refreshMultiLayerSummaryIfNeeded()
        }
    }

    private func refreshMultiLayerSummaryIfNeeded() {
        multiLayerSummaryTask?.cancel()
        guard model.sharedSummaryConfig.grouping == .byMaskLayer,
              model.maskLayers.count > 1,
              let b = model.bundle,
              !model.isDepthColorProjectionActive else {
            return
        }
        let activeID = model.activeMaskLayer?.id
        let otherLayers = model.maskLayers.filter { $0.id != activeID && $0.isVisible }
        let key = multiLayerSummaryKey
        guard !otherLayers.isEmpty else {
            additionalLayerStatsCache = []
            additionalLayerStatsKey = key
            return
        }
        if key == additionalLayerStatsKey && !additionalLayerStatsCache.isEmpty {
            return
        }

        let resolved = model.resolveROIsForScope(model.maskStatsScope)
        let rawFlag = model.showRaw
        let spots = model.effectiveSpotiflow != nil ? model.filteredSpotiflowSpots(ignoringImageSync: true) : nil
        additionalLayerStatsToken &+= 1
        let token = additionalLayerStatsToken

        multiLayerSummaryTask = Task {
            let summaries = await Task.detached(priority: .userInitiated) { () -> [MaskStatsSummary] in
                otherLayers.map { layer in
                    MaskStatsEngine.extract(
                        maskPlane: layer.plane,
                        layerName: layer.name,
                        bundle: b,
                        showRaw: rawFlag,
                        scopeROIs: resolved.rois,
                        scopeLabel: resolved.label,
                        spots: spots,
                        excludedIDs: layer.excludedCellIDs,
                        flaggedIDs: layer.flaggedCellIDs
                    )
                }
            }.value
            await MainActor.run {
                guard token == additionalLayerStatsToken, !Task.isCancelled else { return }
                additionalLayerStatsCache = summaries
                additionalLayerStatsKey = key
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

            if !model.maskLayers.isEmpty {
                Button {
                    model.openSpatialCompartments()
                } label: {
                    Label(compact ? "Comp." : "Compartments…", systemImage: "circle.lefthalf.filled.righthalf.striped.horizontal")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Configure spatial mask compartments (Inside A, Cytoplasm A−B, Overlap A∩B, Rim)")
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
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Run Cellpose / SAM, create a mask from Threshold, or import a *_mask.tif.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 18)
                    if !isLabelMask && model.bundle != nil {
                        VStack(spacing: 6) {
                            Button {
                                model.openCellposeForActiveRegion(restrictToROI: false)
                            } label: {
                                Label("Segment (Cellpose / SAM)…", systemImage: "brain.head.profile")
                                    .frame(maxWidth: 204)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))

                            Button {
                                model.analysisStudioTab = .threshold
                                model.openAnalysisStudio()
                            } label: {
                                Label("Create from Threshold…", systemImage: "waveform.path.ecg")
                                    .frame(maxWidth: 204)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            Button {
                                model.presentImportMaskLayerPanel()
                            } label: {
                                Label("Import *_mask.tif…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: 204)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                        .padding(.top, 2)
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
                        Text(verbatim: "ACTIVE: \(active.name)")
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .tracking(0.3)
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
            guard !isActive || model.lastMaskStats == nil else { return }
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
        return stats.objects.filter { obj in
            if curationFilter == .flagged && !obj.isFlagged { return false }
            guard !q.isEmpty else { return true }
            return "\(obj.id)".contains(q)
                || "#\(obj.id)".contains(q)
                || (obj.roiName?.lowercased().contains(q) == true)
        }
    }

    private func filteredHiddenIDs(_ hiddenIDs: [UInt32]) -> [UInt32] {
        let q = objectFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return hiddenIDs }
        return hiddenIDs.filter { cid in
            "\(cid)".contains(q) || "#\(cid)".contains(q)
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
            if selectedObjectID == cellID {
                selectedObjectID = nil
                model.setSelectedCell(id32: nil)
            }
            if selectedHiddenID == cellID {
                selectedHiddenID = nil
            }
            model.eraseMaskCellPermanently(cellID)
        }
    }

    private func channelAccentColor(at idx: Int) -> Color? {
        guard let channels = model.bundle?.channels, channels.indices.contains(idx) else { return nil }
        return channels[idx].display.tint.color
    }

    private func buildObjectTableModel(
        objects: [MaskObjectStat],
        chLabels: [String]
    ) -> (
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        objectByRowID: [String: MaskObjectStat]
    ) {
        let hasROI = objects.contains { $0.roiName != nil }
        let hasSpots = objects.contains { $0.spotCount != nil || $0.channels.contains { $0.spotCount != nil } }
        let hasCalibratedArea = objects.contains { $0.areaUm2 != nil }

        var columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "ID", width: .fixed(64), alignment: .leading),
        ]
        if hasROI {
            columns.append(ScientificTableColumn(
                id: "roi",
                title: "ROI",
                width: .flexible(min: 80, ideal: 102, max: 160),
                alignment: .leading
            ))
        }
        columns.append(ScientificTableColumn(
            id: "area",
            title: hasCalibratedArea ? "Area (µm²)" : "Area (px)",
            width: .fixed(80),
            alignment: .trailing
        ))
        columns.append(ScientificTableColumn(
            id: "perim",
            title: "Perim (px)",
            width: .fixed(72),
            alignment: .trailing
        ))
        columns.append(ScientificTableColumn(
            id: "circ",
            title: "Circ",
            width: .fixed(50),
            alignment: .trailing
        ))
        if hasSpots {
            columns.append(ScientificTableColumn(
                id: "totalSpots",
                title: "Total Spots",
                width: .fixed(74),
                alignment: .trailing
            ))
        }
        for (idx, lbl) in chLabels.enumerated() {
            let accent = channelAccentColor(at: idx)
            columns.append(ScientificTableColumn(
                id: "chMean_\(idx)",
                title: "\(lbl) Mean",
                width: .fixed(88),
                alignment: .trailing,
                accentColor: accent,
                help: "Mean 16-bit intensity in \(lbl)"
            ))
            if hasSpots {
                columns.append(ScientificTableColumn(
                    id: "chSpots_\(idx)",
                    title: "\(lbl) Spots",
                    width: .fixed(82),
                    alignment: .trailing,
                    accentColor: accent,
                    help: "Per-channel spots inside object for \(lbl)"
                ))
            }
        }
        columns.append(ScientificTableColumn(
            id: "status",
            title: "Status",
            width: .fixed(72),
            alignment: .center
        ))

        let activeSelID = selectedObjectID ?? modelSelectedCellID32
        var rows: [ScientificTableRow] = []
        rows.reserveCapacity(objects.count)
        var objectByRowID: [String: MaskObjectStat] = [:]
        objectByRowID.reserveCapacity(objects.count)

        for obj in objects {
            let rowID = "\(obj.id)"
            let isSel = activeSelID == obj.id
            let areaText: String = {
                if hasCalibratedArea {
                    if let a = obj.areaUm2 { return String(format: "%.1f", a) }
                    return "\(obj.areaPx) px"
                }
                return Fmt.grouped(obj.areaPx)
            }()
            let areaSort = obj.areaUm2 ?? Double(obj.areaPx)

            var cells: [String: ScientificCellContent] = [
                "id": ScientificCellContent(
                    "#\(obj.id)",
                    textColor: isSel ? WorkbenchPalette.emerald : (obj.isFlagged ? Darkroom.amber : Darkroom.text),
                    isMonospaced: true,
                    isBold: isSel || obj.isFlagged,
                    sortNumber: Double(obj.id)
                ),
                "area": ScientificCellContent(
                    areaText,
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: areaSort
                ),
                "perim": ScientificCellContent(
                    String(format: "%.1f", obj.perimeterPx),
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: obj.perimeterPx
                ),
                "circ": ScientificCellContent(
                    String(format: "%.2f", obj.circularity),
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: obj.circularity
                ),
                "status": obj.isFlagged
                    ? ScientificCellContent(
                        "",
                        badge: ScientificCellBadge("Flagged", color: Darkroom.amber),
                        sortNumber: 1,
                        sortText: "Flagged"
                    )
                    : ScientificCellContent(
                        "Active",
                        textColor: Darkroom.tertiary,
                        sortNumber: 0,
                        sortText: "Active"
                    ),
            ]
            if hasROI {
                cells["roi"] = ScientificCellContent(
                    obj.roiName ?? "—",
                    textColor: obj.roiName != nil ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.tertiary
                )
            }
            if hasSpots {
                let sc = obj.spotCount ?? 0
                cells["totalSpots"] = ScientificCellContent(
                    obj.spotCount.map(String.init) ?? "0",
                    textColor: sc > 0 ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.tertiary,
                    isMonospaced: true,
                    sortNumber: Double(sc)
                )
            }
            for (idx, _) in chLabels.enumerated() {
                if idx < obj.channels.count {
                    let ch = obj.channels[idx]
                    cells["chMean_\(idx)"] = ScientificCellContent(
                        String(format: "%.1f", ch.mean),
                        textColor: Darkroom.text,
                        isMonospaced: true,
                        sortNumber: ch.mean
                    )
                    if hasSpots {
                        let chSc = ch.spotCount ?? 0
                        cells["chSpots_\(idx)"] = ScientificCellContent(
                            ch.spotCount.map(String.init) ?? "0",
                            textColor: chSc > 0 ? Color(red: 0.14, green: 0.92, blue: 1.0) : Darkroom.tertiary,
                            isMonospaced: true,
                            sortNumber: Double(chSc)
                        )
                    }
                } else {
                    cells["chMean_\(idx)"] = .dash
                    if hasSpots { cells["chSpots_\(idx)"] = .dash }
                }
            }

            objectByRowID[rowID] = obj
            rows.append(ScientificTableRow(
                id: rowID,
                cells: cells,
                isFlagged: obj.isFlagged,
                rowTint: obj.isFlagged ? Darkroom.amber.opacity(0.05) : nil
            ))
        }
        return (columns, rows, objectByRowID)
    }

    private func buildHiddenTableModel(
        hiddenIDs: [UInt32],
        layerName: String
    ) -> (columns: [ScientificTableColumn], rows: [ScientificTableRow]) {
        let columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "Object_ID", width: .fixed(84), alignment: .leading),
            ScientificTableColumn(id: "layer", title: "Mask_Layer", width: .flexible(min: 120, ideal: 180, max: 280), alignment: .leading),
            ScientificTableColumn(id: "status", title: "Status", width: .fixed(84), alignment: .center),
            ScientificTableColumn(id: "flagged", title: "Flagged", width: .fixed(76), alignment: .center),
        ]
        let rows: [ScientificTableRow] = hiddenIDs.map { cid in
            let isFlagged = model.isMaskCellFlagged(cid)
            return ScientificTableRow(
                id: "\(cid)",
                cells: [
                    "id": ScientificCellContent("\(cid)", textColor: Darkroom.text, isMonospaced: true, isBold: true, sortNumber: Double(cid)),
                    "layer": ScientificCellContent(layerName, textColor: Darkroom.secondary),
                    "status": ScientificCellContent("Hidden", textColor: Darkroom.secondary, sortText: "Hidden"),
                    "flagged": isFlagged
                        ? ScientificCellContent("Yes", textColor: Darkroom.amber, sortNumber: 1, sortText: "Yes")
                        : ScientificCellContent("No", textColor: Darkroom.tertiary, sortNumber: 0, sortText: "No"),
                ],
                isFlagged: isFlagged,
                isDimmed: true
            )
        }
        return (columns, rows)
    }

    private func buildFilteredMaskStatsSummary(from stats: MaskStatsSummary, objects: [MaskObjectStat]) -> MaskStatsSummary {
        guard objects.count != stats.objects.count else { return stats }
        let totalPx = objects.reduce(0) { $0 + $1.areaPx }
        let umAreas = objects.compactMap(\.areaUm2)
        let totalUm2: Double? = (!objects.isEmpty && umAreas.count == objects.count) ? umAreas.reduce(0, +) : nil
        return MaskStatsSummary(
            layerName: stats.layerName,
            scopeLabel: stats.scopeLabel,
            objectCount: objects.count,
            totalAreaPx: totalPx,
            totalAreaUm2: totalUm2,
            objects: objects,
            channelLabels: stats.channelLabels,
            elapsedMs: stats.elapsedMs
        )
    }

    private var objectStatsPane: some View {
        let stats = model.lastMaskStats
        let objects = filteredObjects
        let chLabels = stats?.channelLabels ?? (model.bundle?.channels.map(\.label) ?? [])
        let flaggedCount = model.activeMaskFlaggedCount
        let allHiddenIDs = (model.activeMaskLayer?.excludedCellIDs ?? []).sorted()
        let visibleHiddenIDs = filteredHiddenIDs(allHiddenIDs)
        let activeLayerName = model.activeMaskLayer?.name ?? stats?.layerName ?? "Primary Mask"

        let objectTable = buildObjectTableModel(objects: objects, chLabels: chLabels)
        let sortedObjectRows = ScientificDataTableSorter.sort(objectTable.rows, by: tableSortSpec)
        let sortedObjects = sortedObjectRows.compactMap { objectTable.objectByRowID[$0.id] }

        let hiddenTable = buildHiddenTableModel(hiddenIDs: visibleHiddenIDs, layerName: activeLayerName)
        let sortedHiddenRows = ScientificDataTableSorter.sort(hiddenTable.rows, by: hiddenSortSpec)

        let effectiveSelectedID32 = selectedObjectID ?? modelSelectedCellID32
        let selectedObject: MaskObjectStat? = {
            guard curationFilter != .hidden, let sid = effectiveSelectedID32 else { return nil }
            return stats?.objects.first(where: { $0.id == sid })
        }()

        // Fix [P2 1.5]: Honest fallback indicator when ROI-scoped with 0 visible ROIs
        let roiScopeFallbackText: String? = {
            guard model.maskStatsScope != .fullImage else { return nil }
            let visibleROIs = model.managedROIs.filter(\.isVisible)
            let resolved = model.resolveROIsForScope(model.maskStatsScope)
            if resolved.rois.isEmpty {
                return "No visible ROIs — showing Full Image"
            }
            if model.maskStatsScope != .activeRegion && visibleROIs.isEmpty {
                return "No visible ROIs — showing \(resolved.label)"
            }
            return nil
        }()

        let availableSummaryGroupings: [SummaryGrouping] = {
            var list: [SummaryGrouping] = [.overall, .byChannel, .byROI, .byFlagStatus, .byMaskLayer]
            if model.bundle?.cellTable != nil {
                list.append(.bySignalProfile)
            }
            return list
        }()

        let extraSummaries: [MaskStatsSummary] = (model.sharedSummaryConfig.grouping == .byMaskLayer && additionalLayerStatsKey == multiLayerSummaryKey)
            ? additionalLayerStatsCache
            : []
        let summaryResult: SummaryTableResult? = stats.map { s in
            let filteredSummary = buildFilteredMaskStatsSummary(from: s, objects: sortedObjects)
            return SummaryTableEngine.summarizeMaskObjects(
                filteredSummary,
                additionalLayers: extraSummaries,
                cellTable: model.bundle?.cellTable,
                config: model.sharedSummaryConfig
            )
        }
        let stem = model.bundle?.title ?? "Fieldglass"
        let isHiddenTab = (curationFilter == .hidden)
        let canExportCurrentTab = isHiddenTab ? !sortedHiddenRows.isEmpty : !sortedObjects.isEmpty

        return VStack(spacing: 0) {
            // Row 1: Adaptive header with Objects count, curation shortcuts, refresh & filtered export
            let titleAndBadge = HStack(spacing: 6) {
                Text("Objects")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .fixedSize()
                if isHiddenTab {
                    Text(verbatim: "\(Fmt.grouped(visibleHiddenIDs.count))/\(Fmt.grouped(allHiddenIDs.count)) hidden")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6.5).padding(.vertical, 2)
                        .foregroundStyle(Darkroom.amber)
                        .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                        .lineLimit(1)
                        .fixedSize()
                } else if let s = stats {
                    let countText = (objects.count < s.objectCount)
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

                if !allHiddenIDs.isEmpty {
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
                    if isHiddenTab {
                        let tsv = ScientificDataTableExporter.format(
                            columns: hiddenTable.columns,
                            rows: sortedHiddenRows,
                            delimiter: "\t"
                        )
                        ScientificDataTableExporter.copyToPasteboard(tsv)
                        model.flashStatus("Copied \(Fmt.grouped(sortedHiddenRows.count)) hidden object\(sortedHiddenRows.count == 1 ? "" : "s") (TSV)")
                    } else {
                        model.copyMaskStatsTSV(objects: sortedObjects)
                    }
                } label: {
                    Label(isHiddenTab ? "Copy Hidden TSV" : "Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(!canExportCurrentTab)
                .help(isHiddenTab
                      ? "Copy visible hidden/excluded objects as tab-separated values"
                      : "Copy visible filtered & sorted table rows as tab-separated values")

                Button {
                    if isHiddenTab {
                        let csv = ScientificDataTableExporter.format(
                            columns: hiddenTable.columns,
                            rows: sortedHiddenRows,
                            delimiter: ","
                        )
                        let safeLayer = activeLayerName.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
                        ScientificDataTableExporter.presentSavePanel(
                            text: csv,
                            suggestedFilename: "\(stem)_\(safeLayer)_hidden_objects.csv",
                            title: "Export Hidden Mask Objects (CSV)",
                            contentType: .commaSeparatedText,
                            directoryURL: model.bundle?.sourceDirectory,
                            onSaved: { url in
                                model.flashStatus("Exported \(Fmt.grouped(sortedHiddenRows.count)) hidden objects to \(url.lastPathComponent)")
                            },
                            onError: { err in
                                model.errorMessage = "CSV export failed: \(err)"
                            }
                        )
                    } else {
                        model.exportMaskStatsCSV(objects: sortedObjects)
                    }
                } label: {
                    Label(isHiddenTab ? "Hidden CSV…" : "CSV…", systemImage: "tablecells")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .disabled(!canExportCurrentTab)
                .help(isHiddenTab
                      ? "Export visible hidden/excluded objects as CSV"
                      : "Export visible filtered & sorted table rows as CSV")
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

            // Row 2: Adaptive Curation Filter Pills + Scope + Search
            let curationPills = HStack(spacing: 3) {
                Button("Active") { curationFilter = .active }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .active))
                Button("Flagged\(flaggedCount > 0 ? " (\(flaggedCount))" : "")") { curationFilter = .flagged }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .flagged))
                Button("Hidden\(allHiddenIDs.isEmpty ? "" : " (\(allHiddenIDs.count))")") { curationFilter = .hidden }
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

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    curationPills
                    scopePicker
                    if let fallback = roiScopeFallbackText {
                        scopeFallbackPill(fallback)
                    }
                    Spacer(minLength: 4)
                    searchBox.frame(minWidth: 120, maxWidth: 220)
                }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        curationPills
                        Spacer(minLength: 4)
                        scopePicker
                    }
                    if let fallback = roiScopeFallbackText {
                        scopeFallbackPill(fallback)
                    }
                    searchBox.frame(minWidth: 0, maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.35))

            if model.isDepthColorProjectionActive {
                Divider().overlay(Darkroom.hairline)
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.amber)
                    Text("Depth-Color Z-projection is visual-only — switch to Max Intensity (MIP) to extract fluorescence stats.")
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

            // Live Summary Bar for active / flagged objects
            if !isHiddenTab, let summaryResult, !sortedObjects.isEmpty {
                Divider().overlay(Darkroom.hairline)
                ScientificSummaryBar(
                    summary: summaryResult,
                    config: Binding(
                        get: { model.sharedSummaryConfig },
                        set: { model.sharedSummaryConfig = $0 }
                    ),
                    availableGroupings: availableSummaryGroupings,
                    availableChannels: chLabels,
                    showCategoryToggles: true,
                    showSummaryTable: $showSummaryTable,
                    suggestedCSVFilename: "\(stem)_mask_summary.csv",
                    exportDirectoryURL: model.bundle?.sourceDirectory,
                    onFeedback: { model.flashStatus($0) }
                )
            }

            // 2-Way Synced Selected-Object Action Strip
            if let sel = selectedObject, !showSummaryTable {
                Divider().overlay(Darkroom.hairline)
                selectedObjectActionStrip(sel)
            }

            Divider().overlay(Darkroom.hairline)

            if isHiddenTab {
                hiddenObjectsPane(
                    allHiddenCount: allHiddenIDs.count,
                    hiddenColumns: hiddenTable.columns,
                    hiddenRows: hiddenTable.rows
                )
            } else if showSummaryTable, let summaryResult, !sortedObjects.isEmpty {
                ScientificSummaryTableView(result: summaryResult)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScientificDataTable(
                    columns: objectTable.columns,
                    rows: objectTable.rows,
                    sortSpec: $tableSortSpec,
                    selectedRowID: effectiveSelectedID32.map { "\($0)" },
                    onSelectRow: { row in
                        if let obj = objectTable.objectByRowID[row.id] {
                            selectedObjectID = obj.id
                            model.setSelectedCell(id32: obj.id)
                            if !model.showMasks { model.showMasks = true }
                            model.requestRedraw()
                        }
                    },
                    onDoubleClickRow: { row in
                        if let obj = objectTable.objectByRowID[row.id] {
                            selectedObjectID = obj.id
                            model.zoomToMaskObject(obj)
                        }
                    },
                    emptyTitle: model.maskLayers.isEmpty
                        ? "No segmentation masks loaded"
                        : (stats == nil ? "Measuring objects…" : "No objects match the current scope or filter"),
                    emptySubtitle: model.maskLayers.isEmpty
                        ? "Segment or import a mask layer on the left to inspect per-object area, circularity, and channel intensities."
                        : (stats == nil
                           ? "Select a mask layer or click refresh to measure segmented objects."
                           : "Clear the search filter or broaden your scope to see objects."),
                    rowContextMenu: { row in
                        if let obj = objectTable.objectByRowID[row.id] {
                            Button("Zoom to Object #\(obj.id)") {
                                selectedObjectID = obj.id
                                model.zoomToMaskObject(obj)
                            }
                            Button(obj.isFlagged ? "Unflag Object #\(obj.id)" : "Flag Object #\(obj.id)") {
                                model.toggleFlagMaskCell(obj.id)
                            }
                            Button("Hide / Exclude Object #\(obj.id)") {
                                model.toggleExcludeMaskCell(obj.id)
                            }
                            Divider()
                            Button("Open Object #\(obj.id) in New Window") {
                                model.openCropInNewWindow(obj.bbox.insetBy(dx: -24, dy: -24), title: "Cell-\(obj.id)")
                            }
                            if model.canOpenZOrtho {
                                Button("3D Orthogonal Z-View of Object #\(obj.id)") {
                                    model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Object #\(obj.id)")
                                }
                            }
                            Button("Promote Object #\(obj.id) → Contour ROI") {
                                model.promoteMaskCellToROI(cellID: obj.id)
                            }
                            Button("Copy Cropped PNG") {
                                model.copyCroppedImageToClipboard(obj.bbox.insetBy(dx: -20, dy: -20), title: "Obj-\(obj.id)")
                            }
                            Divider()
                            Button("Erase Object #\(obj.id) from Mask…", role: .destructive) {
                                confirmEraseMaskCell(obj.id)
                            }
                        }
                    }
                )
            }
        }
    }

    private func scopeFallbackPill(_ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.amber)
            Text(verbatim: text)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Darkroom.amber)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(Darkroom.amber.opacity(0.12)))
        .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.28)))
        .fixedSize()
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
                model.zoomToMaskObject(obj)
            } label: {
                Label("Zoom", systemImage: "scope")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()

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

            Button {
                selectedObjectID = nil
                model.setSelectedCell(id32: nil)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9.5, weight: .semibold))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Clear object selection")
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

    private func hiddenObjectsPane(
        allHiddenCount: Int,
        hiddenColumns: [ScientificTableColumn],
        hiddenRows: [ScientificTableRow]
    ) -> some View {
        VStack(spacing: 0) {
            if allHiddenCount > 0 {
                HStack(spacing: 8) {
                    Text(verbatim: "\(allHiddenCount) hidden object\(allHiddenCount == 1 ? "" : "s") excluded from overlay, stats, and exports")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let selHidden = selectedHiddenID {
                        Button("Restore #\(selHidden)") {
                            selectedHiddenID = nil
                            model.toggleExcludeMaskCell(selHidden)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        Button {
                            confirmEraseMaskCell(selHidden)
                        } label: {
                            Label("Erase #\(selHidden)", systemImage: "trash")
                                .foregroundStyle(Darkroom.clipRed)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                    }
                    Button("Restore All") {
                        selectedHiddenID = nil
                        model.unhideAllMaskCells()
                        curationFilter = .active
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Darkroom.sidebar.opacity(0.45))
                Divider().overlay(Darkroom.hairline)
            }

            ScientificDataTable(
                columns: hiddenColumns,
                rows: hiddenRows,
                sortSpec: $hiddenSortSpec,
                selectedRowID: selectedHiddenID.map { "\($0)" },
                onSelectRow: { row in
                    selectedHiddenID = UInt32(row.id)
                },
                onDoubleClickRow: { row in
                    if let cid = UInt32(row.id) {
                        selectedHiddenID = nil
                        model.toggleExcludeMaskCell(cid)
                    }
                },
                emptyTitle: allHiddenCount == 0
                    ? "No hidden objects in the active mask layer"
                    : "No hidden objects match the search filter",
                emptySubtitle: allHiddenCount == 0
                    ? "Hide an object from the table or canvas to exclude it non-destructively from overlays, stats, and exports."
                    : "Clear the search box to view all \(allHiddenCount) hidden objects.",
                rowContextMenu: { row in
                    if let cid = UInt32(row.id) {
                        Button("Restore Cell #\(cid)") {
                            if selectedHiddenID == cid { selectedHiddenID = nil }
                            model.toggleExcludeMaskCell(cid)
                        }
                        Button(model.isMaskCellFlagged(cid) ? "Unflag Cell #\(cid)" : "Flag Cell #\(cid)") {
                            model.toggleFlagMaskCell(cid)
                        }
                        Divider()
                        Button("Erase Cell #\(cid) from Mask…", role: .destructive) {
                            confirmEraseMaskCell(cid)
                        }
                    }
                }
            )
        }
    }
}
