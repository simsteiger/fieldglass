import Foundation

// MARK: - Self-Contained Lab Notebook HTML5 Report Generator

public struct LabReportInput: Sendable {
    public let title: String
    public let filePath: String
    public let generatedAt: Date
    public let widthPx: Int
    public let heightPx: Int
    public let originalWidthPx: Int
    public let originalHeightPx: Int
    public let overviewDownsampleFactor: Int
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let physicalSizeZUm: Double?
    public let fileFormat: String
    public let bitDepthSummary: String
    public let sourceStage: String      // "Corrected" or "Raw"
    public let partnerTransformSummary: String?
    public let channelSummaries: [(index: Int, label: String, wavelengthNm: Int?, black: UInt16, white: UInt16, gamma: Double, lut: String, visible: Bool)]
    public let snapshotPNGData: Data?   // Base64-embedded Retina annotated composite figure
    public let qcReports: [ChannelQCReport]
    public let roiMeasurements: [ROIMeasurementResult]
    public let maskStats: MaskStatsSummary?
    public let colocalizations: [ColocalizationResult]
    public let cellCounterSummaries: [CellCounterClassSummary]
    public let spotTotalCount: Int
    public let spotSummaryLines: [String]
    public let notes: String?

    public init(
        title: String,
        filePath: String,
        generatedAt: Date = Date(),
        widthPx: Int,
        heightPx: Int,
        originalWidthPx: Int? = nil,
        originalHeightPx: Int? = nil,
        overviewDownsampleFactor: Int = 1,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        physicalSizeZUm: Double? = nil,
        fileFormat: String = "TIFF",
        bitDepthSummary: String = "16-bit uint16",
        sourceStage: String = "Corrected",
        partnerTransformSummary: String? = nil,
        channelSummaries: [(index: Int, label: String, wavelengthNm: Int?, black: UInt16, white: UInt16, gamma: Double, lut: String, visible: Bool)] = [],
        snapshotPNGData: Data? = nil,
        qcReports: [ChannelQCReport] = [],
        roiMeasurements: [ROIMeasurementResult] = [],
        maskStats: MaskStatsSummary? = nil,
        colocalizations: [ColocalizationResult] = [],
        cellCounterSummaries: [CellCounterClassSummary] = [],
        spotTotalCount: Int = 0,
        spotSummaryLines: [String] = [],
        notes: String? = nil
    ) {
        self.title = title
        self.filePath = filePath
        self.generatedAt = generatedAt
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.originalWidthPx = originalWidthPx ?? widthPx
        self.originalHeightPx = originalHeightPx ?? heightPx
        self.overviewDownsampleFactor = max(1, overviewDownsampleFactor)
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.physicalSizeZUm = physicalSizeZUm
        self.fileFormat = fileFormat
        self.bitDepthSummary = bitDepthSummary
        self.sourceStage = sourceStage
        self.partnerTransformSummary = partnerTransformSummary
        self.channelSummaries = channelSummaries
        self.snapshotPNGData = snapshotPNGData
        self.qcReports = qcReports
        self.roiMeasurements = roiMeasurements
        self.maskStats = maskStats
        self.colocalizations = colocalizations
        self.cellCounterSummaries = cellCounterSummaries
        self.spotTotalCount = spotTotalCount
        self.spotSummaryLines = spotSummaryLines
        self.notes = notes
    }
}

public enum LabReportGenerator {
    private static let maxRenderedMaskObjectRows = 120

    /// Generates a crisp, self-contained HTML5 scientific report with responsive clean typography, embedded PNG figure,
    /// provenance table, Channel QC diagnostics, and every active quantitative table (including BG-subtracted CTCF!).
    public static func generateHTML(_ input: LabReportInput) -> String {
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]
        let isoDate = isoFormatter.string(from: input.generatedAt)

        let displayFormatter = DateFormatter()
        displayFormatter.dateStyle = .medium
        displayFormatter.timeStyle = .short
        let humanDate = displayFormatter.string(from: input.generatedAt)

        let safeTitle = escapeHTML(input.title.isEmpty ? "Untitled Acquisition" : input.title)
        let safePath = escapeHTML(input.filePath)
        let safeStage = escapeHTML(input.sourceStage)
        let safeFormat = escapeHTML(input.fileFormat)
        let safeBitDepth = escapeHTML(input.bitDepthSummary)

        var html = ""
        html.reserveCapacity(32_768)

