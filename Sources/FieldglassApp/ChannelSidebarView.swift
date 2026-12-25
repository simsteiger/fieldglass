import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Quiet Instrument Right Inspector (Channels | Layers | Tools)
//
// Calm, Lightroom / Capture One-inspired hierarchy:
//   1. Pinned non-scrolling Dataset Header (13 pt filename, 11 pt monospaced metadata,
//      quiet Simple | Advanced switcher, Folder Image Scrubber when >1 file)
//   2. Advanced-only 3-tab inspector switcher: Channels | Layers | Tools (hidden in Simple mode)
//      - Channels (always default on open): Global Contrast + Focus-Selected Accordion (Auto)
//        or Always Detailed / Always Compact density + unified ColorLUTChip
//      - Layers (Advanced only): Masks, Spots, ROIs, Partner Image, Time Series
//      - Tools (Advanced only): DIPS Stepper & Pipeline actions (DIPS Runner, Cellpose/SAM,
//        Find Spots, Threshold & Coloc, 3D Z-View, Process QC, Stitch QC, Raw .ims Grid)
//   3. Quiet Actionable Footer Bar (Shortcuts ?, Undo, Save Project, Settings)

struct ChannelSidebarView: View {
    let model: AppModel
    @ViewState private var channelFilter = ""
    @ViewState private var showFilterField = false
    @FocusState private var isFilterFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            if let bundle = model.bundle {
                // 1. Pinned non-scrolling dataset header
                DatasetHeaderStrip(model: model, bundle: bundle)
                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                // 2. Quiet 3-tab segmented switcher (Advanced mode ONLY — hidden in Simple mode)
                if !model.isSimpleMode {
                    InspectorTabBar(model: model)
                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                }

                // 3. Active tab content (Simple mode always shows Channels only)
                let activeTab: SidebarInspectorTab = model.isSimpleMode ? .channels : model.activeInspectorTab
                ScrollView {
                    switch activeTab {
                    case .channels:
                        channelsTabContent(bundle: bundle)
                    case .layers:
                        layersTabContent(bundle: bundle)
                    case .tools:
                        toolsTabContent(bundle: bundle)
                    }
                }
                .scrollIndicators(.never)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                SidebarFooterBar(model: model)
            }
        }
        .background(Darkroom.sidebar)
        .onChange(of: model.bundle?.sourceURLs) { _, _ in
            channelFilter = ""
            showFilterField = false
            isFilterFocused = false
        }
        .onChange(of: model.bundle?.title) { _, _ in
            channelFilter = ""
            showFilterField = false
            isFilterFocused = false
        }
    }

    // MARK: - Tab 1: Channels

    @ViewBuilder
    private func channelsTabContent(bundle: ChannelBundle) -> some View {
        LazyVStack(spacing: 8, pinnedViews: [.sectionHeaders]) {
            Section {
                VStack(spacing: 6) {
                    if bundle.isLabelMask {
                        LabelMaskCard(model: model, bundle: bundle)
                    } else {
                        let query = channelFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let filteredChannels: [(offset: Int, element: LoadedChannel)] = bundle.channels.enumerated().filter { _, ch in
                            query.isEmpty
                                || ch.label.lowercased().contains(query)
                                || ch.plane.url.lastPathComponent.lowercased().contains(query)
                        }

                        if showFilterField || bundle.channels.count > 6 || !channelFilter.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Darkroom.tertiary)
                                TextField("Filter \(bundle.channels.count) channels…", text: $channelFilter)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Darkroom.text)
                                    .focused($isFilterFocused)
                                    .onSubmit {
                                        isFilterFocused = false
                                        model.window?.makeFirstResponder(model.canvas)
                                    }
                                    .onExitCommand {
                                        isFilterFocused = false
                                        model.window?.makeFirstResponder(model.canvas)
                                    }
                                if !query.isEmpty {
                                    Text(verbatim: "\(filteredChannels.count)/\(bundle.channels.count)")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .foregroundStyle(Darkroom.secondary)
                                        .fixedSize()
                                }
                                if !channelFilter.isEmpty {
                                    Button {
                                        channelFilter = ""
                                        isFilterFocused = false
                                        model.window?.makeFirstResponder(model.canvas)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Darkroom.tertiary)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Clear channel filter")
                                }
                            }
                            .padding(.horizontal, 8).padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.045)))
                            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
                        }

                        if filteredChannels.isEmpty && !query.isEmpty {
                            HStack(spacing: 6) {
                                Text(verbatim: "No channels match “\(channelFilter)”")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(Darkroom.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer(minLength: 4)
                                Button("Clear") {
                                    channelFilter = ""
                                    isFilterFocused = false
                                    model.window?.makeFirstResponder(model.canvas)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                            .padding(.horizontal, 10).padding(.vertical, 10)
                            .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.card))
                        } else {
                            let densityOverride = model.compactChannelCardsOverride
                            let isAutoFocusAccordion = (densityOverride == nil && bundle.channels.count > 1)
                            let focusedID = model.selectedChannelID ?? bundle.channels.first?.id

                            ForEach(filteredChannels, id: \.element.id) { item in
                                let i = item.offset
                                let ch = item.element
                                let isFocused = (ch.id == focusedID)
                                let isExpanded: Bool = {
                                    switch densityOverride {
                                    case nil:
                                        return !isAutoFocusAccordion || isFocused
                                    case false?:
                                        return true
                                    case true?:
                                        return model.expandedChannelIDs.contains(ch.id)
                                    }
                                }()

                                if isExpanded {
                                    ChannelCard(
                                        model: model,
                                        index: i,
                                        channel: ch,
                                        isFocused: isAutoFocusAccordion && isFocused,
                                        onSelect: {
                                            if model.selectedChannelID != ch.id {
                                                withAnimation(.easeOut(duration: 0.14)) {
                                                    model.selectedChannelID = ch.id
                                                }
                                            }
                                        },
                                        onCollapseToCompact: densityOverride == true
                                            ? {
                                                withAnimation(.easeOut(duration: 0.14)) {
                                                    _ = model.expandedChannelIDs.remove(ch.id)
                                                }
                                            }
                                            : nil
                                    )
                                } else {
                                    CompactChannelRow(model: model, index: i, channel: ch) {
                                        withAnimation(.easeOut(duration: 0.14)) {
                                            model.selectedChannelID = ch.id
                                            if densityOverride == true {
                                                model.expandedChannelIDs.insert(ch.id)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    // Quiet 1-line link at the bottom of Simple mode if advanced layers exist
                    if model.isSimpleMode && model.hasAdvancedContext {
                        Button {
                            model.setWorkspaceMode(.advanced)
                        } label: {
                            HStack(spacing: 6) {
                                Text("Layers available · Switch to Advanced")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Darkroom.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(Darkroom.tertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 4)
                        .help("Switch to Advanced mode (⌥⌘E)")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 12)
            } header: {
                if !bundle.isLabelMask {
                    ChannelsStickyHeader(
                        model: model,
                        bundle: bundle,
                        showFilterField: $showFilterField,
                        channelFilter: $channelFilter
                    )
                }
            }
        }
    }

    // MARK: - Tab 2: Layers (Advanced mode only)

    @ViewBuilder
    private func layersTabContent(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.isEnrichingDIPS {
                DIPSEnrichmentBanner(model: model)
            }

            // 1. Masks
            MasksLayerSection(model: model, bundle: bundle)

            // 2. Spots
            if let spotDS = model.effectiveSpotiflow {
                SpotiflowSidebarModule(model: model, dataset: spotDS)
            } else if !bundle.isStandardRGB && !bundle.isLabelMask {
                EmptySpotsLayerSection(model: model)
            }

            // 3. Managed ROIs
            ROIsLayerSection(model: model)

            // 4. Partner Image / Spatial Imaging
            if model.hasSpatialCompanionContext {
                SpatialPartnerSidebarModule(model: model)
            } else if !bundle.isLabelMask {
                EmptyPartnerLayerSection(model: model)
            }

            // 5. 5D Time-Series
            if bundle.stackDimensions?.hasT == true || model.timeSeriesProfile != nil {
                TimeSeriesSidebarModule(model: model, bundle: bundle)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }

    // MARK: - Tab 3: Tools (Advanced mode only)

    @ViewBuilder
    private func toolsTabContent(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.isEnrichingDIPS {
                DIPSEnrichmentBanner(model: model)
            }

            if !bundle.isLabelMask {
                ToolsTabModule(model: model, bundle: bundle)
            } else {
                LabelMaskCard(model: model, bundle: bundle)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
    }
}

// MARK: - Quiet 3-Tab Inspector Segmented Control (Channels | Layers | Tools)

private struct InspectorTabBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 2) {
            ForEach(SidebarInspectorTab.allCases) { tab in
                let isSelected = model.activeInspectorTab == tab
                Button {
                    withAnimation(.easeOut(duration: 0.12)) {
                        model.activeInspectorTab = tab
                    }
                } label: {
                    HStack(spacing: 5) {
                        Text(tab.rawValue)
                            .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        if tab == .layers && model.hasOverlayLayers {
                            Circle()
                                .fill(isSelected ? Color.black.opacity(0.45) : Darkroom.secondary.opacity(0.75))
                                .frame(width: 5, height: 5)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(isSelected ? Color.black.opacity(0.88) : Darkroom.secondary)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(isSelected ? Color.white.opacity(0.88) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.28)))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Darkroom.sidebar)
    }
}

// MARK: - DIPS Enrichment Quiet Progress Strip

private struct DIPSEnrichmentBanner: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 7) {
            ProgressView().controlSize(.mini)
            Text(verbatim: model.dipsEnrichmentStage ?? "Loading DIPS context…")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("Skip") { model.skipDIPSEnrichment() }
                .buttonStyle(DarkroomButtonStyle(compact: true))
        }
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.035)))
    }
}

// MARK: - Reusable Collapsible Sidebar Module Container

