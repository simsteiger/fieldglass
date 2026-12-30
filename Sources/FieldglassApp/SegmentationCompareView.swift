import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Interactive Segmentation Comparison & Sensitivity Analysis View
//
// Embedded directly inside MaskManagerView (`Detail | Summary | Scatter & Gate | Compare`) when >= 2 mask
// layers exist. Every headline metric card is clickable: filtering the per-cell drilldown table AND
// highlighting the exact affected Mask A cell IDs directly on the live Metal GPU canvas.

enum SegCompareFilterKind: String, CaseIterable, Identifiable {
    case all = "All"
    case split = "Split"
    case merged = "Merged"
    case onlyInA = "A only"
    case boundaryShifted = "Boundary Δ"
    case spotReassigned = "Spots Changed"
    case classChanged = "Class Changed"
    case matched = "Matched"

    var id: String { rawValue }
}

@Observable
@MainActor
final class SegmentationCompareState {
    var layerAID: UUID? = nil
    var layerBID: UUID? = nil
    var lastReportedLayerAID: UUID? = nil
    var lastReportedLayerBID: UUID? = nil
    var minIoU: Double = 0.15
    var restrictToROIBounds: Bool = false
    var activeFilter: SegCompareFilterKind = .all
    var pendingFilterAfterSwap: SegCompareFilterKind? = nil
    var activeHighlightLabel: String? = nil
    var report: SegmentationSensitivityReport? = nil
    var isComputing: Bool = false
    var computedKey: String = ""
    var inFlightKey: String = ""
    var sortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "status", direction: .ascending)
    var selectedRowID: String? = nil
    var lastLoadToken: Int? = nil

    @ObservationIgnored var computeTask: Task<Void, Never>? = nil

    nonisolated init() {}

    func cancelComputation() {
        computeTask?.cancel()
        computeTask = nil
        inFlightKey = ""
        isComputing = false
    }

    func resetForDatasetChange() {
        cancelComputation()
        layerAID = nil
        layerBID = nil
        lastReportedLayerAID = nil
        lastReportedLayerBID = nil
        restrictToROIBounds = false
        activeFilter = .all
        pendingFilterAfterSwap = nil
        activeHighlightLabel = nil
        selectedRowID = nil
        report = nil
        computedKey = ""
    }
}

private struct SegCompareStripViewportWidthKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct SegCompareStripTrailingEdgeKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

struct SegmentationCompareView: View {
    let model: AppModel
    private let externalState: SegmentationCompareState?
    @ViewState private var localState = SegmentationCompareState()

    @ViewState private var showLayerAPopover = false
    @ViewState private var showLayerBPopover = false
    @ViewState private var showIoUPopover = false
    @ViewState private var stripViewportWidth: CGFloat = 0
    @ViewState private var stripTrailingEdge: CGFloat = 0

    init(model: AppModel, state: SegmentationCompareState? = nil) {
        self.model = model
        self.externalState = state
    }

    private var state: SegmentationCompareState {
        externalState ?? localState
    }

    private var layers: [SegmentationMaskLayer] {
        model.maskLayers
    }

    private var resolvedLayerA: SegmentationMaskLayer? {
        if let id = state.layerAID, let match = layers.first(where: { $0.id == id }) {
            return match
        }
        return model.activeMaskLayer ?? layers.first
    }

    private var resolvedLayerB: SegmentationMaskLayer? {
        let aID = resolvedLayerA?.id
        if let id = state.layerBID, id != aID, let match = layers.first(where: { $0.id == id }) {
            return match
        }
        return layers
            .filter { $0.id != aID }
            .max(by: { $0.activeObjectCount < $1.activeObjectCount })
    }

    private var hasDimensionMismatch: Bool {
        guard let a = resolvedLayerA, let b = resolvedLayerB else { return false }
        return a.plane.width != b.plane.width || a.plane.height != b.plane.height
    }

    private var canRestrictToBBounds: Bool {
        guard let a = resolvedLayerA, let b = resolvedLayerB else { return false }
        return !Self.isROIScoped(a) && Self.isROIScoped(b)
    }

    private var effectiveRestrictToBBounds: Bool {
        canRestrictToBBounds && state.restrictToROIBounds
    }

    private var isStale: Bool {
        state.isComputing || (state.computedKey != requestKey)
    }

    private var scopeMismatchMessage: String? {
        guard let a = resolvedLayerA, let b = resolvedLayerB else { return nil }
        let aScoped = Self.isROIScoped(a)
        let bScoped = Self.isROIScoped(b)
        guard aScoped || bScoped else { return nil }
        let labelA = a.roiScopeLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Full Image"
        let labelB = b.roiScopeLabel?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Full Image"
        if aScoped && !bScoped {
            return "Scope caveat: Mask A is ROI-scoped (\(labelA)) while Mask B covers Full Image — B-only counts include cells outside the ROI."
        }
        if !aScoped && bScoped {
            if state.restrictToROIBounds {
                return "Scope restricted to Mask B’s active bounds (\(labelB)) — Mask A cells outside Mask B’s ROI are ignored."
            }
            return "Scope caveat: Mask A covers Full Image while Mask B is ROI-scoped (\(labelB)) — A-only counts include cells outside Mask B’s ROI."
        }
        if labelA != labelB {
            return "Scope caveat: Mask A (\(labelA)) and Mask B (\(labelB)) have different ROI scopes — unmatched counts may reflect non-overlapping regions."
        }
        return nil
    }

    private var spotFilterKey: String {
        guard let ds = model.effectiveSpotiflow else { return "none" }
        let runID = model.activeSpotiflowRun?.id ?? "direct"
        let hidden = model.effectiveHiddenSpotChannelLabels(for: ds, ignoringImageSync: true)
            .sorted()
            .joined(separator: ",")
        let overrides = model.spotChannelThresholds.isEmpty
            ? "u"
            : model.spotChannelThresholds.keys.sorted().map { ch in
                "\(ch)=\(String(format: "%.3f", model.spotChannelThresholds[ch] ?? model.spotProbThreshold))"
            }.joined(separator: ";")
        return "\(runID):\(ds.spots.count):\(model.spotCurationVersion):\(String(format: "%.4f", model.spotProbThreshold)):\(overrides):\(hidden)"
    }