        html += """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>\(safeTitle) — Fieldglass Lab Report</title>
        <style>
        :root {
            --bg: #f6f7f9;
            --surface: #ffffff;
            --surface-alt: #f9fafb;
            --ink: #111418;
            --ink-muted: #535c68;
            --ink-faint: #7b8491;
            --border: #dfe3ea;
            --border-strong: #c8cfd9;
            --accent: #0f766e;
            --accent-soft: #ecfdf5;
            --accent-ink: #065f46;
            --amber-soft: #fffbeb;
            --amber-ink: #92400e;
            --red-soft: #fef2f2;
            --red-ink: #991b1b;
            --violet-soft: #f5f3ff;
            --violet-ink: #5b21b6;
            --darkroom: #0d0d0e;
            --mono: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", monospace;
            --sans: system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, Helvetica, Arial, sans-serif;
        }
        * { box-sizing: border-box; }
        html, body {
            margin: 0;
            padding: 0;
            background: var(--bg);
            color: var(--ink);
            font-family: var(--sans);
            font-size: 13.5px;
            line-height: 1.5;
            -webkit-font-smoothing: antialiased;
        }
        .page {
            max-width: 1120px;
            margin: 0 auto;
            padding: 28px 24px 48px;
        }
        .header-card {
            background: var(--surface);
            border: 1px solid var(--border);
            border-radius: 12px;
            padding: 22px 24px;
            margin-bottom: 18px;
            box-shadow: 0 1px 2px rgba(16, 24, 40, 0.04);
        }
        .eyebrow-row {
            display: flex;
            flex-wrap: wrap;
            align-items: center;
            justify-content: space-between;
            gap: 8px;
            margin-bottom: 8px;
        }
        .eyebrow {
            font-size: 11px;
            font-weight: 700;
            letter-spacing: 0.08em;
            text-transform: uppercase;
            color: var(--accent);
        }
        .timestamp {
            font-family: var(--mono);
            font-size: 11.5px;
            color: var(--ink-faint);
        }
        h1 {
            margin: 0 0 6px;
            font-size: 22px;
            line-height: 1.25;
            letter-spacing: -0.015em;
            color: var(--ink);
            word-break: break-word;
        }
        .filepath {
            font-family: var(--mono);
            font-size: 11.5px;
            color: var(--ink-muted);
            word-break: break-all;
            margin-bottom: 14px;
        }
        .kpi-strip {
            display: flex;
            flex-wrap: wrap;
            gap: 8px;
        }
        .kpi-pill {
            display: inline-flex;
            align-items: center;
            gap: 6px;
            padding: 5px 10px;
            border-radius: 7px;
            border: 1px solid var(--border);
            background: var(--surface-alt);
            font-size: 12px;
        }
        .kpi-pill .k {
            color: var(--ink-faint);
            font-weight: 600;
            font-size: 11px;
            text-transform: uppercase;
            letter-spacing: 0.04em;
        }
        .kpi-pill .v {
            font-family: var(--mono);
            font-weight: 600;
            color: var(--ink);
        }
        .card {
            background: var(--surface);
            border: 1px solid var(--border);
            border-radius: 12px;
            padding: 18px 22px;
            margin-bottom: 18px;
            box-shadow: 0 1px 2px rgba(16, 24, 40, 0.04);
            break-inside: avoid;
            page-break-inside: avoid;
        }
        .card.allow-break {
            break-inside: auto;
            page-break-inside: auto;
        }
        .section-head {
            display: flex;
            flex-wrap: wrap;
            align-items: baseline;
            justify-content: space-between;
            gap: 8px;
            margin-bottom: 12px;
            padding-bottom: 8px;
            border-bottom: 1px solid var(--border);
        }
        .section-head h2 {
            margin: 0;
            font-size: 15px;
            font-weight: 700;
            letter-spacing: -0.01em;
            color: var(--ink);
        }
        .section-sub {
            font-size: 12px;
            color: var(--ink-muted);
            font-family: var(--mono);
        }
        .figure-frame {
            background: var(--darkroom);
            border-radius: 9px;
            padding: 12px;
            text-align: center;
            border: 1px solid #22252a;
        }
        .figure-frame img {
            max-width: 100%;
            max-height: 560px;
            width: auto;
            height: auto;
            display: inline-block;
            border-radius: 4px;
        }
        .figure-caption {
            margin-top: 10px;
            font-size: 12px;
            color: var(--ink-muted);
            display: flex;
            flex-wrap: wrap;
            justify-content: space-between;
            gap: 8px;
        }
        .meta-grid {
            display: grid;
            grid-template-columns: repeat(auto-fill, minmax(220px, 1fr));
            gap: 10px 16px;
            margin-bottom: 16px;
        }
        .meta-item {
            padding: 8px 10px;
            background: var(--surface-alt);
            border: 1px solid var(--border);
            border-radius: 8px;
        }
        .meta-item .label {
            font-size: 10.5px;
            font-weight: 700;
            text-transform: uppercase;
            letter-spacing: 0.05em;
            color: var(--ink-faint);
            margin-bottom: 2px;
        }
        .meta-item .val {
            font-family: var(--mono);
            font-size: 12.5px;
            color: var(--ink);
            word-break: break-word;
        }
        .notes-box {
            padding: 10px 12px;
            border-left: 3px solid var(--accent);
            background: var(--surface-alt);
            border-radius: 0 8px 8px 0;
            margin-bottom: 14px;
            font-size: 12.5px;
            color: var(--ink);
        }
        .table-wrap {
            width: 100%;
            overflow-x: auto;
        }
        table {
            width: 100%;
            border-collapse: collapse;
            font-size: 12px;
            font-variant-numeric: tabular-nums;
        }
        thead {
            display: table-header-group;
        }
        tr {
            break-inside: avoid;
            page-break-inside: avoid;
        }
        th {
            text-align: left;
            font-weight: 700;
            font-size: 11px;
            text-transform: uppercase;
            letter-spacing: 0.04em;
            color: var(--ink-muted);
            background: var(--surface-alt);
            border-bottom: 1.5px solid var(--border-strong);
            padding: 7px 9px;
            white-space: nowrap;
        }
        td {
            padding: 6.5px 9px;
            border-bottom: 1px solid var(--border);
            color: var(--ink);
            vertical-align: middle;
        }
        tbody tr:nth-child(even) td {
            background: #fcfcfd;
        }
        tfoot td {
            background: #f3f5f8;
            font-weight: 700;
            border-top: 1.5px solid var(--border-strong);
            border-bottom: none;
        }
        .num {
            text-align: right;
            font-family: var(--mono);
            white-space: nowrap;
        }
        .mono {
            font-family: var(--mono);
        }
        .badge {
            display: inline-block;
            padding: 2px 7px;
            border-radius: 999px;
            font-size: 10.5px;
            font-weight: 700;
            letter-spacing: 0.02em;
            white-space: nowrap;
        }
        .badge-ok { background: var(--accent-soft); color: var(--accent-ink); border: 1px solid #a7f3d0; }
        .badge-warn { background: var(--amber-soft); color: var(--amber-ink); border: 1px solid #fde68a; }
        .badge-bad { background: var(--red-soft); color: var(--red-ink); border: 1px solid #fecaca; }
        .badge-shift { background: var(--violet-soft); color: var(--violet-ink); border: 1px solid #ddd6fe; }
        .badge-neutral { background: #eef1f5; color: #374151; border: 1px solid #d1d5db; }
        .ctcf-col {
            background: #f0fdf4 !important;
            color: #065f46;
            font-weight: 600;
        }
        .swatch {
            display: inline-block;
            width: 11px;
            height: 11px;
            border-radius: 3px;
            vertical-align: -1.5px;
            margin-right: 6px;
            border: 1px solid rgba(0, 0, 0, 0.18);
        }
        .bar-track {
            width: 120px;
            height: 8px;
            background: #e5e7eb;
            border-radius: 999px;
            overflow: hidden;
            display: inline-block;
            vertical-align: middle;
        }
        .bar-fill {
            height: 100%;
            border-radius: 999px;
        }
        .spot-list {
            list-style: none;
            padding: 0;
            margin: 0;
            display: grid;
            grid-template-columns: repeat(auto-fill, minmax(280px, 1fr));
            gap: 8px;
        }
        .spot-list li {
            padding: 8px 10px;
            background: var(--surface-alt);
            border: 1px solid var(--border);
            border-radius: 8px;
            font-size: 12.5px;
        }
        .sub-heading {
            margin: 14px 0 8px;
            font-size: 12.5px;
            font-weight: 700;
            color: var(--ink-muted);
            text-transform: uppercase;
            letter-spacing: 0.04em;
        }
        .footnote {
            margin-top: 8px;
            font-size: 11.5px;
            color: var(--ink-faint);
        }
        .report-footer {
            margin-top: 24px;
            padding-top: 14px;
            border-top: 1px solid var(--border);
            display: flex;
            flex-wrap: wrap;
            justify-content: space-between;
            gap: 8px;
            font-size: 11.5px;
            color: var(--ink-faint);
        }
        @page {
            margin: 14mm;
        }
        @media print {
            body { background: #ffffff; font-size: 11.5px; }
            .page { max-width: none; padding: 0; }
            .header-card, .card {
                box-shadow: none;
                border-color: #d0d5dd;
                margin-bottom: 12px;
                padding: 14px 16px;
            }
            .figure-frame {
                background: #0d0d0e !important;
                -webkit-print-color-adjust: exact;
                print-color-adjust: exact;
            }
            .badge, .ctcf-col, .swatch, .bar-fill, th, tfoot td {
                -webkit-print-color-adjust: exact;
                print-color-adjust: exact;
            }
            .figure-frame img { max-height: 360px; }
        }
        </style>
        </head>
        <body>
        <main class="page">
        """