struct SidebarModuleSection<Trailing: View, Content: View>: View {
    let model: AppModel
    let moduleID: String
    let icon: String
    let title: String
    let summary: String
    var accent: Color = Darkroom.secondary
    var isActiveAccent: Bool = false
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    private var isCollapsed: Bool {
        model.isSidebarModuleCollapsed(moduleID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeOut(duration: 0.14)) {
                        model.toggleSidebarModule(moduleID)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 10)
                        Image(systemName: icon)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isActiveAccent ? accent : Darkroom.secondary)
                        Text(verbatim: title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                        if !summary.isEmpty {
                            Text(verbatim: summary)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        Spacer(minLength: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                trailing()
            }
            .padding(.horizontal, 9)
            .frame(height: 34)

            if !isCollapsed {
                Rectangle().fill(Darkroom.hairline).frame(height: 1)
                VStack(alignment: .leading, spacing: 7) {
                    content()
                }
                .padding(9)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isActiveAccent ? accent.opacity(0.28) : Darkroom.hairline)
        )
    }
}

// MARK: - 1. Pinned Non-Scrolling Dataset Header

private struct DatasetHeaderStrip: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            // Filename + image info
            HStack(spacing: 6) {
                Text(model.spatialBundle?.manifest.studyName ?? bundle.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.spatialBundle?.bundleURL.path ?? bundle.sourceDirectory.path)
                Spacer(minLength: 4)
                DIPSInfoButton(model: model, bundle: bundle, info: bundle.dipsInfo)
            }

            // Clean monospaced metadata readout
            Text(verbatim: AppModel.metadataLine(for: bundle))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            // Quiet Simple | Advanced segmented switcher
            HStack(spacing: 2) {
                modeSegment(title: "Simple", symbol: "eye", mode: .simple)
                modeSegment(title: "Advanced", symbol: "slider.horizontal.3", mode: .advanced)
            }
            .padding(2)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.28)))
            .help("Simple or Advanced workspace mode (⌥⌘E)")

            if model.folderTIFFs.count > 1 {
                FolderImageScrubberStrip(model: model)
            }

            if bundle.isLabelMask {
                LabelMaskBadge(cells: bundle.maskCellCount)
            }

            if let qc = model.detectCompanionQC {
                DetectCompanionQCPill(model: model, qc: qc)
            }

            if bundle.overviewDownsampleFactor > 1, let ow = bundle.originalWidth, let oh = bundle.originalHeight {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 10, weight: .semibold))
                    Text(verbatim: "\(bundle.overviewDownsampleFactor)× Overview of \(Fmt.grouped(ow))×\(Fmt.grouped(oh))")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                }
                .foregroundStyle(Darkroom.amber)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.amber.opacity(0.12)))
            }

            if model.canLoadSiblings {
                Button { model.loadSiblingStack() } label: {
                    Label("Load Siblings · \(model.siblingChannelURLs.count) ch  ⌘L", systemImage: "square.stack.3d.up.fill")
                }
                .buttonStyle(EmeraldPillStyle())
                .help(model.siblingChannelURLs.map(\.lastPathComponent).joined(separator: "\n"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 34) // clear transparent titlebar
        .padding(.bottom, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func modeSegment(title: String, symbol: String, mode: WorkspaceComplexityMode) -> some View {
        let active = model.workspaceMode == mode
        return Button {
            model.setWorkspaceMode(mode, userInitiated: true)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(active ? Color.black.opacity(0.88) : Darkroom.secondary)
            .background(RoundedRectangle(cornerRadius: 4.5).fill(active ? Color.white.opacity(0.86) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct FolderImageScrubberStrip: View {
    let model: AppModel
    @ViewState private var showPicker = false
    @ViewState private var filterText = ""
    @FocusState private var isSearchFocused: Bool

    private var currentIndex: Int {
        let idx = model.folderIndex ?? 0
        return min(max(0, idx), max(0, model.folderTIFFs.count - 1))
    }

    private var activeFilename: String {
        guard model.folderTIFFs.indices.contains(currentIndex) else {
            return model.bundle?.title ?? ""
        }
        return model.folderTIFFs[currentIndex].lastPathComponent
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                model.stepFolder(by: -1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Previous image (⌥←)")

            Button {
                showPicker.toggle()
            } label: {
                HStack(spacing: 5) {
                    Text(verbatim: "\(currentIndex + 1)/\(model.folderTIFFs.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.text)
                        .fixedSize()
                    Text("·")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                    Text(verbatim: activeFilename)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4.5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(showPicker ? 0.11 : 0.05)))
                .contentShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help(model.isCustomBrowseQueue
                  ? "Jump to any dropped file (\(model.folderTIFFs.count) files)"
                  : "Jump to any image in this folder (\(model.folderTIFFs.count) files)")
            .popover(isPresented: $showPicker, arrowEdge: .leading) {
                folderPickerPopover
            }

            Button {
                model.stepFolder(by: 1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Next image (⌥→)")
        }
    }

    private var folderPickerPopover: some View {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let items: [(offset: Int, element: URL)] = model.folderTIFFs.enumerated().filter { _, url in
            q.isEmpty || url.lastPathComponent.lowercased().contains(q)
        }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: model.isCustomBrowseQueue ? "square.stack.fill" : "folder.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                Text(verbatim: "\(model.isCustomBrowseQueue ? "Dropped Files" : "Folder Images") (\(model.folderTIFFs.count))")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if let label = model.folderPositionLabel {
                    Text(verbatim: label)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
                TextField("Filter files in folder…", text: $filterText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.text)
                    .focused($isSearchFocused)
                    .onSubmit {
                        if let first = items.first {
                            model.openFolderImage(at: first.offset)
                            showPicker = false
                        }
                    }
                if !filterText.isEmpty {
                    Button { filterText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.32)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))

            if items.isEmpty {
                HStack(spacing: 6) {
                    Text(verbatim: "No files match “\(filterText)”")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Clear") { filterText = "" }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .padding(.vertical, 12)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(items, id: \.offset) { item in
                                let isCurrent = item.offset == currentIndex
                                Button {
                                    model.openFolderImage(at: item.offset)
                                    showPicker = false
                                } label: {
                                    HStack(spacing: 7) {
                                        Text(verbatim: "\(item.offset + 1)")
                                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(isCurrent ? Color.black.opacity(0.70) : Darkroom.tertiary)
                                            .frame(width: 26, alignment: .trailing)
                                        Text(verbatim: item.element.lastPathComponent)
                                            .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.black.opacity(0.88) : Darkroom.text)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10.5, weight: .bold))
                                                .foregroundStyle(Color.black.opacity(0.85))
                                        }
                                    }
                                    .padding(.horizontal, 7).padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(isCurrent ? Color.white.opacity(0.88) : Color.clear))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(item.offset)
                            }
                        }
                    }
                    .frame(maxHeight: 280)
                    .onAppear {
                        proxy.scrollTo(currentIndex, anchor: .center)
                    }
                }
            }
        }
        .padding(11)
        .frame(width: 310)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .onAppear {
            filterText = ""
            isSearchFocused = true
        }
    }
}

// MARK: - 2A. Layers Tab Sections (Masks · Spots · ROIs · Partner Image · Time Series)

private struct MasksLayerSection: View {
    let model: AppModel
    let bundle: ChannelBundle

    private var summaryText: String {
        if !model.maskLayers.isEmpty {
            let n = model.maskLayers.count
            let totalCells = model.maskLayers.reduce(0) { $0 + $1.activeObjectCount }
            if n == 1 {
                return "\(Fmt.grouped(totalCells)) cell\(totalCells == 1 ? "" : "s")"
            }
            return "\(n) layers · \(Fmt.grouped(totalCells))"
        }
        if let mA = model.spatialMaskA {
            return "\(Fmt.grouped(mA.uniqueCellCount)) cells"
        }
        if bundle.hasMaskOverlay {
            return "\(Fmt.grouped(bundle.maskCellCount)) cells"
        }
        if bundle.maskURL != nil {
            return "Available"
        }
        return "None"
    }

    var body: some View {
        let hasLoadedMasks = bundle.hasMaskOverlay || !model.maskLayers.isEmpty || model.spatialMaskA != nil
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "circle.hexagongrid")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(model.showMasks && hasLoadedMasks ? WorkbenchPalette.emerald : Darkroom.secondary)
                Text("Masks")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: summaryText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if !bundle.isLabelMask {
                    if hasLoadedMasks {
                        Button(model.showMasks ? "On" : "Off") {
                            model.toggleMasks()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMasks))
                        .help("Toggle segmentation masks (M)")
                    } else if bundle.maskURL != nil {
                        Button {
                            model.toggleMasks()
                        } label: {
                            HStack(spacing: 4) {
                                if model.isMaskLoading {
                                    ProgressView().controlSize(.mini).scaleEffect(0.75)
                                }
                                Text(model.isMaskLoading ? "Loading…" : "Load Mask")
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .disabled(model.isMaskLoading)
                        .help("Load deferred segmentation mask on demand (M)")
                    }
                }
            }

            // Inline mask layer roster with object counts & curation pills (opens Masks Manager directly)
            if !model.maskLayers.isEmpty {
                VStack(spacing: 4) {
                    ForEach(Array(model.maskLayers.prefix(5))) { layer in
                        sidebarMaskLayerRow(layer)
                    }
                    if model.maskLayers.count > 5 {
                        Button {
                            model.openMaskManager()
                        } label: {
                            Text(verbatim: "+\(model.maskLayers.count - 5) more layer\(model.maskLayers.count - 5 == 1 ? "" : "s") — open Masks Manager…")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 4)
                    }
                }
            } else if let mA = model.spatialMaskA {
                sidebarImplicitMaskRow(
                    title: "Spatial Mask A",
                    count: mA.uniqueCellCount,
                    color: WorkbenchPalette.emerald
                )
            } else if bundle.hasMaskOverlay {
                let title = bundle.dipsOverview != nil ? "Nuclei / Cells (DIPS)" : "Primary Mask"
                sidebarImplicitMaskRow(
                    title: title,
                    count: bundle.maskCellCount,
                    color: WorkbenchPalette.emerald
                )
            }

            if let table = bundle.cellTable, !bundle.isStandardRGB {
                CellPopulationStrip(model: model, table: table)
            }

            HStack(spacing: 6) {
                Button {
                    model.toggleMaskManager()
                } label: {
                    Label("Masks Manager…", systemImage: "circle.hexagongrid")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMaskManager))
                .help("Open Masks Manager (⇧⌘M)")

                if !bundle.isLabelMask && !hasLoadedMasks {
                    Button {
                        model.openCellposeForActiveRegion(restrictToROI: model.activeRegionContext != nil)
                    } label: {
                        Label("Segment…", systemImage: "brain.head.profile")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Run Cellpose / SAM segmentation (⌥⌘C)")
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func sidebarMaskLayerRow(_ layer: SegmentationMaskLayer) -> some View {
        let isActive = model.activeMaskLayer?.id == layer.id
        let isVisible = layer.isVisible && (model.showMasks || bundle.isLabelMask)
        let col = Color(
            red: Double((layer.colorARGB >> 16) & 0xFF) / 255.0,
            green: Double((layer.colorARGB >> 8) & 0xFF) / 255.0,
            blue: Double(layer.colorARGB & 0xFF) / 255.0
        )
        let flaggedCount = layer.flaggedCellIDs.subtracting(layer.excludedCellIDs).count
        let hiddenCount = layer.excludedCellIDs.count

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(col)
                    .frame(width: 7, height: 7)
                    .opacity(isVisible ? 1 : 0.3)
                Text(verbatim: layer.name)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "\(Fmt.grouped(layer.activeObjectCount)) cell\(layer.activeObjectCount == 1 ? "" : "s")")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isActive ? WorkbenchPalette.emerald : Darkroom.secondary)
                    .fixedSize()
                if !bundle.isLabelMask {
                    Button {
                        model.toggleMaskLayerVisibility(layer.id)
                    } label: {
                        Image(systemName: isVisible ? "eye" : "eye.slash")
                            .font(.system(size: 10.5))
                            .foregroundStyle(isVisible ? Darkroom.secondary : Darkroom.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help(isVisible ? "Hide \(layer.name)" : "Show \(layer.name)")
                }
            }

            if flaggedCount > 0 || hiddenCount > 0 {
                HStack(spacing: 4) {
                    if flaggedCount > 0 {
                        Text(verbatim: "\(flaggedCount) flagged")
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.amber)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                    }
                    if hiddenCount > 0 {
                        Text(verbatim: "\(hiddenCount) hidden")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.white.opacity(0.08)))
                    }
                    Spacer(minLength: 0)
                }
                .padding(.leading, 13)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(isActive ? Color.white.opacity(0.08) : Color.black.opacity(0.16)))
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onTapGesture {
            model.selectMaskLayer(layer.id)
            model.openMaskManager()
            model.extractActiveMaskStats()
        }
        .help("\(layer.name) (\(layer.source.rawValue)) — click to inspect in Masks Manager")
    }

    private func sidebarImplicitMaskRow(title: String, count: Int, color: Color) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 7, height: 7)
                .opacity(model.showMasks || bundle.isLabelMask ? 1 : 0.3)
            Text(verbatim: title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Text(verbatim: "\(Fmt.grouped(count)) cell\(count == 1 ? "" : "s")")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(WorkbenchPalette.emerald)
                .fixedSize()
        }
        .padding(.horizontal, 7).padding(.vertical, 4.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.06)))
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onTapGesture {
            model.syncMaskLayersFromBundle()
            model.openMaskManager()
            model.extractActiveMaskStats()
        }
        .help("Click to inspect \(title) in Masks Manager")
    }
}

