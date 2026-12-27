import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Unified Clipboard & Save-Panel Export Helper

@MainActor
enum ClipboardAndSaveHelper {
    /// Writes plain UTF-8 text to the macOS general pasteboard and flashes an optional status toast.
    static func copyText(_ text: String, status: String?, model: AppModel) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        if let status, !status.isEmpty {
            model.flashStatus(status)
        }
    }

    /// Writes binary data (e.g. PNG image payload) to the macOS general pasteboard and flashes an optional status toast.
    static func copyData(
        _ data: Data,
        type: NSPasteboard.PasteboardType,
        status: String?,
        model: AppModel
    ) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setData(data, forType: type)
        if let status, !status.isEmpty {
            model.flashStatus(status)
        }
    }

    /// Presents a standard macOS `NSSavePanel` for UTF-8 text content, writes atomically, and flashes
    /// either the success status toast or an `"Export failed: ..."` toast cleanly.
    static func presentTextSavePanel(
        title: String,
        defaultFilename: String,
        allowedContentTypes: [UTType],
        content: String,
        directoryURL: URL? = nil,
        successStatus: ((URL) -> String)? = nil,
        model: AppModel
    ) {
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = defaultFilename
        panel.allowedContentTypes = allowedContentTypes
        panel.canCreateDirectories = true
        panel.directoryURL = directoryURL ?? model.bundle?.sourceDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            let msg = successStatus?(url) ?? "Saved \(url.lastPathComponent)"
            if !msg.isEmpty {
                model.flashStatus(msg)
            }
        } catch {
            model.flashStatus("Export failed: \(error.localizedDescription)")
        }
    }

    /// Unified Summary-vs-Detail TSV clipboard export shared across ROI, Mask, Spot, and Particle tables.
    static func exportSummaryOrDetailTSV(
        showSummary: Bool,
        summary: SummaryTableResult?,
        summarySortSpec: ScientificSortSpec? = nil,
        detailTSV: () -> String,
        summaryStatus: String? = nil,
        detailStatus: String,
        model: AppModel
    ) {
        if showSummary, let summary {
            let ordered = ScientificSummaryTableSorter.sortedResult(summary, by: summarySortSpec)
            guard !ordered.rows.isEmpty else { return }
            let msg = summaryStatus ?? "Copied summary TSV (\(ordered.rows.count) rows)"
            copyText(ordered.formatTSV(), status: msg, model: model)
        } else {
            let tsv = detailTSV()
            guard !tsv.isEmpty else { return }
            copyText(tsv, status: detailStatus, model: model)
        }
    }

    /// Unified Summary-vs-Detail CSV `NSSavePanel` export shared across ROI, Mask, Spot, and Particle tables.
    static func exportSummaryOrDetailCSV(
        showSummary: Bool,
        summary: SummaryTableResult?,
        summarySortSpec: ScientificSortSpec? = nil,
        detailCSV: () -> String,
        summaryFilename: String,
        detailFilename: String,
        summaryTitle: String = "Export Summary CSV",
        detailTitle: String = "Export CSV",
        directoryURL: URL? = nil,
        summarySuccessStatus: ((URL, Int) -> String)? = nil,
        detailSuccessStatus: ((URL) -> String)? = nil,
        model: AppModel
    ) {
        if showSummary, let summary {
            let ordered = ScientificSummaryTableSorter.sortedResult(summary, by: summarySortSpec)
            guard !ordered.rows.isEmpty else { return }
            presentTextSavePanel(
                title: summaryTitle,
                defaultFilename: summaryFilename,
                allowedContentTypes: [.commaSeparatedText],
                content: ordered.formatCSV(),
                directoryURL: directoryURL,
                successStatus: { url in
                    summarySuccessStatus?(url, ordered.rows.count)
                        ?? "Exported summary (\(ordered.rows.count) rows) to \(url.lastPathComponent)"
                },
                model: model
            )
        } else {
            let csv = detailCSV()
            guard !csv.isEmpty else { return }
            presentTextSavePanel(
                title: detailTitle,
                defaultFilename: detailFilename,
                allowedContentTypes: [.commaSeparatedText],
                content: csv,
                directoryURL: directoryURL,
                successStatus: detailSuccessStatus,
                model: model
            )
        }
    }
}

// MARK: - Reusable Table Export Toolbar Button Pair

/// Consistent `Copy TSV` / `Copy Summary TSV` + `CSV…` / `Summary CSV…` toolbar button pair
/// with uniform darkroom styling, SF symbols (`doc.on.clipboard` / `tablecells`), tooltips, and disabled state.
struct TableExportToolbarButtons: View {
    let showSummary: Bool
    let isDisabled: Bool
    var detailCopyLabel: String = "Copy TSV"
    var summaryCopyLabel: String = "Copy Summary TSV"
    var detailCSVLabel: String = "CSV…"
    var summaryCSVLabel: String = "Summary CSV…"
    var copyHelp: String? = nil
    var csvHelp: String? = nil
    var prominentCopy: Bool = false
    let onCopyTSV: () -> Void
    let onExportCSV: () -> Void

    private var resolvedCopyLabel: String {
        showSummary ? summaryCopyLabel : detailCopyLabel
    }

    private var resolvedCSVLabel: String {
        showSummary ? summaryCSVLabel : detailCSVLabel
    }

    private var resolvedCopyHelp: String {
        if let copyHelp { return copyHelp }
        return showSummary
            ? "Copy the displayed summary table as tab-separated values"
            : "Copy visible rows as tab-separated values (Excel / Prism / R)"
    }

    private var resolvedCSVHelp: String {
        if let csvHelp { return csvHelp }
        return showSummary
            ? "Export the displayed summary table as CSV"
            : "Export visible rows as CSV"
    }

    var body: some View {
        Group {
            Button(action: onCopyTSV) {
                Label(resolvedCopyLabel, systemImage: "doc.on.clipboard")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: prominentCopy))
            .fixedSize()
            .disabled(isDisabled)
            .help(resolvedCopyHelp)

            Button(action: onExportCSV) {
                Label(resolvedCSVLabel, systemImage: "tablecells")
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .disabled(isDisabled)
            .help(resolvedCSVHelp)
        }
    }
}

// MARK: - Canonical Floating Workbench Window Controls (Pin + Calm Done)

/// Canonical trailing window controls (Pin toggle + calm Done button) shared across all floating workbench windows.
/// Intentionally avoids `.keyboardShortcut(.cancelAction)` so `FieldglassApp.mainKeyMonitor` owns hierarchical
/// `Esc` (popover -> active draw -> close) and `⌘.` (DIPS Runner stop vs close) deterministically.
struct WorkbenchWindowTrailingControls: View {
    let model: AppModel
    let kind: WorkbenchWindowKind
    var showPin: Bool = true
    var onClose: (() -> Void)? = nil

    private static let pinnedTint = Color(red: 0.28, green: 0.85, blue: 0.72)

    var body: some View {
        HStack(spacing: 6) {
            if showPin {
                let isPinned = model.isSubwindowFloating(kind)
                Button {
                    model.toggleSubwindowFloating(kind)
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isPinned ? Self.pinnedTint : Darkroom.secondary)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: isPinned))
                .fixedSize()
                .help(isPinned ? "Pinned above canvas — click to unpin" : "Pin above canvas")
            }

            Button("Done") {
                if let onClose {
                    onClose()
                } else {
                    model.closeSubwindow(kind)
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Close \(kind.shortTitle) (Esc / ⌘W)")
        }
        .fixedSize()
    }
}
