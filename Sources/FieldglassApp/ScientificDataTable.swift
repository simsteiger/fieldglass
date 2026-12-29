import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Unified Sortable Scientific Table & Custom Summarization Controls

enum ScientificColumnAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing

    var swiftUIAlignment: Alignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

enum ScientificColumnWidth: Equatable, Sendable {
    case fixed(CGFloat)
    case flexible(min: CGFloat, ideal: CGFloat? = nil, max: CGFloat = .infinity)

    var minimumWidth: CGFloat {
        switch self {
        case .fixed(let w): return w
        case .flexible(let minW, _, _): return minW
        }
    }
}

struct ScientificTableColumn: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let width: ScientificColumnWidth
    let alignment: ScientificColumnAlignment
    let isSortable: Bool
    let accentColor: Color?
    let help: String?

    init(
        id: String,
        title: String,
        width: ScientificColumnWidth,
        alignment: ScientificColumnAlignment = .leading,
        isSortable: Bool = true,
        accentColor: Color? = nil,
        help: String? = nil
    ) {
        self.id = id
        self.title = title
        self.width = width
        self.alignment = alignment
        self.isSortable = isSortable
        self.accentColor = accentColor
        self.help = help
    }
}

enum ScientificSortDirection: String, Equatable, Codable, Sendable {
    case ascending
    case descending

    mutating func toggle() {
        self = (self == .ascending) ? .descending : .ascending
    }
}

struct ScientificSortSpec: Equatable, Sendable {
    var columnID: String
    var direction: ScientificSortDirection

    init(columnID: String, direction: ScientificSortDirection = .ascending) {
        self.columnID = columnID
        self.direction = direction
    }
}

struct ScientificCellBadge: Equatable, Sendable {
    let text: String
    let color: Color
    let isOutlined: Bool

    init(_ text: String, color: Color, isOutlined: Bool = false) {
        self.text = text
        self.color = color
        self.isOutlined = isOutlined
    }
}

struct ScientificCellContent: Equatable, Sendable {
    let text: String
    let secondaryText: String?
    let dotColor: Color?
    let leadingBadge: ScientificCellBadge?
    let badge: ScientificCellBadge?
    let textColor: Color?
    let isMonospaced: Bool
    let isBold: Bool
    let sortNumber: Double?
    let sortText: String?
    let help: String?

    init(
        _ text: String,
        secondaryText: String? = nil,
        dotColor: Color? = nil,
        leadingBadge: ScientificCellBadge? = nil,
        badge: ScientificCellBadge? = nil,
        textColor: Color? = nil,
        isMonospaced: Bool = false,
        isBold: Bool = false,
        sortNumber: Double? = nil,
        sortText: String? = nil,
        help: String? = nil
    ) {
        self.text = text
        self.secondaryText = secondaryText
        self.dotColor = dotColor
        self.leadingBadge = leadingBadge
        self.badge = badge
        self.textColor = textColor
        self.isMonospaced = isMonospaced
        self.isBold = isBold
        self.sortNumber = sortNumber
        self.sortText = sortText
        self.help = help
    }

    static let dash = ScientificCellContent("—", textColor: Darkroom.tertiary, isMonospaced: true)
}

struct ScientificTableRow: Identifiable, Equatable, Sendable {
    let id: String
    let cells: [String: ScientificCellContent]
    let isFlagged: Bool
    let isDimmed: Bool
    let rowTint: Color?

    init(
        id: String,
        cells: [String: ScientificCellContent],
        isFlagged: Bool = false,
        isDimmed: Bool = false,
        rowTint: Color? = nil
    ) {
        self.id = id
        self.cells = cells
        self.isFlagged = isFlagged
        self.isDimmed = isDimmed
        self.rowTint = rowTint
    }

    func cell(for columnID: String) -> ScientificCellContent {
        cells[columnID] ?? .dash
    }
}

enum ScientificDataTableSorter {
    static func sort(_ rows: [ScientificTableRow], by spec: ScientificSortSpec?) -> [ScientificTableRow] {
        guard let spec else { return rows }
        let indexed = Array(rows.enumerated())
        let sorted = indexed.sorted { lhsPair, rhsPair in
            let lhs = lhsPair.element.cell(for: spec.columnID)
            let rhs = rhsPair.element.cell(for: spec.columnID)
            let lNum = lhs.sortNumber.flatMap { $0.isFinite ? $0 : nil }
            let rNum = rhs.sortNumber.flatMap { $0.isFinite ? $0 : nil }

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

            let lt = lhs.sortText ?? lhs.text
            let rt = rhs.sortText ?? rhs.text
            let cmp = lt.localizedStandardCompare(rt)
            if cmp != .orderedSame {
                return spec.direction == .ascending
                    ? (cmp == .orderedAscending)
                    : (cmp == .orderedDescending)
            }
            return lhsPair.offset < rhsPair.offset
        }
        return sorted.map(\.element)
    }
}

enum ScientificDataTableExporter {
    static func format(
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        delimiter: String = "\t"
    ) -> String {
        func escape(_ raw: String) -> String {
            if delimiter == "," {
                if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
                    return "\"\(raw.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return raw
            }
            return raw
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }

        var lines: [String] = [columns.map { escape($0.title) }.joined(separator: delimiter)]
        lines.reserveCapacity(rows.count + 1)
        for row in rows {
            let line = columns.map { col -> String in
                let c = row.cell(for: col.id)
                let primary = c.text.isEmpty ? (c.badge?.text ?? c.leadingBadge?.text ?? "") : c.text
                if let sec = c.secondaryText, !sec.isEmpty {
                    return escape(primary.isEmpty ? sec : "\(primary) \(sec)")
                }
                return escape(primary)
            }.joined(separator: delimiter)
            lines.append(line)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func copyToPasteboard(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
    }

    @MainActor
    static func presentSavePanel(
        text: String,
        suggestedFilename: String,
        title: String = "Save Table",
        contentType: UTType = .commaSeparatedText,
        directoryURL: URL? = nil,
        onSaved: ((URL) -> Void)? = nil,
        onError: ((String) -> Void)? = nil
    ) {
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = suggestedFilename
        panel.allowedContentTypes = [contentType]
        panel.canCreateDirectories = true
        panel.directoryURL = directoryURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            onSaved?(url)
        } catch {
            onError?(error.localizedDescription)
        }
    }
}

// MARK: - Unified Virtualized Sortable Table View

private struct ScientificTableScrollRequest: Equatable {
    let rowID: String
    let token: Int
}

struct ScientificDataTable<RowContextMenu: View>: View {
    let columns: [ScientificTableColumn]
    let rows: [ScientificTableRow]
    @Binding var sortSpec: ScientificSortSpec?
    var selectedRowID: String?
    var selectedRowIDs: Set<String>
    var onSelectRow: ((ScientificTableRow) -> Void)?
    var onDoubleClickRow: ((ScientificTableRow) -> Void)?
    var emptyTitle: String
    var emptySubtitle: String?
    var maxRenderedRows: Int
    var rowHeight: CGFloat
    var preSorted: Bool
    var totalRowCount: Int?
    var scrollToRowID: String?
    var scrollToRowToken: Int
    let rowContextMenu: (ScientificTableRow) -> RowContextMenu