private struct EmptySpotsLayerSection: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Text("Spots")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text("None")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                Spacer(minLength: 4)
            }

            HStack(spacing: 6) {
                Button {
                    model.openSpotManager(tab: .layers)
                } label: {
                    Label("Spots…", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
                .help("Open unified Spots workspace — Find Spots, Layers, PSF & Overlap (⇧⌘O)")

                Button {
                    model.openRunner(.spots)
                } label: {
                    Label("Spotiflow…", systemImage: "play.rectangle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Run Spotiflow batch detection (MPS/GPU)")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }
}

private struct ROIsLayerSection: View {
    let model: AppModel

    var body: some View {
        let count = model.managedROIs.count
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "selection.pin.in.out")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(count > 0 && model.showManagedROIs ? Darkroom.text : Darkroom.secondary)
                Text("ROIs")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: count == 0 ? "None" : "\(count) ROI\(count == 1 ? "" : "s")")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(count > 0 ? Darkroom.secondary : Darkroom.tertiary)
                Spacer(minLength: 4)
                if count > 0 {
                    Button(model.showManagedROIs ? "On" : "Off") {
                        model.showManagedROIs.toggle()
                        model.requestRedraw()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showManagedROIs))
                    .help("Show or hide managed ROIs on canvas")
                }
            }

            HStack(spacing: 6) {
                Button {
                    model.toggleROIManager()
                } label: {
                    Label("ROI Manager…", systemImage: "selection.pin.in.out")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showROIManager))
                .help("Open ROI Manager (⇧⌘R)")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }
}

private struct EmptyPartnerLayerSection: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.filled.connected.trianglepath.dotted")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Text("Partner Image")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text("None")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                Spacer(minLength: 4)
            }

            HStack(spacing: 6) {
                Button {
                    model.presentComparePartnerPanel()
                } label: {
                    Label("Compare with…", systemImage: "rectangle.split.2x1")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Compare with another image (⌘D)")

                Button {
                    model.presentOpenSpatialBundlePanel()
                } label: {
                    Label("Spatial Bundle…", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Open a .fgspatial bundle (⇧⌘B)")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }
}

// MARK: - 2B. Tools Tab Module (DIPS Stepper, Compare & Analysis Actions)

private struct ToolsTabModule: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            // DIPS stages & pipeline stepper when present
            if !bundle.isStandardRGB && (bundle.dipsStages.count > 1 || bundle.dipsOverview != nil) {
                let stageSummary = bundle.dipsStages.first(where: \.isCurrent)?.displayName ?? ""
                SidebarModuleSection(
                    model: model,
                    moduleID: "pipeline",
                    icon: "wand.and.stars",
                    title: "DIPS Pipeline",
                    summary: stageSummary
                ) {
                    if model.isDIPSStudioInstalled {
                        Button {
                            model.openInDIPSStudio()
                        } label: {
                            Label("Studio", systemImage: "arrow.up.forward.app")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Open this dataset in DIPS Studio (full pipeline, batch & remote GPU)")
                    }
                } content: {
                    if bundle.dipsStages.count > 1 {
                        DIPSStageBar(model: model, stages: bundle.dipsStages)
                    }
                    if let overview = bundle.dipsOverview {
                        DIPSPipelineStepper(model: model, overview: overview)
                    }
                }
            }

            // Primary Tools & Quantification grid
            VStack(alignment: .leading, spacing: 8) {
                Text("Tools")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    if !bundle.isStandardRGB {
                        Button {
                            model.openRunner()
                        } label: {
                            Label("DIPS Runner…", systemImage: "play.rectangle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Open DIPS Pipeline Runner (⇧⌘D)")
                    }

                    Button {
                        model.openCellposeForActiveRegion(restrictToROI: model.activeRegionContext != nil)
                    } label: {
                        Label("Cellpose / SAM…", systemImage: "brain.head.profile")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Run Cellpose / SAM (⌥⌘C)")

                    if !bundle.isStandardRGB {
                        Button {
                            model.openSpotManager(tab: .layers)
                        } label: {
                            Label("Spots & RS-FISH…", systemImage: "sparkles")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager))
                        .help("Open unified Spots & RS-FISH workspace — DoG + RS, Fiji RS-FISH, layers, PSF & Overlap (⇧⌘O)")
                    }

                    Button {
                        model.toggleAnalysisStudio()
                    } label: {
                        Label("Threshold & Coloc…", systemImage: "waveform.path.ecg")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showAnalysisStudio || model.thresholdEnabled))
                    .help("Threshold and 2D Colocalization (⇧⌘T)")

                    Button {
                        model.previewBlackBorderTrim()
                    } label: {
                        Label("Trim Borders", systemImage: "crop.rotate")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Detect and trim black stitched outer borders until every row and column has complete signal")

                    if model.canOpenZOrtho {
                        Button {
                            model.openZOrthoForSelectedCell()
                        } label: {
                            Label("3D Z-View…", systemImage: "cube")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.openWorkbenchWindows.contains(.zOrtho)))
                        .help("3D Orthogonal XY/XZ/YZ Z-View (⌥⌘Z)")
                    }

                    if !bundle.isStandardRGB {
                        if model.canInspectProcessCorrection {
                            Button { model.openProcessInspector() } label: {
                                Label("Process QC…", systemImage: "wand.and.rays")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showProcessInspector))
                            .help("Inspect Flat-Field & Chromatic Aberration corrections (⌥⌘P)")
                        }

                        if bundle.stitchOverlay != nil {
                            Button { model.openStitchInspector() } label: {
                                Label("Stitch QC…", systemImage: "point.3.connected.trianglepath.dotted")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showStitchInspector))
                            .help("Open Stitch Graph & Pre-Stitch Inspector (⌥⌘S)")

                            Button { model.toggleSeams() } label: {
                                Label("Seams", systemImage: "square.grid.3x3")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showStitchSeams))
                            .help("Toggle stitching seam overlap corridors (S)")
                        }

                        if model.canOpenIMSTileGrid {
                            Button { model.openIMSTileGrid() } label: {
                                Label("Raw .ims Grid…", systemImage: "square.grid.3x3.topleft.filled")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showIMSTileGrid))
                            .help("Open Raw .ims Tile Grid Inspector (⌥⌘I)")
                        }
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))

            // Stage Compare & Raw Blink row (when non-spatial compare is available)
            let showCompare = model.spatialBundle == nil && (model.canCompare || model.compareMode != .off)
            let showRawBlink = !bundle.isStandardRGB && bundle.dipsStages.count <= 1 && bundle.hasAnyRawSibling
            if showCompare || showRawBlink {
                VStack(alignment: .leading, spacing: 7) {
                    Text("Compare")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    HStack(spacing: 6) {
                        if showCompare {
                            Button { model.toggleCompare(.wipe) } label: { Label("Wipe", systemImage: "rectangle.split.2x1") }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .wipe))
                                .disabled(model.splitGrid)
                                .help("Compare with Wipe (W)")
                            Button { model.toggleCompare(.difference) } label: { Label("Residual", systemImage: "plusminus") }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .difference))
                                .disabled(model.splitGrid)
                                .help("Inspect signed pixel residual (D)")
                        }
                        if showRawBlink {
                            Button(model.showRaw ? "Raw" : "Raw Blink") { model.toggleRawBlink() }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showRaw))
                                .help("Blink corrected ↔ raw sibling (Space)")
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
            }
        }
    }
}

