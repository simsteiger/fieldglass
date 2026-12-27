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

    init(_ text: String, color: Color) {
        self.text = text
        self.color = color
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
                if let sec = c.secondaryText, !sec.isEmpty {
                    return escape("\(c.text) \(sec)")
                }
                return escape(c.text)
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
    var onSelectRow: ((ScientificTableRow) -> Void)?
    var onDoubleClickRow: ((ScientificTableRow) -> Void)?
    var emptyTitle: String
    var emptySubtitle: String?
    var maxRenderedRows: Int
    var rowHeight: CGFloat
    var preSorted: Bool
    var totalRowCount: Int?
    let rowContextMenu: (ScientificTableRow) -> RowContextMenu

    @FocusState private var isTableFocused: Bool
    @ViewState private var keyboardScrollRequest: ScientificTableScrollRequest? = nil

    init(
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        sortSpec: Binding<ScientificSortSpec?>,
        selectedRowID: String? = nil,
        onSelectRow: ((ScientificTableRow) -> Void)? = nil,
        onDoubleClickRow: ((ScientificTableRow) -> Void)? = nil,
        emptyTitle: String = "No rows to display",
        emptySubtitle: String? = nil,
        maxRenderedRows: Int = 4_000,
        rowHeight: CGFloat = 25,
        preSorted: Bool = false,
        totalRowCount: Int? = nil,
        @ViewBuilder rowContextMenu: @escaping (ScientificTableRow) -> RowContextMenu
    ) {
        self.columns = columns
        self.rows = rows
        self._sortSpec = sortSpec
        self.selectedRowID = selectedRowID
        self.onSelectRow = onSelectRow
        self.onDoubleClickRow = onDoubleClickRow
        self.emptyTitle = emptyTitle
        self.emptySubtitle = emptySubtitle
        self.maxRenderedRows = maxRenderedRows
        self.rowHeight = rowHeight
        self.preSorted = preSorted
        self.totalRowCount = totalRowCount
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
        let displayRows = allSorted.count > maxRenderedRows ? Array(allSorted.prefix(maxRenderedRows)) : allSorted
        let effectiveTotal = max(allSorted.count, totalRowCount ?? allSorted.count)
        let truncatedCount = max(0, effectiveTotal - displayRows.count)

        GeometryReader { geo in
            let viewportW = max(240, geo.size.width)
            let tableW = max(viewportW, totalMinimumWidth)
            let needsHScroll = totalMinimumWidth > viewportW + 1

            ZStack(alignment: .trailing) {
                Group {
                    if needsHScroll {
                        ScrollView(.horizontal, showsIndicators: true) {
                            tableBody(
                                width: tableW,
                                viewportWidth: viewportW,
                                displayRows: displayRows,
                                truncatedCount: truncatedCount,
                                totalCount: effectiveTotal
                            )
                        }
                    } else {
                        tableBody(
                            width: viewportW,
                            viewportWidth: viewportW,
                            displayRows: displayRows,
                            truncatedCount: truncatedCount,
                            totalCount: effectiveTotal
                        )
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)

                if needsHScroll {
                    LinearGradient(
                        colors: [.clear, Darkroom.canvas.opacity(0.85)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 22)
                    .frame(maxHeight: .infinity)
                    .allowsHitTesting(false)

                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 8.5, weight: .bold))
                                .foregroundStyle(Darkroom.secondary.opacity(0.85))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 3)
                                .background(Darkroom.sidebar.opacity(0.88), in: Capsule())
                        }
                        .padding(.top, 5)
                        .padding(.trailing, 3)
                        Spacer(minLength: 0)
                    }
                    .frame(width: 22)
                    .allowsHitTesting(false)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .background(Darkroom.canvas)
        .focusable()
        .focused($isTableFocused)
        .focusEffectDisabled()
        .onKeyPress { press in
            handleKeyPress(press, displayRows: displayRows)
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
        displayRows: [ScientificTableRow],
        truncatedCount: Int,
        totalCount: Int
    ) -> some View {
        VStack(spacing: 0) {
            headerRow
                .frame(width: width, alignment: .leading)
            Divider().overlay(Darkroom.hairline)

            if displayRows.isEmpty {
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
                                    rowHeight: rowHeight,
                                    isSelected: selectedRowID == row.id,
                                    onSelectRow: rowSelectHandler,
                                    onDoubleClickRow: onDoubleClickRow
                                )
                                .contextMenu {
                                    rowContextMenu(row)
                                }
                                .id(row.id)
                            }
                            if truncatedCount > 0 {
                                HStack(spacing: 6) {
                                    Image(systemName: "line.3.horizontal.decrease.circle")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Darkroom.amber)
                                    Text("Showing first \(displayRows.count.formatted()) of \(totalCount.formatted()) rows — filter or export for the complete table.")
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
                }
            }
        }
        .frame(width: width, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
    }

    private var headerRow: some View {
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
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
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
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                } else if column.isSortable && isHovered {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 8))
                        .foregroundStyle(Darkroom.tertiary)
                }
                if column.alignment == .leading {
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 3)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4)
                    .fill(isHovered && column.isSortable ? Color.white.opacity(0.06) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!column.isSortable)
        .onHover { hovering in
            isHovered = hovering
        }
        .modifier(ScientificColumnWidthModifier(width: column.width, alignment: column.alignment.swiftUIAlignment))
        .help(column.help ?? (column.isSortable ? "Sort by \(column.title)" : column.title))
    }
}