        // MARK: 1. Header Banner & KPI Pills
        html += """
        <header class="header-card">
            <div class="eyebrow-row">
                <span class="eyebrow">Fieldglass Lab Notebook Report</span>
                <span class="timestamp">Generated \(escapeHTML(humanDate)) · \(escapeHTML(isoDate))</span>
            </div>
            <h1>\(safeTitle)</h1>
            <div class="filepath">\(safePath)</div>
            <div class="kpi-strip">
                <span class="kpi-pill"><span class="k">Size</span><span class="v">\(input.widthPx) &times; \(input.heightPx) px</span></span>
        """

        if let pxX = input.physicalSizeXUm, pxX.isFinite, pxX > 0 {
            let pxY = (input.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }) ?? pxX
            let calStr = abs(pxX - pxY) < 1e-6
                ? String(format: "%.4g µm/px", pxX)
                : String(format: "%.4g × %.4g µm/px", pxX, pxY)
            html += "<span class=\"kpi-pill\"><span class=\"k\">Calibration</span><span class=\"v\">\(escapeHTML(calStr))</span></span>\n"
        }
        html += "<span class=\"kpi-pill\"><span class=\"k\">Channels</span><span class=\"v\">\(input.channelSummaries.count)</span></span>\n"
        html += "<span class=\"kpi-pill\"><span class=\"k\">Stage</span><span class=\"v\">\(safeStage)</span></span>\n"
        html += "<span class=\"kpi-pill\"><span class=\"k\">Format</span><span class=\"v\">\(safeFormat) · \(safeBitDepth)</span></span>\n"

        if !input.roiMeasurements.isEmpty {
            html += "<span class=\"kpi-pill\"><span class=\"k\">ROIs</span><span class=\"v\">\(input.roiMeasurements.count)</span></span>\n"
        }
        if let ms = input.maskStats {
            html += "<span class=\"kpi-pill\"><span class=\"k\">Segmented</span><span class=\"v\">\(ms.objectCount)</span></span>\n"
        }
        if input.spotTotalCount > 0 {
            html += "<span class=\"kpi-pill\"><span class=\"k\">Spots</span><span class=\"v\">\(input.spotTotalCount)</span></span>\n"
        }
        if !input.colocalizations.isEmpty {
            html += "<span class=\"kpi-pill\"><span class=\"k\">Coloc Pairs</span><span class=\"v\">\(input.colocalizations.count)</span></span>\n"
        }
        let totalCountedCells = input.cellCounterSummaries.reduce(0) { $0 + $1.count }
        if totalCountedCells > 0 {
            html += "<span class=\"kpi-pill\"><span class=\"k\">Cell Counter</span><span class=\"v\">\(totalCountedCells)</span></span>\n"
        }

        html += """
            </div>
        </header>
        """

        // MARK: 2. Annotated Figure Snapshot
        if let pngData = input.snapshotPNGData, !pngData.isEmpty {
            let b64 = pngData.base64EncodedString()
            let visibleLabels = input.channelSummaries.filter(\.visible).map { ch -> String in
                if let nm = ch.wavelengthNm, nm > 0, !ch.label.contains("\(nm)") {
                    return "\(nm) nm \(ch.label)"
                }
                return ch.label
            }
            let channelListStr = visibleLabels.isEmpty ? "Composite" : visibleLabels.joined(separator: " · ")
            var fovDimNote = "\(input.widthPx) × \(input.heightPx) px"
            if let pxX = input.physicalSizeXUm, pxX.isFinite, pxX > 0 {
                let pxY = (input.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }) ?? pxX
                let fovW = Double(input.widthPx) * pxX
                let fovH = Double(input.heightPx) * pxY
                fovDimNote += String(format: " (%.1f × %.1f µm)", fovW, fovH)
            }
            html += """
            <section class="card">
                <div class="section-head">
                    <h2>Annotated Composite Snapshot</h2>
                    <span class="section-sub">\(escapeHTML(fovDimNote))</span>
                </div>
                <div class="figure-frame">
                    <img src="data:image/png;base64,\(b64)" alt="Annotated fluorescence composite of \(safeTitle)">
                </div>
                <div class="figure-caption">
                    <span><strong>Visible channels:</strong> \(escapeHTML(channelListStr))</span>
                    <span><strong>Source:</strong> \(safeStage)</span>
                </div>
            </section>
            """
        }

        // MARK: 3. Acquisition, Calibration & Display Provenance
        html += renderProvenanceSection(input)

        // MARK: 4. Channel Optical QC Diagnostics
        if !input.qcReports.isEmpty {
            html += renderQCSection(input.qcReports)
        }

        // MARK: 5. ROI Measurements (including BG-subtracted CTCF)
        if !input.roiMeasurements.isEmpty {
            html += renderROISection(input.roiMeasurements)
        }

        // MARK: 6. Segmentation Mask Statistics (including BG-subtracted CTCF)
        if let maskStats = input.maskStats {
            html += renderMaskStatsSection(maskStats)
        }

        // MARK: 7. 2D Colocalization
        if !input.colocalizations.isEmpty {
            html += renderColocalizationSection(input.colocalizations)
        }

        // MARK: 8. Spots, Overlaps & Spatial Compartments
        if input.spotTotalCount > 0 || !input.spotSummaryLines.isEmpty {
            html += renderSpotsSection(totalCount: input.spotTotalCount, lines: input.spotSummaryLines)
        }

        // MARK: 9. Multi-Class Cell Counter
        if !input.cellCounterSummaries.isEmpty {
            html += renderCellCounterSection(input.cellCounterSummaries)
        }

        // MARK: 10. Footer
        html += """
        <footer class="report-footer">
            <span>Generated by Fieldglass · Self-contained offline HTML5 Lab Report</span>
            <span>Tip: Press ⌘P &rarr; Save as PDF for archival lab-meeting handouts</span>
        </footer>
        </main>
        </body>
        </html>
        """

        return html
    }

    // MARK: - Section Builders

    private static func renderProvenanceSection(_ input: LabReportInput) -> String {
        var s = """
        <section class="card">
            <div class="section-head">
                <h2>Acquisition, Calibration &amp; Display Provenance</h2>
                <span class="section-sub">Reproducible B / W / &gamma; Recipe</span>
            </div>
            <div class="meta-grid">
        """

        func metaItem(_ label: String, _ value: String) {
            s += """
            <div class="meta-item">
                <div class="label">\(escapeHTML(label))</div>
                <div class="val">\(escapeHTML(value))</div>
            </div>
            """
        }

        metaItem("Image Dimensions", "\(input.widthPx) × \(input.heightPx) px")
        if input.overviewDownsampleFactor > 1 {
            metaItem("Native Full Resolution", "\(input.originalWidthPx) × \(input.originalHeightPx) px (\(input.overviewDownsampleFactor)× overview)")
        }
        if let pxX = input.physicalSizeXUm, pxX.isFinite, pxX > 0 {
            let pxY = (input.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }) ?? pxX
            metaItem("Pixel Calibration (XY)", String(format: "%.5g × %.5g µm/px", pxX, pxY))
            let fovW = Double(input.widthPx) * pxX
            let fovH = Double(input.heightPx) * pxY
            metaItem("Physical Field of View", String(format: "%.2f × %.2f µm", fovW, fovH))
        } else {
            metaItem("Pixel Calibration (XY)", "Uncalibrated (pixel units)")
        }
        if let dz = input.physicalSizeZUm, dz.isFinite, dz > 0 {
            metaItem("Z-Spacing", String(format: "%.4g µm/slice", dz))
        }
        metaItem("File Format", input.fileFormat)
        metaItem("Bit Depth & Encoding", input.bitDepthSummary)
        metaItem("Intensity Stage", input.sourceStage)
        if let pt = input.partnerTransformSummary, !pt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            metaItem("Partner Registration", pt)
        }
        s += "</div>\n"

        if let notes = input.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !notes.isEmpty {
            s += "<div class=\"notes-box\"><strong>Analysis Context &amp; Notes:</strong> \(escapeHTML(notes))</div>\n"
        }

        if !input.channelSummaries.isEmpty {
            s += """
            <div class="table-wrap">
            <table>
                <thead>
                    <tr>
                        <th>Ch</th>
                        <th>Channel Label</th>
                        <th class="num">Wavelength</th>
                        <th>Visible</th>
                        <th class="num">Black (B)</th>
                        <th class="num">White (W)</th>
                        <th class="num">Gamma (&gamma;)</th>
                        <th>LUT / Tint</th>
                    </tr>
                </thead>
                <tbody>
            """
            for ch in input.channelSummaries {
                let wlStr = ch.wavelengthNm.map { "\($0) nm" } ?? "—"
                let visBadge = ch.visible
                    ? "<span class=\"badge badge-ok\">Shown</span>"
                    : "<span class=\"badge badge-neutral\">Hidden</span>"
                s += """
                <tr>
                    <td class="mono">C\(ch.index + 1)</td>
                    <td><strong>\(escapeHTML(ch.label))</strong></td>
                    <td class="num">\(escapeHTML(wlStr))</td>
                    <td>\(visBadge)</td>
                    <td class="num">\(ch.black)</td>
                    <td class="num">\(ch.white)</td>
                    <td class="num">\(fmt(ch.gamma, decimals: 2))</td>
                    <td class="mono">\(escapeHTML(ch.lut))</td>
                </tr>
                """
            }
            s += "</tbody></table></div>\n"
        }

        s += "</section>\n"
        return s
    }

    private static func renderQCSection(_ reports: [ChannelQCReport]) -> String {
        var s = """
        <section class="card">
            <div class="section-head">
                <h2>Channel Optical QC Diagnostics</h2>
                <span class="section-sub">SNR &middot; Saturation &middot; Radial Vignetting &middot; Chromatic Shift</span>
            </div>
            <div class="table-wrap">
            <table>
                <thead>
                    <tr>
                        <th>Channel</th>
                        <th>Status</th>
                        <th class="num">Est. SNR</th>
                        <th class="num">BG Mode &plusmn; &sigma;</th>
                        <th class="num">Saturated %</th>
                        <th class="num">Dyn. Range %</th>
                        <th class="num">Vignetting</th>
                        <th class="num">Chromatic Shift</th>
                    </tr>
                </thead>
                <tbody>
        """

        for r in reports {
            let badgeClass: String = switch r.statusLabel.lowercased() {
            case "healthy": "badge-ok"
            case "clipped": "badge-bad"
            case "shift": "badge-shift"
            default: "badge-warn"
            }
            let labelDisplay: String = {
                if let nm = r.wavelengthNm, nm > 0, !r.label.contains("\(nm)") {
                    return "\(r.label) (\(nm) nm)"
                }
                return r.label
            }()
            let shiftDisplay: String = {
                guard let sp = r.shiftFromRefPx else { return "Reference" }
                let pxStr = String(format: "(%+.2f, %+.2f) px", sp.dx, sp.dy)
                if let nm = r.shiftFromRefNm, nm.isFinite {
                    return "\(pxStr) · \(String(format: "%.0f nm", nm))"
                }
                return pxStr
            }()
            let bgStr = "\(fmt(r.bgMode, decimals: 1)) ± \(fmt(r.bgSigma, decimals: 1))"
            s += """
            <tr>
                <td><strong>\(escapeHTML(labelDisplay))</strong></td>
                <td><span class="badge \(badgeClass)">\(escapeHTML(r.statusLabel))</span></td>
                <td class="num">\(fmt(r.estimatedSNR, decimals: 1))</td>
                <td class="num">\(escapeHTML(bgStr))</td>
                <td class="num">\(fmt(r.saturatedPercent, decimals: 3))%</td>
                <td class="num">\(fmt(r.dynamicRangeUsedPct, decimals: 1))%</td>
                <td class="num">\(fmt(r.radialVignettingRatio, decimals: 2))&times;</td>
                <td class="num">\(escapeHTML(shiftDisplay))</td>
            </tr>
            """
        }

        s += """
                </tbody>
            </table>
            </div>
            <p class="footnote">Radial Vignetting compares outer-corner 95th percentile signal against central 25% region (&ge;0.75&times; uniform). Chromatic Shift is measured via 2D FFT phase correlation against the reference channel.</p>
        </section>
        """
        return s
    }

    private static func renderROISection(_ measurements: [ROIMeasurementResult]) -> String {
        let hasAreaUm2 = measurements.contains { $0.areaUm2 != nil }
        let hasCells = measurements.contains { $0.cellCount != nil }
        let hasSpots = measurements.contains { $0.spotCount != nil }
        let hasRoles = measurements.contains { $0.isBackground || $0.isFlagged }
        let hasCTCF = measurements.contains { r in r.channels.contains { $0.ctcf != nil } }

        // Collect consistent channel columns in order
        let channelHeaders: [(id: String, label: String)] = {
            var seen = Set<String>()
            var out: [(id: String, label: String)] = []
            for m in measurements {
                for ch in m.channels {
                    if seen.insert(ch.id).inserted {
                        let lbl = ch.isPartner ? "Partner: \(ch.channelLabel)" : ch.channelLabel
                        out.append((ch.id, lbl))
                    }
                }
            }
            return out
        }()

        let fgCount = measurements.filter { !$0.isBackground }.count
        let bgCount = measurements.filter(\.isBackground).count
        let subtitle: String = {
            var parts = ["\(measurements.count) ROI\(measurements.count == 1 ? "" : "s")"]
            if bgCount > 0 { parts.append("\(bgCount) Background") }
            if hasCTCF { parts.append("BG-Subtracted CTCF active") }
            return parts.joined(separator: " · ")
        }()

        var s = """
        <section class="card allow-break">
            <div class="section-head">
                <h2>ROI Quantitative Measurements\(hasCTCF ? " &amp; CTCF" : "")</h2>
                <span class="section-sub">\(escapeHTML(subtitle))</span>
            </div>
            <div class="table-wrap">
            <table>
                <thead>
                    <tr>
                        <th>ROI Name</th>
                        <th>Type</th>
        """
        if hasRoles { s += "<th>Role</th>" }
        s += "<th class=\"num\">Area (px)</th>"
        if hasAreaUm2 { s += "<th class=\"num\">Area (&micro;m&sup2;)</th>" }
        s += "<th class=\"num\">Perim.</th>"
        if hasCells { s += "<th class=\"num\">Cells</th>" }
        if hasSpots { s += "<th class=\"num\">Spots</th>" }

        for ch in channelHeaders {
            let safeCh = escapeHTML(ch.label)
            s += "<th class=\"num\">\(safeCh)<br>Mean</th>"
            s += "<th class=\"num\">\(safeCh)<br>SD</th>"
            s += "<th class=\"num\">\(safeCh)<br>IntDen</th>"
            if hasCTCF {
                s += "<th class=\"num ctcf-col\">\(safeCh)<br>Corr. Mean</th>"
                s += "<th class=\"num ctcf-col\">\(safeCh)<br>CTCF</th>"
            }
        }
        s += "</tr></thead><tbody>\n"

        for r in measurements {
            let byID = Dictionary(uniqueKeysWithValues: r.channels.map { ($0.id, $0) })
            s += "<tr>"
            s += "<td><strong>\(escapeHTML(r.roiName))</strong></td>"
            s += "<td class=\"mono\">\(escapeHTML(r.roiType.displayName))</td>"
            if hasRoles {
                let roleBadge: String
                if r.isBackground {
                    roleBadge = "<span class=\"badge badge-neutral\">BG</span>"
                } else if r.isFlagged {
                    roleBadge = "<span class=\"badge badge-warn\">Flagged</span>"
                } else {
                    roleBadge = "<span class=\"badge badge-ok\">FG</span>"
                }
                s += "<td>\(roleBadge)</td>"
            }
            s += "<td class=\"num\">\(r.pixelCount)</td>"
            if hasAreaUm2 {
                s += "<td class=\"num\">\(r.areaUm2.map { fmt($0, decimals: 2) } ?? "—")</td>"
            }
            let perimText = r.perimeterUm.map { "\(fmt($0, decimals: 1)) µm" } ?? "\(fmt(r.perimeterPx, decimals: 1)) px"
            s += "<td class=\"num\">\(escapeHTML(perimText))</td>"
            if hasCells { s += "<td class=\"num\">\(r.cellCount.map(String.init) ?? "—")</td>" }
            if hasSpots { s += "<td class=\"num\">\(r.spotCount.map(String.init) ?? "—")</td>" }

            for ch in channelHeaders {
                if let m = byID[ch.id] {
                    s += "<td class=\"num\">\(fmt(m.mean, decimals: 1))</td>"
                    s += "<td class=\"num\">\(fmt(m.stdDev, decimals: 1))</td>"
                    s += "<td class=\"num\">\(fmtCompact(m.intDen))</td>"
                    if hasCTCF {
                        s += "<td class=\"num ctcf-col\">\(m.correctedMean.map { fmt($0, decimals: 1) } ?? "—")</td>"
                        s += "<td class=\"num ctcf-col\">\(m.ctcf.map { fmtCompact($0) } ?? "—")</td>"
                    }
                } else {
                    s += "<td class=\"num\">—</td><td class=\"num\">—</td><td class=\"num\">—</td>"
                    if hasCTCF {
                        s += "<td class=\"num ctcf-col\">—</td><td class=\"num ctcf-col\">—</td>"
                    }
                }
            }
            s += "</tr>\n"
        }
        s += "</tbody>\n"

        // Foreground Summary Row when >= 2 foreground ROIs exist
        let fgROIs = measurements.filter { !$0.isBackground }
        if fgROIs.count >= 2 {
            s += "<tfoot><tr>"
            s += "<td colspan=\"\(hasRoles ? 3 : 2)\">Foreground Mean (n=\(fgCount))</td>"
            let meanAreaPx = fgROIs.map { Double($0.pixelCount) }.reduce(0, +) / Double(fgROIs.count)
            s += "<td class=\"num\">\(fmt(meanAreaPx, decimals: 1))</td>"
            if hasAreaUm2 {
                let areas = fgROIs.compactMap(\.areaUm2)
                let avgA = areas.isEmpty ? nil : areas.reduce(0, +) / Double(areas.count)
                s += "<td class=\"num\">\(avgA.map { fmt($0, decimals: 2) } ?? "—")</td>"
            }
            s += "<td class=\"num\">—</td>"
            if hasCells { s += "<td class=\"num\">—</td>" }
            if hasSpots {
                let sp = fgROIs.compactMap(\.spotCount)
                let avgSp = sp.isEmpty ? nil : Double(sp.reduce(0, +)) / Double(sp.count)
                s += "<td class=\"num\">\(avgSp.map { fmt($0, decimals: 1) } ?? "—")</td>"
            }
            for ch in channelHeaders {
                let vals = fgROIs.compactMap { $0.channels.first(where: { $0.id == ch.id }) }
                if !vals.isEmpty {
                    let avgMean = vals.map(\.mean).reduce(0, +) / Double(vals.count)
                    let avgSD = sampleStdDev(vals.map(\.mean))
                    let avgIntDen = vals.map(\.intDen).reduce(0, +) / Double(vals.count)
                    s += "<td class=\"num\">\(fmt(avgMean, decimals: 1))</td>"
                    s += "<td class=\"num\">&plusmn;\(fmt(avgSD, decimals: 1))</td>"
                    s += "<td class=\"num\">\(fmtCompact(avgIntDen))</td>"
                    if hasCTCF {
                        let cMeans = vals.compactMap(\.correctedMean)
                        let ctcfs = vals.compactMap(\.ctcf)
                        let avgCM = cMeans.isEmpty ? nil : cMeans.reduce(0, +) / Double(cMeans.count)
                        let avgCTCF = ctcfs.isEmpty ? nil : ctcfs.reduce(0, +) / Double(ctcfs.count)
                        s += "<td class=\"num ctcf-col\">\(avgCM.map { fmt($0, decimals: 1) } ?? "—")</td>"
                        s += "<td class=\"num ctcf-col\">\(avgCTCF.map { fmtCompact($0) } ?? "—")</td>"
                    }
                } else {
                    s += "<td class=\"num\">—</td><td class=\"num\">—</td><td class=\"num\">—</td>"
                    if hasCTCF {
                        s += "<td class=\"num ctcf-col\">—</td><td class=\"num ctcf-col\">—</td>"
                    }
                }
            }
            s += "</tr></tfoot>\n"
        }

        s += "</table></div>"
        if hasCTCF {
            s += "<p class=\"footnote\">CTCF (Corrected Total Cell Fluorescence) = RawIntDen &minus; (Area<sub>px</sub> &times; Mean<sub>BG</sub>), using area-weighted background reference ROI(s).</p>"
        }
        s += "</section>\n"
        return s
    }

    private static func renderMaskStatsSection(_ summary: MaskStatsSummary) -> String {
        let hasAreaUm2 = summary.totalAreaUm2 != nil || summary.objects.contains { $0.areaUm2 != nil }
        let hasSpots = summary.objects.contains { $0.spotCount != nil }
        let hasCTCF = summary.objects.contains { obj in obj.channels.contains { $0.ctcf != nil } }

        let totalAreaText: String = {
            if let um2 = summary.totalAreaUm2, um2.isFinite {
                return "\(summary.totalAreaPx) px (\(fmt(um2, decimals: 1)) µm²)"
            }
            return "\(summary.totalAreaPx) px"
        }()

        var s = """
        <section class="card allow-break">
            <div class="section-head">
                <h2>Segmentation Mask Quantification\(hasCTCF ? " &amp; CTCF" : "")</h2>
                <span class="section-sub">\(escapeHTML(summary.layerName)) &middot; \(escapeHTML(summary.scopeLabel)) &middot; \(summary.objectCount) objects &middot; Total area \(escapeHTML(totalAreaText))</span>
            </div>
        """

        // 1. Population Per-Channel Summary Table
        let chIndices: [(index: Int, label: String)] = {
            if let first = summary.objects.first, !first.channels.isEmpty {
                return first.channels.map { ($0.channelIndex, $0.channelLabel) }
            }
            return summary.channelLabels.enumerated().map { ($0.offset, $0.element) }
        }()

        if !summary.objects.isEmpty && !chIndices.isEmpty {
            s += """
            <div class="sub-heading">Population Summary Across All \(summary.objects.count) Objects</div>
            <div class="table-wrap">
            <table>
                <thead>
                    <tr>
                        <th>Channel</th>
                        <th class="num">Mean &plusmn; SD</th>
                        <th class="num">Median</th>
                        <th class="num">Min / Max</th>
                        <th class="num">Mean IntDen</th>
            """
            if hasCTCF {
                s += "<th class=\"num ctcf-col\">Mean Corr. Intensity</th>"
                s += "<th class=\"num ctcf-col\">Mean CTCF</th>"
                s += "<th class=\"num ctcf-col\">Median CTCF</th>"
            }
            s += "</tr></thead><tbody>\n"

            for ch in chIndices {
                let stats = summary.objects.compactMap { $0.channels.first(where: { $0.channelIndex == ch.index }) }
                guard !stats.isEmpty else { continue }
                let means = stats.map(\.mean)
                let avgM = means.reduce(0, +) / Double(means.count)
                let sdM = sampleStdDev(means)
                let medM = median(means)
                let minM = means.min() ?? 0
                let maxM = means.max() ?? 0
                let avgID = stats.map(\.intDen).reduce(0, +) / Double(stats.count)

                s += """
                <tr>
                    <td><strong>\(escapeHTML(ch.label))</strong></td>
                    <td class="num">\(fmt(avgM, decimals: 1)) &plusmn; \(fmt(sdM, decimals: 1))</td>
                    <td class="num">\(fmt(medM, decimals: 1))</td>
                    <td class="num">\(fmt(minM, decimals: 1)) / \(fmt(maxM, decimals: 1))</td>
                    <td class="num">\(fmtCompact(avgID))</td>
                """
                if hasCTCF {
                    let cMeans = stats.compactMap(\.correctedMean)
                    let ctcfs = stats.compactMap(\.ctcf)
                    let avgCM = cMeans.isEmpty ? nil : cMeans.reduce(0, +) / Double(cMeans.count)
                    let avgCTCF = ctcfs.isEmpty ? nil : ctcfs.reduce(0, +) / Double(ctcfs.count)
                    let medCTCF = ctcfs.isEmpty ? nil : median(ctcfs)
                    s += "<td class=\"num ctcf-col\">\(avgCM.map { fmt($0, decimals: 1) } ?? "—")</td>"
                    s += "<td class=\"num ctcf-col\">\(avgCTCF.map { fmtCompact($0) } ?? "—")</td>"
                    s += "<td class=\"num ctcf-col\">\(medCTCF.map { fmtCompact($0) } ?? "—")</td>"
                }
                s += "</tr>\n"
            }
            s += "</tbody></table></div>\n"
        }

        // 2. Per-Object Detail Table (bounded cleanly to keep large whole-slide HTML crisp)
        if !summary.objects.isEmpty {
            let displayed = Array(summary.objects.prefix(maxRenderedMaskObjectRows))
            let truncated = summary.objects.count > displayed.count
            s += """
            <div class="sub-heading">Per-Object Measurements\(truncated ? " (First \(displayed.count) of \(summary.objects.count))" : "")</div>
            <div class="table-wrap">
            <table>
                <thead>
                    <tr>
                        <th class="num">Cell ID</th>
                        <th class="num">Area (px)</th>
            """
            if hasAreaUm2 { s += "<th class=\"num\">Area (&micro;m&sup2;)</th>" }
            s += "<th class=\"num\">Circ.</th>"
            if hasSpots { s += "<th class=\"num\">Spots</th>" }
            for ch in chIndices {
                let safeCh = escapeHTML(ch.label)
                s += "<th class=\"num\">\(safeCh)<br>Mean</th>"
                if hasCTCF {
                    s += "<th class=\"num ctcf-col\">\(safeCh)<br>CTCF</th>"
                }
            }
            s += "</tr></thead><tbody>\n"

            for obj in displayed {
                let byIdx = Dictionary(uniqueKeysWithValues: obj.channels.map { ($0.channelIndex, $0) })
                let idText = obj.isFlagged ? "#\(obj.id) ★" : "#\(obj.id)"
                s += "<tr>"
                s += "<td class=\"num\"><strong>\(escapeHTML(idText))</strong></td>"
                s += "<td class=\"num\">\(obj.areaPx)</td>"
                if hasAreaUm2 {
                    s += "<td class=\"num\">\(obj.areaUm2.map { fmt($0, decimals: 2) } ?? "—")</td>"
                }
                s += "<td class=\"num\">\(fmt(obj.circularity, decimals: 2))</td>"
                if hasSpots {
                    s += "<td class=\"num\">\(obj.spotCount.map(String.init) ?? "—")</td>"
                }
                for ch in chIndices {
                    if let c = byIdx[ch.index] {
                        s += "<td class=\"num\">\(fmt(c.mean, decimals: 1))</td>"
                        if hasCTCF {
                            s += "<td class=\"num ctcf-col\">\(c.ctcf.map { fmtCompact($0) } ?? "—")</td>"
                        }
                    } else {
                        s += "<td class=\"num\">—</td>"
                        if hasCTCF { s += "<td class=\"num ctcf-col\">—</td>" }
                    }
                }
                s += "</tr>\n"
            }
            s += "</tbody></table></div>\n"
            if truncated {
                s += "<p class=\"footnote\">Showing the first \(displayed.count) of \(summary.objects.count) segmented objects to keep this standalone report compact. Export the Data Bundle CSV for the complete per-object table.</p>"
            }
        }

        s += "</section>\n"
        return s
    }

    private static func renderColocalizationSection(_ colocs: [ColocalizationResult]) -> String {
        var s = """
        <section class="card">
            <div class="section-head">
                <h2>2D Quantitative Colocalization</h2>
                <span class="section-sub">Pearson r &middot; Manders tM1/tM2 &middot; Li&apos;s ICQ &middot; Costes Thresholds</span>
            </div>
            <div class="table-wrap">
            <table>
                <thead>
                    <tr>
                        <th>Channel Pair</th>
                        <th>Signal</th>
                        <th>Threshold Method</th>
                        <th class="num">Pearson r</th>
                        <th class="num">r (above thr.)</th>
                        <th class="num">Manders tM1</th>
                        <th class="num">Manders tM2</th>
                        <th class="num">Li ICQ</th>
                        <th class="num">Double-Pos %</th>
                        <th class="num">Jaccard %</th>
                        <th class="num">Thresholds (A / B)</th>
                    </tr>
                </thead>
                <tbody>
        """

        for c in colocs {
            let (interpText, badgeCls): (String, String) = {
                if c.pearsonR >= 0.70 { return ("Strong +", "badge-ok") }
                if c.pearsonR >= 0.40 { return ("Moderate +", "badge-ok") }
                if c.pearsonR >= 0.15 { return ("Weak +", "badge-warn") }
                if c.pearsonR <= -0.25 { return ("Segregated", "badge-shift") }
                return ("Uncorrelated", "badge-neutral")
            }()
            let pair = "\(c.channelALabel) × \(c.channelBLabel)"
            let thrText = "\(fmt(c.thresholdAPhysical, decimals: 0)) / \(fmt(c.thresholdBPhysical, decimals: 0))"
            s += """
            <tr>
                <td><strong>\(escapeHTML(pair))</strong></td>
                <td><span class="badge \(badgeCls)">\(escapeHTML(interpText))</span></td>
                <td class="mono">\(escapeHTML(c.thresholdMethodUsed))</td>
                <td class="num"><strong>\(fmt(c.pearsonR, decimals: 3))</strong></td>
                <td class="num">\(fmt(c.pearsonAboveThreshold, decimals: 3))</td>
                <td class="num">\(fmt(c.mandersM1, decimals: 3))</td>
                <td class="num">\(fmt(c.mandersM2, decimals: 3))</td>
                <td class="num">\(fmt(c.liICQ, decimals: 3))</td>
                <td class="num">\(fmt(c.doublePositivePercent, decimals: 1))%</td>
                <td class="num">\(fmt(c.jaccardOverlapPercent, decimals: 1))%</td>
                <td class="num">\(escapeHTML(thrText))</td>
            </tr>
            """
        }

        s += "</tbody></table></div></section>\n"
        return s
    }

    private static func renderSpotsSection(totalCount: Int, lines: [String]) -> String {
        var s = """
        <section class="card">
            <div class="section-head">
                <h2>Spots, Overlaps &amp; Spatial Compartments</h2>
                <span class="section-sub">\(totalCount) passing spot\(totalCount == 1 ? "" : "s")</span>
            </div>
        """

        if lines.isEmpty {
            s += "<p class=\"footnote\">\(totalCount) spot detection\(totalCount == 1 ? "" : "s") active at current probability threshold.</p>"
        } else {
            s += "<ul class=\"spot-list\">\n"
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                if let colonIdx = trimmed.firstIndex(of: ":") {
                    let key = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    let val = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !key.isEmpty && !val.isEmpty {
                        s += "<li><strong>\(escapeHTML(key)):</strong> <span class=\"mono\">\(escapeHTML(val))</span></li>\n"
                        continue
                    }
                }
                s += "<li>\(escapeHTML(trimmed))</li>\n"
            }
            s += "</ul>\n"
        }
        s += "</section>\n"
        return s
    }

    private static func renderCellCounterSection(_ summaries: [CellCounterClassSummary]) -> String {
        let total = summaries.reduce(0) { $0 + $1.count }
        var s = """
        <section class="card">
            <div class="section-head">
                <h2>Multi-Class Cell Counter Summary</h2>
                <span class="section-sub">\(total) marked cell\(total == 1 ? "" : "s") across \(summaries.count) class\(summaries.count == 1 ? "" : "es")</span>
            </div>
            <div class="table-wrap">
            <table>
                <thead>
                    <tr>
                        <th>Class</th>
                        <th>Label</th>
                        <th class="num">Count</th>
                        <th class="num">% of Total</th>
                        <th>Distribution</th>
                    </tr>
                </thead>
                <tbody>
        """

        for item in summaries {
            let hexColor = ColorHexParser.formatRGBHex(item.colorARGB)
            let pct = max(0.0, min(100.0, item.percentOfTotal))
            s += """
            <tr>
                <td class="mono">Class \(item.classIndex)</td>
                <td><span class="swatch" style="background:\(hexColor);"></span><strong>\(escapeHTML(item.name))</strong></td>
                <td class="num">\(item.count)</td>
                <td class="num">\(fmt(pct, decimals: 1))%</td>
                <td>
                    <span class="bar-track"><span class="bar-fill" style="width:\(String(format: "%.1f", pct))%;background:\(hexColor);"></span></span>
                </td>
            </tr>
            """
        }

        s += """
                </tbody>
                <tfoot>
                    <tr>
                        <td colspan="2">Total</td>
                        <td class="num">\(total)</td>
                        <td class="num">\(total > 0 ? "100.0%" : "0.0%")</td>
                        <td></td>
                    </tr>
                </tfoot>
            </table>
            </div>
        </section>
        """
        return s
    }

    // MARK: - Escaping & Numeric Formatting Helpers

    public static func escapeHTML(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 16)
        for ch in raw {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func fmt(_ value: Double, decimals: Int) -> String {
        guard value.isFinite else { return "—" }
        return String(format: "%.\(decimals)f", value)
    }

    private static func fmtCompact(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        let mag = abs(value)
        if mag >= 1_000_000 {
            return String(format: "%.3e", value)
        }
        if mag >= 1000 {
            return String(format: "%.0f", value)
        }
        return String(format: "%.1f", value)
    }

    private static func sampleStdDev(_ values: [Double]) -> Double {
        let valid = values.filter(\.isFinite)
        guard valid.count >= 2 else { return 0 }
        let mean = valid.reduce(0, +) / Double(valid.count)
        let sq = valid.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) }
        return sqrt(sq / Double(valid.count - 1))
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return 0.5 * (sorted[mid - 1] + sorted[mid])
        }
        return sorted[mid]
    }
}