// MARK: - 2C. Time-Series (T) & Photobleaching Decay Curve Module

private struct TimeSeriesSidebarModule: View {
    let model: AppModel
    let bundle: ChannelBundle
    @ViewState private var normalized = true

    var body: some View {
        let sizeT = bundle.stackDimensions?.sizeT ?? model.timeSeriesProfile?.frameCount ?? 1
        let summary = model.timeSeriesProfile.map { p in
            let maxBleach = p.curves.map(\.bleachingPercent).max() ?? 0
            return String(format: "%d frames · -%.0f%%", p.frameCount, maxBleach)
        } ?? "\(sizeT) frames"

        SidebarModuleSection(
            model: model,
            moduleID: "timeseries",
            icon: "chart.xyaxis.line",
            title: "Time Series",
            summary: summary,
            accent: Color(red: 0.98, green: 0.68, blue: 0.24),
            isActiveAccent: model.isPlaying
        ) {
            Button {
                model.computeTimeSeriesProfile()
            } label: {
                if model.isComputingTimeSeries {
                    ProgressView().controlSize(.mini)
                } else {
                    Text(model.timeSeriesProfile == nil ? "Plot T" : "Refresh")
                        .font(.system(size: 11, weight: .medium))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .help("Compute multi-channel intensity / photobleaching trajectory across all T frames")
        } content: {
            if let prof = model.timeSeriesProfile {
                HStack(spacing: 5) {
                    Text(verbatim: prof.scopeLabel)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer()
                    Button(normalized ? "F / F₀" : "Raw uint16") { normalized.toggle() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: normalized))
                    Button { model.copyTimeSeriesTSV() } label: {
                        Label("TSV", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }

                // Interactive clickable T-trajectory plot with live playhead
                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    let h = max(1, geo.size.height)
                    let nT = max(2, prof.frameCount)
                    let curT = min(max(0, model.displayT), nT - 1)
                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, size in
                            let allVals: [Double] = prof.curves.flatMap { normalized ? $0.normalizedByT : $0.meanByT }
                            let lo = normalized ? 0.0 : (allVals.min() ?? 0.0)
                            let hi = max(lo + 1e-4, normalized ? max(1.05, allVals.max() ?? 1.0) : (allVals.max() ?? 1.0))

                            for frac in [0.25, 0.5, 0.75] {
                                let y = size.height * CGFloat(frac)
                                var g = Path()
                                g.move(to: CGPoint(x: 0, y: y))
                                g.addLine(to: CGPoint(x: size.width, y: y))
                                ctx.stroke(g, with: .color(Color.white.opacity(0.06)), lineWidth: 0.75)
                            }

                            for curve in prof.curves {
                                let vals = normalized ? curve.normalizedByT : curve.meanByT
                                guard vals.count >= 2 else { continue }
                                var path = Path()
                                for (t, v) in vals.enumerated() {
                                    let px = CGFloat(t) / CGFloat(vals.count - 1) * size.width
                                    let py = size.height - CGFloat((v - lo) / (hi - lo)) * (size.height - 6) - 3
                                    if t == 0 { path.move(to: CGPoint(x: px, y: py)) }
                                    else { path.addLine(to: CGPoint(x: px, y: py)) }
                                }
                                ctx.stroke(path, with: .color(curve.tint.color), lineWidth: 1.5)
                            }

                            let playX = CGFloat(curT) / CGFloat(nT - 1) * size.width
                            var playLine = Path()
                            playLine.move(to: CGPoint(x: playX, y: 0))
                            playLine.addLine(to: CGPoint(x: playX, y: size.height))
                            ctx.stroke(playLine, with: .color(Color.white.opacity(0.75)), lineWidth: 1.2)
                        }
                        .background(RoundedRectangle(cornerRadius: 5).fill(Color.black.opacity(0.35)))
                        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.hairline))
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { g in
                                    let frac = min(max(0, g.location.x / w), 1)
                                    let frame = Int((frac * Double(nT - 1)).rounded())
                                    if frame != model.displayT { model.setT(frame) }
                                }
                        )
                    }
                    .frame(width: w, height: h)
                }
                .frame(height: 70)

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 4)], alignment: .leading, spacing: 4) {
                    ForEach(prof.curves) { c in
                        HStack(spacing: 5) {
                            Circle().fill(c.tint.color).frame(width: 6.5, height: 6.5)
                            Text(verbatim: "\(c.label): \(String(format: "%.0f%%", c.retentionFraction * 100))")
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            } else {
                Text("Click Plot T to measure intensity and bleaching across all \(sizeT) frames.")
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
    }
}

// MARK: - 2D. Collapsible Spots Module

private struct SpotiflowSidebarModule: View {
    let model: AppModel
    let dataset: SpotiflowDataset
    @ViewState private var showPerChannelPopover = false

    var body: some View {
        let runs = model.allSpotiflowRuns
        let filteredCount = model.filteredSpotiflowSpots().count
        let compactCount = filteredCount >= 10_000
            ? String(format: "%.1fk", Double(filteredCount) / 1000.0)
            : Fmt.grouped(filteredCount)
        let summary = String(format: "%@/%@ · p≥%.2f", compactCount, Fmt.grouped(dataset.totalCount), model.spotProbThreshold)
        let hasOverrides = model.hasCustomPerChannelSpotThresholds

        SidebarModuleSection(
            model: model,
            moduleID: "spotiflow",
            icon: "sparkles",
            title: "Spots",
            summary: summary,
            accent: WorkbenchPalette.emerald,
            isActiveAccent: model.showSpotiflowOverlay
        ) {
            Button(model.showSpotiflowOverlay ? "On" : "Off") {
                model.toggleSpots()
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowOverlay))
            .help("Toggle spot overlay (O)")
        } content: {
            HStack(spacing: 5) {
                Button { model.openSpotManager(tab: .layers) } label: {
                    Label("Spots…", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true, active: model.showSpotManager && model.activeSpotsTab == .layers))
                .help("Open Spots — Layers, Detection & Table (⇧⌘O)")

                Button { model.openSpotiflowInvestigator() } label: {
                    Label("PSF & Overlap", systemImage: "scope")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotiflowInvestigator))
                .help("Open Spots on the PSF & Overlap tab (⌥⌘O)")

                Button { model.openRunner(.spots) } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Run Spotiflow batch detection (MPS/GPU)")
            }

            if !runs.isEmpty {
                VStack(spacing: 4) {
                    ForEach(Array(runs.prefix(4))) { run in
                        let isActive = run.id == model.activeSpotiflowRun?.id
                        let isVisible = model.isSpotLayerVisible(run.id)
                        let argb = model.spotLayerColorARGB(run)
                        let col = Color(
                            red: Double((argb >> 16) & 0xFF) / 255.0,
                            green: Double((argb >> 8) & 0xFF) / 255.0,
                            blue: Double(argb & 0xFF) / 255.0
                        )
                        let name = model.spotLayerDisplayName(run)
                        let cntStr = run.dataset.totalCount >= 10_000
                            ? String(format: "%.1fk", Double(run.dataset.totalCount) / 1000.0)
                            : Fmt.grouped(run.dataset.totalCount)
                        HStack(spacing: 6) {
                            Circle()
                                .fill(col)
                                .frame(width: 7, height: 7)
                                .opacity(isVisible ? 1 : 0.3)
                            Text(verbatim: name)
                                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                                .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: cntStr)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize()
                            Button {
                                model.toggleSpotLayerVisibility(run.id)
                            } label: {
                                Image(systemName: isVisible ? "eye" : "eye.slash")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(isVisible ? Darkroom.secondary : Darkroom.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help(isVisible ? "Hide \(name)" : "Show \(name)")
                            Button {
                                model.removeSpotLayer(run.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.tertiary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove \(name) from session")
                        }
                        .padding(.horizontal, 7).padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 5).fill(isActive ? Color.white.opacity(0.08) : Color.black.opacity(0.16)))
                        .contentShape(RoundedRectangle(cornerRadius: 5))
                        .onTapGesture {
                            model.selectSpotiflowRun(run.id)
                        }
                    }
                    if runs.count > 4 {
                        Button {
                            model.openSpotManager()
                        } label: {
                            Text(verbatim: "+\(runs.count - 4) more layer\(runs.count - 4 == 1 ? "" : "s") — open Spots Manager…")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 4)
                    }
                }
            }

            HStack(spacing: 6) {
                Text(verbatim: hasOverrides ? "Global p" : String(format: "p ≥ %.2f", model.spotProbThreshold))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(hasOverrides ? Darkroom.amber : Darkroom.text)
                    .frame(width: 62, alignment: .leading)
                Slider(
                    value: Binding(
                        get: { model.spotProbThreshold },
                        set: { model.setSpotProbThreshold($0) }
                    ),
                    in: 0.0...0.99
                )
                .controlSize(.mini)
                if dataset.channels.count > 1 {
                    Button {
                        showPerChannelPopover.toggle()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 10))
                            Text("Ch p")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showPerChannelPopover || hasOverrides))
                    .help("Adjust probability threshold per channel")
                    .popover(isPresented: $showPerChannelPopover, arrowEdge: .leading) {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text("Per-Channel Probability")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.text)
                                Spacer()
                                if hasOverrides {
                                    Button("Sync All") { model.resetSpotChannelThresholds() }
                                        .buttonStyle(DarkroomButtonStyle(compact: true))
                                }
                            }
                            ForEach(dataset.channels) { ch in
                                let chP = model.effectiveSpotThreshold(for: ch.label)
                                let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                                let short = ch.wavelengthNm.map { "\($0)" } ?? ch.label
                                HStack(spacing: 6) {
                                    Circle().fill(tint).frame(width: 6.5, height: 6.5)
                                    Text(verbatim: short)
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Darkroom.text)
                                        .frame(width: 40, alignment: .leading)
                                    Slider(
                                        value: Binding(
                                            get: { model.effectiveSpotThreshold(for: ch.label) },
                                            set: { model.setSpotChannelThreshold($0, for: ch.label) }
                                        ),
                                        in: 0.0...0.99
                                    )
                                    .controlSize(.mini)
                                    .frame(width: 120)
                                    Text(verbatim: String(format: "%.2f", chP))
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(model.spotChannelThresholds[ch.label] != nil ? tint : Darkroom.secondary)
                                        .frame(width: 38, alignment: .trailing)
                                }
                            }
                        }
                        .padding(11)
                        .background(Darkroom.card)
                    }
                }
            }

            if model.showSpotiflowOverlay && dataset.channels.count > 1 {
                let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: dataset)
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        Button("All") { model.showAllSpotChannels() }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: !model.spotSyncWithImageChannels && model.hiddenSpotChannels.isEmpty))
                            .help("Show spots from all channels")
                        ForEach(dataset.channels) { ch in
                            let hidden = hiddenLabels.contains(ch.label)
                            let solo = model.isSpotChannelSoloed(ch.id)
                            let tint = model.spotChannelColor(wavelengthNm: ch.wavelengthNm, label: ch.label)
                            let short = ch.wavelengthNm.map { "\($0)" } ?? ch.label
                            HStack(spacing: 2) {
                                Button {
                                    model.toggleSpotChannel(ch.id)
                                } label: {
                                    HStack(spacing: 4) {
                                        Circle().fill(tint).frame(width: 6.5, height: 6.5).opacity(hidden ? 0.25 : 1)
                                        Text(verbatim: short).font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    }
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true, active: !hidden))
                                .help("Toggle \(ch.label) spots")
                                Button("S") { model.soloSpotChannel(ch.id) }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: solo))
                                    .help("Solo \(ch.label) spots")
                            }
                        }
                        Button {
                            model.toggleSpotSyncWithImageChannels()
                        } label: {
                            Image(systemName: "link")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.spotSyncWithImageChannels))
                        .help("Sync visible spot channels with the image's visible/soloed channels")
                    }
                }
                .scrollIndicators(.never)
            }
        }
    }
}

