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

struct MaskManagerView: View {
    let model: AppModel
    @ViewState private var editingLayerID: UUID?
    @ViewState private var renameDraft = ""
    @ViewState private var colorPickerLayerID: UUID?
    @ViewState private var objectFilterText = ""
    @ViewState private var sortKey: MaskObjectSortKey = .id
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
            if model.lastMaskStats == nil && !model.maskLayers.isEmpty {
                model.extractActiveMaskStats()
            }
        }
        .onChange(of: model.textureGeneration) {
            model.lastMaskStats = nil
        }
        .onChange(of: model.showRaw) {
            model.lastMaskStats = nil
        }
    }

    private var headerBar: some View {
        let isPinned = model.isSubwindowFloating(.maskManager)
        return HStack(spacing: 8) {
            Image(systemName: "circle.hexagongrid.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(WorkbenchPalette.emerald)
            Text("Masks & Cellpose Manager")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Darkroom.text)

            Divider().frame(height: 16).overlay(Darkroom.hairline)

            Button {
                model.openCellposeForActiveRegion(restrictToROI: false, scope: model.managedROIs.isEmpty ? .fullImage : .allManagedROIs)
            } label: {
                Label("Run Cellpose / SAM…", systemImage: "brain.head.profile")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .help("Launch CellposeSAM / Cellpose v3 on Full Image, Active ROI, or All Managed ROIs (MPS/GPU)")

            Button {
                model.presentImportMaskLayerPanel()
            } label: {
                Label("Import Mask…", systemImage: "square.and.arrow.down")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Load any uint16 label mask TIFF (*_mask.tif) as a new layer")

            Spacer(minLength: 6)

            Toggle("Auto-Save", isOn: Binding(
                get: { model.autoSaveROIsAndMasks },
                set: { model.setAutoSaveROIsAndMasks($0) }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Darkroom.secondary)
            .help("Automatically save ROIs & Mask Layers as sidecar files beside the image")

            Button {
                model.presentSaveROIsAndMasksPackagePanel()
            } label: {
                Label("Save ROIs + Masks…", systemImage: "externaldrive.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Export RoiSet.zip + all Mask Layers + Stats CSVs together")

            Button {
                ExportDataBridge.presentDataBundleFolderExport(model: model)
            } label: {
                Label("Data Bundle…", systemImage: "folder.badge.plus")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(model.bundle == nil)
            .help("Export complete Data & Stats bundle folder (Mask CSVs + 16-bit Mask TIFFs + ROI stats + Spots + Manifest JSON)")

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
                HStack {
                    Text(verbatim: "MASK LAYERS (\(model.maskLayers.count))")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .tracking(0.6)
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    Button(model.showMasks ? "Overlay ON" : "Overlay OFF") {
                        model.toggleMasks()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMasks))
                    .disabled(model.maskLayers.isEmpty)
                }

                HStack(spacing: 4) {
                    Text("Style").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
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
                    Text("Opacity").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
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
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 32, alignment: .trailing)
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
                    Text("Run CellposeSAM (Full Image, Active ROI, or All Managed ROIs), create a GPU Threshold mask in Analysis Studio, or import any *_mask.tif.")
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
                                Label("Export Figure…", systemImage: "photo.badge.arrow.down")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Open Export & Crop Studio with “\(active.name)” selected")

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
            Text("Masks render at 60 fps on Metal · Extract Object Stats quantifies 10,000+ objects directly without creating slow canvas ROIs")
                .font(.system(size: 9.5))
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
                        .onSubmit {
                            model.renameMaskLayer(layer.id, to: renameDraft)
                            editingLayerID = nil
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
                    }
                }
                HStack(spacing: 6) {
                    Text(verbatim: "\(Fmt.grouped(layer.objectCount)) objects")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                    if let scope = layer.roiScopeLabel {
                        Text(verbatim: "· \(scope)")
                            .font(.system(size: 9.5, design: .monospaced))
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
            .help("Save \(layer.name) as 16-bit label TIFF")

            Button { model.toggleMaskLayerVisibility(layer.id) } label: {
                Image(systemName: (isActive ? model.showMasks : layer.isVisible) ? "eye" : "eye.slash")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle((isActive ? model.showMasks : layer.isVisible) ? Darkroom.secondary : Darkroom.tertiary)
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
        let base = q.isEmpty ? stats.objects : stats.objects.filter { obj in
            "\(obj.id)".contains(q)
            || (obj.roiName?.lowercased().contains(q) == true)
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

        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                Text("DIRECT MASK OBJECT STATS")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Darkroom.secondary)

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
                .frame(width: 146)

                if let s = stats {
                    Text(verbatim: "\(Fmt.grouped(s.objectCount)) objs · \(String(format: "%.0f ms", s.elapsedMs))")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                }

                Spacer(minLength: 4)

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

            // Filter + Sort bar
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                    TextField("Filter by Object #ID or ROI name…", text: $objectFilterText)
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
                .frame(maxWidth: 230)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.28)))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))

                Text("Sort").font(.system(size: 9.5)).foregroundStyle(Darkroom.tertiary)
                ForEach(MaskObjectSortKey.allCases) { sk in
                    Button(sk.rawValue) { sortKey = sk }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: sortKey == sk))
                }
                Spacer(minLength: 0)
                if let selID = selectedObjectID, let obj = objects.first(where: { $0.id == selID }) {
                    Button {
                        model.promoteMaskCellToROI(cellID: obj.id)
                    } label: {
                        Label("Promote #\(obj.id) → ROI", systemImage: "selection.pin.in.out")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Convert just Object #\(obj.id) into an editable Polygon ROI")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.35))

            Divider().overlay(Darkroom.hairline)

            if objects.isEmpty {
                VStack(spacing: 8) {
                    Text(stats == nil
                         ? "Click “Extract” above to quantify every segmented object across all channels in milliseconds."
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
        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(Darkroom.sidebar)
        .overlay(alignment: .bottom) { Divider().overlay(Darkroom.hairline) }
    }

    private func objectRow(_ obj: MaskObjectStat, hasROI: Bool, hasSpots: Bool) -> some View {
        let isSel = (selectedObjectID == obj.id) || (model.selectedCellID.map(UInt32.init) == obj.id)
        let areaStr = obj.areaUm2.map { String(format: "%.1f µm²", $0) } ?? "\(obj.areaPx) px"
        return HStack(spacing: 8) {
            Text(verbatim: "#\(obj.id)")
                .foregroundStyle(isSel ? WorkbenchPalette.emerald : Darkroom.text)
                .fontWeight(isSel ? .bold : .medium)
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
        .font(.system(size: 10, design: .monospaced))
        .monospacedDigit()
        .foregroundStyle(Darkroom.secondary)
        .padding(.horizontal, 12).padding(.vertical, 5)
        .background(isSel ? Color.white.opacity(0.08) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            selectedObjectID = obj.id
            model.zoomToMaskObject(obj)
        }
        .contextMenu {
            Button("Zoom to Object #\(obj.id)") { selectedObjectID = obj.id; model.zoomToMaskObject(obj) }
            if model.canOpenZOrtho {
                Button("3D Orthogonal Z-View of Object #\(obj.id)") {
                    model.openZOrthoForRect(obj.bbox.insetBy(dx: -36, dy: -36), title: "Object #\(obj.id)")
                }
            }
            Button("Promote Object #\(obj.id) → Polygon ROI") { model.promoteMaskCellToROI(cellID: obj.id) }
            Button("Copy Cropped PNG") { model.copyCroppedImageToClipboard(obj.bbox.insetBy(dx: -20, dy: -20), title: "Obj-\(obj.id)") }
        }
    }
}