private struct ScientificTableRowView: View {
    let columns: [ScientificTableColumn]
    let row: ScientificTableRow
    let index: Int
    let width: CGFloat
    let rowHeight: CGFloat
    let isSelected: Bool
    let onSelectRow: ((ScientificTableRow) -> Void)?
    let onDoubleClickRow: ((ScientificTableRow) -> Void)?

    @ViewState private var isHovered = false

    var body: some View {
        let bg: Color = {
            if isSelected { return Color.accentColor.opacity(0.20) }
            if isHovered { return Color.white.opacity(0.05) }
            if let tint = row.rowTint { return tint }
            return (index % 2 == 1) ? Color.white.opacity(0.02) : Color.clear
        }()

        let rowBase = HStack(spacing: 8) {
            ForEach(columns) { col in
                cellView(content: row.cell(for: col.id), column: col)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(width: width, alignment: .leading)
        .frame(minHeight: rowHeight)
        .background(bg)
        .overlay(alignment: .leading) {
            if isSelected {
                Rectangle().fill(Color.accentColor).frame(width: 2.5)
            } else if row.isFlagged {
                Rectangle().fill(Darkroom.amber).frame(width: 2.5)
            }
        }
        .opacity(row.isDimmed ? 0.55 : 1.0)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
        }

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
                    .font(.system(size: 9, weight: .bold))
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
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(badge.color)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(badge.color.opacity(0.16), in: Capsule())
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
        onSelectRow: ((ScientificTableRow) -> Void)? = nil,
        onDoubleClickRow: ((ScientificTableRow) -> Void)? = nil,
        emptyTitle: String = "No rows to display",
        emptySubtitle: String? = nil,
        maxRenderedRows: Int = 4_000,
        rowHeight: CGFloat = 25,
        preSorted: Bool = false,
        totalRowCount: Int? = nil
    ) {
        self.init(
            columns: columns,
            rows: rows,
            sortSpec: sortSpec,
            selectedRowID: selectedRowID,
            onSelectRow: onSelectRow,
            onDoubleClickRow: onDoubleClickRow,
            emptyTitle: emptyTitle,
            emptySubtitle: emptySubtitle,
            maxRenderedRows: maxRenderedRows,
            rowHeight: rowHeight,
            preSorted: preSorted,
            totalRowCount: totalRowCount,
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
                if let mIdx = measureColIdx, mIdx < row.cells.count, !row.cells[mIdx].isEmpty {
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

    private var columns: [ScientificTableColumn] {
        result.columns.enumerated().map { idx, col in
            let accent: Color? = col.accentARGB.map { argb in
                Color(
                    red: Double((argb >> 16) & 0xFF) / 255.0,
                    green: Double((argb >> 8) & 0xFF) / 255.0,
                    blue: Double(argb & 0xFF) / 255.0
                )
            }
            let width: ScientificColumnWidth = {
                if idx == 0 { return .flexible(min: 110, ideal: 150, max: 240) }
                if !col.isNumeric { return .flexible(min: 100, ideal: 140, max: 220) }
                return .fixed(78)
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
        return sorted.rows.map { row in
            var map: [String: ScientificCellContent] = [:]
            map.reserveCapacity(cols.count)
            for (idx, col) in cols.enumerated() {
                let text = sorted.displayCell(for: row, at: idx, placeholder: "—")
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
                                    .font(.system(size: 9.5, weight: .semibold))
                                Text("+\(result.notes.count - 1) note\(result.notes.count - 1 == 1 ? "" : "s")")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.07), in: Capsule())
                            .overlay(Capsule().strokeBorder(Darkroom.hairline, lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                        .help("View all \(result.notes.count) summary notes")
                        .popover(isPresented: $showNotesPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("SUMMARY NOTES (\(result.notes.count))")
                                    .font(.system(size: 10, weight: .bold, design: .rounded))
                                    .tracking(0.5)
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

struct ScientificSummaryBar: View {
    let summary: SummaryTableResult
    @Binding var config: SummaryConfig
    let availableGroupings: [SummaryGrouping]
    var availableChannels: [String] = []
    var effectiveGrouping: SummaryGrouping? = nil
    var showCategoryToggles: Bool = true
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
    @ViewState private var newPresetName = ""
    @ViewState private var presetsRevision = 0

    private static let preferredHeadlineColumnIDs: [String] = [
        "metric_Mean",
        "metric_Median",
        SummaryColumn.scalarValueColumnID,
        "metric_N",
        "metric_Sum",
    ]

    private static let dispersionOnlyColumnIDs: Set<String> = [
        "metric_SD",
        "metric_SEM",
        "metric_IQR",
        "metric_CV_pct",
        "metric_Max",
        "metric_P10",
        "metric_P90",
    ]

    private var activePresetLabel: String {
        if let name = config.presetName, !name.isEmpty {
            return name
        }
        return "Custom"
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

    private func primaryHeadlineCell(for row: SummaryRow) -> (title: String, value: String)? {
        let cols = summary.columns
        // 1. Prefer central tendency / scalar value / sample count in strict order.
        for colID in Self.preferredHeadlineColumnIDs {
            guard let idx = cols.firstIndex(where: { $0.id == colID }) else { continue }
            let val = row.displayValue(at: idx, placeholder: "")
            if !val.isEmpty && val != "—" {
                return (cols[idx].title, val)
            }
        }
        // 2. Fallback to the first non-dispersion numeric column (NEVER grab SD/SEM/IQR/CV%/Max/P10/P90).
        for (idx, col) in cols.enumerated() where col.isNumeric && !Self.dispersionOnlyColumnIDs.contains(col.id) {
            let val = row.displayValue(at: idx, placeholder: "")
            if !val.isEmpty && val != "—" {
                return (col.title, val)
            }
        }
        return nil
    }

    private var highlightPills: [(label: String, value: String)] {
        guard !summary.rows.isEmpty else { return [] }
        let hasDatasetCol = (summary.columns.first?.id == "dataset")
        let uniqueDatasets: Set<String> = hasDatasetCol
            ? Set(summary.rows.compactMap { row -> String? in
                guard let ds = row.cells.first, !ds.isEmpty else { return nil }
                return ds
            })
            : []
        let spansMultipleDatasets = hasDatasetCol && uniqueDatasets.count > 1

        func compactGroup(_ raw: String) -> String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = trimmed.range(of: "·") {
                let after = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !after.isEmpty { return after }
            }
            return trimmed
        }

        func makePill(for row: SummaryRow) -> (label: String, value: String)? {
            guard let headline = primaryHeadlineCell(for: row) else { return nil }
            let datasetName = hasDatasetCol ? (row.cells.first ?? "") : ""
            let groupClean = row.groupLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let isGenericGroup = groupClean.isEmpty
                || groupClean == "All"
                || groupClean.hasPrefix("All ")
                || groupClean == "Overall"
                || groupClean == "Particles"
            let shortGroup = compactGroup(groupClean)
            let label: String
            if spansMultipleDatasets && !datasetName.isEmpty {
                label = isGenericGroup
                    ? "\(datasetName) · \(row.metricLabel)"
                    : "\(datasetName) · \(shortGroup) · \(row.metricLabel)"
            } else {
                label = isGenericGroup ? row.metricLabel : "\(shortGroup) · \(row.metricLabel)"
            }
            return (label, "\(headline.title) \(headline.value)")
        }

        if spansMultipleDatasets {
            // Show one headline pill per dataset first (up to 4), then top up to 3 if needed.
            var pills: [(label: String, value: String)] = []
            var seenDatasets = Set<String>()
            var usedIDs = Set<String>()
            for row in summary.rows {
                guard pills.count < 4 else { break }
                let ds = row.cells.first ?? ""
                guard !ds.isEmpty, !seenDatasets.contains(ds), let pill = makePill(for: row) else { continue }
                seenDatasets.insert(ds)
                usedIDs.insert(row.id)
                pills.append(pill)
            }
            if pills.count < 3 {
                for row in summary.rows where !usedIDs.contains(row.id) {
                    guard pills.count < 3 else { break }
                    if let pill = makePill(for: row) {
                        usedIDs.insert(row.id)
                        pills.append(pill)
                    }
                }
            }
            return pills
        }

        var pills: [(label: String, value: String)] = []
        for row in summary.rows {
            guard pills.count < 3 else { break }
            if let pill = makePill(for: row) {
                pills.append(pill)
            }
        }
        return pills
    }

    private static func compactMetricLabel(_ label: String) -> String {
        guard let open = label.range(of: " ("),
              let close = label.range(of: ")", range: open.upperBound..<label.endIndex) else {
            return label
        }
        var stripped = label
        stripped.removeSubrange(open.lowerBound..<close.upperBound)
        let cleaned = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? label : cleaned
    }

    @ViewBuilder
    private func summarizeButtonLabel(subtitle: String?) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "function")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
                .fixedSize()
            Text("Summarize")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            if let subtitle, !subtitle.isEmpty {
                Text(verbatim: subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .semibold))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            showConfigPopover ? Color.white.opacity(0.15) : Darkroom.card,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(showConfigPopover ? Color.white.opacity(0.36) : Darkroom.hairline, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func highlightPillBody(label: String, value: String, extraCount: Int, allowTruncate: Bool) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: label)
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .fixedSize(horizontal: !allowTruncate, vertical: false)
            Text(verbatim: value)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .fixedSize()
            if extraCount > 0 {
                Text(verbatim: "+\(extraCount)")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(Color.white.opacity(0.04), in: Capsule())
        .overlay(Capsule().strokeBorder(Darkroom.hairline.opacity(0.65), lineWidth: 0.7))
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                showConfigPopover.toggle()
            } label: {
                ViewThatFits(in: .horizontal) {
                    summarizeButtonLabel(subtitle: "· \(activePresetLabel) · \(displayedGrouping.rawValue)")
                    summarizeButtonLabel(subtitle: "· \(activePresetLabel)")
                    summarizeButtonLabel(subtitle: nil)
                }
            }
            .buttonStyle(.plain)
            .layoutPriority(0)
            .help("Summarize · \(activePresetLabel) · \(displayedGrouping.rawValue)")
            .popover(isPresented: $showConfigPopover, arrowEdge: .bottom) {
                summaryPopoverContent
            }

            if config.selectedChannelLabels != nil {
                Button {
                    var next = config
                    next.selectedChannelLabels = nil
                    config = next
                } label: {
                    HStack(spacing: 3.5) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 9.5))
                        Text("Clear channel filter")
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Darkroom.amber)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(Darkroom.amber.opacity(0.14), in: Capsule())
                    .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.35), lineWidth: 0.8))
                }
                .buttonStyle(.plain)
                .fixedSize()
                .layoutPriority(2)
                .help("Clear active summary channel filter to include all channels")
            }

            if showHighlightPills, let headline = highlightPills.first {
                let extraCount = max(0, highlightPills.count - 1)
                let shortLabel = Self.compactMetricLabel(headline.label)
                let tooltipBody = highlightPills.map { "\($0.label): \($0.value)" }.joined(separator: "\n")
                let fullHelp = showModeToggle
                    ? "\(tooltipBody)\n\nClick Summary Table for full breakdown."
                    : tooltipBody
                ViewThatFits(in: .horizontal) {
                    highlightPillBody(label: headline.label, value: headline.value, extraCount: extraCount, allowTruncate: false)
                    highlightPillBody(label: shortLabel, value: headline.value, extraCount: extraCount, allowTruncate: false)
                    highlightPillBody(label: shortLabel, value: headline.value, extraCount: extraCount, allowTruncate: true)
                }
                .layoutPriority(1)
                .help(fullHelp)
            }

            Spacer(minLength: 0)

            if showModeToggle {
                Button {
                    showSummaryTable.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: showSummaryTable ? "list.bullet.rectangle" : "tablecells.badge.ellipsis")
                            .font(.system(size: 10.5))
                        Text(showSummaryTable ? "Detail Table" : "Summary Table")
                            .font(.system(size: 10.5, weight: .medium))
                            .lineLimit(1)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showSummaryTable))
                .fixedSize()
                .layoutPriority(3)
                .help("Toggle between individual rows and the custom summary table")
            }

            let sortedExportSummary = ScientificSummaryTableSorter.sortedResult(summary, by: summarySortSpec)

            Button {
                showSummaryExportPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("Summary")
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showSummaryExportPopover))
            .fixedSize()
            .layoutPriority(3)
            .disabled(sortedExportSummary.rows.isEmpty)
            .help("Copy or save custom summary table (TSV, Markdown, CSV)")
            .popover(isPresented: $showSummaryExportPopover, arrowEdge: .bottom) {
                summaryExportPopoverContent(sortedExportSummary: sortedExportSummary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.92))
    }