    @FocusState private var isTableFocused: Bool
    @ViewState private var keyboardScrollRequest: ScientificTableScrollRequest? = nil

    init(
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        sortSpec: Binding<ScientificSortSpec?>,
        selectedRowID: String? = nil,
        selectedRowIDs: Set<String> = [],
        onSelectRow: ((ScientificTableRow) -> Void)? = nil,
        onDoubleClickRow: ((ScientificTableRow) -> Void)? = nil,
        emptyTitle: String = "No rows to display",
        emptySubtitle: String? = nil,
        maxRenderedRows: Int = 4_000,
        rowHeight: CGFloat = 26,
        preSorted: Bool = false,
        totalRowCount: Int? = nil,
        scrollToRowID: String? = nil,
        scrollToRowToken: Int = 0,
        @ViewBuilder rowContextMenu: @escaping (ScientificTableRow) -> RowContextMenu
    ) {
        self.columns = columns
        self.rows = rows
        self._sortSpec = sortSpec
        self.selectedRowID = selectedRowID
        self.selectedRowIDs = selectedRowIDs
        self.onSelectRow = onSelectRow
        self.onDoubleClickRow = onDoubleClickRow
        self.emptyTitle = emptyTitle
        self.emptySubtitle = emptySubtitle
        self.maxRenderedRows = maxRenderedRows
        self.rowHeight = rowHeight
        self.preSorted = preSorted
        self.totalRowCount = totalRowCount
        self.scrollToRowID = scrollToRowID
        self.scrollToRowToken = scrollToRowToken
        self.rowContextMenu = rowContextMenu
    }

    private var sortedRows: [ScientificTableRow] {
        preSorted ? rows : ScientificDataTableSorter.sort(rows, by: sortSpec)
    }

    private var totalMinimumWidth: CGFloat {
        let colSum = columns.reduce(CGFloat(0)) { $0 + $1.width.minimumWidth }
        let spacing = CGFloat(max(0, columns.count - 1)) * 8
        return colSum + spacing + 20
    }

