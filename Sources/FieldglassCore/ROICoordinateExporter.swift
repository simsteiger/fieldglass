import CoreGraphics
import Foundation

// MARK: - Smart ROI Pixel & Physical (µm) Coordinates Exporter (CSV / TSV / RFC 7946 GeoJSON)

/// Pure-Swift exporter that converts `ImageJROI` definitions into exact vertex coordinates
/// (pixel and calibrated µm) in tidy CSV/TSV tables and RFC 7946 GeoJSON `FeatureCollection`
/// compatible with QuPath, `shapely`, `geopandas`, `napari`, and `matplotlib`.
public enum ROICoordinateExporter: Sendable {

    // MARK: - Vertex Resolution

    /// Resolves ordered image-pixel vertices for any `ImageJROI` shape.
    ///
    /// - `.rect`: 4 clockwise corners `(minX, minY), (maxX, minY), (maxX, maxY), (minX, maxY)`.
    /// - `.oval`: `ovalSamples` evenly spaced ellipse perimeter points `(cx + rx·cos θ, cy + ry·sin θ)`.
    /// - `.polygon`, `.freehand`, `.traced`: exact `roi.points` (or fallback 4 bounds corners if `< 2` points).
    /// - `.line`: `[lineStart, lineEnd]` (or fallback endpoints / bounds diagonal).
    /// - `.polyline`, `.freeline`, `.angle`: exact `roi.points`.
    /// - `.point`: exact `roi.points` (or fallback `[bounds center]`).
    /// - `.noRoi`: `[]`.
    public static func resolvedVertices(
        for roi: ImageJROI,
        ovalSamples: Int = 64
    ) -> [(x: Double, y: Double)] {
        let bbox = roi.bounds.standardized
        func rectCorners(_ r: CGRect) -> [(x: Double, y: Double)] {
            [
                (Double(r.minX), Double(r.minY)),
                (Double(r.maxX), Double(r.minY)),
                (Double(r.maxX), Double(r.maxY)),
                (Double(r.minX), Double(r.maxY)),
            ]
        }

        switch roi.type {
        case .rect:
            return rectCorners(bbox)

        case .oval:
            let count = max(3, ovalSamples)
            let cx = Double(bbox.midX)
            let cy = Double(bbox.midY)
            let rx = Double(bbox.width) * 0.5
            let ry = Double(bbox.height) * 0.5
            var pts: [(x: Double, y: Double)] = []
            pts.reserveCapacity(count)
            let step = (2.0 * Double.pi) / Double(count)
            for i in 0..<count {
                let theta = step * Double(i)
                pts.append((cx + rx * cos(theta), cy + ry * sin(theta)))
            }
            return pts

        case .polygon, .freehand, .traced:
            if roi.points.count >= 2 {
                return roi.points.map { (Double($0.x), Double($0.y)) }
            }
            return rectCorners(bbox)

        case .line:
            if let s = roi.lineStart, let e = roi.lineEnd {
                return [(Double(s.x), Double(s.y)), (Double(e.x), Double(e.y))]
            }
            if roi.points.count >= 2 {
                let first = roi.points[0]
                let last = roi.points[roi.points.count - 1]
                return [(Double(first.x), Double(first.y)), (Double(last.x), Double(last.y))]
            }
            return [(Double(bbox.minX), Double(bbox.minY)), (Double(bbox.maxX), Double(bbox.maxY))]

        case .polyline, .freeline, .angle:
            return roi.points.map { (Double($0.x), Double($0.y)) }

        case .point:
            if !roi.points.isEmpty {
                return roi.points.map { (Double($0.x), Double($0.y)) }
            }
            return [(Double(bbox.midX), Double(bbox.midY))]

        case .noRoi:
            return []
        }
    }

    // MARK: - Tidy Vertex-Per-Row CSV / TSV Table