    private var requestKey: String {
        guard let a = resolvedLayerA, let b = resolvedLayerB else { return "none|\(model.loadToken)" }
        let calX = model.bundle?.hasValidCalibration == true ? (model.bundle?.physicalSizeXUm ?? -1) : -1
        let calY = model.bundle?.hasValidCalibration == true ? (model.bundle?.effectivePhysicalSizeYUm ?? -1) : -1
        let exA = "\(a.excludedCellIDs.count):\(Self.setDigest(a.excludedCellIDs))"
        let exB = "\(b.excludedCellIDs.count):\(Self.setDigest(b.excludedCellIDs))"
        let clsA = "\(a.cellClasses.count):\(Self.classMapDigest(a.cellClasses))"
        let clsB = "\(b.cellClasses.count):\(Self.classMapDigest(b.cellClasses))"
        let roiTag = effectiveRestrictToBBounds ? "roiB" : "full"
        return "\(model.loadToken)|\(a.id.uuidString):\(a.name):r\(a.planeRevision)|\(b.id.uuidString):\(b.name):r\(b.planeRevision)|\(a.plane.width)x\(a.plane.height)|\(b.plane.width)x\(b.plane.height)|\(a.objectCount)|\(b.objectCount)|\(exA)|\(exB)|\(clsA)|\(clsB)|\(spotFilterKey)|\(String(format: "%.2f", state.minIoU))|\(roiTag)|\(String(format: "%.5f:%.5f", calX, calY))"
    }