    var body: some View {
        let allSorted = sortedRows
        let prefixRows = allSorted.count > maxRenderedRows ? Array(allSorted.prefix(maxRenderedRows)) : allSorted
        let pinnedSlice: (rows: [ScientificTableRow], startIndex: Int, skippedCount: Int) = {
            guard allSorted.count > maxRenderedRows else { return ([], 0, 0) }
            let candidateIDs: [String] = [scrollToRowID, selectedRowID].compactMap { id in
                guard let id, !id.isEmpty else { return nil }
                return id
            }
            for targetID in candidateIDs {
                if let targetIdx = allSorted[maxRenderedRows...].firstIndex(where: { $0.id == targetID }) {
                    let sliceStart = max(maxRenderedRows, targetIdx - 12)
                    let sliceEnd = min(allSorted.count, targetIdx + 13)
                    return (Array(allSorted[sliceStart..<sliceEnd]), sliceStart, sliceStart - maxRenderedRows)
                }
            }
            return ([], 0, 0)
        }()
        let allDisplayedRows = pinnedSlice.rows.isEmpty ? prefixRows : (prefixRows + pinnedSlice.rows)
        let effectiveTotal = max(allSorted.count, totalRowCount ?? allSorted.count)
        let truncatedCount = max(0, effectiveTotal - allDisplayedRows.count)

        GeometryReader { geo in
            let viewportW = max(240, geo.size.width)
            let needsHScroll = totalMinimumWidth > viewportW + 1
            let trailingPad: CGFloat = needsHScroll ? 38 : 10
            let tableW = max(viewportW, totalMinimumWidth + (needsHScroll ? 32 : 0))

            ZStack(alignment: .topTrailing) {
                Group {
                    if needsHScroll {
                        ScrollView(.horizontal, showsIndicators: true) {
                            tableBody(
                                width: tableW,
                                viewportWidth: viewportW,
                                trailingPadding: trailingPad,
                                displayRows: prefixRows,
                                pinnedRows: pinnedSlice.rows,
                                pinnedStartIndex: pinnedSlice.startIndex,
                                skippedBeforePinned: pinnedSlice.skippedCount,
                                truncatedCount: truncatedCount,
                                totalCount: effectiveTotal
                            )
                        }
                    } else {
                        tableBody(
                            width: viewportW,
                            viewportWidth: viewportW,
                            trailingPadding: trailingPad,
                            displayRows: prefixRows,
                            pinnedRows: pinnedSlice.rows,
                            pinnedStartIndex: pinnedSlice.startIndex,
                            skippedBeforePinned: pinnedSlice.skippedCount,
                            truncatedCount: truncatedCount,
                            totalCount: effectiveTotal
                        )
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)

                if needsHScroll {
                    // Body edge fade matched to the 38 pt header cap so overflowing numbers dissolve cleanly before the right edge
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: Darkroom.canvas.opacity(0.92), location: 0.48),
                            .init(color: Darkroom.canvas, location: 0.72),
                            .init(color: Darkroom.canvas, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 38)
                    .frame(maxHeight: .infinity)
                    .padding(.top, 29)
                    .allowsHitTesting(false)

                    // Opaque-at-trailing header cap so clipped header characters fade cleanly BEFORE the chevron
                    ZStack(alignment: .trailing) {
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0.0),
                                .init(color: Darkroom.sidebar.opacity(0.92), location: 0.45),
                                .init(color: Darkroom.sidebar, location: 0.68),
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .padding(.trailing, 7)
                    }
                    .frame(width: 38, height: 28)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .background(Darkroom.canvas)
        .overlay {
            if isTableFocused {
                Rectangle()
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .focusable()
        .focused($isTableFocused)
        .focusEffectDisabled()
        .onKeyPress { press in
            handleKeyPress(press, displayRows: allDisplayedRows)
        }
    }

    private func handleKeyPress(_ press: KeyPress, displayRows: [ScientificTableRow]) -> KeyPress.Result {
        guard press.modifiers.isEmpty, !displayRows.isEmpty else { return .ignored }
        switch press.key {
        case .downArrow:
            guard onSelectRow != nil else { return .ignored }
            let nextRow: ScientificTableRow
            if let selID = selectedRowID, let idx = displayRows.firstIndex(where: { $0.id == selID }) {
                nextRow = displayRows[min(displayRows.count - 1, idx + 1)]
            } else {
                nextRow = displayRows[0]
            }
            onSelectRow?(nextRow)
            keyboardScrollRequest = ScientificTableScrollRequest(
                rowID: nextRow.id,
                token: (keyboardScrollRequest?.token ?? 0) &+ 1
            )
            return .handled
        case .upArrow:
            guard onSelectRow != nil else { return .ignored }
            let prevRow: ScientificTableRow
            if let selID = selectedRowID, let idx = displayRows.firstIndex(where: { $0.id == selID }) {
                prevRow = displayRows[max(0, idx - 1)]
            } else {
                prevRow = displayRows[displayRows.count - 1]
            }
            onSelectRow?(prevRow)
            keyboardScrollRequest = ScientificTableScrollRequest(
                rowID: prevRow.id,
                token: (keyboardScrollRequest?.token ?? 0) &+ 1
            )
            return .handled
        case .return:
            guard let onDoubleClickRow,
                  let selID = selectedRowID,
                  let currentRow = displayRows.first(where: { $0.id == selID }) else {
                return .ignored
            }
            onDoubleClickRow(currentRow)
            return .handled
        default:
            return .ignored
        }
    }

    @ViewBuilder
    private func tableBody(
        width: CGFloat,
        viewportWidth: CGFloat,
        trailingPadding: CGFloat,
        displayRows: [ScientificTableRow],
        pinnedRows: [ScientificTableRow],
        pinnedStartIndex: Int,
        skippedBeforePinned: Int,
        truncatedCount: Int,
        totalCount: Int
    ) -> some View {
        VStack(spacing: 0) {
            headerRow(trailingPadding: trailingPadding)
                .frame(width: width, alignment: .leading)
            Divider().overlay(Darkroom.hairline)

            if displayRows.isEmpty && pinnedRows.isEmpty {
                VStack(spacing: 6) {
                    Text(emptyTitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if let emptySubtitle, !emptySubtitle.isEmpty {
                        Text(emptySubtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: min(420, max(180, viewportWidth - 48)))
                    }
                }
                .frame(width: viewportWidth)
                .frame(maxHeight: .infinity)
                .padding(20)
                .frame(width: width, alignment: .leading)
            } else {
                let rowSelectHandler: ((ScientificTableRow) -> Void)? = onSelectRow.map { handler in
                    { selected in
                        isTableFocused = true
                        handler(selected)
                    }
                }
                ScrollViewReader { scrollProxy in
                    ScrollView(.vertical, showsIndicators: true) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(displayRows.enumerated()), id: \.element.id) { idx, row in
                                ScientificTableRowView(
                                    columns: columns,
                                    row: row,
                                    index: idx,
                                    width: width,
                                    trailingPadding: trailingPadding,
                                    rowHeight: rowHeight,
                                    isSelected: selectedRowID == row.id || selectedRowIDs.contains(row.id),
                                    onSelectRow: rowSelectHandler,
                                    onDoubleClickRow: onDoubleClickRow
                                )
                                .contextMenu {
                                    rowContextMenu(row)
                                }
                                .id(row.id)
                            }
                            if !pinnedRows.isEmpty {
                                if skippedBeforePinned > 0 {
                                    HStack(spacing: 6) {
                                        Image(systemName: "ellipsis")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(Darkroom.tertiary)
                                        Text(verbatim: "\(Fmt.grouped(skippedBeforePinned)) rows skipped · showing rows \(Fmt.grouped(pinnedStartIndex + 1))–\(Fmt.grouped(pinnedStartIndex + pinnedRows.count)) around target")
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(Darkroom.secondary)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(Darkroom.sidebar.opacity(0.55))
                                }
                                ForEach(Array(pinnedRows.enumerated()), id: \.element.id) { offset, row in
                                    ScientificTableRowView(
                                        columns: columns,
                                        row: row,
                                        index: pinnedStartIndex + offset,
                                        width: width,
                                        trailingPadding: trailingPadding,
                                        rowHeight: rowHeight,
                                        isSelected: selectedRowID == row.id || selectedRowIDs.contains(row.id),
                                        onSelectRow: rowSelectHandler,
                                        onDoubleClickRow: onDoubleClickRow
                                    )
                                    .contextMenu {
                                        rowContextMenu(row)
                                    }
                                    .id(row.id)
                                }
                            }
                            if truncatedCount > 0 {
                                let shownCount = displayRows.count + pinnedRows.count
                                HStack(spacing: 6) {
                                    Image(systemName: "line.3.horizontal.decrease.circle")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Darkroom.amber)
                                    Text(verbatim: pinnedRows.isEmpty
                                         ? "Showing first \(Fmt.grouped(displayRows.count)) of \(Fmt.grouped(totalCount)) rows — filter or export for the complete table."
                                         : "Showing \(Fmt.grouped(shownCount)) of \(Fmt.grouped(totalCount)) rows — filter or export for the complete table.")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Darkroom.secondary)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Darkroom.sidebar.opacity(0.65))
                            }
                        }
                        .frame(width: width, alignment: .leading)
                    }
                    .frame(width: width)
                    .frame(maxHeight: .infinity)
                    .onChange(of: keyboardScrollRequest) { _, req in
                        guard let req else { return }
                        withAnimation(.easeOut(duration: 0.1)) {
                            scrollProxy.scrollTo(req.rowID, anchor: nil)
                        }
                    }
                    .onChange(of: scrollToRowToken) { _, _ in
                        guard let target = scrollToRowID, !target.isEmpty else { return }
                        withAnimation(.easeOut(duration: 0.14)) {
                            scrollProxy.scrollTo(target, anchor: .center)
                        }
                    }
                }
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private func headerRow(trailingPadding: CGFloat) -> some View {
        HStack(spacing: 8) {
            ForEach(columns) { col in
                ScientificHeaderCellView(
                    column: col,
                    isSorted: sortSpec?.columnID == col.id,
                    direction: sortSpec?.direction ?? .ascending,
                    onTapSort: {
                        guard col.isSortable else { return }
                        if var current = sortSpec, current.columnID == col.id {
                            current.direction.toggle()
                            sortSpec = current
                        } else {
                            // Numeric/trailing columns default descending first for fast max-first inspection; text ascending.
                            let initialDir: ScientificSortDirection = (col.alignment == .trailing) ? .descending : .ascending
                            sortSpec = ScientificSortSpec(columnID: col.id, direction: initialDir)
                        }
                    }
                )
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
        .padding(.trailing, trailingPadding)
        .frame(height: 28)
        .background(Darkroom.sidebar)
    }
}

private struct ScientificHeaderCellView: View {
    let column: ScientificTableColumn
    let isSorted: Bool
    let direction: ScientificSortDirection
    let onTapSort: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: onTapSort) {
            HStack(spacing: 4) {
                if column.alignment == .trailing {
                    Spacer(minLength: 0)
                }
                if let dot = column.accentColor {
                    Circle()
                        .fill(dot)
                        .frame(width: 6, height: 6)
                }
                Text(column.title)
                    .font(.system(size: 10.5, weight: isSorted ? .semibold : .medium))
                    .foregroundStyle(isSorted ? Darkroom.text : Darkroom.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if isSorted {
                    Image(systemName: direction == .ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.85))
                } else if column.isSortable && isHovered {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                }
                if column.alignment == .leading {
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, 2)
            .modifier(ScientificColumnWidthModifier(width: column.width, alignment: column.alignment.swiftUIAlignment))
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                    .fill(isHovered && column.isSortable ? Color.white.opacity(0.06) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!column.isSortable)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(Text(verbatim: column.title))
        .accessibilityValue(
            isSorted
                ? (direction == .ascending ? "Sorted ascending" : "Sorted descending")
                : (column.isSortable ? "Sortable" : "")
        )
        .accessibilityAddTraits(.isHeader)
        .help(column.help ?? (column.isSortable ? "Sort by \(column.title)" : column.title))
    }
}

private struct ScientificTableRowView: View {
    let columns: [ScientificTableColumn]
    let row: ScientificTableRow
    let index: Int
    let width: CGFloat
    let trailingPadding: CGFloat
    let rowHeight: CGFloat
    let isSelected: Bool
    let onSelectRow: ((ScientificTableRow) -> Void)?
    let onDoubleClickRow: ((ScientificTableRow) -> Void)?

    @ViewState private var isHovered = false

    private var rowAccessibilityLabel: String {
        let summary = columns.prefix(4).compactMap { col -> String? in
            let cell = row.cell(for: col.id)
            let value = cell.text.isEmpty ? (cell.badge?.text ?? cell.leadingBadge?.text ?? "") : cell.text
            guard !value.isEmpty, value != "—" else { return nil }
            return "\(col.title) \(value)"
        }.joined(separator: ", ")
        return summary.isEmpty ? "Row \(index + 1)" : summary
    }

    var body: some View {
        let bg: Color = {
            if isSelected { return Color.white.opacity(0.13) }
            if isHovered { return Color.white.opacity(0.05) }
            if let tint = row.rowTint { return tint }
            return Color.clear
        }()

        let rowBase = HStack(spacing: 8) {
            ForEach(columns) { col in
                cellView(content: row.cell(for: col.id), column: col)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 10)
        .padding(.trailing, trailingPadding)
        .frame(width: width, alignment: .leading)
        .frame(minHeight: rowHeight)
        .background(bg)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(Color.white.opacity(0.85)).frame(width: 2)
            } else if row.isFlagged {
                Rectangle().fill(Darkroom.amber).frame(width: 2)
            }
        }
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.white.opacity(0.04)).frame(height: 0.5)
        }
        .opacity(row.isDimmed ? 0.55 : 1.0)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: rowAccessibilityLabel))
        .accessibilityAddTraits(isSelected ? .isSelected : AccessibilityTraits())

        if let onDoubleClickRow {
            rowBase
                .onTapGesture(count: 2) {
                    onSelectRow?(row)
                    onDoubleClickRow(row)
                }
                .onTapGesture(count: 1) {
                    onSelectRow?(row)
                }
        } else if let onSelectRow {
            rowBase
                .onTapGesture {
                    onSelectRow(row)
                }
        } else {
            rowBase
        }
    }

    @ViewBuilder
    private func cellView(content: ScientificCellContent, column: ScientificTableColumn) -> some View {
        let base = HStack(spacing: 4) {
            if column.alignment == .trailing {
                Spacer(minLength: 0)
            }
            if let dot = content.dotColor {
                Circle()
                    .fill(dot)
                    .frame(width: 6, height: 6)
            }
            if let leadingBadge = content.leadingBadge {
                Text(leadingBadge.text)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(leadingBadge.color)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(leadingBadge.color.opacity(0.18), in: Capsule())
                    .lineLimit(1)
                    .fixedSize()
            }
            Text(content.text)
                .font(
                    content.isMonospaced
                        ? .system(size: 11, weight: content.isBold ? .semibold : .regular, design: .monospaced)
                        : .system(size: 11, weight: content.isBold ? .semibold : .regular)
                )
                .monospacedDigit()
                .foregroundStyle(content.textColor ?? Darkroom.text)
                .lineLimit(1)
                .truncationMode(.tail)
            if let sec = content.secondaryText, !sec.isEmpty {
                Text(sec)
                    .font(.system(size: 10))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)
            }
            if let badge = content.badge {
                Text(badge.text)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(badge.color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(badge.color.opacity(badge.isOutlined ? 0.07 : 0.16), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(badge.isOutlined ? badge.color.opacity(0.65) : .clear, lineWidth: 0.75)
                    )
                    .lineLimit(1)
                    .fixedSize()
            }
            if column.alignment == .leading {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 3)
        .modifier(ScientificColumnWidthModifier(width: column.width, alignment: column.alignment.swiftUIAlignment))

        if let helpText = content.help, !helpText.isEmpty {
            base.help(helpText)
        } else {
            base
        }
    }
}

extension ScientificDataTable where RowContextMenu == EmptyView {
    init(
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        sortSpec: Binding<ScientificSortSpec?>,
        selectedRowID: String? = nil,
        selectedRowIDs: Set<String> = [],
        onSelectRow: ((ScientificTableRow) -> Void)? = nil,
        onDoubleClickRow: ((ScientificTableRow) -> Void)? = nil,
        emptyTitle: String = "No rows to display",
        emptySubtitle: String? = nil,
        maxRenderedRows: Int = 4_000,
        rowHeight: CGFloat = 26,
        preSorted: Bool = false,
        totalRowCount: Int? = nil,
        scrollToRowID: String? = nil,
        scrollToRowToken: Int = 0
    ) {
        self.init(
            columns: columns,
            rows: rows,
            sortSpec: sortSpec,
            selectedRowID: selectedRowID,
            selectedRowIDs: selectedRowIDs,
            onSelectRow: onSelectRow,
            onDoubleClickRow: onDoubleClickRow,
            emptyTitle: emptyTitle,
            emptySubtitle: emptySubtitle,
            maxRenderedRows: maxRenderedRows,
            rowHeight: rowHeight,
            preSorted: preSorted,
            totalRowCount: totalRowCount,
            scrollToRowID: scrollToRowID,
            scrollToRowToken: scrollToRowToken,
            rowContextMenu: { _ in EmptyView() }
        )
    }
}

private struct ScientificColumnWidthModifier: ViewModifier {
    let width: ScientificColumnWidth
    let alignment: Alignment

    func body(content: Content) -> some View {
        switch width {
        case .fixed(let w):
            content.frame(width: w, alignment: alignment)
        case .flexible(let minW, let idealW, let maxW):
            content.frame(minWidth: minW, idealWidth: idealW, maxWidth: maxW, alignment: alignment)
        }
    }
}

// MARK: - SummaryTableResult -> Partition-Safe Sorter & Unified Table Adapter

enum ScientificSummaryTableSorter {
    private struct PartitionedEntry {
        let datasetKey: String
        let measureKey: String
        let row: SummaryRow
    }

    private struct PartitionKey: Hashable {
        let dataset: String
        let measure: String
    }

    /// Returns a copy of `result` with rows sorted using the exact partition-safe `(dataset, measure)`
    /// rules rendered by `ScientificSummaryTableView`, so exported TSV/CSV/Markdown match on-screen order.
    static func sortedResult(_ result: SummaryTableResult, by sortSpec: ScientificSortSpec?) -> SummaryTableResult {
        guard let spec = sortSpec,
              let colIdx = result.columns.firstIndex(where: { $0.id == spec.columnID }),
              result.rows.count > 1 else {
            return result
        }

        let cols = result.columns
        let hasDatasetCol = (cols.first?.id == "dataset")
        let measureColIdx = cols.firstIndex(where: { $0.id == "measure" })

        let entries: [PartitionedEntry] = result.rows.map { row in
            let datasetKey = hasDatasetCol ? (row.cells.first ?? "") : ""
            let measureKey: String = {
                // Wide per-entity pivot tables have no `measure` column — keep one unified partition
                // so clicking any column header sorts all entities together.
                guard let mIdx = measureColIdx else { return "" }
                if mIdx < row.cells.count, !row.cells[mIdx].isEmpty {
                    return row.cells[mIdx]
                }
                return row.metricLabel
            }()
            return PartitionedEntry(datasetKey: datasetKey, measureKey: measureKey, row: row)
        }

        let sortedRows: [SummaryRow]
        if spec.columnID == "dataset" && hasDatasetCol {
            var datasetOrder: [String] = []
            var byDataset: [String: [SummaryRow]] = [:]
            for entry in entries {
                if byDataset[entry.datasetKey] == nil { datasetOrder.append(entry.datasetKey) }
                byDataset[entry.datasetKey, default: []].append(entry.row)
            }
            let sortedDatasets = Array(datasetOrder.enumerated()).sorted { lhs, rhs in
                let cmp = lhs.element.localizedStandardCompare(rhs.element)
                if cmp != .orderedSame {
                    return spec.direction == .ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
                }
                return lhs.offset < rhs.offset
            }.map(\.element)
            sortedRows = sortedDatasets.flatMap { byDataset[$0] ?? [] }
        } else if spec.columnID == "measure" {
            var datasetOrder: [String] = []
            var byDataset: [String: [PartitionedEntry]] = [:]
            for entry in entries {
                if byDataset[entry.datasetKey] == nil { datasetOrder.append(entry.datasetKey) }
                byDataset[entry.datasetKey, default: []].append(entry)
            }
            var out: [SummaryRow] = []
            out.reserveCapacity(entries.count)
            for ds in datasetOrder {
                let dsEntries = byDataset[ds] ?? []
                var measureOrder: [String] = []
                var byMeasure: [String: [SummaryRow]] = [:]
                for e in dsEntries {
                    if byMeasure[e.measureKey] == nil { measureOrder.append(e.measureKey) }
                    byMeasure[e.measureKey, default: []].append(e.row)
                }
                let sortedMeasures = Array(measureOrder.enumerated()).sorted { lhs, rhs in
                    let cmp = lhs.element.localizedStandardCompare(rhs.element)
                    if cmp != .orderedSame {
                        return spec.direction == .ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
                    }
                    return lhs.offset < rhs.offset
                }.map(\.element)
                for m in sortedMeasures {
                    out.append(contentsOf: byMeasure[m] ?? [])
                }
            }
            sortedRows = out
        } else {
            var partitionOrder: [PartitionKey] = []
            var partitions: [PartitionKey: [SummaryRow]] = [:]
            for entry in entries {
                let key = PartitionKey(dataset: entry.datasetKey, measure: entry.measureKey)
                if partitions[key] == nil { partitionOrder.append(key) }
                partitions[key, default: []].append(entry.row)
            }
            var out: [SummaryRow] = []
            out.reserveCapacity(entries.count)
            for key in partitionOrder {
                guard let groupRows = partitions[key] else { continue }
                let sortedGroup = Array(groupRows.enumerated()).sorted { lhsPair, rhsPair in
                    let lText = result.displayCell(for: lhsPair.element, at: colIdx, placeholder: "—")
                    let rText = result.displayCell(for: rhsPair.element, at: colIdx, placeholder: "—")
                    let lNum: Double? = (lText == "—") ? nil : (colIdx < lhsPair.element.sortValues.count ? lhsPair.element.sortValues[colIdx].flatMap { $0.isFinite ? $0 : nil } : nil)
                    let rNum: Double? = (rText == "—") ? nil : (colIdx < rhsPair.element.sortValues.count ? rhsPair.element.sortValues[colIdx].flatMap { $0.isFinite ? $0 : nil } : nil)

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

                    let cmp = lText.localizedStandardCompare(rText)
                    if cmp != .orderedSame {
                        return spec.direction == .ascending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
                    }
                    return lhsPair.offset < rhsPair.offset
                }.map(\.element)
                out.append(contentsOf: sortedGroup)
            }
            sortedRows = out
        }

        return SummaryTableResult(
            title: result.title,
            subtitle: result.subtitle,
            columns: result.columns,
            rows: sortedRows,
            notes: result.notes,
            effectiveGrouping: result.effectiveGrouping
        )
    }
}

struct ScientificSummaryTableView: View {
    let result: SummaryTableResult
    private let sortSpecBinding: Binding<ScientificSortSpec?>?
    var showHeaderBar: Bool = true
    @ViewState private var internalSortSpec: ScientificSortSpec?
    @ViewState private var showNotesPopover = false

    init(
        result: SummaryTableResult,
        sortSpec sortSpecBinding: Binding<ScientificSortSpec?>? = nil,
        showHeaderBar: Bool = true
    ) {
        self.result = result
        self.sortSpecBinding = sortSpecBinding
        self.showHeaderBar = showHeaderBar
    }

    private var effectiveSortSpecBinding: Binding<ScientificSortSpec?> {
        sortSpecBinding ?? $internalSortSpec
    }

    private var currentSortSpec: ScientificSortSpec? {
        sortSpecBinding?.wrappedValue ?? internalSortSpec
    }

    private var columnIDs: [String] {
        result.columns.map(\.id)
    }

    private var activeSortSpec: ScientificSortSpec? {
        guard let spec = currentSortSpec, result.columns.contains(where: { $0.id == spec.columnID }) else {
            return nil
        }
        return spec
    }

    private func columnDecimalPlaces(for colIdx: Int, in table: SummaryTableResult) -> Int {
        guard colIdx >= 0, colIdx < table.columns.count else { return 0 }
        let col = table.columns[colIdx]
        guard col.isNumeric,
              col.id != "metric_n",
              col.id != "cell_id",
              col.id != "objects",
              col.id != "cells",
              col.id != "spots",
              col.id != "pixels",
              !col.id.hasPrefix("ch_spots_") else {
            return 0
        }
        var maxFrac = 0
        for row in table.rows {
            let raw = row.displayValue(at: colIdx, placeholder: "")
            guard !raw.isEmpty, let dot = raw.firstIndex(of: ".") else { continue }
            let frac = raw[raw.index(after: dot)...]
            if !frac.isEmpty, frac.allSatisfy(\.isASCII), frac.allSatisfy(\.isNumber) {
                maxFrac = max(maxFrac, frac.count)
            }
        }
        return min(maxFrac, 3)
    }

    private func formattedSummaryCell(
        in table: SummaryTableResult,
        row: SummaryRow,
        colIdx: Int,
        decimalPlaces: Int
    ) -> String {
        let base = table.displayCell(for: row, at: colIdx, placeholder: "—")
        guard base != "—",
              decimalPlaces > 0,
              colIdx < row.sortValues.count,
              let num = row.sortValues[colIdx],
              num.isFinite else {
            return base
        }
        let stripped = base.replacingOccurrences(of: ",", with: "")
        let body = stripped.hasPrefix("-") ? stripped.dropFirst() : stripped[...]
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2,
              !parts[0].isEmpty,
              parts.allSatisfy({ p in p.allSatisfy(\.isASCII) && p.allSatisfy(\.isNumber) }) else {
            return base
        }
        let epsilon = 0.5 * pow(10.0, -Double(decimalPlaces))
        let cleanVal = abs(num) < epsilon ? 0.0 : num
        let formatted = String(format: "%.\(decimalPlaces)f", cleanVal)
        return SummaryTableResult.formatGroupedNumericString(formatted)
    }

    private var columns: [ScientificTableColumn] {
        result.columns.enumerated().map { idx, col in
            let accent: Color? = col.accentARGB.map { argb in
                Color(
                    red: Double((argb >> 16) & 0xFF) / 255.0,
                    green: Double((argb >> 8) & 0xFF) / 255.0,
                    blue: Double(argb & 0xFF) / 255.0
                )
            }
            let decimals = columnDecimalPlaces(for: idx, in: result)
            let titleWidth = CGFloat(col.title.count) * 6.8 + 26
            let width: ScientificColumnWidth = {
                if idx == 0 {
                    let minW = max(112, min(190, ceil(titleWidth)))
                    return .flexible(min: minW, ideal: max(150, minW + 14), max: 240)
                }
                if !col.isNumeric {
                    let minW = max(78, min(180, ceil(titleWidth)))
                    return .flexible(min: minW, ideal: minW + 16, max: 220)
                }
                let maxCellChars = result.rows.prefix(120).reduce(0) { best, row in
                    max(best, formattedSummaryCell(in: result, row: row, colIdx: idx, decimalPlaces: decimals).count)
                }
                let contentWidth = CGFloat(maxCellChars) * 6.9 + 18
                let floorW: CGFloat = (col.title == "N") ? 46 : 78
                let numericW = max(floorW, min(158, ceil(max(titleWidth, contentWidth))))
                return .fixed(numericW)
            }()
            return ScientificTableColumn(
                id: col.id,
                title: col.title,
                width: width,
                alignment: col.isNumeric ? .trailing : .leading,
                isSortable: true,
                accentColor: accent
            )
        }
    }

    private var partitionSortedRows: [ScientificTableRow] {
        let sorted = ScientificSummaryTableSorter.sortedResult(result, by: activeSortSpec)
        let cols = sorted.columns
        let colDecimals = cols.indices.map { columnDecimalPlaces(for: $0, in: sorted) }
        return sorted.rows.map { row in
            var map: [String: ScientificCellContent] = [:]
            map.reserveCapacity(cols.count)
            for (idx, col) in cols.enumerated() {
                let text = formattedSummaryCell(in: sorted, row: row, colIdx: idx, decimalPlaces: colDecimals[idx])
                let isPlaceholder = (text == "—")
                let num: Double? = isPlaceholder ? nil : (idx < row.sortValues.count ? row.sortValues[idx] : nil)
                map[col.id] = ScientificCellContent(
                    text,
                    textColor: isPlaceholder
                        ? Darkroom.tertiary
                        : (col.isNumeric ? Darkroom.text : (idx == 0 ? Darkroom.text : Darkroom.secondary)),
                    isMonospaced: col.isNumeric || isPlaceholder,
                    isBold: idx == 0 && !isPlaceholder,
                    sortNumber: num
                )
            }
            return ScientificTableRow(id: row.id, cells: map)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if showHeaderBar && (!result.subtitle.isEmpty || !result.notes.isEmpty) {
                HStack(spacing: 8) {
                    Text(result.subtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    if let firstNote = result.notes.first {
                        Text("·  \(firstNote)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(result.notes.joined(separator: "\n"))
                    }
                    Spacer(minLength: 4)
                    if result.notes.count > 1 {
                        Button {
                            showNotesPopover.toggle()
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "info.circle")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("+\(result.notes.count - 1) note\(result.notes.count - 1 == 1 ? "" : "s")")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2.5)
                            .background(Color.white.opacity(0.07), in: Capsule())
                            .overlay(Capsule().strokeBorder(Darkroom.hairline, lineWidth: 0.7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("View all \(result.notes.count) summary notes")
                        .popover(isPresented: $showNotesPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Summary notes (\(result.notes.count))")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                Divider().overlay(Darkroom.hairline)
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 6) {
                                        ForEach(Array(result.notes.enumerated()), id: \.offset) { idx, note in
                                            HStack(alignment: .top, spacing: 6) {
                                                Text("\(idx + 1).")
                                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                    .foregroundStyle(Darkroom.tertiary)
                                                    .frame(width: 18, alignment: .trailing)
                                                Text(verbatim: note)
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(Darkroom.text)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                    }
                                }
                                .frame(maxHeight: 240)
                            }
                            .padding(12)
                            .frame(width: 360)
                            .background(Darkroom.sidebar)
                            .preferredColorScheme(.dark)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Darkroom.card.opacity(0.65))
                Divider().overlay(Darkroom.hairline)
            }

            ScientificDataTable(
                columns: columns,
                rows: partitionSortedRows,
                sortSpec: effectiveSortSpecBinding,
                emptyTitle: "No summary statistics yet",
                emptySubtitle: "Select metrics or broaden filters to summarize this dataset.",
                preSorted: true
            )
        }
        .onChange(of: columnIDs) { _, _ in
            effectiveSortSpecBinding.wrappedValue = nil
        }
    }
}

// MARK: - Reusable Live Summary Strip & Custom Summarization Popover

private struct SummaryOptionChip: View {
    let title: String
    let isSelected: Bool
    var monospaced: Bool = false
    var helpText: String? = nil
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        let base = Button(action: action) {
            Text(verbatim: title)
                .font(
                    monospaced
                        ? .system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced)
                        : .system(size: 11, weight: isSelected ? .semibold : .medium)
                )
                .foregroundStyle(isSelected ? Darkroom.text : Darkroom.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .padding(.horizontal, 6)
                .background(
                    isSelected
                        ? Color.white.opacity(isHovered ? 0.20 : 0.16)
                        : (isHovered ? Color.white.opacity(0.10) : Color.white.opacity(0.06)),
                    in: RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                )
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.16), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.5
                            )
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }

        if let helpText, !helpText.isEmpty {
            base.help(helpText)
        } else {
            base
        }
    }
}

private struct SummaryExportRowButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.text)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5.5)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(isHovered ? Color.white.opacity(0.09) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

struct ScientificSummaryBar: View {
    let summary: SummaryTableResult
    @Binding var config: SummaryConfig
    let availableGroupings: [SummaryGrouping]
    var availableChannels: [String] = []
    var effectiveGrouping: SummaryGrouping? = nil
    var showCategoryToggles: Bool = true
    var showSpotsCategoryToggle: Bool = true
    var showModeToggle: Bool = true
    var showHighlightPills: Bool = true
    @Binding var showSummaryTable: Bool
    var summarySortSpec: ScientificSortSpec? = nil
    var hideDuplicateTSVCSV: Bool = false
    var exportButtonPrefix: String = ""
    var suggestedCSVFilename: String = "custom_summary.csv"
    var exportDirectoryURL: URL? = nil
    var onFeedback: ((String) -> Void)? = nil

    @ViewState private var showConfigPopover = false
    @ViewState private var showSummaryExportPopover = false
    @ViewState private var isConfigHovered = false
    @ViewState private var newPresetName = ""
    @ViewState private var presetsRevision = 0

    private var activePresetLabel: String {
        config.displayPresetLabel
    }

    private var displayedGrouping: SummaryGrouping {
        if let effectiveGrouping { return effectiveGrouping }
        if !summary.columns.isEmpty || !summary.notes.isEmpty {
            return summary.effectiveGrouping
        }
        if availableGroupings.contains(config.grouping) {
            return config.grouping
        }
        return availableGroupings.first ?? summary.effectiveGrouping
    }

    private var isShowingSummary: Bool {
        !showModeToggle || showSummaryTable
    }

    private var acrossAllGroupings: [SummaryGrouping] {
        availableGroupings.filter { !$0.isWidePivot }
    }

    private var perEntityGroupings: [SummaryGrouping] {
        availableGroupings.filter(\.isWidePivot)
    }

    private var showExtraColumnToggles: Bool {
        showCategoryToggles && (displayedGrouping.isWidePivot || !perEntityGroupings.isEmpty)
    }

    @ViewBuilder
    private func configureButtonLabel(primary: String, secondary: String?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "function")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
                .fixedSize()
            Text(verbatim: primary)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            if let secondary, !secondary.isEmpty {
                Text(verbatim: "· \(secondary)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize()
        }
        .padding(.horizontal, 8.5)
        .frame(height: 24)
        .background(
            showConfigPopover
                ? Color.white.opacity(0.16)
                : (isConfigHovered ? Color.white.opacity(0.10) : Color.white.opacity(0.06)),
            in: RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
        )
        .contentShape(Rectangle())
    }

    var body: some View {
        let sortedExportSummary = ScientificSummaryTableSorter.sortedResult(summary, by: summarySortSpec)
        let canExport = !sortedExportSummary.rows.isEmpty

        HStack(spacing: 8) {
            if showModeToggle {
                DarkroomSegmentedSwitch(
                    options: [
                        (value: false, title: "Detail"),
                        (value: true, title: "Summary"),
                    ],
                    selection: $showSummaryTable,
                    compact: true,
                    helpText: "Switch between individual detail rows and the summary table"
                )
                .fixedSize()
                .layoutPriority(4)
            }

            if isShowingSummary {
                let fullPrimary = displayedGrouping.isWidePivot ? displayedGrouping.shortLabel : activePresetLabel
                let fullSecondary = displayedGrouping.isWidePivot ? "Wide Columns" : displayedGrouping.shortLabel

                Button {
                    showConfigPopover.toggle()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        configureButtonLabel(primary: fullPrimary, secondary: fullSecondary)
                        configureButtonLabel(primary: fullPrimary, secondary: nil)
                        configureButtonLabel(primary: "Configure", secondary: nil)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { isConfigHovered = $0 }
                .layoutPriority(2)
                .help("Configure summary grouping, statistics, and columns (\(fullPrimary) · \(fullSecondary))")
                .popover(isPresented: $showConfigPopover, arrowEdge: .bottom) {
                    summaryPopoverContent
                }

                if config.selectedChannelLabels != nil {
                    Button {
                        var next = config
                        next.selectedChannelLabels = nil
                        config = next
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                            Text("Clear channel filter")
                                .font(.system(size: 10.5, weight: .semibold))
                                .lineLimit(1)
                        }
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Darkroom.amber.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.35), lineWidth: 0.8))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .layoutPriority(2)
                    .help("Clear active summary channel filter to include all channels")
                }
            }

            Spacer(minLength: 4)

            if isShowingSummary {
                if hideDuplicateTSVCSV {
                    Button("Copy MD") {
                        copySummaryMarkdown(sortedExportSummary)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(!canExport)
                    .help("Copy the displayed summary table as formatted Markdown")
                    .layoutPriority(3)
                } else {
                    let tsvLabel = "Copy \(exportButtonPrefix)TSV"
                    let mdLabel = "Copy \(exportButtonPrefix)MD"
                    let csvLabel = "Save \(exportButtonPrefix)CSV…"
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            Button(tsvLabel) {
                                copySummaryTSV(sortedExportSummary)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .disabled(!canExport)
                            .help("Copy the displayed summary table as tab-separated values")

                            Button(mdLabel) {
                                copySummaryMarkdown(sortedExportSummary)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .disabled(!canExport)
                            .help("Copy the displayed summary table as formatted Markdown")

                            Button(csvLabel) {
                                saveSummaryCSV(sortedExportSummary)
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .fixedSize()
                            .disabled(!canExport)
                            .help("Save the displayed summary table as CSV")
                        }

                        Button {
                            showSummaryExportPopover.toggle()
                        } label: {
                            HStack(spacing: 4) {
                                Text("Export Summary")
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showSummaryExportPopover))
                        .fixedSize()
                        .disabled(!canExport)
                        .help("Copy or save the displayed summary table (TSV, Markdown, CSV)")
                        .popover(isPresented: $showSummaryExportPopover, arrowEdge: .bottom) {
                            summaryExportPopoverContent(sortedExportSummary: sortedExportSummary)
                        }
                    }
                    .layoutPriority(3)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.92))
    }

    private func copySummaryTSV(_ sortedExportSummary: SummaryTableResult) {
        ScientificDataTableExporter.copyToPasteboard(sortedExportSummary.formatTSV())
        onFeedback?("Copied summary TSV (\(sortedExportSummary.rows.count) rows)")
    }

    private func copySummaryMarkdown(_ sortedExportSummary: SummaryTableResult) {
        ScientificDataTableExporter.copyToPasteboard(sortedExportSummary.formatMarkdown())
        onFeedback?("Copied summary Markdown (\(sortedExportSummary.rows.count) rows)")
    }

    private func saveSummaryCSV(_ sortedExportSummary: SummaryTableResult) {
        ScientificDataTableExporter.presentSavePanel(
            text: sortedExportSummary.formatCSV(),
            suggestedFilename: suggestedCSVFilename,
            title: "Export Custom Summary CSV",
            contentType: .commaSeparatedText,
            directoryURL: exportDirectoryURL,
            onSaved: { url in
                onFeedback?("Saved \(url.lastPathComponent)")
            },
            onError: { err in
                onFeedback?("Export failed: \(err)")
            }
        )
    }

    private func summaryExportPopoverContent(sortedExportSummary: SummaryTableResult) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !hideDuplicateTSVCSV {
                SummaryExportRowButton(title: "Copy \(exportButtonPrefix)TSV", symbol: "doc.on.clipboard") {
                    showSummaryExportPopover = false
                    copySummaryTSV(sortedExportSummary)
                }
            }
            SummaryExportRowButton(title: "Copy Markdown", symbol: "doc.text") {
                showSummaryExportPopover = false
                copySummaryMarkdown(sortedExportSummary)
            }
            if !hideDuplicateTSVCSV {
                Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
                SummaryExportRowButton(title: "Save \(exportButtonPrefix)CSV…", symbol: "tablecells") {
                    showSummaryExportPopover = false
                    saveSummaryCSV(sortedExportSummary)
                }
            }
        }
        .padding(8)
        .frame(width: 196)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private var summaryPopoverContent: some View {
        let _ = presetsRevision
        let allPresets = SummaryPresetStore.allPresets()
        let acrossAll = acrossAllGroupings
        let perEntity = perEntityGroupings
        let showDualGroupingSections = !acrossAll.isEmpty && !perEntity.isEmpty

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // Grouping (Across All vs Per Entity Wide Columns)
                if availableGroupings.count > 1 {
                    VStack(alignment: .leading, spacing: 8) {
                        if showDualGroupingSections {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Across all")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                groupingGrid(acrossAll)
                            }
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Per entity (wide columns)")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                groupingGrid(perEntity)
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(perEntity.isEmpty ? "Group by" : "Per entity (wide columns)")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                groupingGrid(availableGroupings)
                            }
                        }
                    }
                }

                // Statistical Presets
                VStack(alignment: .leading, spacing: 6) {
                    Text("Statistical presets")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(allPresets) { preset in
                            presetCard(preset)
                        }
                    }
                }

