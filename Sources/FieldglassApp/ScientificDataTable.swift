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
                                onSelectRow: onSelectRow,
                                onDoubleClickRow: onDoubleClickRow
                            )
                            .contextMenu {
                                rowContextMenu(row)
                            }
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

        HStack(spacing: 8) {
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
        .onTapGesture(count: 2) {
            onSelectRow?(row)
            onDoubleClickRow?(row)
        }
        .onTapGesture(count: 1) {
            onSelectRow?(row)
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

// MARK: - SummaryTableResult -> Unified Sortable ScientificDataTable Adapter

struct ScientificSummaryTableView: View {
    let result: SummaryTableResult
    @ViewState private var sortSpec: ScientificSortSpec?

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

    private var rows: [ScientificTableRow] {
        let cols = result.columns
        return result.rows.map { row in
            var map: [String: ScientificCellContent] = [:]
            for (idx, col) in cols.enumerated() {
                let text = idx < row.cells.count ? row.cells[idx] : "—"
                let num = idx < row.sortValues.count ? row.sortValues[idx] : nil
                map[col.id] = ScientificCellContent(
                    text,
                    textColor: col.isNumeric ? Darkroom.text : (idx == 0 ? Darkroom.text : Darkroom.secondary),
                    isMonospaced: col.isNumeric,
                    isBold: idx == 0,
                    sortNumber: num
                )
            }
            return ScientificTableRow(id: row.id, cells: map)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !result.subtitle.isEmpty || !result.notes.isEmpty {
                HStack(spacing: 8) {
                    Text(result.subtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                    if let note = result.notes.first {
                        Text("·  \(note)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Darkroom.card.opacity(0.65))
                Divider().overlay(Darkroom.hairline)
            }

            ScientificDataTable(
                columns: columns,
                rows: rows,
                sortSpec: $sortSpec,
                emptyTitle: "No summary statistics yet",
                emptySubtitle: "Select metrics or broaden filters to summarize this dataset."
            )
        }
    }
}

// MARK: - Reusable Live Summary Strip & Custom Summarization Popover

struct ScientificSummaryBar: View {
    let summary: SummaryTableResult
    @Binding var config: SummaryConfig
    let availableGroupings: [SummaryGrouping]
    var availableChannels: [String] = []
    var showCategoryToggles: Bool = true
    @Binding var showSummaryTable: Bool
    var suggestedCSVFilename: String = "custom_summary.csv"
    var exportDirectoryURL: URL? = nil
    var onFeedback: ((String) -> Void)? = nil

    @ViewState private var showConfigPopover = false
    @ViewState private var newPresetName = ""
    @ViewState private var presetsRevision = 0

    private var activePresetLabel: String {
        if let name = config.presetName, !name.isEmpty {
            return name
        }
        return "Custom"
    }

    private var highlightPills: [(label: String, value: String)] {
        guard !summary.rows.isEmpty else { return [] }
        let metricColIdx = summary.columns.firstIndex(where: { $0.isNumeric })
        guard let mIdx = metricColIdx else { return [] }
        let valueColIdx = min(summary.columns.count - 1, mIdx + (summary.columns.count > mIdx + 1 ? 1 : 0))
        let colTitle = summary.columns[valueColIdx].title
        return summary.rows.prefix(3).compactMap { row in
            guard valueColIdx < row.cells.count else { return nil }
            let val = row.cells[valueColIdx]
            guard !val.isEmpty, val != "—" else { return nil }
            let label = row.groupLabel.isEmpty ? row.metricLabel : "\(row.groupLabel) · \(row.metricLabel)"
            return (label, "\(colTitle): \(val)")
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Button {
                showConfigPopover.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "function")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .fixedSize()
                    Text("Summarize")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .layoutPriority(1)
                    Text("· \(activePresetLabel) · \(config.grouping.rawValue)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Darkroom.card, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Darkroom.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .popover(isPresented: $showConfigPopover, arrowEdge: .bottom) {
                summaryPopoverContent
            }

            if !highlightPills.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(highlightPills.enumerated()), id: \.offset) { _, item in
                            HStack(spacing: 4) {
                                Text(item.label)
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .lineLimit(1)
                                Text(item.value)
                                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.white.opacity(0.04), in: Capsule())
                            .fixedSize()
                        }
                    }
                    .padding(.trailing, 18)
                }
                .clipped()
                .overlay(alignment: .trailing) {
                    LinearGradient(
                        colors: [.clear, Darkroom.sidebar.opacity(0.95)],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: 20)
                    .allowsHitTesting(false)
                }
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }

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
                .foregroundStyle(showSummaryTable ? Color.black : Darkroom.text)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    showSummaryTable ? Color.accentColor : Darkroom.card,
                    in: RoundedRectangle(cornerRadius: 6)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(showSummaryTable ? Color.accentColor : Darkroom.hairline, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Toggle between individual rows and the custom summary table")

            Button {
                ScientificDataTableExporter.copyToPasteboard(summary.formatTSV())
                onFeedback?("Copied summary TSV (\(summary.rows.count) rows)")
            } label: {
                Text("TSV")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Darkroom.card, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .disabled(summary.rows.isEmpty)
            .help("Copy custom summary as TSV")

            Button {
                ScientificDataTableExporter.copyToPasteboard(summary.formatMarkdown())
                onFeedback?("Copied summary Markdown (\(summary.rows.count) rows)")
            } label: {
                Text("MD")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Darkroom.card, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .disabled(summary.rows.isEmpty)
            .help("Copy custom summary as Markdown table")

            Button {
                ScientificDataTableExporter.presentSavePanel(
                    text: summary.formatCSV(),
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
            } label: {
                Text("CSV")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(Darkroom.card, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .disabled(summary.rows.isEmpty)
            .help("Export custom summary as CSV")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.sidebar.opacity(0.92))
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
                                var next = preset.config
                                if !availableGroupings.contains(next.grouping), let first = availableGroupings.first {
                                    next.grouping = first
                                }
                                config = next
                            } label: {
                                Text(preset.name)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? Color.black : Darkroom.text)
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .buttonStyle(.plain)

                            if !preset.isBuiltIn {
                                Button {
                                    SummaryPresetStore.deleteCustomPreset(id: preset.id)
                                    presetsRevision &+= 1
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 8.5, weight: .bold))
                                        .foregroundStyle(isSelected ? Color.black.opacity(0.7) : Darkroom.tertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Delete custom preset")
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(
                            isSelected ? Color.accentColor : Darkroom.card,
                            in: RoundedRectangle(cornerRadius: 6)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6)
                                .stroke(isSelected ? Color.accentColor : Darkroom.hairline, lineWidth: 1)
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
                            let selected = config.grouping == grp
                            Button {
                                var next = config
                                next.grouping = grp
                                next.presetName = nil
                                config = next
                            } label: {
                                Text(grp.rawValue)
                                    .font(.system(size: 11, weight: selected ? .semibold : .regular))
                                    .foregroundStyle(selected ? Color.black : Darkroom.text)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 4)
                                    .background(selected ? Color.accentColor : Darkroom.card, in: RoundedRectangle(cornerRadius: 6))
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
                                .foregroundStyle(selected ? Color.black : Darkroom.text)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .background(selected ? Color.accentColor : Darkroom.card, in: RoundedRectangle(cornerRadius: 5))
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

            // Channel subset filter
            if availableChannels.count > 1 {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("CHANNELS")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                        Spacer()
                        if config.selectedChannelLabels != nil {
                            Button("All") {
                                var c = config
                                c.selectedChannelLabels = nil
                                c.presetName = nil
                                config = c
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                        }
                    }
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
                }
            }

            Divider().overlay(Darkroom.hairline)

            // Save custom preset
            HStack(spacing: 6) {
                TextField("Save preset name…", text: $newPresetName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                Button("Save Preset") {
                    let saved = SummaryPresetStore.saveCustomPreset(name: newPresetName, config: config)
                    config = saved.config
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