    /// Formats resolved ROI vertices as a tidy one-vertex-per-row CSV (RFC-4180 escaped) or TSV table.
    public static func formatTable(
        rois: [ImageJROI],
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        delimiter: String = ",",
        ovalSamples: Int = 64
    ) -> String {
        let calX: Double? = physicalSizeXUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let calY: Double? = physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? calX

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

        func fmtCoord(_ value: Double?) -> String {
            guard let v = value, v.isFinite else { return "" }
            let normalized = abs(v) < 1e-12 ? 0.0 : v
            return String(format: "%.3f", normalized)
        }

        let header = [
            "ROI_Name", "ROI_ID", "Type", "Closed", "Vertex_Index",
            "X_px", "Y_px", "X_um", "Y_um",
            "Bounds_X_px", "Bounds_Y_px", "Bounds_W_px", "Bounds_H_px",
            "Flagged", "Visible",
        ]
        var lines: [String] = [header.map(escape).joined(separator: delimiter)]

        for (roiIdx, roi) in rois.enumerated() {
            let vertices = resolvedVertices(for: roi, ovalSamples: ovalSamples)
            guard !vertices.isEmpty else { continue }

            let trimmedName = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedName.isEmpty ? "ROI \(roiIdx + 1)" : trimmedName
            let roiID = roi.id.uuidString
            let typeName = roi.type.displayName
            let closedStr = roi.type.isClosedArea ? "true" : "false"
            let bbox = roi.bounds.standardized
            let bx = fmtCoord(Double(bbox.minX))
            let by = fmtCoord(Double(bbox.minY))
            let bw = fmtCoord(Double(bbox.width))
            let bh = fmtCoord(Double(bbox.height))
            let flaggedStr = roi.isFlagged ? "true" : "false"
            let visibleStr = roi.isVisible ? "true" : "false"

            lines.reserveCapacity(lines.count + vertices.count)
            for (vIdx, pt) in vertices.enumerated() {
                let xPx = fmtCoord(pt.x)
                let yPx = fmtCoord(pt.y)
                let xUm = calX.map { fmtCoord(pt.x * $0) } ?? ""
                let yUm = calY.map { fmtCoord(pt.y * $0) } ?? ""
                let fields = [
                    displayName, roiID, typeName, closedStr, String(vIdx),
                    xPx, yPx, xUm, yUm,
                    bx, by, bw, bh,
                    flaggedStr, visibleStr,
                ]
                lines.append(fields.map(escape).joined(separator: delimiter))
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - RFC 7946 GeoJSON FeatureCollection

    /// Formats ROIs as a pretty-printed, sorted-keys RFC 7946 GeoJSON `FeatureCollection`
    /// in top-left-origin image-pixel coordinate space (`[x_px, y_px]`).
    public static func formatGeoJSON(
        rois: [ImageJROI],
        imageWidth: Int,
        imageHeight: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        ovalSamples: Int = 64
    ) -> String {
        let calX: Double? = physicalSizeXUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let calY: Double? = physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? calX

        var features: [GeoJSONFeature] = []
        features.reserveCapacity(rois.count)

        for (roiIdx, roi) in rois.enumerated() {
            let vertices = resolvedVertices(for: roi, ovalSamples: ovalSamples)
                .filter { $0.x.isFinite && $0.y.isFinite }
            guard !vertices.isEmpty else { continue }

            let geometry: GeoJSONGeometry
            switch roi.type {
            case .rect, .oval, .polygon, .freehand, .traced:
                let ringSource: [(x: Double, y: Double)]
                if vertices.count >= 3 {
                    ringSource = vertices
                } else {
                    let b = roi.bounds.standardized
                    ringSource = [
                        (Double(b.minX), Double(b.minY)),
                        (Double(b.maxX), Double(b.minY)),
                        (Double(b.maxX), Double(b.maxY)),
                        (Double(b.minX), Double(b.maxY)),
                    ]
                }
                var ring = ringSource.map { [round3($0.x), round3($0.y)] }
                if let first = ring.first, let last = ring.last, first != last {
                    ring.append(first)
                }
                geometry = .polygon([ring])

            case .line, .polyline, .freeline, .angle:
                let coords = vertices.map { [round3($0.x), round3($0.y)] }
                if coords.count == 1 {
                    geometry = .point(coords[0])
                } else {
                    geometry = .lineString(coords)
                }

            case .point:
                let coords = vertices.map { [round3($0.x), round3($0.y)] }
                if coords.count == 1 {
                    geometry = .point(coords[0])
                } else {
                    geometry = .multiPoint(coords)
                }

            case .noRoi:
                continue
            }

            let trimmedName = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedName.isEmpty ? "ROI \(roiIdx + 1)" : trimmedName
            let bbox = roi.bounds.standardized
            let colorHex = String(format: "#%06X", roi.strokeColorARGB & 0x00FF_FFFF)

            let props = GeoJSONProperties(
                id: roi.id.uuidString,
                name: displayName,
                roiType: roi.type.displayName,
                colorHex: colorHex,
                flagged: roi.isFlagged,
                visible: roi.isVisible,
                boundsPx: GeoJSONBounds(
                    x: round3(Double(bbox.minX)),
                    y: round3(Double(bbox.minY)),
                    width: round3(Double(bbox.width)),
                    height: round3(Double(bbox.height))
                )
            )
            features.append(GeoJSONFeature(
                type: "Feature",
                id: roi.id.uuidString,
                geometry: geometry,
                properties: props
            ))
        }

        let collection = GeoJSONFeatureCollection(
            type: "FeatureCollection",
            metadata: GeoJSONMetadata(
                imageWidthPx: max(0, imageWidth),
                imageHeightPx: max(0, imageHeight),
                pixelSizeXUm: calX,
                pixelSizeYUm: calY,
                coordinateSpace: "image_pixels_top_left_origin"
            ),
            features: features
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(collection),
              let json = String(data: data, encoding: .utf8) else {
            return "{\"features\":[],\"type\":\"FeatureCollection\"}\n"
        }
        return json + "\n"
    }

    // MARK: - Private Helpers & GeoJSON Codable Models

    private static func round3(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        let rounded = (value * 1000.0).rounded() / 1000.0
        return abs(rounded) < 1e-12 ? 0.0 : rounded
    }

    private struct GeoJSONFeatureCollection: Encodable, Sendable {
        let type: String
        let metadata: GeoJSONMetadata
        let features: [GeoJSONFeature]
    }

    private struct GeoJSONMetadata: Encodable, Sendable {
        let imageWidthPx: Int
        let imageHeightPx: Int
        let pixelSizeXUm: Double?
        let pixelSizeYUm: Double?
        let coordinateSpace: String

        enum CodingKeys: String, CodingKey {
            case imageWidthPx = "image_width_px"
            case imageHeightPx = "image_height_px"
            case pixelSizeXUm = "pixel_size_x_um"
            case pixelSizeYUm = "pixel_size_y_um"
            case coordinateSpace = "coordinate_space"
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(imageWidthPx, forKey: .imageWidthPx)
            try c.encode(imageHeightPx, forKey: .imageHeightPx)
            try c.encode(pixelSizeXUm, forKey: .pixelSizeXUm)
            try c.encode(pixelSizeYUm, forKey: .pixelSizeYUm)
            try c.encode(coordinateSpace, forKey: .coordinateSpace)
        }
    }

    private struct GeoJSONFeature: Encodable, Sendable {
        let type: String
        let id: String
        let geometry: GeoJSONGeometry
        let properties: GeoJSONProperties
    }

    private enum GeoJSONGeometry: Encodable, Sendable {
        case point([Double])
        case multiPoint([[Double]])
        case lineString([[Double]])
        case polygon([[[Double]]])

        enum CodingKeys: String, CodingKey {
            case type
            case coordinates
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .point(let coord):
                try c.encode("Point", forKey: .type)
                try c.encode(coord, forKey: .coordinates)
            case .multiPoint(let coords):
                try c.encode("MultiPoint", forKey: .type)
                try c.encode(coords, forKey: .coordinates)
            case .lineString(let coords):
                try c.encode("LineString", forKey: .type)
                try c.encode(coords, forKey: .coordinates)
            case .polygon(let rings):
                try c.encode("Polygon", forKey: .type)
                try c.encode(rings, forKey: .coordinates)
            }
        }
    }

    private struct GeoJSONBounds: Encodable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    private struct GeoJSONProperties: Encodable, Sendable {
        let id: String
        let name: String
        let roiType: String
        let colorHex: String
        let flagged: Bool
        let visible: Bool
        let boundsPx: GeoJSONBounds

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case roiType = "roi_type"
            case colorHex = "color_hex"
            case flagged
            case visible
            case boundsPx = "bounds_px"
        }
    }
}