    var body: some View {
        VStack(spacing: CGFloat(0)) {
            controlHeader
            Divider().overlay(Darkroom.hairline)

            if layers.count < 2 {
                emptyPairState
            } else if let a = resolvedLayerA, let b = resolvedLayerB, hasDimensionMismatch {
                VStack(spacing: CGFloat(8)) {
                    Image(systemName: "rectangle.dashed.and.paperclip")
                        .font(.system(size: CGFloat(20)))
                        .foregroundStyle(Darkroom.amber)
                    Text("Mask dimensions do not match")
                        .font(.system(size: CGFloat(12), weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text(verbatim: "\(a.name) (\(a.plane.width)×\(a.plane.height)) vs \(b.name) (\(b.plane.width)×\(b.plane.height))")
                        .font(.system(size: CGFloat(11), design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if state.isComputing && state.report == nil {
                VStack(spacing: CGFloat(10)) {
                    ProgressView().controlSize(.small)
                    Text("Comparing segmentations, boundary displacement & spot stability…")
                        .font(.system(size: CGFloat(11.5)))
                        .foregroundStyle(Darkroom.secondary)
                    Button("Cancel") {
                        cancelComputation()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let rep = state.report {
                VStack(spacing: CGFloat(0)) {
                    if let caveat = scopeMismatchMessage {
                        scopeCaveatBanner(caveat)
                        Divider().overlay(Darkroom.hairline)
                    }
                    let orderedRows = sortedComparisonRows(for: rep)
                    VStack(spacing: CGFloat(0)) {
                        metricStrip(for: rep)
                        Divider().overlay(Darkroom.hairline)
                        drilldownTable(for: rep, orderedRows: orderedRows)
                    }
                    .opacity(isStale ? 0.45 : 1.0)
                    .allowsHitTesting(!isStale)
                }
            } else {
                VStack(spacing: CGFloat(10)) {
                    Text("Comparison paused")
                        .font(.system(size: CGFloat(12), weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    Button("Run Comparison") {
                        recomputeIfNeeded(force: true)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            if let prevToken = state.lastLoadToken, prevToken != model.loadToken {
                state.resetForDatasetChange()
            }
            state.lastLoadToken = model.loadToken
            if let expected = state.activeHighlightLabel,
               model.cellHighlightSource != .compare(expected) {
                state.activeHighlightLabel = nil
            }
            syncDefaultLayerSelection()
            recomputeIfNeeded()
        }
        .onDisappear {
            cancelComputation()
        }
        .onChange(of: model.loadToken) { _, newToken in
            state.resetForDatasetChange()
            state.lastLoadToken = newToken
            syncDefaultLayerSelection()
            recomputeIfNeeded()
        }
        .onChange(of: requestKey) { _, _ in
            syncDefaultLayerSelection()
            recomputeIfNeeded()
        }
        .onChange(of: model.cellHighlightSource) { _, newValue in
            if let expected = state.activeHighlightLabel, newValue != .compare(expected) {
                state.activeHighlightLabel = nil
                if state.activeFilter != .all {
                    state.activeFilter = .all
                }
            }
        }
    }

    // MARK: - Controls Header

    private var controlHeader: some View {
        let exportRowsCount = state.report.map { filteredRows(for: $0).count } ?? 0
        let canExport = !isStale && exportRowsCount > 0

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: CGFloat(6)) {
                layerASelectorButton(compact: false)
                swapLayersButton
                layerBSelectorButton(compact: false)
                iouThresholdButton
                headerStatusBadge
                Spacer(minLength: CGFloat(4))
                exportActionButtons(exportRowsCount: exportRowsCount, canExport: canExport)
            }
            .frame(minWidth: CGFloat(740))

            VStack(alignment: .leading, spacing: CGFloat(5)) {
                HStack(spacing: CGFloat(6)) {
                    layerASelectorButton(compact: true)
                    swapLayersButton
                    layerBSelectorButton(compact: true)
                }
                HStack(spacing: CGFloat(6)) {
                    iouThresholdButton
                    headerStatusBadge
                    Spacer(minLength: CGFloat(4))
                    exportActionButtons(exportRowsCount: exportRowsCount, canExport: canExport)
                }
            }
        }
        .padding(.horizontal, CGFloat(12))
        .padding(.vertical, CGFloat(7))
        .background(Darkroom.sidebar.opacity(0.95))
    }

    private func layerASelectorButton(compact: Bool) -> some View {
        Button {
            showLayerAPopover.toggle()
        } label: {
            HStack(spacing: CGFloat(4)) {
                Text("A:")
                    .font(.system(size: CGFloat(10.5), weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                Text(verbatim: resolvedLayerA?.name ?? "Select A")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: compact ? .infinity : CGFloat(200), alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: CGFloat(10), weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: showLayerAPopover, fill: compact))
        .popover(isPresented: $showLayerAPopover, arrowEdge: .bottom) {
            layerPickerPopover(selectedID: resolvedLayerA?.id, excludingID: nil) { chosen in
                state.layerAID = chosen.id
                if state.layerBID == chosen.id {
                    state.layerBID = layers.first(where: { $0.id != chosen.id })?.id
                }
                state.restrictToROIBounds = false
                state.activeFilter = .all
                state.activeHighlightLabel = nil
                state.selectedRowID = nil
                if case .compare = model.cellHighlightSource {
                    model.clearCellHighlight()
                }
                showLayerAPopover = false
            }
        }
        .help("Reference mask (Mask A)")
    }

    private var swapLayersButton: some View {
        Button {
            swapLayers()
        } label: {
            Image(systemName: "arrow.left.arrow.right")
                .font(.system(size: CGFloat(10.5), weight: .semibold))
        }
        .buttonStyle(DarkroomButtonStyle(compact: true))
        .disabled(resolvedLayerA == nil || resolvedLayerB == nil)
        .fixedSize()
        .help("Swap Mask A and Mask B to inspect B-only cells directly on canvas")
    }

    private func layerBSelectorButton(compact: Bool) -> some View {
        Button {
            showLayerBPopover.toggle()
        } label: {
            HStack(spacing: CGFloat(4)) {
                Text("B:")
                    .font(.system(size: CGFloat(10.5), weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                Text(verbatim: resolvedLayerB?.name ?? "Select B")
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: compact ? .infinity : CGFloat(200), alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: CGFloat(10), weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: showLayerBPopover, fill: compact))
        .popover(isPresented: $showLayerBPopover, arrowEdge: .bottom) {
            layerPickerPopover(selectedID: resolvedLayerB?.id, excludingID: resolvedLayerA?.id) { chosen in
                state.layerBID = chosen.id
                state.restrictToROIBounds = false
                state.activeFilter = .all
                state.activeHighlightLabel = nil
                state.selectedRowID = nil
                if case .compare = model.cellHighlightSource {
                    model.clearCellHighlight()
                }
                showLayerBPopover = false
            }
        }
        .help("Alternative mask to compare against Mask A")
    }

    private var iouThresholdButton: some View {
        Button {
            showIoUPopover.toggle()
        } label: {
            Text(verbatim: String(format: "IoU ≥ %.2f", state.minIoU))
                .font(.system(size: CGFloat(10.5), design: .monospaced))
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: showIoUPopover))
        .fixedSize()
        .popover(isPresented: $showIoUPopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: CGFloat(3)) {
                Text("Minimum Match IoU")
                    .font(.system(size: CGFloat(10), weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                    .padding(.horizontal, CGFloat(6))
                    .padding(.top, CGFloat(2))
                ForEach([0.15, 0.30, 0.50], id: \.self) { thr in
                    Button {
                        state.minIoU = thr
                        showIoUPopover = false
                    } label: {
                        HStack(spacing: CGFloat(6)) {
                            Image(systemName: abs(state.minIoU - thr) < 1e-6 ? "checkmark" : "")
                                .font(.system(size: CGFloat(10), weight: .semibold))
                                .frame(width: CGFloat(12))
                            Text(verbatim: String(format: "IoU ≥ %.2f", thr))
                                .font(.system(size: CGFloat(11.5), design: .monospaced))
                            Spacer()
                        }
                        .foregroundStyle(Darkroom.text)
                        .padding(.horizontal, CGFloat(8))
                        .padding(.vertical, CGFloat(5))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(CGFloat(8))
            .frame(width: CGFloat(148))
            .background(Darkroom.card)
            .preferredColorScheme(.dark)
        }
        .help("Minimum Intersection-over-Union required for 1:1 cell identity matching")
    }

    @ViewBuilder
    private var headerStatusBadge: some View {
        if state.isComputing {
            HStack(spacing: CGFloat(5)) {
                ProgressView().controlSize(.mini).scaleEffect(CGFloat(0.78))
                Text("Updating…")
                    .font(.system(size: CGFloat(10.5)))
                    .foregroundStyle(Darkroom.secondary)
                Button("Cancel") {
                    cancelComputation()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }
            .fixedSize()
        } else if isStale && layers.count >= 2 && !hasDimensionMismatch {
            HStack(spacing: CGFloat(5)) {
                Text("Outdated")
                    .font(.system(size: CGFloat(10.5), weight: .medium))
                    .foregroundStyle(Darkroom.amber)
                Button("Recompute") {
                    recomputeIfNeeded(force: true)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }
            .fixedSize()
        } else if let rep = state.report {
            Text(verbatim: String(format: "%.0f ms", rep.elapsedMs))
                .font(.system(size: CGFloat(10), design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize()
        }
    }

    @ViewBuilder
    private func exportActionButtons(exportRowsCount: Int, canExport: Bool) -> some View {
        if let rep = state.report {
            let filterDesc = state.activeFilter == .all ? "" : "\(state.activeFilter.rawValue.lowercased()) "
            Button {
                let ordered = sortedComparisonRows(for: rep)
                let tsv = SegmentationSensitivityEngine.formatTable(
                    rep,
                    classNames: model.counterClassNames,
                    delimiter: "\t",
                    rowsOverride: ordered,
                    activeFilterLabel: state.activeFilter.rawValue
                )
                ClipboardAndSaveHelper.copyText(
                    tsv,
                    status: "Copied \(Fmt.grouped(ordered.count)) \(filterDesc)cells as TSV",
                    model: model
                )
            } label: {
                Label("Copy TSV", systemImage: "doc.on.clipboard")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(!canExport)
            .fixedSize()
            .help("Copy \(Fmt.grouped(exportRowsCount)) \(filterDesc)cells as TSV in current filter & sort order")

            Button {
                let ordered = sortedComparisonRows(for: rep)
                let exportedCount = ordered.count
                let csv = SegmentationSensitivityEngine.formatTable(
                    rep,
                    classNames: model.counterClassNames,
                    delimiter: ",",
                    rowsOverride: ordered,
                    activeFilterLabel: state.activeFilter.rawValue
                )
                let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
                ClipboardAndSaveHelper.presentTextSavePanel(
                    title: "Export Segmentation Comparison (CSV)",
                    defaultFilename: "\(stem)_segmentation_compare.csv",
                    allowedContentTypes: [.commaSeparatedText],
                    content: csv,
                    successStatus: { url in "Saved \(Fmt.grouped(exportedCount)) cells to \(url.lastPathComponent)" },
                    model: model
                )
            } label: {
                Label("CSV…", systemImage: "tablecells")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .disabled(!canExport)
            .fixedSize()
            .help("Export \(Fmt.grouped(exportRowsCount)) \(filterDesc)cells as CSV in current filter & sort order")
        }
    }

    private func scopeCaveatBanner(_ message: String) -> some View {
        let restrictButton = Button {
            state.restrictToROIBounds.toggle()
        } label: {
            Label("Restrict to B Bounds", systemImage: "crop")
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: state.restrictToROIBounds))
        .fixedSize()
        .help(
            state.restrictToROIBounds
                ? "Comparing only Mask A cells whose centroid falls inside Mask B’s active bounding box — click to include Full Image"
                : "Ignore Mask A cells outside Mask B’s active pixel bounding box so A-only counts stay scoped to Mask B’s ROI"
        )

        return ViewThatFits(in: .horizontal) {
            HStack(spacing: CGFloat(7)) {
                Image(systemName: state.restrictToROIBounds ? "crop" : "exclamationmark.triangle")
                    .font(.system(size: CGFloat(11), weight: .semibold))
                    .foregroundStyle(Darkroom.amber)
                Text(verbatim: message)
                    .font(.system(size: CGFloat(11)))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)
                Spacer(minLength: CGFloat(4))
                if canRestrictToBBounds {
                    restrictButton
                }
            }
            .frame(minWidth: canRestrictToBBounds ? CGFloat(680) : CGFloat(0))

            VStack(alignment: .leading, spacing: CGFloat(5)) {
                HStack(spacing: CGFloat(7)) {
                    Image(systemName: state.restrictToROIBounds ? "crop" : "exclamationmark.triangle")
                        .font(.system(size: CGFloat(11), weight: .semibold))
                        .foregroundStyle(Darkroom.amber)
                    Text(verbatim: message)
                        .font(.system(size: CGFloat(11)))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(2)
                    Spacer(minLength: CGFloat(4))
                }
                if canRestrictToBBounds {
                    HStack {
                        Spacer(minLength: CGFloat(0))
                        restrictButton
                    }
                }
            }
        }
        .padding(.horizontal, CGFloat(12))
        .padding(.vertical, CGFloat(6))
        .background(Darkroom.amber.opacity(0.08))
    }

    private func layerPickerPopover(
        selectedID: UUID?,
        excludingID: UUID?,
        onSelect: @escaping (SegmentationMaskLayer) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: CGFloat(2)) {
            ForEach(layers.filter { $0.id != excludingID }) { layer in
                Button {
                    onSelect(layer)
                } label: {
                    HStack(spacing: CGFloat(6)) {
                        Image(systemName: layer.id == selectedID ? "checkmark" : "")
                            .font(.system(size: CGFloat(10), weight: .semibold))
                            .frame(width: CGFloat(12))
                        Text(verbatim: layer.name)
                            .font(.system(size: CGFloat(11.5)))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: CGFloat(6))
                        Text(verbatim: "\(Fmt.grouped(layer.activeObjectCount))")
                            .font(.system(size: CGFloat(10), design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    .foregroundStyle(Darkroom.text)
                    .padding(.horizontal, CGFloat(8))
                    .padding(.vertical, CGFloat(5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(CGFloat(8))
        .frame(width: CGFloat(280))
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    // MARK: - Clickable Sensitivity Metric Cards

    private func metricStrip(for rep: SegmentationSensitivityReport) -> some View {
        let canScrollRight = stripTrailingEdge > stripViewportWidth + CGFloat(4)
        let shiftedIDs = Set(rep.rows.filter { ($0.boundaryDisplacementPx ?? 0) > 0.01 }.map(\.id))

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: CGFloat(6)) {
                metricCard(
                    title: "Matched",
                    value: String(format: "%.1f%%", rep.matchedPercentA),
                    subtitle: "\(Fmt.grouped(rep.matchedCount)) / \(Fmt.grouped(rep.totalCellsA)) · IoU \(String(format: "%.2f", rep.medianIoU))",
                    dotColor: WorkbenchPalette.emerald,
                    filter: .matched,
                    highlightIDs: rep.matchedIDsA
                )
                metricCard(
                    title: "Split in B",
                    value: Fmt.grouped(rep.splitCount),
                    subtitle: String(format: "%.1f%% of A", rep.splitPercentA),
                    dotColor: Darkroom.amber,
                    filter: .split,
                    highlightIDs: rep.splitIDsA
                )
                metricCard(
                    title: "Merged in B",
                    value: Fmt.grouped(rep.mergedCount),
                    subtitle: String(format: "%.1f%% of A", rep.mergedPercentA),
                    dotColor: Darkroom.amber,
                    filter: .merged,
                    highlightIDs: rep.mergedIDsA
                )
                metricCard(
                    title: "A only",
                    value: Fmt.grouped(rep.unmatchedACount),
                    subtitle: String(format: "%.1f%% of A · %@ B only", rep.unmatchedPercentA, Fmt.grouped(rep.unmatchedBCount)),
                    dotColor: Darkroom.clipRed,
                    filter: .onlyInA,
                    highlightIDs: rep.unmatchedIDsA
                )
                if let dispUm = rep.medianBoundaryDisplacementUm {
                    let subtitleText: String = {
                        if let p95Um = rep.medianBoundaryDisplacementP95Um {
                            return String(format: "median %.2f · P95 %.2f µm", dispUm, p95Um)
                        }
                        return rep.medianBoundaryDisplacementPx.map { String(format: "median %.2f px", $0) } ?? "median"
                    }()
                    let helpText: String = {
                        let detail: String
                        if let p95Um = rep.medianBoundaryDisplacementP95Um {
                            if let dispPx = rep.medianBoundaryDisplacementPx, let p95Px = rep.medianBoundaryDisplacementP95Px {
                                detail = String(format: " (median %.2f µm / %.2f px · P95 %.2f µm / %.2f px)", dispUm, dispPx, p95Um, p95Px)
                            } else {
                                detail = String(format: " (median %.2f µm · P95 %.2f µm)", dispUm, p95Um)
                            }
                        } else {
                            detail = ""
                        }
                        return "Edge distance A→B across matched cells\(detail) — click to filter and highlight \(Fmt.grouped(shiftedIDs.count)) boundary-shifted cells on canvas"
                    }()
                    metricCard(
                        title: "Boundary Δ",
                        value: String(format: "%.2f µm", dispUm),
                        subtitle: subtitleText,
                        dotColor: Darkroom.secondary,
                        filter: .boundaryShifted,
                        highlightIDs: shiftedIDs,
                        sortOverride: ScientificSortSpec(columnID: "disp", direction: .descending),
                        helpOverride: helpText
                    )
                } else if let dispPx = rep.medianBoundaryDisplacementPx {
                    let subtitleText: String = {
                        if let p95Px = rep.medianBoundaryDisplacementP95Px {
                            return String(format: "median %.2f · P95 %.2f px", dispPx, p95Px)
                        }
                        return "median (uncalibrated)"
                    }()
                    let helpText: String = {
                        let detail = rep.medianBoundaryDisplacementP95Px.map {
                            String(format: " (median %.2f px · P95 %.2f px)", dispPx, $0)
                        } ?? ""
                        return "Edge distance A→B across matched cells\(detail) — click to filter and highlight \(Fmt.grouped(shiftedIDs.count)) boundary-shifted cells on canvas"
                    }()
                    metricCard(
                        title: "Boundary Δ",
                        value: String(format: "%.2f px", dispPx),
                        subtitle: subtitleText,
                        dotColor: Darkroom.secondary,
                        filter: .boundaryShifted,
                        highlightIDs: shiftedIDs,
                        sortOverride: ScientificSortSpec(columnID: "disp", direction: .descending),
                        helpOverride: helpText
                    )
                }
                if let spotPct = rep.reassignedSpotPercent {
                    let bOnlyNote = (rep.gainedSpotCount > 0 && rep.spotAffectedCellIDsA.isEmpty)
                        ? " · +\(Fmt.grouped(rep.gainedSpotCount)) in B only"
                        : ""
                    metricCard(
                        title: "Spots Changed",
                        value: String(format: "%.1f%%", spotPct),
                        subtitle: "\(Fmt.grouped(rep.reassignedSpotCount)) / \(Fmt.grouped(rep.assignedSpotCount)) spots\(bOnlyNote)",
                        dotColor: Darkroom.secondary,
                        filter: .spotReassigned,
                        highlightIDs: rep.spotAffectedCellIDsA
                    )
                }
                if let clsPct = rep.changedClassPercent {
                    metricCard(
                        title: "Class Changed",
                        value: String(format: "%.1f%%", clsPct),
                        subtitle: "\(Fmt.grouped(rep.changedClassCount)) / \(Fmt.grouped(rep.comparedClassCount)) cells",
                        dotColor: Darkroom.secondary,
                        filter: .classChanged,
                        highlightIDs: rep.changedClassCellIDsA
                    )
                }
                if state.activeFilter != .all {
                    Button {
                        state.activeFilter = .all
                        state.activeHighlightLabel = nil
                        if case .compare = model.cellHighlightSource {
                            model.clearCellHighlight()
                        }
                    } label: {
                        Label("Reset", systemImage: "xmark.circle")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Show all cells and clear canvas highlight")
                }
            }
            .padding(.horizontal, CGFloat(12))
            .padding(.vertical, CGFloat(8))
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: SegCompareStripTrailingEdgeKey.self,
                        value: proxy.frame(in: .named("segCompareMetricStrip")).maxX
                    )
                }
            )
        }
        .coordinateSpace(name: "segCompareMetricStrip")
        .background(
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SegCompareStripViewportWidthKey.self,
                    value: proxy.size.width
                )
            }
        )
        .onPreferenceChange(SegCompareStripViewportWidthKey.self) { width in
            stripViewportWidth = width
        }
        .onPreferenceChange(SegCompareStripTrailingEdgeKey.self) { maxX in
            stripTrailingEdge = maxX
        }
        .overlay(alignment: .trailing) {
            if canScrollRight {
                HStack(spacing: CGFloat(0)) {
                    Spacer(minLength: CGFloat(0))
                    Image(systemName: "chevron.right")
                        .font(.system(size: CGFloat(10), weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.trailing, CGFloat(6))
                }
                .frame(width: CGFloat(28))
                .frame(maxHeight: .infinity)
                .background(
                    LinearGradient(
                        colors: [Darkroom.canvas.opacity(0.0), Darkroom.canvas.opacity(0.92)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )
                .allowsHitTesting(false)
            }
        }
        .background(Darkroom.canvas.opacity(0.65))
    }

    private func metricCard(
        title: String,
        value: String,
        subtitle: String,
        dotColor: Color,
        filter: SegCompareFilterKind,
        highlightIDs: Set<UInt32>,
        sortOverride: ScientificSortSpec? = nil,
        helpOverride: String? = nil
    ) -> some View {
        let isSelected = (state.activeFilter == filter)
        return Button {
            if isSelected {
                state.activeFilter = .all
                state.activeHighlightLabel = nil
                if case .compare = model.cellHighlightSource {
                    model.clearCellHighlight()
                }
            } else {
                state.activeFilter = filter
                if let sortOverride {
                    state.sortSpec = sortOverride
                }
                highlightCellsOnCanvas(highlightIDs, label: title)
            }
        } label: {
            VStack(alignment: .leading, spacing: CGFloat(2)) {
                HStack(spacing: CGFloat(4)) {
                    Circle().fill(dotColor).frame(width: CGFloat(5.5), height: CGFloat(5.5))
                    Text(verbatim: title)
                        .font(.system(size: CGFloat(10), weight: .semibold))
                        .foregroundStyle(isSelected ? Darkroom.text : Darkroom.secondary)
                }
                Text(verbatim: value)
                    .font(.system(size: CGFloat(13.5), weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.text)
                Text(verbatim: subtitle)
                    .font(.system(size: CGFloat(10), design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, CGFloat(10))
            .padding(.vertical, CGFloat(6))
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                    .fill(isSelected ? Color.white.opacity(0.14) : Darkroom.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                    .strokeBorder(
                        isSelected ? Color.white.opacity(0.35) : Darkroom.hairline,
                        lineWidth: isSelected ? CGFloat(1.0) : CGFloat(0.75)
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
        }
        .buttonStyle(.plain)
        .help(helpOverride ?? "Click to filter table and highlight \(Fmt.grouped(highlightIDs.count)) \(title.lowercased()) cells on canvas")
    }

    // MARK: - Filtering, Sorting & Per-Cell Drilldown Table

    private func filteredRows(for rep: SegmentationSensitivityReport) -> [SegmentationCellSensitivityRow] {
        switch state.activeFilter {
        case .all: return rep.rows
        case .split: return rep.rows.filter { $0.status == .split }
        case .merged: return rep.rows.filter { $0.status == .merged }
        case .onlyInA: return rep.rows.filter { $0.status == .onlyInA }
        case .boundaryShifted: return rep.rows.filter { ($0.boundaryDisplacementPx ?? 0) > 0.01 }
        case .spotReassigned: return rep.rows.filter { $0.reassignedSpots > 0 }
        case .classChanged: return rep.rows.filter(\.classChanged)
        case .matched: return rep.rows.filter { $0.status == .matched }
        }
    }

    private func sortedComparisonRows(for rep: SegmentationSensitivityReport) -> [SegmentationCellSensitivityRow] {
        let base = filteredRows(for: rep)
        guard let spec = state.sortSpec else { return base }
        let hasCal = rep.physicalSizeXUm != nil

        func statusRank(_ status: SegmentationCellMatchStatus) -> Double {
            switch status {
            case .split: return 0
            case .merged: return 1
            case .onlyInA: return 2
            case .matched: return 3
            }
        }

        func numericKey(_ r: SegmentationCellSensitivityRow) -> Double? {
            let raw: Double?
            switch spec.columnID {
            case "id": raw = Double(r.id)
            case "status": raw = statusRank(r.status)
            case "matchB": raw = r.matchedIDsB.first.map(Double.init)
            case "iou": raw = r.iou
            case "areaDelta": raw = r.areaDeltaPercent
            case "disp": raw = hasCal ? r.boundaryDisplacementUm : r.boundaryDisplacementPx
            case "spots": raw = Double(r.spotsA)
            case "reassigned": raw = Double(r.reassignedSpots)
            case "classes": raw = r.classChanged ? 0.0 : 1.0
            default: raw = nil
            }
            return raw.flatMap { $0.isFinite ? $0 : nil }
        }

        let indexed = Array(base.enumerated())
        let sorted = indexed.sorted { lhsPair, rhsPair in
            let lNum = numericKey(lhsPair.element)
            let rNum = numericKey(rhsPair.element)
            if lNum != nil || rNum != nil {
                switch (lNum, rNum) {
                case let (a?, b?):
                    if a != b {
                        return spec.direction == .ascending ? (a < b) : (a > b)
                    }
                    return lhsPair.offset < rhsPair.offset
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    break
                }
            }
            return lhsPair.offset < rhsPair.offset
        }
        return sorted.map(\.element)
    }

    private func drilldownTable(
        for rep: SegmentationSensitivityReport,
        orderedRows: [SegmentationCellSensitivityRow]
    ) -> some View {
        let hasCal = rep.physicalSizeXUm != nil
        let hasSpots = rep.assignedSpotCount > 0
        let hasClasses = rep.comparedClassCount > 0

        var cols: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "Cell A", width: .fixed(CGFloat(66)), alignment: .leading),
            ScientificTableColumn(id: "status", title: "Status", width: .fixed(CGFloat(92)), alignment: .center),
            ScientificTableColumn(id: "matchB", title: "Match B", width: .fixed(CGFloat(82)), alignment: .leading),
            ScientificTableColumn(id: "iou", title: "IoU", width: .fixed(CGFloat(58)), alignment: .trailing),
            ScientificTableColumn(id: "areaDelta", title: "Area Δ%", width: .fixed(CGFloat(74)), alignment: .trailing),
            ScientificTableColumn(id: "disp", title: hasCal ? "Edge Δ (µm)" : "Edge Δ (px)", width: .fixed(CGFloat(86)), alignment: .trailing),
        ]
        if hasSpots {
            cols.append(ScientificTableColumn(id: "spots", title: "Spots A→B", width: .fixed(CGFloat(88)), alignment: .trailing))
            cols.append(ScientificTableColumn(id: "reassigned", title: "Reassigned", width: .fixed(CGFloat(80)), alignment: .trailing))
        }
        if hasClasses {
            cols.append(ScientificTableColumn(id: "classes", title: "Class A→B", width: .flexible(min: CGFloat(110), ideal: CGFloat(136), max: CGFloat(180)), alignment: .leading))
        }

        var rowMap: [String: SegmentationCellSensitivityRow] = [:]
        rowMap.reserveCapacity(orderedRows.count)

        let tableRows: [ScientificTableRow] = orderedRows.map { r in
            let rowID = "\(r.id)"
            rowMap[rowID] = r
            let statusColor: Color = {
                switch r.status {
                case .matched: return WorkbenchPalette.emerald
                case .split, .merged: return Darkroom.amber
                case .onlyInA: return Darkroom.clipRed
                }
            }()
            let statusRank: Double = {
                switch r.status {
                case .split: return 0
                case .merged: return 1
                case .onlyInA: return 2
                case .matched: return 3
                }
            }()
            let matchBText = r.matchedIDsB.isEmpty ? "—" : r.matchedIDsB.prefix(3).map { "#\($0)" }.joined(separator: ", ")
            let areaDeltaText = r.areaDeltaPercent.map { String(format: "%+.1f%%", $0) } ?? "—"
            let dispVal = hasCal ? r.boundaryDisplacementUm : r.boundaryDisplacementPx
            let dispText = dispVal.map { String(format: "%.2f", $0) } ?? "—"
            let dispHelp: String? = {
                if hasCal, let du = r.boundaryDisplacementUm {
                    let pxPart = r.boundaryDisplacementPx.map { String(format: " (%.2f px)", $0) } ?? ""
                    if let p95u = r.boundaryDisplacementP95Um {
                        let p95PxPart = r.boundaryDisplacementP95Px.map { String(format: " / %.2f px", $0) } ?? ""
                        return String(format: "Mean edge Δ: %.2f µm%@ · P95: %.2f µm%@", du, pxPart, p95u, p95PxPart)
                    }
                    return String(format: "Mean edge Δ: %.2f µm%@", du, pxPart)
                }
                if let dp = r.boundaryDisplacementPx {
                    if let p95p = r.boundaryDisplacementP95Px {
                        return String(format: "Mean edge Δ: %.2f px · P95: %.2f px", dp, p95p)
                    }
                    return String(format: "Mean edge Δ: %.2f px", dp)
                }
                return nil
            }()

            var cells: [String: ScientificCellContent] = [
                "id": ScientificCellContent("#\(r.id)", textColor: Darkroom.text, isMonospaced: true, isBold: true, sortNumber: Double(r.id)),
                "status": ScientificCellContent("", badge: ScientificCellBadge(r.status.rawValue, color: statusColor), sortNumber: statusRank, sortText: r.status.rawValue),
                "matchB": ScientificCellContent(matchBText, textColor: Darkroom.secondary, isMonospaced: true, sortNumber: r.matchedIDsB.first.map(Double.init)),
                "iou": ScientificCellContent(String(format: "%.2f", r.iou), textColor: r.iou >= 0.7 ? Darkroom.text : Darkroom.secondary, isMonospaced: true, sortNumber: r.iou),
                "areaDelta": ScientificCellContent(areaDeltaText, textColor: Darkroom.secondary, isMonospaced: true, sortNumber: r.areaDeltaPercent),
                "disp": ScientificCellContent(dispText, textColor: Darkroom.secondary, isMonospaced: true, sortNumber: dispVal, help: dispHelp),
            ]
            if hasSpots {
                cells["spots"] = ScientificCellContent(
                    "\(r.spotsA)→\(r.spotsB)",
                    textColor: r.spotsA != r.spotsB ? Darkroom.text : Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: Double(r.spotsA)
                )
                cells["reassigned"] = ScientificCellContent(
                    r.reassignedSpots > 0 ? "\(r.reassignedSpots)" : "0",
                    textColor: r.reassignedSpots > 0 ? Darkroom.amber : Darkroom.tertiary,
                    isMonospaced: true,
                    sortNumber: Double(r.reassignedSpots)
                )
            }
            if hasClasses {
                let cA = r.classA.map { model.counterClassName(for: $0) } ?? "—"
                let cB = r.classB.map { model.counterClassName(for: $0) } ?? "—"
                cells["classes"] = ScientificCellContent(
                    "\(cA) → \(cB)",
                    textColor: r.classChanged ? Darkroom.amber : Darkroom.secondary,
                    sortNumber: r.classChanged ? 0 : 1,
                    sortText: "\(cA) \(cB)"
                )
            }
            return ScientificTableRow(id: rowID, cells: cells)
        }

        if state.activeFilter == .spotReassigned && tableRows.isEmpty && rep.gainedSpotCount > 0 {
            return AnyView(
                VStack(spacing: CGFloat(8)) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: CGFloat(18)))
                        .foregroundStyle(Darkroom.secondary)
                    Text(verbatim: "+\(Fmt.grouped(rep.gainedSpotCount)) spot\(rep.gainedSpotCount == 1 ? "" : "s") gained inside B-only cells")
                        .font(.system(size: CGFloat(12), weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text("No Mask A cells lost or swapped spots; all reassigned spots fall in unmatched Mask B cells.")
                        .font(.system(size: CGFloat(11)))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: CGFloat(380))
                    Button {
                        if let a = resolvedLayerA, let b = resolvedLayerB {
                            state.pendingFilterAfterSwap = .spotReassigned
                            state.layerAID = b.id
                            state.layerBID = a.id
                            state.restrictToROIBounds = false
                            state.activeFilter = .spotReassigned
                            state.selectedRowID = nil
                            state.activeHighlightLabel = nil
                            if case .compare = model.cellHighlightSource {
                                model.clearCellHighlight()
                            }
                        }
                    } label: {
                        Label("Swap A ↔ B to Inspect", systemImage: "arrow.left.arrow.right")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            )
        }

        return AnyView(ScientificDataTable(
            columns: cols,
            rows: tableRows,
            sortSpec: Binding(
                get: { state.sortSpec },
                set: { state.sortSpec = $0 }
            ),
            selectedRowID: state.selectedRowID,
            onSelectRow: { tableRow in
                state.selectedRowID = tableRow.id
                if let row = rowMap[tableRow.id] {
                    focusCellOnCanvas(row)
                }
            },
            onDoubleClickRow: { tableRow in
                state.selectedRowID = tableRow.id
                if let row = rowMap[tableRow.id] {
                    focusCellOnCanvas(row)
                }
            },
            emptyTitle: "No cells match the “\(state.activeFilter.rawValue)” filter.",
            preSorted: true
        ) { tableRow in
            if let row = rowMap[tableRow.id] {
                Button("Focus on Canvas") {
                    state.selectedRowID = tableRow.id
                    focusCellOnCanvas(row)
                }
                Button("Highlight Cell #\(row.id)") {
                    state.selectedRowID = tableRow.id
                    state.activeHighlightLabel = nil
                    model.setGatedCellHighlightIDs([row.id], source: .compare("Cell #\(row.id)"))
                    focusCellOnCanvas(row)
                }
            }
        })
    }

    private var emptyPairState: some View {
        VStack(spacing: CGFloat(8)) {
            Image(systemName: "square.on.square.intersection.dashed")
                .font(.system(size: CGFloat(22)))
                .foregroundStyle(Darkroom.tertiary)
            Text("Load at least two mask layers to compare segmentations")
                .font(.system(size: CGFloat(12), weight: .medium))
                .foregroundStyle(Darkroom.secondary)
            Text("Import another *_mask.tif or run CellposeSAM / Threshold alongside DIPS to audit split, merged, boundary-shifted, and spot-reassigned cells.")
                .font(.system(size: CGFloat(11)))
                .foregroundStyle(Darkroom.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: CGFloat(360))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Actions & Async Computation

    private static func isROIScoped(_ layer: SegmentationMaskLayer) -> Bool {
        guard let raw = layer.roiScopeLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return false }
        let lower = raw.lowercased()
        return lower != "full image" && lower != "32-bit spatial" && lower != "full frame"
    }

    private static func setDigest(_ set: Set<UInt32>) -> UInt64 {
        var acc: UInt64 = 0
        for v in set {
            acc &+= UInt64(v) &* 0x9E37_79B9_7F4A_7C15
        }
        return acc
    }

    private static func classMapDigest(_ map: [UInt32: Int]) -> UInt64 {
        var acc: UInt64 = 0
        for (k, v) in map {
            acc &+= (UInt64(k) &* 0x9E37_79B9_7F4A_7C15) ^ (UInt64(bitPattern: Int64(v)) &* 0xBF58_476D_1CE4_E5B9)
        }
        return acc
    }

    /// Spots filtered strictly by probability thresholds, manual spot curation (already applied in `effectiveSpotiflow`),
    /// and explicit spot-channel visibility — independent of `spotCellFilter` and colocalization-only overlay!
    private func comparisonSpots() -> [SpotiflowSpot]? {
        guard let ds = model.effectiveSpotiflow else { return nil }
        let hiddenLabels = model.effectiveHiddenSpotChannelLabels(for: ds, ignoringImageSync: true)
        let overrides = model.spotChannelThresholds
        let globalP = model.spotProbThreshold
        return ds.spots.filter { spot in
            let thresh = overrides[spot.channelLabel] ?? globalP
            guard spot.probability >= thresh else { return false }
            if hiddenLabels.contains(spot.channelLabel) { return false }
            return true
        }
    }

    private func syncDefaultLayerSelection() {
        if state.layerAID == nil || !layers.contains(where: { $0.id == state.layerAID }) {
            state.layerAID = model.activeMaskLayer?.id ?? layers.first?.id
        }
        if state.layerBID == nil || state.layerBID == state.layerAID || !layers.contains(where: { $0.id == state.layerBID }) {
            state.layerBID = layers
                .filter { $0.id != state.layerAID }
                .max(by: { $0.activeObjectCount < $1.activeObjectCount })?.id
        }
    }

    private func swapLayers() {
        guard let a = resolvedLayerA, let b = resolvedLayerB else { return }
        state.layerAID = b.id
        state.layerBID = a.id
        state.restrictToROIBounds = false
        state.activeFilter = .all
        state.activeHighlightLabel = nil
        state.selectedRowID = nil
        if case .compare = model.cellHighlightSource {
            model.clearCellHighlight()
        }
    }

    private func highlightSpec(
        for filter: SegCompareFilterKind,
        in rep: SegmentationSensitivityReport
    ) -> (ids: Set<UInt32>, label: String)? {
        switch filter {
        case .all: return nil
        case .matched: return (rep.matchedIDsA, "Matched")
        case .split: return (rep.splitIDsA, "Split in B")
        case .merged: return (rep.mergedIDsA, "Merged in B")
        case .onlyInA: return (rep.unmatchedIDsA, "A only")
        case .boundaryShifted:
            guard rep.medianBoundaryDisplacementPx != nil || rep.medianBoundaryDisplacementUm != nil else { return nil }
            let shifted = Set(rep.rows.filter { ($0.boundaryDisplacementPx ?? 0) > 0.01 }.map(\.id))
            return (shifted, "Boundary Δ")
        case .spotReassigned:
            guard rep.reassignedSpotPercent != nil else { return nil }
            return (rep.spotAffectedCellIDsA, "Spots Changed")
        case .classChanged:
            guard rep.changedClassPercent != nil else { return nil }
            return (rep.changedClassCellIDsA, "Class Changed")
        }
    }

    private func reapplyActiveFilterHighlight(for rep: SegmentationSensitivityReport) {
        guard state.activeFilter != .all else { return }
        guard let spec = highlightSpec(for: state.activeFilter, in: rep) else {
            state.activeFilter = .all
            state.pendingFilterAfterSwap = nil
            state.activeHighlightLabel = nil
            if case .compare = model.cellHighlightSource {
                model.clearCellHighlight()
            }
            return
        }
        if spec.ids.isEmpty {
            state.activeHighlightLabel = nil
            if case .compare = model.cellHighlightSource {
                model.clearCellHighlight()
            }
        } else {
            if let a = resolvedLayerA, model.activeMaskLayerID != a.id {
                model.selectMaskLayer(a.id)
            }
            state.activeHighlightLabel = spec.label
            model.showMasks = true
            model.setGatedCellHighlightIDs(spec.ids, source: .compare(spec.label))
        }
    }

    private func highlightCellsOnCanvas(_ ids: Set<UInt32>, label: String) {
        if let a = resolvedLayerA, model.activeMaskLayerID != a.id {
            model.selectMaskLayer(a.id)
        }
        if ids.isEmpty {
            state.activeHighlightLabel = nil
            if case .compare = model.cellHighlightSource {
                model.clearCellHighlight()
            }
            model.flashStatus("No \(label.lowercased()) cells found")
            return
        }
        state.activeHighlightLabel = label
        model.showMasks = true
        model.setGatedCellHighlightIDs(ids, source: .compare(label))
        model.flashStatus("Highlighting \(Fmt.grouped(ids.count)) \(label.lowercased()) cell\(ids.count == 1 ? "" : "s") on canvas")
    }

    private func focusCellOnCanvas(_ row: SegmentationCellSensitivityRow) {
        if let a = resolvedLayerA, model.activeMaskLayerID != a.id {
            model.selectMaskLayer(a.id)
        }
        model.showMasks = true
        model.setSelectedCell(id32: row.id)
        model.focus(onImage: CGPoint(x: row.centroidX, y: row.centroidY), atScale: max(model.scale, CGFloat(2.5)))
        model.requestRedraw()
    }

    private func cancelComputation() {
        state.cancelComputation()
    }

    private func recomputeIfNeeded(force: Bool = false) {
        let key = requestKey
        let targetState = state
        if !force && targetState.isComputing && targetState.inFlightKey == key {
            return
        }
        // Cancel any in-flight computation BEFORE checking `computedKey` so A -> B -> A cancels B cleanly.
        targetState.cancelComputation()
        guard force || key != targetState.computedKey else { return }
        guard let a = resolvedLayerA, let b = resolvedLayerB,
              a.plane.width == b.plane.width, a.plane.height == b.plane.height else {
            targetState.report = nil
            targetState.computedKey = key
            return
        }
        let existingMaskA = model.rawMask32Plane(for: a)
        let existingMaskB = model.rawMask32Plane(for: b)
        let planeA = a.plane
        let planeB = b.plane
        let urlA = a.url ?? a.plane.url
        let urlB = b.url ?? b.plane.url
        let aName = a.name
        let bName = b.name
        let capturedLayerAID = a.id
        let capturedLayerBID = b.id
        let exclA = a.excludedCellIDs
        let exclB = b.excludedCellIDs
        let clsA = a.cellClasses
        let clsB = b.cellClasses
        let spots = comparisonSpots()
        let calX = model.bundle?.hasValidCalibration == true ? model.bundle?.physicalSizeXUm : nil
        let calY = model.bundle?.hasValidCalibration == true ? model.bundle?.effectivePhysicalSizeYUm : nil
        let iouThreshold = targetState.minIoU
        let restrictToB = effectiveRestrictToBBounds

        targetState.inFlightKey = key
        targetState.isComputing = true
        targetState.computeTask = Task {
            let worker = Task.detached(priority: .userInitiated) { () -> SegmentationSensitivityReport? in
                guard !Task.isCancelled else { return nil }
                let maskA: MaskPlane = existingMaskA ?? {
                    var labels = [UInt32](repeating: 0, count: planeA.pixels.count)
                    planeA.pixels.withUnsafeBufferPointer { src in
                        labels.withUnsafeMutableBufferPointer { dst in
                            guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                            for i in 0..<src.count { dp[i] = UInt32(sp[i]) }
                        }
                    }
                    return MaskPlane(url: urlA, width: planeA.width, height: planeA.height, labels: labels, sourceFormat: "tiff16")
                }()
                guard !Task.isCancelled else { return nil }
                let maskB: MaskPlane = existingMaskB ?? {
                    var labels = [UInt32](repeating: 0, count: planeB.pixels.count)
                    planeB.pixels.withUnsafeBufferPointer { src in
                        labels.withUnsafeMutableBufferPointer { dst in
                            guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                            for i in 0..<src.count { dp[i] = UInt32(sp[i]) }
                        }
                    }
                    return MaskPlane(url: urlB, width: planeB.width, height: planeB.height, labels: labels, sourceFormat: "tiff16")
                }()
                guard !Task.isCancelled else { return nil }
                let computed = SegmentationSensitivityEngine.compare(
                    maskA: maskA,
                    maskB: maskB,
                    layerAName: aName,
                    layerBName: bName,
                    excludedIDsA: exclA,
                    excludedIDsB: exclB,
                    spots: spots,
                    classesA: clsA,
                    classesB: clsB,
                    physicalSizeXUm: calX,
                    physicalSizeYUm: calY,
                    minIoU: iouThreshold,
                    restrictToActiveBoundsOfB: restrictToB
                )
                return Task.isCancelled ? nil : computed
            }

            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard !Task.isCancelled, let result, requestKey == key else { return }
            let pairChanged = (targetState.lastReportedLayerAID != capturedLayerAID || targetState.lastReportedLayerBID != capturedLayerBID)
            targetState.report = result
            targetState.computedKey = key
            targetState.inFlightKey = ""
            targetState.isComputing = false
            targetState.lastReportedLayerAID = capturedLayerAID
            targetState.lastReportedLayerBID = capturedLayerBID
            if pairChanged {
                if let preserved = targetState.pendingFilterAfterSwap {
                    targetState.pendingFilterAfterSwap = nil
                    targetState.activeFilter = preserved
                    targetState.selectedRowID = nil
                    reapplyActiveFilterHighlight(for: result)
                } else {
                    targetState.activeFilter = .all
                    targetState.activeHighlightLabel = nil
                    targetState.selectedRowID = nil
                    if case .compare = model.cellHighlightSource {
                        model.clearCellHighlight()
                    }
                }
            } else if targetState.activeFilter != .all {
                reapplyActiveFilterHighlight(for: result)
            }
        }
    }
}