// MARK: - 2E. Collapsible Partner Image Module (Spatial Imaging)

private struct SpatialPartnerSidebarModule: View {
    let model: AppModel
    @ViewState private var expandedPartnerChannel: Int? = nil

    var body: some View {
        let pCount = model.partnerChannelStates.count
        let summary = pCount > 0 ? "\(pCount) ch" : "Registered"
        SidebarModuleSection(
            model: model,
            moduleID: "spatial",
            icon: "point.3.filled.connected.trianglepath.dotted",
            title: "Partner Image",
            summary: summary,
            accent: Color(red: 0.14, green: 0.92, blue: 1.00),
            isActiveAccent: model.activeCompare != .off || model.showSpatialPoints || model.showDualMaskOverlay
        ) {
            Button("Spatial Imaging…") { model.openSpatialWorkbench() }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpatialWorkbench))
                .help("Open Spatial Imaging (⌥⌘X)")
        } content: {
            if model.partnerChannelStates.isEmpty {
                HStack(spacing: 5) {
                    if model.canCompare {
                        Button("Wipe") { model.toggleCompare(.wipe) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .wipe))
                            .help("Compare with Wipe (W)")
                        Button("Anaglyph") { model.toggleCompare(.anaglyph) }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeCompare == .anaglyph))
                        Button("Blink") { model.togglePartnerBlink() }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showPartnerBlink))
                            .help("Blink full-frame Primary ↔ Partner (Space)")
                    }
                    Spacer(minLength: 0)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if model.partnerChannelStates.count > 1 || (model.bundle?.channels.count ?? 0) > 1 {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 5), GridItem(.flexible(), spacing: 5)], spacing: 5) {
                            Button("Smart Colors") { model.assignSmartCrossModalityColors() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .frame(maxWidth: .infinity)
                            if model.partnerChannelStates.count > 1 {
                                Button("DAPI + Markers") { model.applyDAPIPlusConfocalMarkersPreset() }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    .frame(maxWidth: .infinity)
                            }
                            Button("All On") { model.showAllCrossModalityChannels() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .frame(maxWidth: .infinity)
                            if !model.partnerNudge.isIdentity {
                                Button("Reset Alignment") { model.resetPartnerNudge() }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, active: true))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                    }

                    ForEach(Array(model.partnerChannelStates.enumerated()), id: \.element.id) { idx, pch in
                        let isExpanded = expandedPartnerChannel == idx
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 5) {
                                ColorLUTChip(
                                    channelTitle: pch.label,
                                    tint: pch.tint,
                                    lut: pch.lut,
                                    customLUTName: pch.customLUTName,
                                    customLUTPath: pch.customLUTPath,
                                    installedFijiLUTs: model.installedFijiLUTs,
                                    compact: true,
                                    onPickTint: { model.setPartnerChannelTint(idx, $0) },
                                    onPickLUT: { model.setPartnerChannelLUT(idx, $0) },
                                    onPickFijiLUT: { model.setPartnerCustomLUT(idx, lut: $0) },
                                    onImportLUT: { model.presentImportPartnerLUTPanel(channelIndex: idx) },
                                    onApplyAllLUT: {
                                        guard model.partnerChannelStates.indices.contains(idx) else { return }
                                        let src = model.partnerChannelStates[idx]
                                        model.recordUndo("Apply Partner LUT to All")
                                        for i in model.partnerChannelStates.indices {
                                            model.partnerChannelStates[i].lut = src.lut
                                            model.partnerChannelStates[i].customLUTName = src.customLUTName
                                            model.partnerChannelStates[i].customLUTPath = src.customLUTPath
                                        }
                                        model.bumpDisplayRevision()
                                        model.requestRedraw()
                                        model.flashStatus("Applied \(src.customLUTName ?? src.lut.shortLabel) to all partner channels")
                                    },
                                    onReloadLUTs: { model.refreshInstalledFijiLUTs() }
                                )
                                Button {
                                    expandedPartnerChannel = isExpanded ? nil : idx
                                } label: {
                                    HStack(spacing: 4) {
                                        Text(verbatim: pch.label)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(pch.isVisible ? Darkroom.text : Darkroom.tertiary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(Darkroom.tertiary)
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Spacer(minLength: 2)
                                Button("Auto") { model.autoContrastPartnerChannel(idx) }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    .help("Auto 1–99.9% contrast & reset γ to 1.00 on \(pch.label)")
                                Button("Smart") { model.smartContrastPartnerChannel(idx) }
                                    .buttonStyle(DarkroomButtonStyle(compact: true))
                                    .help("Background-suppressing Smart Contrast on \(pch.label)")
                                if model.partnerChannelStates.count > 1 {
                                    Button("S") { model.soloPartnerChannel(idx) }
                                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPartnerChannelSoloed(idx)))
                                        .help("Solo partner channel \(pch.label)")
                                }
                                Button { model.setPartnerChannelVisible(idx, !pch.isVisible) } label: {
                                    Image(systemName: pch.isVisible ? "eye" : "eye.slash").frame(width: 14)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help(pch.isVisible ? "Hide \(pch.label)" : "Show \(pch.label)")
                            }

                            if isExpanded {
                                let chMax: Double = {
                                    if let cb = model.compareBundle, cb.channels.indices.contains(idx) {
                                        let adaptive = Double(cb.channels[idx].stats.adaptiveDomainMax)
                                        return max(256.0, max(adaptive, Double(pch.whitePoint)))
                                    }
                                    return max(256.0, Double(pch.whitePoint))
                                }()
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text("B").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(Darkroom.tertiary).frame(width: 12)
                                        Slider(
                                            value: Binding(
                                                get: { min(Double(pch.blackPoint), max(0, chMax - 1)) },
                                                set: {
                                                    let b = UInt16(clamping: Int($0))
                                                    let minW: UInt16 = b < 65535 ? b + 1 : 65535
                                                    model.setPartnerChannelWindow(idx, black: b, white: max(pch.whitePoint, minW))
                                                }
                                            ), in: 0...max(1, chMax - 1)
                                        ).controlSize(.mini)
                                        Text(Fmt.grouped(pch.blackPoint)).font(.system(size: 10.5, design: .monospaced)).monospacedDigit().foregroundStyle(Darkroom.secondary).frame(width: 48, alignment: .trailing)
                                    }
                                    HStack(spacing: 6) {
                                        Text("W").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(Darkroom.tertiary).frame(width: 12)
                                        Slider(
                                            value: Binding(
                                                get: { min(max(Double(pch.whitePoint), 1), chMax) },
                                                set: {
                                                    let val = UInt16(clamping: Int($0))
                                                    let minW: UInt16 = pch.blackPoint < 65535 ? pch.blackPoint + 1 : 65535
                                                    model.setPartnerChannelWindow(idx, black: pch.blackPoint, white: max(val, minW))
                                                }
                                            ), in: 1...chMax
                                        ).controlSize(.mini)
                                        Text(Fmt.grouped(pch.whitePoint)).font(.system(size: 10.5, design: .monospaced)).monospacedDigit().foregroundStyle(Darkroom.secondary).frame(width: 48, alignment: .trailing)
                                    }
                                    HStack(spacing: 6) {
                                        Text("γ").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(Darkroom.tertiary).frame(width: 12)
                                        Slider(
                                            value: Binding(
                                                get: { Double(pch.gamma) },
                                                set: {
                                                    guard model.partnerChannelStates.indices.contains(idx) else { return }
                                                    model.partnerChannelStates[idx].gamma = Float($0)
                                                    model.bumpDisplayRevision()
                                                    model.requestRedraw()
                                                }
                                            ),
                                            in: 0.25...3.0,
                                            onEditingChanged: { editing in
                                                if editing { model.recordUndo("Adjust Partner Ch \(idx + 1) Gamma") }
                                            }
                                        ).controlSize(.mini)
                                        Text(String(format: "%.2f", pch.gamma))
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(abs(pch.gamma - 1.0) > 0.01 ? Darkroom.amber : Darkroom.secondary)
                                            .frame(width: 48, alignment: .trailing)
                                            .contentShape(Rectangle())
                                            .onTapGesture(count: 2) {
                                                guard model.partnerChannelStates.indices.contains(idx) else { return }
                                                model.recordUndo("Reset Partner Ch \(idx + 1) Gamma")
                                                model.partnerChannelStates[idx].gamma = 1.0
                                                model.bumpDisplayRevision()
                                                model.requestRedraw()
                                            }
                                            .help("Double-click to reset partner γ to 1.00")
                                    }
                                    HStack(spacing: 6) {
                                        Text("α").font(.system(size: 10.5, weight: .semibold, design: .monospaced)).foregroundStyle(Darkroom.tertiary).frame(width: 12)
                                        Slider(
                                            value: Binding(
                                                get: { Double(pch.opacity) },
                                                set: { model.setPartnerChannelOpacity(idx, Float($0)) }
                                            ), in: 0.05...1.0
                                        ).controlSize(.mini)
                                        Text(verbatim: "\(Int((pch.opacity * 100).rounded()))%").font(.system(size: 10.5, design: .monospaced)).monospacedDigit().foregroundStyle(Darkroom.secondary).frame(width: 48, alignment: .trailing)
                                    }
                                }
                                .padding(.horizontal, 7).padding(.vertical, 6)
                                .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.035)))
                            }
                        }
                    }
                }
            }
        }
    }
}