    private func summaryExportPopoverContent(sortedExportSummary: SummaryTableResult) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            summaryExportMenuRow(title: "Copy Summary TSV", symbol: "doc.on.clipboard") {
                showSummaryExportPopover = false
                ScientificDataTableExporter.copyToPasteboard(sortedExportSummary.formatTSV())
                onFeedback?("Copied summary TSV (\(sortedExportSummary.rows.count) rows)")
            }
            summaryExportMenuRow(title: "Copy Markdown", symbol: "doc.text") {
                showSummaryExportPopover = false
                ScientificDataTableExporter.copyToPasteboard(sortedExportSummary.formatMarkdown())
                onFeedback?("Copied summary Markdown (\(sortedExportSummary.rows.count) rows)")
            }
            Divider().overlay(Darkroom.hairline).padding(.vertical, 2)
            summaryExportMenuRow(title: "Save Summary CSV…", symbol: "tablecells") {
                showSummaryExportPopover = false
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
        }
        .padding(8)
        .frame(width: 196)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func summaryExportMenuRow(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.text)
                Spacer()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var summaryPopoverContent: some View {
        let _ = presetsRevision
        let allPresets = SummaryPresetStore.allPresets()
        return VStack(alignment: .leading, spacing: 12) {
            // Presets
            VStack(alignment: .leading, spacing: 6) {
                Text("SUMMARY PRESETS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 6)], alignment: .leading, spacing: 6) {
                    ForEach(allPresets) { preset in
                        let isSelected = config.presetName == preset.name
                        HStack(spacing: 4) {
                            Button {
                                if preset.isBuiltIn {
                                    // Built-in presets apply ONLY their stat/metric set — preserving the user's
                                    // chosen grouping, channel subset filter, and category toggles.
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
                                Text(preset.name)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? Darkroom.text : Darkroom.secondary)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)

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
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Delete custom preset")
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            isSelected ? Color.white.opacity(0.15) : Darkroom.card,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(isSelected ? Color.white.opacity(0.36) : Darkroom.hairline, lineWidth: 1)
                        )
                    }
                }
            }

            // Grouping
            if availableGroupings.count > 1 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("GROUP BY")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(availableGroupings) { grp in
                            let selected = displayedGrouping == grp
                            Button {
                                var next = config
                                next.grouping = grp
                                next.presetName = nil
                                config = next
                            } label: {
                                Text(grp.rawValue)
                                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Darkroom.text : Darkroom.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                    .background(selected ? Color.white.opacity(0.15) : Darkroom.card, in: RoundedRectangle(cornerRadius: 6))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(selected ? Color.white.opacity(0.36) : Darkroom.hairline, lineWidth: 1)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Metrics
            VStack(alignment: .leading, spacing: 6) {
                Text("STATISTICS")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 62), spacing: 5)], alignment: .leading, spacing: 5) {
                    ForEach(SummaryMetric.allCases) { metric in
                        let selected = config.effectiveMetrics.contains(metric)
                        Button {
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
                        } label: {
                            Text(metric.shortLabel)
                                .font(.system(size: 11, weight: selected ? .semibold : .regular, design: .monospaced))
                                .foregroundStyle(selected ? Darkroom.text : Darkroom.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(selected ? Color.white.opacity(0.15) : Darkroom.card, in: RoundedRectangle(cornerRadius: 5))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(selected ? Color.white.opacity(0.36) : Darkroom.hairline, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            // Categories
            if showCategoryToggles {
                HStack(spacing: 12) {
                    Toggle("Geometry", isOn: Binding(
                        get: { config.includeGeometry },
                        set: { var c = config; c.includeGeometry = $0; c.presetName = nil; config = c }
                    ))
                    Toggle("Intensity", isOn: Binding(
                        get: { config.includeIntensity },
                        set: { var c = config; c.includeIntensity = $0; c.presetName = nil; config = c }
                    ))
                    Toggle("Spots", isOn: Binding(
                        get: { config.includeSpots },
                        set: { var c = config; c.includeSpots = $0; c.presetName = nil; config = c }
                    ))
                }
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.text)
            }

            // Channel subset filter — ALWAYS show Clear button when a channel filter is active, even on 1-channel images
            if availableChannels.count > 1 || config.selectedChannelLabels != nil {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("CHANNELS")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                        Spacer()
                        if config.selectedChannelLabels != nil {
                            Button("Clear channel filter") {
                                var c = config
                                c.selectedChannelLabels = nil
                                config = c
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.amber)
                        }
                    }
                    if availableChannels.count > 1 {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 5)], alignment: .leading, spacing: 5) {
                            ForEach(availableChannels, id: \.self) { label in
                                let on = config.includesChannel(label)
                                Button {
                                    var c = config
                                    var set = c.selectedChannelLabels ?? Set(availableChannels)
                                    if set.contains(label) {
                                        if set.count > 1 { set.remove(label) }
                                    } else {
                                        set.insert(label)
                                    }
                                    c.selectedChannelLabels = (set.count == availableChannels.count) ? nil : set
                                    c.presetName = nil
                                    config = c
                                } label: {
                                    Text(label)
                                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 3)
                                        .background(on ? Color.white.opacity(0.11) : Darkroom.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } else if let stale = config.selectedChannelLabels {
                        Text("Active filter (\(stale.sorted().joined(separator: ", "))) restricts this single-channel view.")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Divider().overlay(Darkroom.hairline)

            // Save custom preset
            HStack(spacing: 6) {
                TextField("Save preset name…", text: $newPresetName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                Button("Save Preset") {
                    let liveSelectedChannels = config.selectedChannelLabels
                    let saved = SummaryPresetStore.saveCustomPreset(name: newPresetName, config: config)
                    var next = saved.config
                    next.selectedChannelLabels = liveSelectedChannels
                    config = next
                    newPresetName = ""
                    presetsRevision &+= 1
                    onFeedback?("Saved preset '\(saved.name)'")
                }
                .disabled(newPresetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .font(.system(size: 11, weight: .medium))
            }
        }
        .padding(14)
        .frame(width: 390)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
    }
}
