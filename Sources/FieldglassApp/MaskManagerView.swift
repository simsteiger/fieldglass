import AppKit
import SwiftUI
import FieldglassCore

// MARK: - Native Floating Masks & Cellpose Manager (⇧⌘M)
//
// Parallel to ROI Manager, dedicated to multi-layer segmentation masks (DIPS Nuclei, CellposeSAM, Cellpose v3,
// Threshold Objects, Imported *_mask.tif) and direct O(W*H) per-object multi-channel quantification — ZERO ROI bloat!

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
    @ViewState private var objectFilterText = ""
    @ViewState private var sortKey: MaskObjectSortKey = .id
    @ViewState private var curationFilter: MaskCurationFilter = .active
    @ViewState private var selectedObjectID: UInt32?

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(Darkroom.hairline)
            HStack(spacing: 0) {
                layersPane
                    .frame(width: 344)
                Divider().overlay(Darkroom.hairline)
                objectStatsPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Darkroom.canvas)
        .onAppear {
            model.syncMaskLayersFromBundle()
            if model.lastMaskStats == nil && !model.maskLayers.isEmpty && !model.isExtractingMaskStats {
                model.extractActiveMaskStats()
            }
        }
        .onChange(of: model.showRaw) {
            if !model.maskLayers.isEmpty && !model.isExtractingMaskStats {
                model.extractActiveMaskStats()
            }
        }
    }

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.maskManager)
        return HStack(spacing: 7) {
            Image(systemName: "circle.hexagongrid.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text("Masks Manager")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)

            Divider().frame(height: 16).overlay(Darkroom.hairline)

            Button {
                model.openCellposeForActiveRegion(restrictToROI: false, scope: model.managedROIs.isEmpty ? .fullImage : .allManagedROIs)
            } label: {
                Label("Cellpose / SAM…", systemImage: "brain.head.profile")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .help("Run Cellpose / SAM on Full Image or ROIs")

            Button {
                model.presentImportMaskLayerPanel()
            } label: {
                Label("Import Mask…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Import a label mask TIFF (*_mask.tif)")

            Spacer(minLength: 6)

            Button {
                model.presentSaveROIsAndMasksPackagePanel()
            } label: {
                Label("Save All…", systemImage: "externaldrive.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Export RoiSet.zip + all Mask Layers + Stats CSVs together")

            Button {
                ExportDataBridge.presentDataBundleFolderExport(model: model)
            } label: {
                Label("Export Measurements…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.bundle == nil)
            .help("Export measurements folder (mask CSVs, 16-bit mask TIFFs, ROI stats, spots & manifest JSON)")

            Button {
                model.toggleSubwindowFloating(.maskManager)
            } label: {
                Image(systemName: isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
            .help(isPinned ? "Pinned above canvas" : "Pin Masks Manager above canvas")

            Button("Done") { model.closeSubwindow(.maskManager) }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .keyboardShortcut(.cancelAction)
                .help("Close Masks Manager (Esc)")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    // MARK: Left Pane — Multi-Layer Mask Stack & Visualizer Controls

    private var layersPane: some View {
        VStack(spacing: 0) {
            // Mask Visualizer style bar
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Text(verbatim: "MASK LAYERS (\(model.maskLayers.count))")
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
                    .help("Automatically save ROIs & Mask Layers as sidecar files beside the image")

                    Button(model.showMasks ? "Show" : "Hidden") {
                        model.toggleMasks()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMasks))
                    .disabled(model.maskLayers.isEmpty)
                    .help("Toggle segmentation mask overlay on canvas (M)")
                }

                HStack(spacing: 4) {
                    Text("Style").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
                    ForEach([(0, "Outline + Fill"), (1, "Outlines"), (2, "Solid")], id: \.0) { code, label in
                        Button(label) {
                            model.maskRenderStyle = code
                            UserDefaults.standard.set(code, forKey: "FGExportMaskStyle")
                            if !model.showMasks && !model.maskLayers.isEmpty { model.toggleMasks() }
                            model.requestRedraw()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.maskRenderStyle == code))
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 6) {
                    Text("Opacity").font(.system(size: 10.5)).foregroundStyle(Darkroom.tertiary)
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
                        .frame(width: 36, alignment: .trailing)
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
                    Text("No segmentation masks loaded")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Run Cellpose / SAM, threshold in Analysis Studio, or import a *_mask.tif file.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18)
                    Button {
                        model.openCellposeForActiveRegion(restrictToROI: false)
                    } label: {
                        Label("Run Cellpose / SAM…", systemImage: "brain.head.profile")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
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

                // Quick actions on active mask layer
                if let active = model.activeMaskLayer {
                    Divider().overlay(Darkroom.hairline)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: "ACTIVE: \(active.name.uppercased())")
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .tracking(0.5)
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                            Button {
                                model.extractActiveMaskStats()
                            } label: {
                                Label("Extract Stats", systemImage: "tablecells")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))

                            Button {
                                model.saveMaskLayer(active.id)
                            } label: {
                                Label("Save Mask .tif…", systemImage: "square.and.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))

                            Button {
                                model.selectMaskLayer(active.id)
                                model.presentExportPanel()
                            } label: {
                                Label("Export Image…", systemImage: "photo.badge.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Open Export with “\(active.name)” selected")

                            Button {
                                model.runner.cellposeConfig.outputMode = .mergeIntoActive
                                model.openCellposeForActiveRegion(restrictToROI: true)
                            } label: {
                                Label("Merge ROI SAM…", systemImage: "plus.circle")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Run CellposeSAM on a new ROI and merge objects into this layer with unique IDs")

                            Button {
                                model.runner.cellposeConfig.outputMode = .addNewLayer
                                model.openCellposeForActiveRegion(restrictToROI: false)
                            } label: {
                                Label("New SAM Layer…", systemImage: "square.stack.3d.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                    .padding(9)
                    .background(Darkroom.card.opacity(0.65))
                }
            }

            Divider().overlay(Darkroom.hairline)
            Text("Double-click to rename · Click row to focus")
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
                .padding(.horizontal, 10).padding(.vertical, 6)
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
                        let c = Color(red: Double((sw.argb >> 16) & 0xFF) / 255.0,
                                      green: Double((sw.argb >> 8) & 0xFF) / 255.0,
                                      blue: Double(sw.argb & 0xFF) / 255.0)
                        Button {
                            model.setMaskLayerColor(layer.id, argb: sw.argb)
                            colorPickerLayerID = nil
                        } label: {
                            Circle().fill(c).frame(width: 16, height: 16)
                                .overlay(Circle().strokeBorder(layer.colorARGB == sw.argb ? Color.white : Color.white.opacity(0.2), lineWidth: layer.colorARGB == sw.argb ? 2 : 0.8))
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
                            .font(.system(size: 8, weight: .bold, design: .rounded))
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
                HStack(spacing: 6) {
                    Text(verbatim: "\(Fmt.grouped(layer.objectCount)) objects")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                    if let scope = layer.roiScopeLabel {
                        Text(verbatim: "· \(scope)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 4)

            if !isActive && model.activeMaskLayer != nil {
                Button { model.mergeMaskLayerIntoActive(layer.id) } label: {
                    Image(systemName: "square.stack.3d.down.right").font(.system(size: 10))
                }
                .buttonStyle(.plain)
                .foregroundStyle(Darkroom.secondary)
                .help("Merge \(layer.name) into active layer with unique IDs")
            }

            Button { model.saveMaskLayer(layer.id) } label: {
                Image(systemName: "square.and.arrow.down").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.secondary)
            .help("Save \(layer.name) as label TIFF")

            Button { model.toggleMaskLayerVisibility(layer.id) } label: {
                Image(systemName: (layer.isVisible && model.showMasks) ? "eye" : "eye.slash")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle((layer.isVisible && model.showMasks) ? Darkroom.secondary : Darkroom.tertiary)
            .help("Toggle mask visibility")

            Button { model.removeMaskLayer(layer.id) } label: {
                Image(systemName: "trash").font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Darkroom.tertiary)
            .help("Remove mask layer from session")
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(isActive ? Color.white.opacity(0.11) : Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(isActive ? col.opacity(0.75) : Darkroom.hairline))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            model.selectMaskLayer(layer.id)
            model.extractActiveMaskStats()
        }
    }

    // MARK: Right Pane — Direct Mask Object Quantification (Full Image OR Multi-ROI Scoped!)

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

    private var objectStatsPane: some View {
        let stats = model.lastMaskStats
        let objects = filteredObjects
        let chLabels = stats?.channelLabels ?? (model.bundle?.channels.map(\.label) ?? [])
        let hasROI = objects.contains { $0.roiName != nil }
        let hasSpots = objects.contains { $0.spotCount != nil }
        let flaggedCount = model.activeMaskFlaggedCount
        let hiddenIDs = (model.activeMaskLayer?.excludedCellIDs ?? []).sorted()

        return VStack(spacing: 0) {
            // Row 1: Title + count pill + Extract / Copy TSV / CSV
            HStack(spacing: 6) {
                Text("Objects")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)

                if let s = stats {
                    Text(verbatim: "\(Fmt.grouped(s.objectCount)) active · \(String(format: "%.0f ms", s.elapsedMs))")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 6.5).padding(.vertical, 2)
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if flaggedCount > 0 {
                    Button {
                        model.hideFlaggedMaskCells()
                    } label: {
                        Label("Hide Flagged (\(flaggedCount))", systemImage: "eye.slash")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Move all flagged objects into the Hidden/Excluded list")
                }

                if !hiddenIDs.isEmpty {
                    Button {
                        model.bakeCleanMaskLayer()
                    } label: {
                        Label("Clean Layer", systemImage: "sparkles.rectangle.stack")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Create a new mask layer with all hidden objects permanently removed")
                }

                Button {
                    model.extractActiveMaskStats()
                } label: {
                    if model.isExtractingMaskStats {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label("Extract", systemImage: "arrow.clockwise")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(model.maskLayers.isEmpty || model.isExtractingMaskStats)

                Button { model.copyMaskStatsTSV() } label: {
                    Label("Copy TSV", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .disabled(stats?.objects.isEmpty ?? true)

                Button { model.exportMaskStatsCSV() } label: {
                    Label("CSV…", systemImage: "tablecells")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .disabled(stats?.objects.isEmpty ?? true)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar.opacity(0.6))

            // Row 2: Curation Filter Pills + Scope + Search + Sort + Promote
            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    Button("Active") { curationFilter = .active }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .active))
                    Button("Flagged\(flaggedCount > 0 ? " (\(flaggedCount))" : "")") { curationFilter = .flagged }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .flagged))
                    Button("Hidden\(hiddenIDs.isEmpty ? "" : " (\(hiddenIDs.count))")") { curationFilter = .hidden }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: curationFilter == .hidden))
                }

                Picker("", selection: Binding(
                    get: { model.maskStatsScope },
                    set: { model.extractActiveMaskStats(scope: $0) }
                )) {
                    ForEach(ROIRunScope.allCases) { sc in
                        Text(sc.rawValue).tag(sc)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 118)

                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                    TextField("Filter #ID or ROI…", text: $objectFilterText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.text)
                    if !objectFilterText.isEmpty {
                        Button { objectFilterText = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7).padding(.vertical, 3.5)
                .frame(minWidth: 90, maxWidth: 160)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))

                Picker("", selection: $sortKey) {
                    ForEach(MaskObjectSortKey.allCases) { sk in
                        Text(sk.rawValue).tag(sk)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 98)
                .help("Sort mask objects")

                Spacer(minLength: 4)

                if let selID = selectedObjectID, let obj = objects.first(where: { $0.id == selID }) {
                    Button {
                        model.promoteMaskCellToROI(cellID: obj.id)
                    } label: {
                        Label("#\(obj.id) → ROI", systemImage: "selection.pin.in.out")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Trace exact contour of Object #\(obj.id) into ROI Manager")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.35))

            Divider().overlay(Darkroom.hairline)

            if curationFilter == .hidden {
                if hiddenIDs.isEmpty {
                    VStack(spacing: 8) {
                        Text("No hidden objects in the active mask layer.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Darkroom.secondary)
                        Text("Click the Hide button on any object row or cell card to exclude bad segmentations non-destructively.")
                            .font(.system(size: 10.5))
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
                                                .font(.system(size: 9.5))
                                                .foregroundStyle(Darkroom.amber)
                                        }
                                        Spacer()
                                        Button("Restore") { model.toggleExcludeMaskCell(cid) }
                                            .buttonStyle(DarkroomButtonStyle(compact: true))
                                        Button {
                                            model.eraseMaskCellPermanently(cid)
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
            } else if objects.isEmpty {
                VStack(spacing: 8) {
                    Text(stats == nil
                         ? "Click Extract to measure segmented objects across all channels."
                         : "No objects match the current scope or filter.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            ForEach(objects.prefix(500)) { obj in
                                objectRow(obj, hasROI: hasROI, hasSpots: hasSpots)
                                Divider().overlay(Darkroom.hairline.opacity(0.35))
                            }
                            if objects.count > 500 {
                                Text(verbatim: "Showing top 500 of \(Fmt.grouped(objects.count)) objects (Copy TSV / CSV exports all \(Fmt.grouped(objects.count)) rows)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .padding(10)
                            }
                        } header: {
                            objectTableHeader(chLabels: chLabels, hasROI: hasROI, hasSpots: hasSpots)
                        }
                    }
                }
            }
        }
    }

    private func objectTableHeader(chLabels: [String], hasROI: Bool, hasSpots: Bool) -> some View {
        HStack(spacing: 8) {
            Text("QC").frame(width: 56, alignment: .leading)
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
            HStack(spacing: 6) {
                Button { model.toggleFlagMaskCell(obj.id) } label: {
                    Image(systemName: obj.isFlagged ? "flag.fill" : "flag")
                        .font(.system(size: 10))
                        .foregroundStyle(obj.isFlagged ? Darkroom.amber : Darkroom.tertiary)
                }
                .buttonStyle(.plain)
                .help(obj.isFlagged ? "Unflag Object #\(obj.id)" : "Flag Object #\(obj.id)")

                Button { model.toggleExcludeMaskCell(obj.id) } label: {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .buttonStyle(.plain)
                .help("Hide & exclude Object #\(obj.id) from overlay, stats, and exports")

                Button { model.eraseMaskCellPermanently(obj.id) } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .buttonStyle(.plain)
                .help("Erase Object #\(obj.id) from mask")
            }
            .frame(width: 56, alignment: .leading)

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
            Button("Erase Object #\(obj.id) from Mask", role: .destructive) { model.eraseMaskCellPermanently(obj.id) }
        }
    }
}