// MARK: - 3. Sticky Channels Header + Global Contrast Bar

private struct ChannelsStickyHeader: View {
    let model: AppModel
    let bundle: ChannelBundle
    @Binding var showFilterField: Bool
    @Binding var channelFilter: String
    @ViewState private var showPalettePopover = false

    private struct PalettePresetOption: Identifiable {
        let id: String
        let title: String
        let detail: String
        let palette: ColorHarmonyPalette
        let swatches: [ChannelTint]
    }

    private static let paletteOptions: [PalettePresetOption] = [
        PalettePresetOption(
            id: "confocal",
            title: "Confocal Standard",
            detail: "Blue · Green · Orange · Magenta",
            palette: .classicConfocal,
            swatches: ColorHarmonyPalette.classicConfocal.previewTints
        ),
        PalettePresetOption(
            id: "okabeIto",
            title: "Okabe-Ito (Colorblind-Safe)",
            detail: "Cyan · Yellow · Magenta · Orange",
            palette: .okabeItoColorblind,
            swatches: ColorHarmonyPalette.okabeItoColorblind.previewTints
        ),
        PalettePresetOption(
            id: "cymg",
            title: "Publication (C·Y·M·G)",
            detail: "Cyan · Yellow · Magenta · Gray",
            palette: .publicationCYMG,
            swatches: ColorHarmonyPalette.publicationCYMG.previewTints
        ),
        PalettePresetOption(
            id: "highContrast",
            title: "High-Contrast Multiplex",
            detail: "Blue · Lime · Rose · Cyan",
            palette: .highContrastMultiplex,
            swatches: ColorHarmonyPalette.highContrastMultiplex.previewTints
        ),
    ]

    private func isPaletteActive(_ option: PalettePresetOption) -> Bool {
        guard !bundle.channels.isEmpty else { return false }
        guard bundle.channels.allSatisfy({ $0.display.lut == .tint && $0.display.customLUTName == nil }) else { return false }
        let currentTints = bundle.channels.map(\.display.tint)
        let wavelengths = bundle.channels.map(\.wavelengthNm)
        let wlExpected = option.palette.tints(count: bundle.channels.count, wavelengths: wavelengths)
        if currentTints == wlExpected { return true }
        let ordered = option.palette.orderedTints
        let indexExpected = bundle.channels.indices.map { ordered[$0 % ordered.count] }
        return currentTints == indexExpected
    }

    var body: some View {
        let visCount = bundle.channels.filter(\.display.isVisible).count
        let densityOverride = model.compactChannelCardsOverride
        let isNarrow = model.sidebarWidth < 300
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                Text("Channels")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: "\(visCount)/\(bundle.channels.count)")
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if !bundle.isStandardRGB && bundle.channels.count >= 1 {
                    Button {
                        showPalettePopover.toggle()
                    } label: {
                        Image(systemName: "paintpalette").font(.system(size: 11))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showPalettePopover))
                    .help("Apply stack-level fluorescence color palette")
                    .popover(isPresented: $showPalettePopover, arrowEdge: .leading) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Color Palettes")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            ForEach(Self.paletteOptions) { preset in
                                let active = isPaletteActive(preset)
                                Button {
                                    model.applyColorPalettePreset(preset.id)
                                    showPalettePopover = false
                                } label: {
                                    HStack(spacing: 8) {
                                        HStack(spacing: 3) {
                                            ForEach(preset.swatches, id: \.self) { tint in
                                                Circle()
                                                    .fill(tint.color)
                                                    .frame(width: 8, height: 8)
                                            }
                                        }
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(verbatim: preset.title)
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundStyle(Darkroom.text)
                                            Text(verbatim: preset.detail)
                                                .font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(Darkroom.tertiary)
                                        }
                                        Spacer(minLength: 4)
                                        if active {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10.5, weight: .bold))
                                                .foregroundStyle(WorkbenchPalette.emerald)
                                        }
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 5.5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(active ? WorkbenchPalette.emerald.opacity(0.12) : Color.white.opacity(0.045)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            if model.compareBundle != nil {
                                Divider().overlay(Darkroom.hairline)
                                Button {
                                    model.assignSmartCrossModalityColors()
                                    showPalettePopover = false
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "sparkles")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(Color(red: 0.14, green: 0.92, blue: 1.0))
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text("Auto Distinct (Cross-Modality)")
                                                .font(.system(size: 11.5, weight: .semibold))
                                                .foregroundStyle(Darkroom.text)
                                            Text("Maximize separation across Primary + Partner")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(Darkroom.tertiary)
                                        }
                                        Spacer(minLength: 4)
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 5.5)
                                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(11)
                        .frame(width: 266)
                        .background(Darkroom.card)
                    }
                }
                if bundle.channels.count > 3 {
                    Button {
                        if showFilterField {
                            showFilterField = false
                            channelFilter = ""
                            model.window?.makeFirstResponder(model.canvas)
                        } else {
                            showFilterField = true
                        }
                    } label: {
                        Image(systemName: "magnifyingglass").font(.system(size: 10.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showFilterField || !channelFilter.isEmpty))
                    .help("Filter channels by name")
                }
                if bundle.channels.count > 1 {
                    HStack(spacing: 2) {
                        Button { model.setCompactChannelCards(nil) } label: {
                            Image(systemName: "rectangle.topthird.inset.filled").font(.system(size: 10.5))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: densityOverride == nil))
                        .help("Auto focus: expand selected channel, keep others compact")
                        Button { model.setCompactChannelCards(false) } label: {
                            Image(systemName: "rectangle.grid.1x2").font(.system(size: 10.5))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: densityOverride == false))
                        .help("Always detailed: expand every channel card")
                        Button { model.setCompactChannelCards(true) } label: {
                            Image(systemName: "list.bullet").font(.system(size: 10.5))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: densityOverride == true))
                        .help("Always compact: collapse all channel rows (⌥⌘L)")
                    }
                }
            }

            HStack(spacing: isNarrow ? 3 : 4) {
                if bundle.isStandardRGB {
                    Button("Linear 0–65535") { model.resetLinearAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                } else {
                    Button("1–99%") { model.autoWindowAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isAutoWindowAll))
                        .help("Auto 1–99% across all channels (A)")
                    Button("Smart") { model.smartBrightnessAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.smartAutoLevelAll > 0))
                        .help("Toggle Smart Brightness on/off (⇧A)")
                    Button("Full") { model.toggleFullWindowAll() }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isFullWindowAll))
                        .help("Toggle Full data range on/off (⇧F)")
                    Button { model.toggleContrastLock() } label: {
                        Image(systemName: model.isContrastLocked ? "lock.fill" : "lock.open")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isContrastLocked))
                    .help(model.isContrastLocked ? "Contrast locked across FOVs (⌘K)" : "Lock B/W, γ & LUT across FOVs (⌘K)")
                }
                Spacer(minLength: 2)
                Button { model.toggleClipOverlay() } label: {
                    if isNarrow {
                        Image(systemName: "exclamationmark.square")
                    } else {
                        Label("Clip", systemImage: "exclamationmark.square")
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showClipOverlay))
                .help("HiLo clipping & 65535 saturation overlay (C)")
                Button { model.resetDisplayAll() } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Reset all channels to visible, 1–99%, γ 1.00, Tint LUT")
            }
        }
        .padding(.horizontal, isNarrow ? 8 : 10)
        .padding(.vertical, 8)
        .background(Darkroom.sidebar.opacity(0.98))
        .overlay(alignment: .bottom) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
    }
}

// MARK: - Label mask card

private struct LabelMaskCard: View {
    let model: AppModel
    let bundle: ChannelBundle

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Segmentation Label Mask")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            let flaggedCount = model.activeMaskLayer.map { $0.flaggedCellIDs.subtracting($0.excludedCellIDs).count } ?? 0
            let hiddenCount = model.activeMaskLayer?.excludedCellIDs.count ?? 0
            HStack(spacing: 6) {
                Text(verbatim: "\(Fmt.grouped(model.activeMaskLayer?.activeObjectCount ?? bundle.maskCellCount)) cells · background = 0")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                if flaggedCount > 0 {
                    Text(verbatim: "\(flaggedCount) flagged")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
                }
                if hiddenCount > 0 {
                    Text(verbatim: "\(hiddenCount) hidden")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Capsule().fill(Color.white.opacity(0.08)))
                }
            }
            Text("Hover for label ID. Open Masks Manager (⇧⌘M) for per-object stats.")
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button { model.toggleMaskManager() } label: {
                    Label("Masks Manager…", systemImage: "circle.hexagongrid")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true, active: model.showMaskManager))
                .help("Open Masks Manager (⇧⌘M)")

                Button { model.toggleROIManager() } label: {
                    Label("ROI Manager…", systemImage: "selection.pin.in.out")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showROIManager))
                .help("Open ROI Manager (⇧⌘R)")
            }
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }
}

private enum WindowField: Hashable {
    case black
    case white
}

private func parseUInt16WindowValue(_ raw: String, fallback: UInt16) -> UInt16 {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: ",", with: "")
    guard !trimmed.isEmpty else { return fallback }
    guard let parsed = Double(trimmed), parsed.isFinite else { return fallback }
    let clamped = min(max(parsed.rounded(), 0.0), 65535.0)
    return UInt16(clamped)
}

// MARK: - Compact Channel Row (calm unfocused row; click to select & expand)

private struct CompactChannelRow: View {
    let model: AppModel
    let index: Int
    let channel: LoadedChannel
    let onExpand: () -> Void