                // Metrics
                VStack(alignment: .leading, spacing: 6) {
                    Text("Statistics")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 62), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(SummaryMetric.allCases) { metric in
                            let selected = config.effectiveMetrics.contains(metric)
                            SummaryOptionChip(
                                title: metric.shortLabel,
                                isSelected: selected,
                                monospaced: true
                            ) {
                                var next = config
                                var metrics = next.effectiveMetrics
                                if selected {
                                    if metrics.count > 1 {
                                        metrics.removeAll { $0 == metric }
                                    }
                                } else {
                                    metrics.append(metric)
                                }
                                next.metrics = metrics
                                next.presetName = nil
                                config = next
                            }
                        }
                    }
                }

                // Categories & Extra Per-Entity Columns
                if showCategoryToggles {
                    let activeCategoryCount =
                        (config.includeGeometry ? 1 : 0)
                        + (config.includeIntensity ? 1 : 0)
                        + ((showSpotsCategoryToggle && config.includeSpots) ? 1 : 0)
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Included categories")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        HStack(spacing: 6) {
                            DarkroomTogglePill("Geometry", isOn: config.includeGeometry, compact: true) {
                                if config.includeGeometry && activeCategoryCount <= 1 { return }
                                var c = config
                                c.includeGeometry.toggle()
                                config = c
                            }
                            DarkroomTogglePill("Intensity", isOn: config.includeIntensity, compact: true) {
                                if config.includeIntensity && activeCategoryCount <= 1 { return }
                                var c = config
                                c.includeIntensity.toggle()
                                config = c
                            }
                            if showSpotsCategoryToggle {
                                DarkroomTogglePill("Spots", isOn: config.includeSpots, compact: true) {
                                    if config.includeSpots && activeCategoryCount <= 1 { return }
                                    var c = config
                                    c.includeSpots.toggle()
                                    config = c
                                }
                            }
                        }
                    }
                }

                if showExtraColumnToggles {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Per-entity columns")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        HStack(spacing: 6) {
                            DarkroomTogglePill(
                                "Spread (SD)",
                                isOn: config.includeSpreadMetrics,
                                compact: true,
                                helpText: "Include per-channel SD and area SD columns in wide per-entity tables"
                            ) {
                                var c = config
                                c.includeSpreadMetrics.toggle()
                                config = c
                            }
                            DarkroomTogglePill(
                                "IntDen",
                                isOn: config.includeIntDen,
                                compact: true,
                                helpText: "Include per-channel Integrated Density (IntDen) columns"
                            ) {
                                var c = config
                                c.includeIntDen.toggle()
                                config = c
                            }
                            DarkroomTogglePill(
                                "Spots/100µm²",
                                isOn: config.includeSpotDensity,
                                compact: true,
                                helpText: "Include calibrated spot density (/100 µm²) column when areas and spots exist"
                            ) {
                                var c = config
                                c.includeSpotDensity.toggle()
                                config = c
                            }
                        }
                    }
                }

                // Channel subset filter — ALWAYS show Clear button when a channel filter is active, even on 1-channel images
                if availableChannels.count > 1 || config.selectedChannelLabels != nil {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Channels")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                            Spacer()
                            if config.selectedChannelLabels != nil {
                                Button {
                                    var c = config
                                    c.selectedChannelLabels = nil
                                    config = c
                                } label: {
                                    Text("Clear channel filter")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(Darkroom.amber)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        if availableChannels.count > 1 {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: 5)], alignment: .leading, spacing: 5) {
                                ForEach(availableChannels, id: \.self) { label in
                                    let on = config.includesChannel(label)
                                    SummaryOptionChip(title: label, isSelected: on) {
                                        var c = config
                                        var set = c.selectedChannelLabels ?? Set(availableChannels)
                                        if set.contains(label) {
                                            if set.count > 1 { set.remove(label) }
                                        } else {
                                            set.insert(label)
                                        }
                                        c.selectedChannelLabels = (set.count == availableChannels.count) ? nil : set
                                        config = c
                                    }
                                }
                            }
                        } else if let stale = config.selectedChannelLabels {
                            Text("Active filter (\(stale.sorted().joined(separator: ", "))) restricts this single-channel view.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                Divider().overlay(Darkroom.hairline)

                // Save custom preset
                HStack(spacing: 6) {
                    TextField("Save preset name…", text: $newPresetName)
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.text)
                        .darkroomField(height: 24)
                        .onSubmit {
                            saveCustomPreset()
                        }
                    Button("Save Preset") {
                        saveCustomPreset()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(14)
        }
        .frame(width: 410)
        .frame(maxHeight: 540)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
    }

    private func saveCustomPreset() {
        let trimmed = newPresetName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let liveSelectedChannels = config.selectedChannelLabels
        let saved = SummaryPresetStore.saveCustomPreset(name: trimmed, config: config)
        var next = saved.config
        next.selectedChannelLabels = liveSelectedChannels
        config = next
        newPresetName = ""
        presetsRevision &+= 1
        onFeedback?("Saved preset '\(saved.name)'")
    }

    @ViewBuilder
    private func groupingGrid(_ groupings: [SummaryGrouping]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 6)], alignment: .leading, spacing: 6) {
            ForEach(groupings) { grp in
                SummaryOptionChip(
                    title: grp.shortLabel,
                    isSelected: displayedGrouping == grp,
                    helpText: grp.description
                ) {
                    var next = config
                    next.grouping = grp
                    config = next
                }
            }
        }
    }

    @ViewBuilder
    private func presetCard(_ preset: SummaryPreset) -> some View {
        let isSelected: Bool = {
            if config.presetName == preset.name { return true }
            if preset.isBuiltIn && config.presetName == nil {
                return config.effectiveMetrics == preset.config.effectiveMetrics
            }
            return false
        }()

        ZStack(alignment: .topTrailing) {
            Button {
                if preset.isBuiltIn {
                    // Built-in presets apply ONLY their statistical metric set — preserving grouping,
                    // channel filter, and category/column toggles.
                    var next = config
                    next.metrics = preset.config.effectiveMetrics
                    next.presetName = preset.name
                    config = next
                } else {
                    var next = preset.config
                    next.selectedChannelLabels = config.selectedChannelLabels
                    if !availableGroupings.contains(next.grouping) {
                        next.grouping = availableGroupings.contains(config.grouping)
                            ? config.grouping
                            : (availableGroupings.first ?? .overall)
                    }
                    config = next
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: preset.displayName)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Darkroom.text : Darkroom.secondary)
                        .lineLimit(1)
                        .padding(.trailing, preset.isBuiltIn ? 0 : 18)
                    Text(verbatim: preset.displayDescription)
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 6)
                .background(
                    isSelected ? Color.white.opacity(0.16) : Darkroom.card,
                    in: RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                )
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.16), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.5
                            )
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(preset.displayDescription)

            if !preset.isBuiltIn {
                Button {
                    SummaryPresetStore.deleteCustomPreset(id: preset.id)
                    if config.presetName == preset.name {
                        var next = config
                        next.presetName = nil
                        config = next
                    }
                    presetsRevision &+= 1
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Delete custom preset")
            }
        }
    }
}
