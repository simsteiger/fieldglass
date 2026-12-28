import CoreGraphics
import Foundation

// MARK: - Smart ROI Pixel & Physical (µm) Coordinates Exporter & GeoJSON Importer (CSV / TSV / RFC 7946 GeoJSON)

/// Errors thrown when parsing, importing, or strictly exporting a GeoJSON ROI document.
public enum ROIGeoJSONImportError: Error, LocalizedError, Sendable {
    case invalidJSON(String)
    case unsupportedRootType(String)
    case nonFiniteCoordinates(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJSON(let reason):
            return "Invalid GeoJSON ROI file: \(reason)"
        case .unsupportedRootType(let typeName):
            return "Unsupported GeoJSON root type “\(typeName)” (expected FeatureCollection or Feature)"
        case .nonFiniteCoordinates(let detail):
            return "ROI contains non-finite coordinates (NaN or ±Infinity): \(detail)"
        }
    }
}

/// Pure-Swift exporter & importer that converts `ImageJROI` definitions to and from exact vertex
/// coordinates (pixel and calibrated µm) in tidy CSV/TSV tables and RFC 7946 GeoJSON
/// `FeatureCollection` compatible with QuPath, `shapely`, `geopandas`, `napari`, and `matplotlib`.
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
            let minX = Double(r.minX), minY = Double(r.minY)
            let maxX = Double(r.maxX), maxY = Double(r.maxY)
            guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return [] }
            return [
                (minX, minY),
                (maxX, minY),
                (maxX, maxY),
                (minX, maxY),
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
            guard cx.isFinite, cy.isFinite, rx.isFinite, ry.isFinite else { return [] }
            var pts: [(x: Double, y: Double)] = []
            pts.reserveCapacity(count)
            let step = (2.0 * Double.pi) / Double(count)
            for i in 0..<count {
                let theta = step * Double(i)
                pts.append((cx + rx * cos(theta), cy + ry * sin(theta)))
            }
            return pts

        case .polygon, .freehand, .traced:
            let finitePts = roi.points.compactMap { pt -> (x: Double, y: Double)? in
                let x = Double(pt.x), y = Double(pt.y)
                return (x.isFinite && y.isFinite) ? (x, y) : nil
            }
            if finitePts.count >= 2 {
                return finitePts
            }
            return rectCorners(bbox)

        case .line:
            if let s = roi.lineStart, let e = roi.lineEnd {
                let pts = [(Double(s.x), Double(s.y)), (Double(e.x), Double(e.y))]
                    .filter { $0.0.isFinite && $0.1.isFinite }
                if !pts.isEmpty { return pts }
            }
            let finitePts = roi.points.compactMap { pt -> (x: Double, y: Double)? in
                let x = Double(pt.x), y = Double(pt.y)
                return (x.isFinite && y.isFinite) ? (x, y) : nil
            }
            if finitePts.count >= 2 {
                return [finitePts[0], finitePts[finitePts.count - 1]]
            }
            let minX = Double(bbox.minX), minY = Double(bbox.minY)
            let maxX = Double(bbox.maxX), maxY = Double(bbox.maxY)
            guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else { return [] }
            return [(minX, minY), (maxX, maxY)]

        case .polyline, .freeline, .angle:
            return roi.points.compactMap { pt -> (x: Double, y: Double)? in
                let x = Double(pt.x), y = Double(pt.y)
                return (x.isFinite && y.isFinite) ? (x, y) : nil
            }

        case .point:
            if !roi.points.isEmpty {
                return roi.points.compactMap { pt -> (x: Double, y: Double)? in
                    let x = Double(pt.x), y = Double(pt.y)
                    return (x.isFinite && y.isFinite) ? (x, y) : nil
                }
            }
            let mx = Double(bbox.midX), my = Double(bbox.midY)
            guard mx.isFinite, my.isFinite else { return [] }
            return [(mx, my)]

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
    /// in top-left-origin image-pixel coordinate space (`[x_px, y_px]`). Non-finite coordinates
    /// (`NaN` / `±Inf`) are strictly filtered out (never silently coerced to `0.0`).
    public static func formatGeoJSON(
        rois: [ImageJROI],
        imageWidth: Int,
        imageHeight: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        ovalSamples: Int = 64
    ) -> String {
        (try? formatGeoJSONInternal(
            rois: rois,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            ovalSamples: ovalSamples,
            strictNonFinite: false
        )) ?? "{\"features\":[],\"type\":\"FeatureCollection\"}\n"
    }

    /// Strict throwing variant of `formatGeoJSON` that throws `ROIGeoJSONImportError.nonFiniteCoordinates`
    /// if any ROI contains `NaN` or `±Inf` coordinates or bounds.
    public static func formatGeoJSONStrict(
        rois: [ImageJROI],
        imageWidth: Int,
        imageHeight: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        ovalSamples: Int = 64
    ) throws -> String {
        try formatGeoJSONInternal(
            rois: rois,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            ovalSamples: ovalSamples,
            strictNonFinite: true
        )
    }

    private static func formatGeoJSONInternal(
        rois: [ImageJROI],
        imageWidth: Int,
        imageHeight: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        ovalSamples: Int,
        strictNonFinite: Bool
    ) throws -> String {
        let calX: Double? = physicalSizeXUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let calY: Double? = physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? calX

        var features: [GeoJSONFeature] = []
        features.reserveCapacity(rois.count)

        for (roiIdx, roi) in rois.enumerated() {
            if strictNonFinite {
                let hasBadPoint = roi.points.contains { !$0.x.isFinite || !$0.y.isFinite }
                let hasBadLine = (roi.lineStart.map { !$0.x.isFinite || !$0.y.isFinite } ?? false)
                    || (roi.lineEnd.map { !$0.x.isFinite || !$0.y.isFinite } ?? false)
                let b = roi.bounds
                let hasBadBounds = !b.origin.x.isFinite || !b.origin.y.isFinite || !b.size.width.isFinite || !b.size.height.isFinite
                if hasBadPoint || hasBadLine || hasBadBounds {
                    throw ROIGeoJSONImportError.nonFiniteCoordinates(roi.name.isEmpty ? "ROI \(roiIdx + 1)" : roi.name)
                }
            }

            let vertices = resolvedVertices(for: roi, ovalSamples: ovalSamples)
                .filter { $0.x.isFinite && $0.y.isFinite }
            guard !vertices.isEmpty else { continue }

            let geometry: GeoJSONGeometry
            let finiteRingForBounds: [(x: Double, y: Double)]
            switch roi.type {
            case .rect, .oval, .polygon, .freehand, .traced:
                let ringSource: [(x: Double, y: Double)]
                if vertices.count >= 3 {
                    ringSource = vertices
                } else {
                    let b = roi.bounds.standardized
                    let minX = Double(b.minX), minY = Double(b.minY)
                    let maxX = Double(b.maxX), maxY = Double(b.maxY)
                    guard minX.isFinite, minY.isFinite, maxX.isFinite, maxY.isFinite else {
                        continue
                    }
                    ringSource = [
                        (minX, minY),
                        (maxX, minY),
                        (maxX, maxY),
                        (minX, maxY),
                    ]
                }
                var ring = ringSource.compactMap { pt -> [Double]? in
                    guard let rx = round3(pt.x), let ry = round3(pt.y) else { return nil }
                    return [rx, ry]
                }
                guard ring.count >= 3 else { continue }
                if let first = ring.first, let last = ring.last, first != last {
                    ring.append(first)
                }
                geometry = .polygon([ring])
                finiteRingForBounds = ringSource

            case .line, .polyline, .freeline, .angle:
                let coords = vertices.compactMap { pt -> [Double]? in
                    guard let rx = round3(pt.x), let ry = round3(pt.y) else { return nil }
                    return [rx, ry]
                }
                guard !coords.isEmpty else { continue }
                if coords.count == 1 {
                    geometry = .point(coords[0])
                } else {
                    geometry = .lineString(coords)
                }
                finiteRingForBounds = vertices

            case .point:
                let coords = vertices.compactMap { pt -> [Double]? in
                    guard let rx = round3(pt.x), let ry = round3(pt.y) else { return nil }
                    return [rx, ry]
                }
                guard !coords.isEmpty else { continue }
                if coords.count == 1 {
                    geometry = .point(coords[0])
                } else {
                    geometry = .multiPoint(coords)
                }
                finiteRingForBounds = vertices

            case .noRoi:
                continue
            }

            let trimmedName = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedName.isEmpty ? "ROI \(roiIdx + 1)" : trimmedName
            let rawBBox = roi.bounds.standardized
            let resolvedBounds: (x: Double, y: Double, w: Double, h: Double)? = {
                if rawBBox.minX.isFinite, rawBBox.minY.isFinite, rawBBox.width.isFinite, rawBBox.height.isFinite,
                   let bx = round3(Double(rawBBox.minX)),
                   let by = round3(Double(rawBBox.minY)),
                   let bw = round3(Double(rawBBox.width)),
                   let bh = round3(Double(rawBBox.height)) {
                    return (bx, by, bw, bh)
                }
                guard let first = finiteRingForBounds.first else { return nil }
                var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
                for pt in finiteRingForBounds.dropFirst() {
                    if pt.x < minX { minX = pt.x }
                    if pt.x > maxX { maxX = pt.x }
                    if pt.y < minY { minY = pt.y }
                    if pt.y > maxY { maxY = pt.y }
                }
                guard let bx = round3(minX), let by = round3(minY),
                      let bw = round3(maxX - minX), let bh = round3(maxY - minY) else {
                    return nil
                }
                return (bx, by, bw, bh)
            }()
            guard let rb = resolvedBounds else { continue }
            let colorHex = String(format: "#%06X", roi.strokeColorARGB & 0x00FF_FFFF)

            let trimmedCounterClassName = roi.counterClassName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let props = GeoJSONProperties(
                id: roi.id.uuidString,
                name: displayName,
                roiType: roi.type.displayName,
                colorHex: colorHex,
                flagged: roi.isFlagged,
                visible: roi.isVisible,
                isBackground: roi.isBackground ? true : nil,
                counterClass: roi.counterClass,
                counterClassName: (trimmedCounterClassName?.isEmpty == false) ? trimmedCounterClassName : nil,
                boundsPx: GeoJSONBounds(
                    x: rb.x,
                    y: rb.y,
                    width: rb.w,
                    height: rb.h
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
        let data = try encoder.encode(collection)
        guard let json = String(data: data, encoding: .utf8) else {
            return "{\"features\":[],\"type\":\"FeatureCollection\"}\n"
        }
        return json + "\n"
    }

    // MARK: - RFC 7946 GeoJSON ROI Importer

    /// Lightweight check whether `data` is a GeoJSON `FeatureCollection` or `Feature` document.
    public static func looksLikeGeoJSON(_ data: Data) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rootType = obj["type"] as? String else {
            return false
        }
        if rootType == "FeatureCollection" {
            return obj["features"] is [Any]
        }
        if rootType == "Feature" {
            return obj["geometry"] is [String: Any]
        }
        return false
    }

    /// Reads and parses a GeoJSON `FeatureCollection` (or single `Feature`) file into `[ImageJROI]`.
    public static func importGeoJSON(from url: URL) throws -> [ImageJROI] {
        let data = try Data(contentsOf: url)
        return try parseGeoJSON(data)
    }

    /// Parses RFC 7946 GeoJSON `FeatureCollection` (or single `Feature`) data into `[ImageJROI]`,
    /// restoring `properties.name`, `properties.color_hex`, `properties.flagged`, `properties.visible`,
    /// and axis-aligned `Rectangle` ROIs symmetrically with `formatGeoJSON(...)`.
    public static func parseGeoJSON(_ data: Data) throws -> [ImageJROI] {
        let rawObj: Any
        do {
            rawObj = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw ROIGeoJSONImportError.invalidJSON(error.localizedDescription)
        }
        guard let root = rawObj as? [String: Any],
              let rootType = root["type"] as? String else {
            throw ROIGeoJSONImportError.invalidJSON("Top-level JSON must be an object with a 'type' field")
        }

        let featureDicts: [[String: Any]]
        switch rootType {
        case "FeatureCollection":
            guard let rawFeatures = root["features"] as? [Any] else {
                throw ROIGeoJSONImportError.invalidJSON("Missing 'features' array in FeatureCollection")
            }
            featureDicts = rawFeatures.compactMap { $0 as? [String: Any] }
        case "Feature":
            featureDicts = [root]
        default:
            throw ROIGeoJSONImportError.unsupportedRootType(rootType)
        }

        var rois: [ImageJROI] = []
        rois.reserveCapacity(featureDicts.count)

        for (idx, feat) in featureDicts.enumerated() {
            guard let geom = feat["geometry"] as? [String: Any],
                  let geomType = geom["type"] as? String,
                  let coords = geom["coordinates"] else {
                continue
            }
            let props = (feat["properties"] as? [String: Any]) ?? [:]
            let baseName = parseGeoJSONName(from: props, fallbackIndex: idx)
            let customColor = parseGeoJSONColorARGB(from: props)
            let isFlagged = parseJSONBool(props["flagged"]) ?? false
            let isVisible = parseJSONBool(props["visible"]) ?? true
            let isBackground = parseJSONBool(props["is_background"]) ?? false
            let counterClass: Int? = {
                guard let raw = props["counter_class"], let n = parseFiniteNumber(raw) else { return nil }
                let i = Int(n.rounded())
                guard abs(n - Double(i)) <= 1e-6, (1...8).contains(i) else { return nil }
                return i
            }()
            let counterClassName: String? = (props["counter_class_name"] as? String).flatMap {
                let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : t
            }
            let declaredType = (props["roi_type"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)

            switch geomType {
            case "Polygon":
                guard let rings = coords as? [Any],
                      let outerRaw = rings.first else { continue }
                let pts = parseClosedRingPoints(outerRaw)
                guard pts.count >= 3 else { continue }
                var roi = buildPolygonOrRectROI(
                    name: baseName,
                    points: pts,
                    declaredType: declaredType,
                    customColorARGB: customColor
                )
                roi.isFlagged = isFlagged
                roi.isVisible = isVisible
                roi.isBackground = isBackground
                roi.counterClass = counterClass
                roi.counterClassName = counterClassName
                rois.append(roi)

            case "MultiPolygon":
                guard let polygons = coords as? [Any] else { continue }
                var built: [ImageJROI] = []
                for polyRaw in polygons {
                    guard let rings = polyRaw as? [Any],
                          let outerRaw = rings.first else { continue }
                    let pts = parseClosedRingPoints(outerRaw)
                    guard pts.count >= 3 else { continue }
                    var roi = buildPolygonOrRectROI(
                        name: baseName,
                        points: pts,
                        declaredType: declaredType,
                        customColorARGB: customColor
                    )
                    roi.isFlagged = isFlagged
                    roi.isVisible = isVisible
                    roi.isBackground = isBackground
                    roi.counterClass = counterClass
                    roi.counterClassName = counterClassName
                    built.append(roi)
                }
                if built.count > 1 {
                    for k in built.indices {
                        built[k].name = "\(baseName) (\(k + 1))"
                    }
                }
                rois.append(contentsOf: built)

            case "LineString":
                let pts = parsePointList(coords)
                guard pts.count >= 2 else { continue }
                var roi: ImageJROI
                if let dt = declaredType, dt.caseInsensitiveCompare("Angle") == .orderedSame {
                    roi = ImageJROI(
                        name: baseName,
                        type: .angle,
                        bounds: ImageJROI.boundingBox(of: pts),
                        points: pts,
                        strokeColorARGB: customColor ?? 0xFFFACC15
                    )
                } else if let dt = declaredType, dt.caseInsensitiveCompare("Freeline") == .orderedSame {
                    roi = ImageJROI(
                        name: baseName,
                        type: .freeline,
                        bounds: ImageJROI.boundingBox(of: pts),
                        points: pts,
                        strokeColorARGB: customColor ?? 0xFFF472B6
                    )
                } else if let dt = declaredType, dt.caseInsensitiveCompare("Polyline") == .orderedSame {
                    roi = ImageJROI.polygon(
                        name: baseName,
                        points: pts,
                        closed: false,
                        colorARGB: customColor ?? 0xFFF472B6
                    )
                } else if pts.count == 2 {
                    roi = ImageJROI.line(
                        name: baseName,
                        start: pts[0],
                        end: pts[1],
                        colorARGB: customColor ?? 0xFFFACC15
                    )
                } else {
                    roi = ImageJROI.polygon(
                        name: baseName,
                        points: pts,
                        closed: false,
                        colorARGB: customColor ?? 0xFFF472B6
                    )
                }
                roi.isFlagged = isFlagged
                roi.isVisible = isVisible
                roi.isBackground = isBackground
                roi.counterClass = counterClass
                roi.counterClassName = counterClassName
                rois.append(roi)

            case "Point":
                guard let pt = parseSinglePoint(coords) else { continue }
                var roi = ImageJROI.multiPoint(
                    name: baseName,
                    points: [pt],
                    colorARGB: customColor ?? 0xFFFACC15
                )
                roi.isFlagged = isFlagged
                roi.isVisible = isVisible
                roi.isBackground = isBackground
                roi.counterClass = counterClass
                roi.counterClassName = counterClassName
                rois.append(roi)

            case "MultiPoint":
                let pts = parsePointList(coords)
                guard !pts.isEmpty else { continue }
                var roi = ImageJROI.multiPoint(
                    name: baseName,
                    points: pts,
                    colorARGB: customColor ?? 0xFFFACC15
                )
                roi.isFlagged = isFlagged
                roi.isVisible = isVisible
                roi.isBackground = isBackground
                roi.counterClass = counterClass
                roi.counterClassName = counterClassName
                rois.append(roi)

            default:
                continue
            }
        }

        return rois
    }

    // MARK: - Private Helpers & GeoJSON Codable Models

    private static func parseFiniteNumber(_ raw: Any) -> Double? {
        guard let num = raw as? NSNumber,
              CFGetTypeID(num) != CFBooleanGetTypeID() else {
            return nil
        }
        let v = num.doubleValue
        return v.isFinite ? v : nil
    }

    private static func parseJSONBool(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        if let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return num.boolValue
        }
        return raw as? Bool
    }

    private static func parseSinglePoint(_ raw: Any) -> CGPoint? {
        guard let arr = raw as? [Any], arr.count >= 2,
              let x = parseFiniteNumber(arr[0]),
              let y = parseFiniteNumber(arr[1]) else {
            return nil
        }
        return CGPoint(x: CGFloat(x), y: CGFloat(y))
    }

    private static func parsePointList(_ raw: Any) -> [CGPoint] {
        guard let arr = raw as? [Any] else { return [] }
        var pts: [CGPoint] = []
        pts.reserveCapacity(arr.count)
        for item in arr {
            if let pt = parseSinglePoint(item) {
                pts.append(pt)
            }
        }
        return pts
    }

    private static func parseClosedRingPoints(_ raw: Any) -> [CGPoint] {
        var pts = parsePointList(raw)
        while pts.count >= 2,
              let first = pts.first,
              let last = pts.last,
              abs(first.x - last.x) <= 1e-6,
              abs(first.y - last.y) <= 1e-6 {
            pts.removeLast()
        }
        return pts
    }

    private static func isAxisAlignedRectangle(_ pts: [CGPoint]) -> Bool {
        guard pts.count == 4 else { return false }
        let bb = ImageJROI.boundingBox(of: pts)
        guard bb.width > 0, bb.height > 0 else { return false }
        let tol: CGFloat = 1e-3
        var cornerMask = 0
        for p in pts {
            let atMinX = abs(p.x - bb.minX) <= tol
            let atMaxX = abs(p.x - bb.maxX) <= tol
            let atMinY = abs(p.y - bb.minY) <= tol
            let atMaxY = abs(p.y - bb.maxY) <= tol
            guard (atMinX || atMaxX), (atMinY || atMaxY) else { return false }
            let bit = (atMaxX ? 1 : 0) | (atMaxY ? 2 : 0)
            cornerMask |= (1 << bit)
        }
        guard cornerMask == 0b1111 else { return false }
        for i in 0..<4 {
            let a = pts[i]
            let b = pts[(i + 1) % 4]
            guard abs(a.x - b.x) <= tol || abs(a.y - b.y) <= tol else { return false }
        }
        return true
    }

    private static func buildPolygonOrRectROI(
        name: String,
        points: [CGPoint],
        declaredType: String?,
        customColorARGB: UInt32?
    ) -> ImageJROI {
        if let dt = declaredType {
            if dt.caseInsensitiveCompare("Rectangle") == .orderedSame,
               isAxisAlignedRectangle(points) {
                return ImageJROI.rectangle(
                    name: name,
                    rect: ImageJROI.boundingBox(of: points),
                    colorARGB: customColorARGB ?? 0xFF34D399
                )
            }
            if dt.caseInsensitiveCompare("Oval") == .orderedSame {
                return ImageJROI.oval(
                    name: name,
                    rect: ImageJROI.boundingBox(of: points),
                    colorARGB: customColorARGB ?? 0xFF38BDF8
                )
            }
            if dt.caseInsensitiveCompare("Freehand") == .orderedSame {
                return ImageJROI(
                    name: name,
                    type: .freehand,
                    bounds: ImageJROI.boundingBox(of: points),
                    points: points,
                    strokeColorARGB: customColorARGB ?? 0xFFF472B6
                )
            }
            if dt.caseInsensitiveCompare("Traced") == .orderedSame {
                return ImageJROI(
                    name: name,
                    type: .traced,
                    bounds: ImageJROI.boundingBox(of: points),
                    points: points,
                    strokeColorARGB: customColorARGB ?? 0xFFF472B6
                )
            }
        }
        return ImageJROI.polygon(
            name: name,
            points: points,
            closed: true,
            colorARGB: customColorARGB ?? 0xFFF472B6
        )
    }

    private static func parseGeoJSONName(from props: [String: Any], fallbackIndex: Int) -> String {
        if let raw = props["name"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if let classification = props["classification"] as? [String: Any],
           let raw = classification["name"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return "ROI \(fallbackIndex + 1)"
    }

    private static func parseGeoJSONColorARGB(from props: [String: Any]) -> UInt32? {
        if let hex = props["color_hex"] as? String,
           let parsed = ColorHexParser.parseARGB(hex) {
            return parsed
        }
        if let hex = props["color"] as? String,
           let parsed = ColorHexParser.parseARGB(hex) {
            return parsed
        }
        if let classification = props["classification"] as? [String: Any],
           let rgb = classification["color"] as? [Any], rgb.count >= 3,
           let r = parseFiniteNumber(rgb[0]),
           let g = parseFiniteNumber(rgb[1]),
           let b = parseFiniteNumber(rgb[2]) {
            let ri = UInt32(min(255, max(0, Int(r.rounded()))))
            let gi = UInt32(min(255, max(0, Int(g.rounded()))))
            let bi = UInt32(min(255, max(0, Int(b.rounded()))))
            return 0xFF00_0000 | (ri << 16) | (gi << 8) | bi
        }
        return nil
    }

    /// Rounds a finite coordinate to 3 decimal places; returns `nil` on `NaN` or `±Infinity`
    /// (never silently fabricates `0.0` for non-finite inputs).
    private static func round3(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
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
        let isBackground: Bool?
        let counterClass: Int?
        let counterClassName: String?
        let boundsPx: GeoJSONBounds

        enum CodingKeys: String, CodingKey {
            case id
            case name
            case roiType = "roi_type"
            case colorHex = "color_hex"
            case flagged
            case visible
            case isBackground = "is_background"
            case counterClass = "counter_class"
            case counterClassName = "counter_class_name"
            case boundsPx = "bounds_px"
        }
    }
}