    private var d: ChannelDisplaySettings { channel.display }
    @ViewState private var isEditingWindow = false
    @ViewState private var didCancelWindowEdit = false
    @ViewState private var blackText = ""
    @ViewState private var whiteText = ""
    @FocusState private var focusedField: WindowField?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Button(action: onExpand) {
                    HStack(spacing: 6) {
                        ChannelIndexBadge(index: index)
                        Text(channel.label)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(channel.plane.url.lastPathComponent)
                        if channel.stats.hasClipWarning && model.bundle?.isStandardRGB != true {
                            Circle().fill(Darkroom.amber).frame(width: 6, height: 6)
                                .help("\(Fmt.grouped(channel.stats.clippedHighCount)) saturated pixels at 65535")
                        }
                        Spacer(minLength: 2)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Select and expand \(channel.label)")

                ColorLUTChip(
                    channelTitle: channel.label,
                    tint: d.tint,
                    lut: d.lut,
                    customLUTName: d.customLUTName,
                    customLUTPath: d.customLUTPath,
                    installedFijiLUTs: model.installedFijiLUTs,
                    compact: true,
                    onPickTint: { model.setTint(index, $0) },
                    onPickLUT: { model.setLUT(index, $0) },
                    onPickFijiLUT: { model.setCustomLUT(index, lut: $0) },
                    onImportLUT: { model.presentImportLUTPanel(channelIndex: index) },
                    onApplyAllLUT: { model.applyChannelLUTToAll(fromIndex: index) },
                    onReloadLUTs: { model.refreshInstalledFijiLUTs() }
                )
                Button { model.toggleVisibility(index) } label: {
                    Image(systemName: d.isVisible ? "eye" : "eye.slash").frame(width: 14)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help(index < 9 ? "Toggle channel (\(index + 1))" : "Toggle channel")
                if (model.bundle?.channels.count ?? 0) > 1 {
                    Button("S") { model.solo(index) }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSoloed(index)))
                        .help(index < 9 ? "Solo channel (⌥\(index + 1))" : "Solo channel")
                }
            }

            HStack(spacing: 6) {
                HistogramControlView(
                    adaptiveBins: channel.stats.adaptiveBins,
                    adaptiveLinearBins: channel.stats.adaptiveLinearBins,
                    adaptiveMin: channel.stats.adaptiveDomainMin,
                    adaptiveMax: channel.stats.adaptiveDomainMax,
                    fullBins: channel.stats.displayBins,
                    fullLinearBins: channel.stats.displayLinearBins,
                    useFullAxis: model.usesFullAxis(channel),
                    hasDetachedZeroPadding: channel.stats.hasDetachedZeroPadding,
                    tint: d.tint.color,
                    black: d.blackPoint,
                    white: d.whitePoint,
                    gamma: d.gamma,
                    p01: channel.stats.p01,
                    p99: channel.stats.p99,
                    compact: true,
                    onDragStart: { model.recordUndo("Adjust Ch \(index + 1) Window") }
                ) { black, white in
                    model.setWindow(index, black: black, white: white)
                }
                Text(verbatim: "\(Fmt.grouped(d.blackPoint))–\(Fmt.grouped(d.whitePoint))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .fixedSize()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { beginEditing() }
                    .help("Double-click to type exact uint16 black / white values")
                    .popover(isPresented: $isEditingWindow, arrowEdge: .leading) {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(verbatim: "\(channel.label) · Display Range (uint16)")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            HStack(spacing: 5) {
                                TextField("black", text: $blackText)
                                    .textFieldStyle(.plain)
                                    .font(Darkroom.mono)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 64)
                                    .padding(.horizontal, 6).padding(.vertical, 3.5)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.20)))
                                    .focused($focusedField, equals: .black)
                                    .onSubmit { commitEditing() }
                                Text("—").foregroundStyle(Darkroom.tertiary)
                                TextField("white", text: $whiteText)
                                    .textFieldStyle(.plain)
                                    .font(Darkroom.mono)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 64)
                                    .padding(.horizontal, 6).padding(.vertical, 3.5)
                                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
                                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.20)))
                                    .focused($focusedField, equals: .white)
                                    .onSubmit { commitEditing() }
                                Button { commitEditing() } label: { Image(systemName: "checkmark") }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                                    .help("Apply (Return)")
                            }
                            .onExitCommand { cancelEditing() }
                        }
                        .padding(11)
                        .background(Darkroom.card)
                        .onAppear {
                            focusedField = .black
                        }
                        .onChange(of: focusedField) { _, new in
                            if new == nil {
                                if didCancelWindowEdit {
                                    didCancelWindowEdit = false
                                } else if isEditingWindow {
                                    commitEditing()
                                }
                            }
                        }
                    }
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.card.opacity(0.76)))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(d.isVisible ? d.tint.color : Color.clear)
                .frame(width: 3)
                .padding(.vertical, 5)
        }
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture { onExpand() }
        .opacity(d.isVisible ? 1 : 0.50)
    }

    private func beginEditing() {
        didCancelWindowEdit = false
        blackText = String(d.blackPoint)
        whiteText = String(d.whitePoint)
        isEditingWindow = true
    }

    private func commitEditing() {
        guard isEditingWindow else { return }
        let bVal = parseUInt16WindowValue(blackText, fallback: d.blackPoint)
        let wVal = parseUInt16WindowValue(whiteText, fallback: d.whitePoint)
        let lo = min(bVal, wVal)
        let hi = max(bVal, wVal)
        isEditingWindow = false
        focusedField = nil
        if lo != d.blackPoint || hi != d.whitePoint {
            model.recordUndo("Set Ch \(index + 1) Window")
            model.setWindow(index, black: lo, white: hi)
        }
        model.window?.makeFirstResponder(model.canvas)
    }

    private func cancelEditing() {
        didCancelWindowEdit = true
        isEditingWindow = false
        focusedField = nil
        model.window?.makeFirstResponder(model.canvas)
    }
}

// MARK: - Detailed Channel Card (Focused Channel)

private struct ChannelCard: View {
    let model: AppModel
    let index: Int
    let channel: LoadedChannel
    var isFocused: Bool = false
    var onSelect: (() -> Void)? = nil
    var onCollapseToCompact: (() -> Void)? = nil

    private var d: ChannelDisplaySettings { channel.display }
    private var useFullAxis: Bool { model.usesFullAxis(channel) }
    @ViewState private var isEditingWindow = false
    @ViewState private var didCancelWindowEdit = false
    @ViewState private var blackText = ""
    @ViewState private var whiteText = ""
    @FocusState private var focusedField: WindowField?

