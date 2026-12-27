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
        .onChange(of: model.focusSearchSignal) { _, _ in
            guard model.focusSearchTargetKind == nil else { return }
            if !model.isSimpleMode && model.activeInspectorTab != .channels {
                model.activeInspectorTab = .channels
            }
            showFilterField = true
            isFilterFocused = true
            Task { @MainActor in
                isFilterFocused = true
            }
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
                                            .frame(width: 18, height: 18)
                                            .contentShape(Rectangle())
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
                                .fill(isSelected ? WorkbenchPalette.emerald : Darkroom.secondary.opacity(0.75))
                                .frame(width: 5, height: 5)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .foregroundStyle(isSelected ? Color.white.opacity(0.96) : Darkroom.secondary)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1)
                            .fill(isSelected ? Color.white.opacity(0.15) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl - 1)
                            .strokeBorder(isSelected ? Color.white.opacity(0.32) : Color.clear)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(2.5)
        .frame(height: 28)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard - 1).fill(Color.black.opacity(0.28)))
        .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard - 1).strokeBorder(Darkroom.hairline))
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
        let showScrubber = model.folderTIFFs.count > 1
        let hideDuplicateTitle = showScrubber && model.spatialBundle == nil

        VStack(alignment: .leading, spacing: 7) {
            if hideDuplicateTitle {
                // Scrubber serves as the single non-duplicated filename header; dimensions + (i) sit cleanly below
                FolderImageScrubberStrip(model: model, prominentHeader: true)

                HStack(alignment: .center, spacing: 6) {
                    Text(verbatim: AppModel.metadataLine(for: bundle))
                        .font(.system(size: 11, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    DIPSInfoButton(model: model, bundle: bundle, info: bundle.dipsInfo)
                }
            } else {
                // Single file or spatial bundle study header + image info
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
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Quiet Simple | Advanced segmented switcher
            HStack(spacing: 2) {
                modeSegment(title: "Simple", symbol: "eye", mode: .simple)
                modeSegment(title: "Advanced", symbol: "slider.horizontal.3", mode: .advanced)
            }
            .padding(2)
            .frame(height: 26)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairline))
            .help("Simple or Advanced workspace mode (⌥⌘E)")

            if showScrubber && !hideDuplicateTitle {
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
            .foregroundStyle(active ? Color.white.opacity(0.96) : Darkroom.secondary)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(active ? Color.white.opacity(0.15) : Color.clear))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).strokeBorder(active ? Color.white.opacity(0.32) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct FolderImageScrubberStrip: View {
    let model: AppModel
    var prominentHeader: Bool = false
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
                        .foregroundStyle(Darkroom.secondary)
                        .fixedSize()
                    Text("·")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.tertiary)
                    Text(verbatim: activeFilename)
                        .font(.system(size: prominentHeader ? 12 : 11, weight: prominentHeader ? .semibold : .medium))
                        .foregroundStyle(prominentHeader ? Darkroom.text : Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4.5)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.white.opacity(showPicker ? 0.12 : 0.05)))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(showPicker ? Color.white.opacity(0.28) : Darkroom.hairline))
                .contentShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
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
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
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
                                            .foregroundStyle(isCurrent ? Darkroom.secondary : Darkroom.tertiary)
                                            .frame(width: 26, alignment: .trailing)
                                        Text(verbatim: item.element.lastPathComponent)
                                            .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(isCurrent ? Color.white.opacity(0.96) : Darkroom.text)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 4)
                                        if isCurrent {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 10.5, weight: .bold))
                                                .foregroundStyle(WorkbenchPalette.emerald)
                                        }
                                    }
                                    .padding(.horizontal, 7).padding(.vertical, 5)
                                    .background(RoundedRectangle(cornerRadius: 5).fill(isCurrent ? Color.white.opacity(0.14) : Color.clear))
                                    .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isCurrent ? Color.white.opacity(0.28) : Color.clear))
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
    @ViewState private var colorPickerLayerID: UUID? = nil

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
                        DarkroomEyeToggle(
                            isVisible: model.showMasks,
                            bordered: true,
                            helpText: model.showMasks
                                ? "Masks visible on canvas — click to hide (M)"
                                : "Masks hidden — click to show (M)"
                        ) {
                            model.toggleMasks()
                        }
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

            // Compact inline Display strip (Both | Outlines | Solid + Opacity slider)
            if hasLoadedMasks && !bundle.isLabelMask {
                VStack(spacing: 5) {
                    HStack(spacing: 3) {
                        ForEach([(0, "Both"), (1, "Outlines"), (2, "Solid")], id: \.0) { code, label in
                            Button(label) {
                                model.setMaskRenderStyle(code)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.maskRenderStyle == code, fill: true))
                        }
                    }
                    HStack(spacing: 6) {
                        Text("Opacity")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Darkroom.secondary)
                        Slider(
                            value: Binding(
                                get: { Double(model.maskOpacity) },
                                set: { model.setMaskOpacity(Float($0)) }
                            ),
                            in: 0.15...1.0
                        )
                        .controlSize(.mini)
                        Text(verbatim: "\(Int((model.maskOpacity * 100).rounded()))%")
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 32, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.20)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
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
                                .padding(.horizontal, 4)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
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

            if hasLoadedMasks,
               (model.activeMaskLayer == nil || model.activeMaskLayer?.source == .dips),
               let table = bundle.cellTable, !bundle.isStandardRGB {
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

                if !bundle.isLabelMask {
                    Button {
                        model.openCellposeForActiveRegion(restrictToROI: model.activeRegionContext != nil)
                    } label: {
                        Label("Segment…", systemImage: "brain.head.profile")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Run Cellpose / SAM segmentation (⌥⌘C)")
                }
            }

            if !bundle.isLabelMask {
                HStack(spacing: 5) {
                    Button {
                        model.presentImportMaskLayerPanel()
                    } label: {
                        Label("Import…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Import a label mask TIFF (*_mask.tif)")

                    if model.hasRemovedDiscoveredMaskLayers {
                        Button("Restore") {
                            model.restoreDiscoveredMaskLayers()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .help("Restore removed discovered mask layers from disk")
                    }

                    if model.maskLayers.count > 1 {
                        Spacer(minLength: 2)
                        Button("Clear All") {
                            model.clearAllMaskLayers()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .help("Remove all mask layers from view (⌘Z to undo)")
                    }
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
        let isPerCellRainbow = !model.customColoredMaskLayerIDs.contains(layer.id)
        let col = Color(
            red: Double((layer.colorARGB >> 16) & 0xFF) / 255.0,
            green: Double((layer.colorARGB >> 8) & 0xFF) / 255.0,
            blue: Double(layer.colorARGB & 0xFF) / 255.0
        )
        let flaggedCount = layer.flaggedCellIDs.subtracting(layer.excludedCellIDs).count
        let hiddenCount = layer.excludedCellIDs.count

        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Button {
                    colorPickerLayerID = (colorPickerLayerID == layer.id) ? nil : layer.id
                } label: {
                    Circle()
                        .fill(col)
                        .frame(width: 8.5, height: 8.5)
                        .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.7))
                        .opacity(isVisible ? 1 : 0.35)
                        .frame(width: 16, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Change \(layer.name) tint or reset to Per-Cell Rainbow")
                .popover(isPresented: Binding(
                    get: { colorPickerLayerID == layer.id },
                    set: { if !$0 { colorPickerLayerID = nil } }
                ), arrowEdge: .leading) {
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            model.resetMaskLayerColorToPerCell(layer.id)
                            colorPickerLayerID = nil
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(AngularGradient(
                                        colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red],
                                        center: .center
                                    ))
                                    .frame(width: 12, height: 12)
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 0.7))
                                Text("Per-Cell Rainbow")
                                    .font(.system(size: 11, weight: isPerCellRainbow ? .semibold : .medium))
                                    .foregroundStyle(Darkroom.text)
                                Spacer(minLength: 6)
                                if isPerCellRainbow {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                }
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4.5)
                            .background(RoundedRectangle(cornerRadius: 5).fill(isPerCellRainbow ? WorkbenchPalette.emerald.opacity(0.14) : Color.white.opacity(0.05)))
                            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isPerCellRainbow ? WorkbenchPalette.emerald.opacity(0.45) : Darkroom.hairline))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Color each cell with a distinct golden-ratio hue")

                        HStack(spacing: 6) {
                            ForEach(AppModel.roiPaletteNamed, id: \.argb) { sw in
                                let c = Color(
                                    red: Double((sw.argb >> 16) & 0xFF) / 255.0,
                                    green: Double((sw.argb >> 8) & 0xFF) / 255.0,
                                    blue: Double(sw.argb & 0xFF) / 255.0
                                )
                                let isSelectedSwatch = !isPerCellRainbow && layer.colorARGB == sw.argb
                                Button {
                                    model.setMaskLayerColor(layer.id, argb: sw.argb)
                                    colorPickerLayerID = nil
                                } label: {
                                    Circle().fill(c).frame(width: 16, height: 16)
                                        .overlay(Circle().strokeBorder(
                                            isSelectedSwatch ? Color.white : Color.white.opacity(0.2),
                                            lineWidth: isSelectedSwatch ? 2 : 0.8
                                        ))
                                        .frame(width: 20, height: 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(sw.name)
                            }
                        }
                    }
                    .padding(9)
                    .background(Darkroom.card)
                    .preferredColorScheme(.dark)
                }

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
                    HStack(spacing: 1) {
                        DarkroomEyeToggle(
                            isVisible: isVisible,
                            bordered: false,
                            helpText: isVisible ? "Hide \(layer.name)" : "Show \(layer.name)"
                        ) {
                            model.toggleMaskLayerVisibility(layer.id)
                        }

                        Button {
                            model.removeMaskLayer(layer.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Darkroom.tertiary)
                                .frame(width: 22, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Remove \(layer.name) from view (⌘Z to undo)")
                    }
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
                .padding(.leading, 18)
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(isActive ? Color.white.opacity(0.09) : Color.black.opacity(0.16)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isActive ? col.opacity(0.55) : Color.clear, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onTapGesture(count: 2) {
            model.selectMaskLayer(layer.id)
            model.openMaskManager()
            model.extractActiveMaskStats()
        }
        .onTapGesture {
            model.selectMaskLayer(layer.id)
        }
        .contextMenu {
            Button("Select") {
                model.selectMaskLayer(layer.id)
            }
            if !bundle.isLabelMask {
                Button("Toggle Visibility") {
                    model.toggleMaskLayerVisibility(layer.id)
                }
                Button("Duplicate") {
                    model.duplicateMaskLayer(layer.id)
                }
            }
            Button("Save as TIFF…") {
                model.saveMaskLayer(layer.id)
            }
            if !bundle.isLabelMask {
                Button("Reset to Per-Cell Rainbow") {
                    model.resetMaskLayerColorToPerCell(layer.id)
                }
                .disabled(isPerCellRainbow)
                Divider()
                Button("Remove Layer", role: .destructive) {
                    model.removeMaskLayer(layer.id)
                }
                Button("Clear All Masks", role: .destructive) {
                    model.clearAllMaskLayers()
                }
            }
        }
        .help("\(layer.name) (\(layer.source.rawValue)) — click to select, double-click to inspect in Masks Manager")
    }

    private func sidebarImplicitMaskRow(title: String, count: Int, color: Color) -> some View {
        let isVisible = model.showMasks || bundle.isLabelMask
        return HStack(spacing: 6) {
            Circle()
                .fill(color)
                .frame(width: 8.5, height: 8.5)
                .opacity(isVisible ? 1 : 0.3)
            Text(verbatim: title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            Text(verbatim: "\(Fmt.grouped(count)) cell\(count == 1 ? "" : "s")")
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(WorkbenchPalette.emerald)
                .fixedSize()
            if !bundle.isLabelMask {
                HStack(spacing: 1) {
                    DarkroomEyeToggle(
                        isVisible: isVisible,
                        bordered: false,
                        helpText: isVisible ? "Hide \(title)" : "Show \(title)"
                    ) {
                        model.toggleMasks()
                    }

                    Button {
                        model.syncMaskLayersFromBundle()
                        if let firstID = model.maskLayers.first?.id {
                            model.removeMaskLayer(firstID)
                        } else {
                            model.clearAllMaskLayers()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Remove \(title) from view (⌘Z to undo)")
                }
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4.5)
        .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(color.opacity(0.45), lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onTapGesture(count: 2) {
            model.syncMaskLayersFromBundle()
            model.openMaskManager()
            model.extractActiveMaskStats()
        }
        .onTapGesture {
            model.syncMaskLayersFromBundle()
        }
        .help("Click to select \(title), double-click to inspect in Masks Manager")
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

    private var activeCropRect: CGRect? {
        guard let r = model.spotROIRect,
              r.width >= AppModel.minROISizePx,
              r.height >= AppModel.minROISizePx else { return nil }
        return r
    }

    var body: some View {
        let count = model.managedROIs.count
        let crop = activeCropRect
        let flaggedCount = model.managedROIs.filter(\.isFlagged).count
        let hiddenCount = model.managedROIs.filter { !$0.isVisible }.count
        let summaryText: String = {
            if count > 0, crop != nil {
                return "\(count) ROI\(count == 1 ? "" : "s") + Crop"
            }
            if count > 0 {
                return "\(count) ROI\(count == 1 ? "" : "s")"
            }
            if crop != nil {
                return "Crop Box"
            }
            return "None"
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "selection.pin.in.out")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(((count > 0 && model.showManagedROIs) || crop != nil) ? Darkroom.text : Darkroom.secondary)
                Text("ROIs")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: summaryText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle((count > 0 || crop != nil) ? Darkroom.secondary : Darkroom.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if count > 0 {
                    DarkroomEyeToggle(
                        isVisible: model.showManagedROIs,
                        bordered: true,
                        helpText: model.showManagedROIs
                            ? "ROIs visible on canvas — click to hide"
                            : "ROIs hidden — click to show"
                    ) {
                        model.setShowManagedROIs(!model.showManagedROIs)
                    }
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
            }

            if let crop {
                HStack(spacing: 5) {
                    Image(systemName: "crop")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.amber)
                    Text(verbatim: "Crop Box · \(Int(crop.width.rounded()))×\(Int(crop.height.rounded())) px")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    Button("Keep (T)") {
                        model.addCurrentSelectionToROIManager()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .help("Promote Crop Box into ROI Manager (T)")
                    Button {
                        model.clearSpotROIRect()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Clear temporary Crop Box (⌘Z to undo)")
                }
                .padding(.horizontal, 7).padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 5).fill(Darkroom.amber.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Darkroom.amber.opacity(0.32)))
            }

            if !model.managedROIs.isEmpty {
                VStack(spacing: 4) {
                    ForEach(Array(model.managedROIs.prefix(5))) { roi in
                        sidebarROIRow(roi)
                    }
                    if model.managedROIs.count > 5 {
                        Button {
                            model.openROIManager()
                        } label: {
                            Text(verbatim: "+\(model.managedROIs.count - 5) more ROI\(model.managedROIs.count - 5 == 1 ? "" : "s") — open ROI Manager…")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Darkroom.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    quickRectButton
                    quickImportROIButton
                    roiManagerButton
                }
                VStack(spacing: 5) {
                    roiManagerButton
                    HStack(spacing: 5) {
                        quickRectButton
                        quickImportROIButton
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card.opacity(0.88)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private var quickRectButton: some View {
        Button {
            let nextTool: ROIDrawTool = (model.roiDrawTool == .rectangle) ? .none : .rectangle
            model.setROIDrawTool(nextTool)
            if nextTool == .rectangle {
                model.window?.makeKeyAndOrderFront(nil)
                model.window?.makeFirstResponder(model.canvas)
            }
        } label: {
            Label("Rect", systemImage: ROIDrawTool.rectangle.symbol)
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.roiDrawTool == .rectangle))
        .fixedSize()
        .help("Draw a rectangle ROI on the canvas")
    }

    private var quickImportROIButton: some View {
        Button {
            model.presentImportROIPanel()
        } label: {
            Label("Import…", systemImage: "square.and.arrow.down")
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
        .fixedSize()
        .help("Import Fiji / ImageJ .roi or RoiSet.zip")
    }

    private var roiManagerButton: some View {
        Button {
            model.toggleROIManager()
        } label: {
            Label("ROI Manager…", systemImage: "selection.pin.in.out")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showROIManager))
        .help("Open ROI Manager (⇧⌘R)")
    }

    private func sidebarROIRow(_ roi: ImageJROI) -> some View {
        let isSelected = model.selectedROIID == roi.id || model.selectedROIIDs.contains(roi.id)
        let isVisible = roi.isVisible && model.showManagedROIs
        let col = Color(
            red: Double((roi.strokeColorARGB >> 16) & 0xFF) / 255.0,
            green: Double((roi.strokeColorARGB >> 8) & 0xFF) / 255.0,
            blue: Double(roi.strokeColorARGB & 0xFF) / 255.0
        )

        return HStack(spacing: 6) {
            Circle()
                .fill(col)
                .frame(width: 7.5, height: 7.5)
                .opacity(isVisible ? 1 : 0.3)
            Text(verbatim: roi.name)
                .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isVisible ? Darkroom.text : Darkroom.tertiary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if roi.isFlagged {
                Image(systemName: "flag.fill")
                    .font(.system(size: 8.5))
                    .foregroundStyle(Darkroom.amber)
            }
            HStack(spacing: 1) {
                DarkroomEyeToggle(
                    isVisible: isVisible,
                    bordered: false,
                    helpText: isVisible ? "Hide \(roi.name)" : "Show \(roi.name)"
                ) {
                    model.toggleManagedROIVisibility(roi.id)
                }

                Button {
                    model.removeManagedROI(roi.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Delete \(roi.name) (⌘Z to undo)")
            }
        }
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 5).fill(isSelected ? Color.white.opacity(0.09) : Color.black.opacity(0.16)))
        .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(isSelected ? col.opacity(0.55) : Color.clear, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 5))
        .onTapGesture(count: 2) {
            model.zoomToManagedROI(roi.id)
        }
        .onTapGesture {
            model.selectROI(roi.id)
        }
        .help("\(roi.name) (\(roi.type.displayName)) — click to select, double-click to zoom")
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

            // Primary Tools & Quantification (1-column full-width list — zero truncation at 280 pt!)
            VStack(alignment: .leading, spacing: 6) {
                Text("Tools")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .padding(.horizontal, 2)

                VStack(spacing: 0) {
                    SidebarToolRow(
                        title: "Cellpose / SAM",
                        symbol: "brain.head.profile",
                        shortcut: "⌥⌘C",
                        isActive: false,
                        helpText: "Run Cellpose / SAM segmentation (⌥⌘C)"
                    ) {
                        model.openCellposeForActiveRegion(restrictToROI: model.activeRegionContext != nil)
                    }

                    if !bundle.isStandardRGB {
                        Rectangle().fill(Darkroom.hairline).frame(height: 1)
                        SidebarToolRow(
                            title: "Spots & RS-FISH",
                            symbol: "sparkles",
                            shortcut: "⇧⌘O",
                            isActive: model.showSpotManager,
                            helpText: "Open unified Spots & RS-FISH workspace — DoG + RS, Fiji RS-FISH, layers, PSF & Overlap (⇧⌘O)"
                        ) {
                            model.openSpotManager(tab: .layers)
                        }
                    }

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                    SidebarToolRow(
                        title: "Threshold & Colocalization",
                        symbol: "waveform.path.ecg",
                        shortcut: "⇧⌘T",
                        isActive: model.showAnalysisStudio || model.thresholdEnabled,
                        helpText: "Threshold and 2D Colocalization (⇧⌘T)"
                    ) {
                        model.toggleAnalysisStudio()
                    }

                    if !bundle.isStandardRGB {
                        Rectangle().fill(Darkroom.hairline).frame(height: 1)
                        SidebarToolRow(
                            title: "DIPS Pipeline Runner",
                            symbol: "play.rectangle",
                            shortcut: "⇧⌘D",
                            isActive: model.openWorkbenchWindows.contains(.runner),
                            helpText: "Open DIPS Pipeline Runner (⇧⌘D)"
                        ) {
                            model.openRunner()
                        }
                    }

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                    SidebarToolRow(
                        title: "Trim Black Borders",
                        symbol: "crop.rotate",
                        shortcut: nil,
                        isActive: false,
                        helpText: "Detect and trim black stitched outer borders until every row and column has complete signal"
                    ) {
                        model.previewBlackBorderTrim()
                    }

                    if model.canOpenZOrtho {
                        Rectangle().fill(Darkroom.hairline).frame(height: 1)
                        SidebarToolRow(
                            title: "3D Orthogonal Z-View",
                            symbol: "cube",
                            shortcut: "⌥⌘Z",
                            isActive: model.openWorkbenchWindows.contains(.zOrtho),
                            helpText: "3D Orthogonal XY/XZ/YZ Z-View (⌥⌘Z)"
                        ) {
                            model.openZOrthoForSelectedCell()
                        }
                    }

                    if !bundle.isStandardRGB {
                        if model.canInspectProcessCorrection {
                            Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            SidebarToolRow(
                                title: "Process QC (FFC & CA)",
                                symbol: "wand.and.rays",
                                shortcut: "⌥⌘P",
                                isActive: model.showProcessInspector,
                                helpText: "Inspect Flat-Field & Chromatic Aberration corrections (⌥⌘P)"
                            ) {
                                model.openProcessInspector()
                            }
                        }

                        if bundle.stitchOverlay != nil {
                            Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            SidebarToolRow(
                                title: "Stitch Graph & Pre-Stitch",
                                symbol: "point.3.connected.trianglepath.dotted",
                                shortcut: "⌥⌘S",
                                isActive: model.showStitchInspector,
                                helpText: "Open Stitch Graph & Pre-Stitch Inspector (⌥⌘S)"
                            ) {
                                model.openStitchInspector()
                            }

                            Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            SidebarToolRow(
                                title: "Stitch Seams Overlay",
                                symbol: "square.grid.3x3",
                                shortcut: "S",
                                isActive: model.showStitchSeams,
                                helpText: "Toggle stitching seam overlap corridors (S)"
                            ) {
                                model.toggleSeams()
                            }
                        }

                        if model.canOpenIMSTileGrid {
                            Rectangle().fill(Darkroom.hairline).frame(height: 1)
                            SidebarToolRow(
                                title: "Raw .ims Tile Grid",
                                symbol: "square.grid.3x3.topleft.filled",
                                shortcut: "⌥⌘I",
                                isActive: model.showIMSTileGrid,
                                helpText: "Open Raw .ims Tile Grid Inspector (⌥⌘I)"
                            ) {
                                model.openIMSTileGrid()
                            }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card.opacity(0.88)))
                .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))
            }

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
                            DarkroomTogglePill(
                                "Wipe",
                                systemImage: "rectangle.split.2x1",
                                isOn: model.activeCompare == .wipe,
                                helpText: "Compare with Wipe (W)"
                            ) {
                                model.toggleCompare(.wipe)
                            }
                            .disabled(model.splitGrid)

                            DarkroomTogglePill(
                                "Residual",
                                systemImage: "plusminus",
                                isOn: model.activeCompare == .difference,
                                helpText: "Inspect signed pixel residual (D)"
                            ) {
                                model.toggleCompare(.difference)
                            }
                            .disabled(model.splitGrid)
                        }
                        if showRawBlink {
                            DarkroomTogglePill(
                                "Raw",
                                isOn: model.showRaw,
                                helpText: "Toggle raw sibling view (Space blinks)"
                            ) {
                                model.toggleRawBlink()
                            }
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
                    DarkroomSegmentedSwitch(
                        options: [(true, "F/F₀"), (false, "Raw")],
                        selection: $normalized,
                        helpText: "Switch between normalized F/F₀ and raw uint16 intensity"
                    )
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
            DarkroomEyeToggle(
                isVisible: model.showSpotiflowOverlay,
                bordered: true,
                helpText: model.showSpotiflowOverlay
                    ? "Spots visible on canvas — click to hide (O)"
                    : "Spots hidden — click to show (O)"
            ) {
                model.toggleSpots()
            }
        } content: {
            HStack(spacing: 5) {
                Button { model.openSpotManager(tab: .layers) } label: {
                    Label("Spots…", systemImage: "sparkles")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showSpotManager && model.activeSpotsTab == .layers))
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
                        let rowVisible = isVisible && model.showSpotiflowOverlay
                        HStack(spacing: 6) {
                            Circle()
                                .fill(col)
                                .frame(width: 7, height: 7)
                                .opacity(rowVisible ? 1 : 0.3)
                            Text(verbatim: name)
                                .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                                .foregroundStyle(rowVisible ? Darkroom.text : Darkroom.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                            Text(verbatim: cntStr)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize()
                            HStack(spacing: 1) {
                                DarkroomEyeToggle(
                                    isVisible: rowVisible,
                                    bordered: false,
                                    helpText: rowVisible ? "Hide \(name)" : "Show \(name)"
                                ) {
                                    model.toggleSpotLayerVisibility(run.id)
                                }
                                Button {
                                    model.removeSpotLayer(run.id)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(Darkroom.tertiary)
                                        .frame(width: 22, height: 22)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help("Remove \(name) from session")
                            }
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
                                .padding(.horizontal, 4)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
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
                                DarkroomSoloButton(
                                    isSoloed: solo,
                                    helpText: "Solo \(ch.label) spots"
                                ) {
                                    model.soloSpotChannel(ch.id)
                                }
                            }
                        }
                        DarkroomTogglePill(
                            nil,
                            systemImage: "link",
                            isOn: model.spotSyncWithImageChannels,
                            helpText: "Sync visible spot channels with the image's visible/soloed channels"
                        ) {
                            model.toggleSpotSyncWithImageChannels()
                        }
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
                        DarkroomTogglePill(
                            "Wipe",
                            isOn: model.activeCompare == .wipe,
                            helpText: "Compare with Wipe (W)"
                        ) {
                            model.toggleCompare(.wipe)
                        }
                        DarkroomTogglePill(
                            "Anaglyph",
                            isOn: model.activeCompare == .anaglyph,
                            helpText: "Compare with Cyan/Magenta Anaglyph"
                        ) {
                            model.toggleCompare(.anaglyph)
                        }
                        DarkroomTogglePill(
                            "Blink",
                            isOn: model.showPartnerBlink,
                            helpText: "Blink full-frame Primary ↔ Partner (Space)"
                        ) {
                            model.togglePartnerBlink()
                        }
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
                                DarkroomEyeToggle(
                                    isVisible: pch.isVisible,
                                    bordered: true,
                                    helpText: pch.isVisible ? "Hide \(pch.label)" : "Show \(pch.label)"
                                ) {
                                    model.setPartnerChannelVisible(idx, !pch.isVisible)
                                }
                                if model.partnerChannelStates.count > 1 {
                                    DarkroomSoloButton(
                                        isSoloed: model.isPartnerChannelSoloed(idx),
                                        helpText: "Solo partner channel \(pch.label)"
                                    ) {
                                        model.soloPartnerChannel(idx)
                                    }
                                }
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

private struct SidebarToolRow: View {
    let title: String
    let symbol: String
    let shortcut: String?
    let isActive: Bool
    let helpText: String
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isActive ? WorkbenchPalette.emerald : Darkroom.secondary)
                    .frame(width: 16, alignment: .center)
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                    .foregroundStyle(isActive ? Color.white.opacity(0.96) : Darkroom.text)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 6)
                if isActive {
                    Circle()
                        .fill(WorkbenchPalette.emerald)
                        .frame(width: 5, height: 5)
                }
                if let shortcut {
                    Text(verbatim: shortcut)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .background(
                Color.white.opacity(isActive ? 0.10 : (isHovered ? 0.055 : 0.0))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(helpText)
    }
}

private struct ContrastStripButtonStyle: ButtonStyle {
    var active: Bool = false
    var iconOnly: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ContrastStripButtonBody(configuration: configuration, active: active, iconOnly: iconOnly)
    }
}

private struct ContrastStripButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let active: Bool
    let iconOnly: Bool

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    var body: some View {
        let fillOpacity: Double = active
            ? (configuration.isPressed ? 0.22 : (isHovered && isEnabled ? 0.19 : 0.15))
            : (configuration.isPressed ? 0.14 : (isHovered && isEnabled ? 0.10 : 0.05))
        let borderOpacity: Double = active
            ? (isHovered && isEnabled ? 0.44 : 0.36)
            : (isHovered && isEnabled ? 0.20 : 0.11)

        configuration.label
            .font(.system(size: 11, weight: active ? .semibold : .medium))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, iconOnly ? 5.5 : 6.5)
            .padding(.vertical, 4)
            .foregroundStyle(active ? Color.white.opacity(0.96) : Darkroom.text)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.white.opacity(fillOpacity)))
            .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Color.white.opacity(borderOpacity)))
            .opacity(isEnabled ? 1.0 : 0.36)
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
    }
}

// MARK: - 3. Sticky Channels Header + Global Contrast Bar

private struct ChannelsStickyHeader: View {
    let model: AppModel
    let bundle: ChannelBundle
    @Binding var showFilterField: Bool
    @Binding var channelFilter: String
    @ViewState private var showPalettePopover = false
    @ViewState private var showDensityPopover = false
    @ViewState private var nuclearPaletteMode: NuclearPaletteMode = .auto

    private enum NuclearPaletteMode: Int, Hashable {
        case auto = 0
        case gray = 1
        case blue = 2

        var neutralNuclearOverride: Bool? {
            switch self {
            case .auto: return nil
            case .gray: return true
            case .blue: return false
            }
        }
    }

    private var channelOpticalHints: [ChannelOpticalHint] {
        bundle.channels.map { ChannelOpticalHint(label: $0.label, wavelengthNm: $0.wavelengthNm) }
    }

    private var hasNuclearChannel: Bool {
        bundle.channels.contains { ch in
            if let nm = ch.wavelengthNm, nm > 0 { return nm < 450 }
            let lower = ch.label.lowercased()
            return lower.contains("dapi") || lower.contains("hoechst") || lower.contains("405")
        }
    }

    private var effectiveNuclearOverride: Bool? {
        hasNuclearChannel ? nuclearPaletteMode.neutralNuclearOverride : nil
    }

    private var mergeCollisionWarning: String? {
        let effectiveTints: [ChannelTint] = bundle.channels.map { ch in
            ch.display.lut == .grayscale ? .gray : ch.display.tint
        }
        let visibleIndices = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
        return ColorHarmonyPalette.detectMergeCollisionWarning(
            tints: effectiveTints,
            visibleIndices: visibleIndices
        )
    }

    private var compactChannelOrderHint: String? {
        guard bundle.channels.count >= 2, bundle.channels.count <= 6 else { return nil }
        let tags: [String] = bundle.channels.map { ch in
            if let nm = ch.wavelengthNm, nm > 0 { return "\(nm)" }
            let trimmed = ch.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.count <= 6 ? trimmed : String(trimmed.prefix(5)) + "…"
        }
        return tags.joined(separator: "·")
    }

    private func isPaletteActive(_ palette: ColorHarmonyPalette, mappedTints: [ChannelTint]) -> Bool {
        guard !bundle.channels.isEmpty else { return false }
        guard bundle.channels.allSatisfy({ $0.display.customLUTName == nil && $0.display.customLUTPath == nil }) else {
            return false
        }
        if palette == .allGrayscale {
            return bundle.channels.allSatisfy {
                $0.display.lut == .grayscale || ($0.display.lut == .tint && $0.display.tint == .gray)
            }
        }
        guard bundle.channels.allSatisfy({ $0.display.lut == .tint }) else { return false }
        let currentTints = bundle.channels.map(\.display.tint)
        return currentTints == mappedTints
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
                        colorHarmonyPopoverContent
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
                    let densityIcon: String = {
                        switch densityOverride {
                        case nil: return "rectangle.topthird.inset.filled"
                        case false?: return "rectangle.grid.1x2"
                        case true?: return "list.bullet"
                        }
                    }()
                    let densityHelp: String = {
                        switch densityOverride {
                        case nil: return "Channel card density: Auto Focus (click to change · ⌥⌘L)"
                        case false?: return "Channel card density: Always Detailed (click to change · ⌥⌘L)"
                        case true?: return "Channel card density: Always Compact (click to change · ⌥⌘L)"
                        }
                    }()
                    Button {
                        showDensityPopover.toggle()
                    } label: {
                        Image(systemName: densityIcon).font(.system(size: 10.5))
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: showDensityPopover))
                    .help(densityHelp)
                    .popover(isPresented: $showDensityPopover, arrowEdge: .leading) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("Channel Card Density")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                            densityOptionRow(
                                title: "Auto (Focus Active)",
                                detail: "Expand selected channel, keep others compact",
                                symbol: "rectangle.topthird.inset.filled",
                                selected: densityOverride == nil
                            ) {
                                model.setCompactChannelCards(nil)
                                showDensityPopover = false
                            }
                            densityOptionRow(
                                title: "Always Detailed",
                                detail: "Expand every channel card",
                                symbol: "rectangle.grid.1x2",
                                selected: densityOverride == false
                            ) {
                                model.setCompactChannelCards(false)
                                showDensityPopover = false
                            }
                            densityOptionRow(
                                title: "Always Compact",
                                detail: "Collapse all channel rows (⌥⌘L)",
                                symbol: "list.bullet",
                                selected: densityOverride == true
                            ) {
                                model.setCompactChannelCards(true)
                                showDensityPopover = false
                            }
                        }
                        .padding(11)
                        .frame(width: 248)
                        .background(Darkroom.card)
                    }
                }
            }

            HStack(spacing: isNarrow ? 2.5 : 3) {
                if bundle.isStandardRGB {
                    Button("Linear 0–65535") { model.resetLinearAll() }
                        .buttonStyle(ContrastStripButtonStyle())
                } else {
                    Button("1–99%") { model.autoWindowAll() }
                        .buttonStyle(ContrastStripButtonStyle(active: model.isAutoWindowAll))
                        .help("Auto 1–99% across all channels (A)")
                    DarkroomTogglePill(
                        "Smart",
                        isOn: model.smartAutoLevelAll > 0,
                        helpText: "Toggle Smart Brightness on/off (⇧A)"
                    ) {
                        model.smartBrightnessAll()
                    }
                    DarkroomTogglePill(
                        "Full",
                        isOn: model.isFullWindowAll,
                        helpText: "Toggle Full data range on/off (⇧F)"
                    ) {
                        model.toggleFullWindowAll()
                    }
                    DarkroomTogglePill(
                        nil,
                        systemImage: model.isContrastLocked ? "lock.fill" : "lock.open",
                        isOn: model.isContrastLocked,
                        activeTint: Darkroom.amber,
                        helpText: model.isContrastLocked
                            ? "Contrast locked across FOVs — click to unlock (⌘K)"
                            : "Lock B/W, γ & LUT across FOVs (⌘K)"
                    ) {
                        model.toggleContrastLock()
                    }
                }
                Spacer(minLength: 2)
                DarkroomTogglePill(
                    "Clip",
                    systemImage: "exclamationmark.square",
                    isOn: model.showClipOverlay,
                    activeTint: Darkroom.amber,
                    helpText: "HiLo clipping & 65535 saturation overlay (C)"
                ) {
                    model.toggleClipOverlay()
                }
                Button { model.resetDisplayAll() } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 10.5))
                }
                .buttonStyle(ContrastStripButtonStyle(iconOnly: true))
                .help("Reset all channels to visible, 1–99%, γ 1.00, Tint LUT")
            }
        }
        .padding(.horizontal, isNarrow ? 8 : 10)
        .padding(.vertical, 8)
        .background(Darkroom.sidebar.opacity(0.98))
        .overlay(alignment: .bottom) { Rectangle().fill(Darkroom.hairline).frame(height: 1) }
    }

    private var colorHarmonyPopoverContent: some View {
        let hints = channelOpticalHints
        let nuclearOverride = effectiveNuclearOverride
        let warning = mergeCollisionWarning
        let orderHint = compactChannelOrderHint

        return VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Text("Color Palettes")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer(minLength: 4)
                if let orderHint {
                    Text(verbatim: orderHint)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            if let warning {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.amber)
                        .padding(.top, 1)
                    Text(verbatim: warning)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.amber.opacity(0.13)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.amber.opacity(0.35), lineWidth: 0.75))
            }

            if hasNuclearChannel {
                HStack(spacing: 6) {
                    Text("DAPI:")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    Spacer(minLength: 4)
                    DarkroomSegmentedSwitch(
                        options: [
                            (NuclearPaletteMode.auto, "Auto"),
                            (NuclearPaletteMode.gray, "Gray"),
                            (NuclearPaletteMode.blue, "Blue"),
                        ],
                        selection: $nuclearPaletteMode,
                        compact: true,
                        helpText: "Auto follows each palette's optical default; Gray or Blue overrides nuclear 405 nm / DAPI live"
                    )
                }
            }

            VStack(spacing: 4) {
                ForEach(ColorHarmonyPalette.allCases) { palette in
                    let mapped = palette.assignTints(for: hints, neutralNuclear: nuclearOverride)
                    let active = isPaletteActive(palette, mappedTints: mapped)
                    let shownDots = Array(mapped.prefix(6))
                    let overflowCount = max(0, mapped.count - shownDots.count)

                    Button {
                        model.applyColorHarmonyPalette(palette, neutralNuclear: nuclearOverride)
                        showPalettePopover = false
                    } label: {
                        HStack(spacing: 8) {
                            HStack(spacing: 3) {
                                ForEach(Array(shownDots.enumerated()), id: \.offset) { _, tint in
                                    Circle()
                                        .fill(tint.color)
                                        .frame(width: 8, height: 8)
                                        .overlay(
                                            Circle()
                                                .strokeBorder(Color.white.opacity(tint == .gray ? 0.28 : 0.12), lineWidth: 0.5)
                                        )
                                }
                                if overflowCount > 0 {
                                    Text(verbatim: "+\(overflowCount)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                            }
                            .frame(minWidth: 44, alignment: .leading)

                            VStack(alignment: .leading, spacing: 1.5) {
                                HStack(spacing: 5) {
                                    Text(verbatim: palette.displayName)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(Darkroom.text)
                                        .lineLimit(1)
                                    if palette.isColorblindFriendly && palette != .allGrayscale {
                                        Text("CB-Safe")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(WorkbenchPalette.emerald)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 0.5)
                                            .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                                    }
                                }
                                Text(verbatim: palette.subtitle)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }
                            Spacer(minLength: 4)
                            if active {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10.5, weight: .bold))
                                    .foregroundStyle(WorkbenchPalette.emerald)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(active ? WorkbenchPalette.emerald.opacity(0.12) : Color.white.opacity(0.045))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .strokeBorder(active ? WorkbenchPalette.emerald.opacity(0.35) : Color.clear, lineWidth: 0.75)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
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
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5.5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.05)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(11)
        .frame(width: 324)
        .background(Darkroom.card)
    }

    private func densityOptionRow(
        title: String,
        detail: String,
        symbol: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selected ? WorkbenchPalette.emerald : Darkroom.secondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: detail)
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(WorkbenchPalette.emerald)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(selected ? Color.white.opacity(0.10) : Color.white.opacity(0.035)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showMaskManager))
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
                DarkroomEyeToggle(
                    isVisible: d.isVisible,
                    bordered: true,
                    helpText: index < 9
                        ? (d.isVisible ? "Hide channel (\(index + 1))" : "Show channel (\(index + 1))")
                        : (d.isVisible ? "Hide channel" : "Show channel")
                ) {
                    model.toggleVisibility(index)
                }
                if (model.bundle?.channels.count ?? 0) > 1 {
                    DarkroomSoloButton(
                        isSoloed: model.isSoloed(index),
                        helpText: index < 9 ? "Solo channel (⌥\(index + 1))" : "Solo channel"
                    ) {
                        model.solo(index)
                    }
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
    @ViewState private var showChannelPresetsPopover = false
    @FocusState private var focusedField: WindowField?

    private var activePresetChipLabel: String {
        if model.smartAutoLevel(channel: index) > 0 { return "Smart" }
        if model.isPresetActive(.log, channel: index) { return "Log γ" }
        if model.isPresetActive(.full, channel: index) { return "Full" }
        if model.isPresetActive(.p1to99, channel: index) { return "1–99%" }
        return useFullAxis ? "16-bit" : "Range"
    }

    private var hasModifiedPresetOrAxis: Bool {
        model.smartAutoLevel(channel: index) > 0
            || model.isPresetActive(.log, channel: index)
            || model.isPresetActive(.full, channel: index)
            || useFullAxis
    }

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
                DarkroomEyeToggle(
                    isVisible: d.isVisible,
                    bordered: true,
                    helpText: index < 9
                        ? (d.isVisible ? "Hide channel (\(index + 1))" : "Show channel (\(index + 1))")
                        : (d.isVisible ? "Hide channel" : "Show channel")
                ) {
                    model.toggleVisibility(index)
                }
                if (model.bundle?.channels.count ?? 0) > 1 {
                    DarkroomSoloButton(
                        isSoloed: model.isSoloed(index),
                        helpText: index < 9 ? "Solo channel (⌥\(index + 1))" : "Solo channel"
                    ) {
                        model.solo(index)
                    }
                }
                if let onCollapseToCompact {
                    Button(action: onCollapseToCompact) {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 18, height: 22)
                            .contentShape(Rectangle())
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
                    .foregroundStyle(abs(d.gamma - 1.0) > 0.01 ? Darkroom.amber : Darkroom.secondary)
                    .frame(width: 32, alignment: .trailing)
                    .onTapGesture(count: 2) {
                        model.recordUndo("Reset Ch \(index + 1) Gamma")
                        model.setGamma(index, 1.0)
                    }
                    .help("Double-click to reset γ to 1.00")

                Button {
                    showChannelPresetsPopover.toggle()
                } label: {
                    HStack(spacing: 3) {
                        Text(verbatim: activePresetChipLabel)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                }
                .buttonStyle(ContrastStripButtonStyle(active: showChannelPresetsPopover || hasModifiedPresetOrAxis))
                .help("Channel contrast presets (1–99%, Smart, Full, Log γ) & histogram axis")
                .popover(isPresented: $showChannelPresetsPopover, arrowEdge: .leading) {
                    channelPresetsPopover
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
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

    private var channelPresetsPopover: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "\(channel.label) Contrast")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)

            channelPresetRow(
                title: "1–99% Auto",
                detail: "Standard percentile stretch",
                active: model.isPresetActive(.p1to99, channel: index)
            ) {
                model.applyPreset(.p1to99, channel: index)
                showChannelPresetsPopover = false
            }

            channelPresetRow(
                title: "Smart Brightness",
                detail: "Suppresses background haze",
                active: model.smartAutoLevel(channel: index) > 0
            ) {
                model.smartBrightness(channel: index)
                showChannelPresetsPopover = false
            }

            channelPresetRow(
                title: "Full Data Range",
                detail: "Min to max observed intensity",
                active: model.isPresetActive(.full, channel: index)
            ) {
                model.applyPreset(.full, channel: index)
                showChannelPresetsPopover = false
            }

            if model.bundle?.isStandardRGB == true {
                channelPresetRow(
                    title: "Linear 0–65,535",
                    detail: "Identity RGB transfer",
                    active: false
                ) {
                    model.resetLinear(index)
                    showChannelPresetsPopover = false
                }
            }

            channelPresetRow(
                title: "Log γ (0.45 ↔ 1.00)",
                detail: "Lift dim cytoplasmic signal",
                active: model.isPresetActive(.log, channel: index)
            ) {
                model.applyPreset(.log, channel: index)
                showChannelPresetsPopover = false
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)
                .padding(.vertical, 2)

            Text("Histogram Axis")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            HStack(spacing: 4) {
                Button("Data") {
                    if useFullAxis { model.toggleFullAxis(channel) }
                    showChannelPresetsPopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: !useFullAxis, fill: true))
                .help("Data-adaptive range (\(Fmt.grouped(channel.stats.adaptiveDomainMin))–\(Fmt.grouped(channel.stats.adaptiveDomainMax)))")

                Button("Full 16-bit") {
                    if !useFullAxis { model.toggleFullAxis(channel) }
                    showChannelPresetsPopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: useFullAxis, fill: true))
                .help("Full 0–65,535 uint16 axis")
            }
        }
        .padding(11)
        .frame(width: 224)
        .background(Darkroom.card)
    }

    private func channelPresetRow(
        title: String,
        detail: String,
        active: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: detail)
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                }
                Spacer(minLength: 4)
                if active {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(WorkbenchPalette.emerald)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(active ? Color.white.opacity(0.10) : Color.white.opacity(0.035)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
    @ViewState private var showSavePopover = false

    var body: some View {
        let compactShortcuts = model.sidebarWidth < 296
        let iconOnlySettings = model.sidebarWidth < 252
        HStack(spacing: compactShortcuts ? 7 : 8) {
            Button {
                model.openShortcuts()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "keyboard").font(.system(size: 11))
                    if !compactShortcuts {
                        Text("Shortcuts")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Text("?")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 4.5).padding(.vertical, 0.5)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.white.opacity(0.08)))
                }
                .foregroundStyle(Darkroom.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Keyboard Shortcuts (?)")

            Spacer(minLength: 4)

            if model.canUndo {
                Button { model.performUndo() } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Undo \(model.undoActionName ?? "") (⌘Z)")
            }

            Button {
                showSavePopover.toggle()
            } label: {
                HStack(spacing: 3.5) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 11))
                    Text("Save")
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.up").font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .foregroundStyle(showSavePopover ? Darkroom.text : Darkroom.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Save Image / Dataset (⌘S) or Save Project (⌃⌘S)")
            .popover(isPresented: $showSavePopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        showSavePopover = false
                        model.presentSaveDatasetPanel()
                    } label: {
                        HStack(spacing: 8) {
                            Label("Save Image / Dataset…", systemImage: "square.and.arrow.down")
                            Spacer(minLength: 8)
                            Text("⌘S")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))

                    Button {
                        showSavePopover = false
                        model.presentSaveProjectPanel()
                    } label: {
                        HStack(spacing: 8) {
                            Label("Save Project…", systemImage: "folder.badge.gearshape")
                            Spacer(minLength: 8)
                            Text("⌃⌘S")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                }
                .padding(8)
                .frame(width: 220)
                .background(Darkroom.card)
            }

            Button {
                model.openPreferences()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "gearshape").font(.system(size: 11))
                    if !iconOnlySettings {
                        Text("Settings")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .foregroundStyle(Darkroom.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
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