    var body: some View {
        let compactLUTChip = model.sidebarWidth < 330
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                HStack(spacing: 6) {
                    ChannelIndexBadge(index: index)
                    Text(channel.label)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .help(channel.plane.url.lastPathComponent)
                }
                .contentShape(Rectangle())
                .onTapGesture { onSelect?() }
                Spacer(minLength: 2)
                ColorLUTChip(
                    channelTitle: channel.label,
                    tint: d.tint,
                    lut: d.lut,
                    customLUTName: d.customLUTName,
                    customLUTPath: d.customLUTPath,
                    installedFijiLUTs: model.installedFijiLUTs,
                    compact: compactLUTChip,
                    onPickTint: { model.setTint(index, $0) },
                    onPickLUT: { model.setLUT(index, $0) },
                    onPickFijiLUT: { model.setCustomLUT(index, lut: $0) },
                    onImportLUT: { model.presentImportLUTPanel(channelIndex: index) },
                    onApplyAllLUT: { model.applyChannelLUTToAll(fromIndex: index) },
                    onReloadLUTs: { model.refreshInstalledFijiLUTs() }
                )
                Button { model.toggleVisibility(index) } label: {
                    Image(systemName: d.isVisible ? "eye" : "eye.slash").frame(width: 14)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help(index < 9 ? "Toggle channel (\(index + 1))" : "Toggle channel")
                if (model.bundle?.channels.count ?? 0) > 1 {
                    Button("S") { model.solo(index) }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isSoloed(index)))
                        .help(index < 9 ? "Solo channel (⌥\(index + 1))" : "Solo channel")
                }
                if let onCollapseToCompact {
                    Button(action: onCollapseToCompact) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 16, height: 18)
                    }
                    .buttonStyle(.plain)
                    .help("Collapse back to compact row")
                }
            }

            HistogramControlView(
                adaptiveBins: channel.stats.adaptiveBins,
                adaptiveLinearBins: channel.stats.adaptiveLinearBins,
                adaptiveMin: channel.stats.adaptiveDomainMin,
                adaptiveMax: channel.stats.adaptiveDomainMax,
                fullBins: channel.stats.displayBins,
                fullLinearBins: channel.stats.displayLinearBins,
                useFullAxis: useFullAxis,
                hasDetachedZeroPadding: channel.stats.hasDetachedZeroPadding,
                tint: d.tint.color,
                black: d.blackPoint,
                white: d.whitePoint,
                gamma: d.gamma,
                p01: channel.stats.p01,
                p99: channel.stats.p99,
                onDragStart: { model.recordUndo("Adjust Ch \(index + 1) Window") }
            ) { black, white in
                model.setWindow(index, black: black, white: white)
            }

            HStack(spacing: 6) {
                if isEditingWindow {
                    windowEditor
                } else {
                    Text("\(Fmt.grouped(d.blackPoint)) — \(Fmt.grouped(d.whitePoint))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { beginEditing() }
                        .help("Double-click to type exact uint16 black / white values · p01–p99: \(Fmt.grouped(channel.stats.p01))–\(Fmt.grouped(channel.stats.p99))")
                }
                Spacer(minLength: 4)
                if !isEditingWindow {
                    HStack(spacing: 5) {
                        Text(verbatim: "med \(Fmt.grouped(channel.stats.median)) · max \(Fmt.grouped(channel.stats.maxValue))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                        if channel.stats.hasClipWarning && model.bundle?.isStandardRGB != true {
                            ClipPill(count: channel.stats.clippedHighCount)
                        }
                    }
                }
            }
            .monospacedDigit()

            HStack(spacing: 6) {
                Text("γ")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Slider(
                    value: Binding(get: { Double(d.gamma) }, set: { model.setGamma(index, Float($0)) }),
                    in: 0.25...3.0,
                    onEditingChanged: { editing in
                        if editing { model.recordUndo("Adjust Ch \(index + 1) Gamma") }
                    }
                )
                .controlSize(.mini)
                Text(String(format: "%.2f", d.gamma))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 32, alignment: .trailing)
                    .onTapGesture(count: 2) {
                        model.recordUndo("Reset Ch \(index + 1) Gamma")
                        model.setGamma(index, 1.0)
                    }
                    .help("Double-click to reset γ to 1.00")
                Button("Log") { model.applyPreset(.log, channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPresetActive(.log, channel: index)))
                    .help("Toggle log-like γ 0.45 ↔ 1.00")
            }

            HStack(spacing: 4) {
                Button("1–99%") { model.applyPreset(.p1to99, channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPresetActive(.p1to99, channel: index)))
                    .help("Auto 1–99% contrast window on \(channel.label)")
                Button("Smart") { model.smartBrightness(channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.smartAutoLevel(channel: index) > 0))
                    .help("Toggle background-suppressing Smart Brightness on \(channel.label)")
                Button("Full") { model.applyPreset(.full, channel: index) }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.isPresetActive(.full, channel: index)))
                    .help("Full data dynamic range on \(channel.label)")
                if model.bundle?.isStandardRGB == true {
                    Button("Linear") { model.resetLinear(index) }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                Spacer(minLength: 4)
                Button {
                    model.toggleFullAxis(channel)
                } label: {
                    Text(useFullAxis ? "16-bit" : "Data")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: useFullAxis))
                .help(useFullAxis
                      ? "Histogram axis: full 0–65,535. Click for data-adaptive axis."
                      : "Histogram axis: data-adaptive (\(Fmt.grouped(channel.stats.adaptiveDomainMin))–\(Fmt.grouped(channel.stats.adaptiveDomainMax))). Click for full 16-bit axis.")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2)
                .fill(d.isVisible ? d.tint.color : Color.clear)
                .frame(width: 3)
                .padding(.vertical, 6)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(isFocused ? Color.white.opacity(0.14) : Darkroom.hairline)
        )
        .opacity(d.isVisible ? 1 : 0.55)
        .onChange(of: d.blackPoint) { _, _ in if isEditingWindow { cancelEditing() } }
        .onChange(of: d.whitePoint) { _, _ in if isEditingWindow { cancelEditing() } }
        .onChange(of: focusedField) { _, new in
            if new == nil {
                if didCancelWindowEdit {
                    didCancelWindowEdit = false
                } else if isEditingWindow {
                    commitEditing()
                }
            }
        }
    }

    private func beginEditing() {
        didCancelWindowEdit = false
        blackText = String(d.blackPoint)
        whiteText = String(d.whitePoint)
        isEditingWindow = true
        Task { @MainActor in
            focusedField = .black
        }
    }

    private func commitEditing() {
        guard isEditingWindow else { return }
        let bVal = parseUInt16WindowValue(blackText, fallback: d.blackPoint)
        let wVal = parseUInt16WindowValue(whiteText, fallback: d.whitePoint)
        let lo = min(bVal, wVal)
        let hi = max(bVal, wVal)
        isEditingWindow = false
        focusedField = nil
        if lo != d.blackPoint || hi != d.whitePoint {
            model.recordUndo("Set Ch \(index + 1) Window")
            model.setWindow(index, black: lo, white: hi)
        }
        model.window?.makeFirstResponder(model.canvas)
    }

    private func cancelEditing() {
        didCancelWindowEdit = true
        isEditingWindow = false
        focusedField = nil
        model.window?.makeFirstResponder(model.canvas)
    }

    private var windowEditor: some View {
        HStack(spacing: 4) {
            field($blackText, prompt: "black", focus: .black)
            Text("—").foregroundStyle(Darkroom.tertiary)
            field($whiteText, prompt: "white", focus: .white)
            Button { commitEditing() } label: { Image(systemName: "checkmark") }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Apply (Return)")
        }
        .onExitCommand { cancelEditing() }
    }

    private func field(_ text: Binding<String>, prompt: String, focus: WindowField) -> some View {
        TextField(prompt, text: text)
            .textFieldStyle(.plain)
            .font(Darkroom.mono)
            .multilineTextAlignment(.trailing)
            .frame(width: 56)
            .padding(.horizontal, 4).padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.black.opacity(0.35)))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.white.opacity(0.22)))
            .focused($focusedField, equals: focus)
            .onSubmit { commitEditing() }
    }
}

private struct ChannelIndexBadge: View {
    let index: Int

    var body: some View {
        Text(verbatim: "\(index + 1)")
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Darkroom.secondary)
            .frame(width: 19, height: 19)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.06)))
    }
}

private struct ClipPill: View {
    let count: Int

    var body: some View {
        Text("Clip")
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(Darkroom.amber)
            .background(Capsule().fill(Darkroom.amber.opacity(0.14)))
            .help(count > 0 ? "\(Fmt.grouped(count)) pixels are saturated at 65535" : "White point is at the 65535 ceiling")
    }
}

// MARK: - 4. Quiet Sidebar Footer Bar (Shortcuts ? · Undo · Save Project · Settings ⌘,)

private struct SidebarFooterBar: View {
    let model: AppModel

    var body: some View {
        HStack(spacing: 8) {
            Button {
                model.openShortcuts()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "keyboard").font(.system(size: 11))
                    Text("Shortcuts").font(.system(size: 11, weight: .medium))
                    Text("?").font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 4.5).padding(.vertical, 0.5)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.08)))
                }
                .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(.plain)
            .help("Open Keyboard Shortcuts & Gestures viewer (? or ⌘/)")

            Spacer(minLength: 4)

            if model.canUndo {
                Button { model.performUndo() } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                }
                .buttonStyle(.plain)
                .help("Undo \(model.undoActionName ?? "") (⌘Z)")
            }

            Button {
                model.presentSaveDatasetPanel()
            } label: {
                Image(systemName: "square.and.arrow.down").font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(.plain)
            .help("Save Image / Dataset… (⌘S)")

            Button {
                model.presentSaveProjectPanel()
            } label: {
                Image(systemName: "tray.and.arrow.down").font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(.plain)
            .help("Save Project… (⌃⌘S)")

            Button {
                model.openPreferences()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape").font(.system(size: 11))
                    Text("Settings").font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(Darkroom.secondary)
            }
            .buttonStyle(.plain)
            .help("Open Fieldglass Settings (⌘,)")
        }
        .padding(.horizontal, 11)
        .frame(height: 32)
        .background(Darkroom.sidebar)
    }
}

// MARK: - Subtle chroma-suite v2 `_detect/` Companion QC Pill & Popover

private struct DetectCompanionQCPill: View {
    let model: AppModel
    let qc: DetectCompanionQC
    @ViewState private var showPopover = false

    private var accent: Color {
        if qc.qcInvalid { return Darkroom.clipRed }
        if !qc.psfWarnings.isEmpty { return Darkroom.amber }
        return WorkbenchPalette.emerald
    }

    private var pillLabel: String {
        if qc.qcInvalid { return "Detect QC · Invalid" }
        if !qc.psfWarnings.isEmpty {
            let n = qc.psfWarnings.count
            return "Detect QC · \(n) warn"
        }
        if qc.psfInSample == true { return "Detect QC · PSF OK" }
        return "Detect QC"
    }

    var body: some View {
        Button {
            showPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(accent)
                    .frame(width: 6, height: 6)
                Text(verbatim: pillLabel)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                if let rim = qc.cellRimPx {
                    Text(verbatim: String(format: "· rim %.0fpx", rim))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(accent.opacity(0.10)))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(accent.opacity(0.28)))
            .contentShape(RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help("Inspect chroma-suite v2 _detect/ QC metadata & companion tables")
        .popover(isPresented: $showPopover, arrowEdge: .leading) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(accent).frame(width: 7, height: 7)
                    Text("chroma-suite _detect/ QC")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Spacer()
                    Button("Reveal") {
                        model.revealInFinder(qc.paramsJSONURL ?? qc.detectDirectory)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }

                Divider().overlay(Darkroom.hairline)

                VStack(alignment: .leading, spacing: 4) {
                    if let psfOK = qc.psfInSample {
                        qcRow("In-Sample PSF", psfOK ? "Calibrated" : "Fallback / Unavailable",
                              color: psfOK ? WorkbenchPalette.emerald : Darkroom.amber)
                    }
                    qcRow("QC Status", qc.qcInvalid ? "Invalid (flagged)" : "Valid",
                          color: qc.qcInvalid ? Darkroom.clipRed : WorkbenchPalette.emerald)
                    if let rim = qc.cellRimPx {
                        qcRow("Cell Rim", String(format: "%.1f px", rim), color: Darkroom.text)
                    }
                    ForEach(qc.psfInSampleMetrics.keys.sorted().prefix(6), id: \.self) { key in
                        if let val = qc.psfInSampleMetrics[key] {
                            qcRow(key, String(format: "%.3f", val), color: Darkroom.secondary)
                        }
                    }
                }

                if !qc.psfWarnings.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("PSF Warnings")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.amber)
                        ForEach(Array(qc.psfWarnings.prefix(6).enumerated()), id: \.offset) { _, w in
                            Text(verbatim: "• \(w)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.amber.opacity(0.08)))
                }

                if qc.hasCompanionTables {
                    let tables: [(String, URL)] = [
                        qc.cellsCSVURL.map { ("Cells CSV", $0) },
                        qc.compartmentsCSVURL.map { ("Compartments CSV", $0) },
                        qc.denseRegionsCSVURL.map { ("Dense Regions CSV", $0) },
                        qc.colocCSVURL.map { ("Colocalization CSV", $0) },
                    ].compactMap { $0 }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Companion Tables")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        ForEach(tables, id: \.0) { label, url in
                            HStack(spacing: 6) {
                                Text(verbatim: label)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Darkroom.text)
                                Spacer()
                                Button("Reveal") {
                                    model.revealInFinder(url)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            }
                        }
                    }
                }
            }
            .padding(12)
            .frame(width: 310)
            .background(Darkroom.card)
        }
    }

    private func qcRow(_ label: String, _ value: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: label)
                .font(.system(size: 10.5))
                .foregroundStyle(Darkroom.tertiary)
            Spacer(minLength: 4)
            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }
}
