import Compression
import CoreGraphics
import Foundation

// MARK: - Native ImageJ / Fiji Binary .roi & RoiSet.zip Codec (Pure Swift, Zero Dependencies)

/// A region of interest compatible with Fiji / ImageJ's binary `.roi` (`Iout` v227) specification
/// and `RoiSet.zip` ROI Manager archives.
public struct ImageJROI: Identifiable, Sendable, Equatable, Codable {
    public enum ShapeType: UInt8, CaseIterable, Sendable, Equatable, Codable {
        case polygon = 0
        case rect = 1
        case oval = 2
        case line = 3
        case freeline = 4
        case polyline = 5
        case noRoi = 6
        case freehand = 7
        case traced = 8
        case angle = 9
        case point = 10

        public var displayName: String {
            switch self {
            case .polygon:  return "Polygon"
            case .rect:     return "Rectangle"
            case .oval:     return "Oval"
            case .line:     return "Line"
            case .freeline: return "Freeline"
            case .polyline: return "Polyline"
            case .noRoi:    return "Empty"
            case .freehand: return "Freehand"
            case .traced:   return "Traced"
            case .angle:    return "Angle"
            case .point:    return "Point"
            }
        }

        public var isClosedArea: Bool {
            switch self {
            case .rect, .oval, .polygon, .freehand, .traced: return true
            default: return false
            }
        }
    }

    public var id: UUID
    public var name: String
    public var type: ShapeType
    /// Bounding box in image pixel coordinates (`x = left, y = top, width = right - left, height = bottom - top`).
    public var bounds: CGRect
    /// Vertex or point coordinates in absolute image pixel coordinates (used by Polygon, Freehand, Polyline, Point, Angle).
    public var points: [CGPoint]
    /// Endpoints for straight `.line` ROIs.
    public var lineStart: CGPoint?
    public var lineEnd: CGPoint?
    public var strokeWidth: Double
    /// ARGB32 color (Fiji convention: `0xAARRGGBB`, e.g. `0xFFFFFF00` = yellow).
    public var strokeColorARGB: UInt32
    /// 1-based hyperstack channel/slice/frame positions (`0` = applies to all).
    public var cPosition: Int
    public var zPosition: Int
    public var tPosition: Int
    public var isVisible: Bool
    /// Non-destructive QC flag (highlighted in ROI Manager & included in exports when any ROI is flagged).
    public var isFlagged: Bool
    /// Marks this ROI as a background region for automatic CTCF (`RawIntDen - Area × BG_Mean`)
    /// and background-subtracted intensity across ROIs and segmentation masks.
    public var isBackground: Bool = false
    /// 1-based Multi-Class Cell Counter class index (`1...8`) when used as a marker cloud; `nil` for regular ROIs.
    public var counterClass: Int? = nil
    /// Optional custom label for a Multi-Class Cell Counter class (e.g. `"Positive"`, `"Negative"`, `"Mitotic"`, `"Apoptotic"`).
    public var counterClassName: String? = nil

    public var isCellCounter: Bool {
        counterClass != nil
    }

    public init(
        id: UUID = UUID(),
        name: String,
        type: ShapeType,
        bounds: CGRect,
        points: [CGPoint] = [],
        lineStart: CGPoint? = nil,
        lineEnd: CGPoint? = nil,
        strokeWidth: Double = 1.5,
        strokeColorARGB: UInt32 = 0xFF38BDF8,
        cPosition: Int = 0,
        zPosition: Int = 0,
        tPosition: Int = 0,
        isVisible: Bool = true,
        isFlagged: Bool = false,
        isBackground: Bool = false,
        counterClass: Int? = nil,
        counterClassName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.type = type
        self.bounds = bounds
        self.points = points
        self.lineStart = lineStart
        self.lineEnd = lineEnd
        self.strokeWidth = strokeWidth
        self.strokeColorARGB = strokeColorARGB
        self.cPosition = cPosition
        self.zPosition = zPosition
        self.tPosition = tPosition
        self.isVisible = isVisible
        self.isFlagged = isFlagged
        self.isBackground = isBackground
        self.counterClass = counterClass
        self.counterClassName = counterClassName
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        type = try c.decode(ShapeType.self, forKey: .type)
        bounds = try c.decode(CGRect.self, forKey: .bounds)
        points = try c.decodeIfPresent([CGPoint].self, forKey: .points) ?? []
        lineStart = try c.decodeIfPresent(CGPoint.self, forKey: .lineStart)
        lineEnd = try c.decodeIfPresent(CGPoint.self, forKey: .lineEnd)
        strokeWidth = try c.decodeIfPresent(Double.self, forKey: .strokeWidth) ?? 1.5
        strokeColorARGB = try c.decodeIfPresent(UInt32.self, forKey: .strokeColorARGB) ?? 0xFF38BDF8
        cPosition = try c.decodeIfPresent(Int.self, forKey: .cPosition) ?? 0
        zPosition = try c.decodeIfPresent(Int.self, forKey: .zPosition) ?? 0
        tPosition = try c.decodeIfPresent(Int.self, forKey: .tPosition) ?? 0
        isVisible = try c.decodeIfPresent(Bool.self, forKey: .isVisible) ?? true
        isFlagged = try c.decodeIfPresent(Bool.self, forKey: .isFlagged) ?? false
        isBackground = try c.decodeIfPresent(Bool.self, forKey: .isBackground) ?? false
        counterClass = try c.decodeIfPresent(Int.self, forKey: .counterClass)
        counterClassName = try c.decodeIfPresent(String.self, forKey: .counterClassName)
    }

    public static func rectangle(name: String, rect: CGRect, colorARGB: UInt32 = 0xFF34D399) -> ImageJROI {
        ImageJROI(name: name, type: .rect, bounds: rect.standardized, strokeColorARGB: colorARGB)
    }

    public static func oval(name: String, rect: CGRect, colorARGB: UInt32 = 0xFF38BDF8) -> ImageJROI {
        ImageJROI(name: name, type: .oval, bounds: rect.standardized, strokeColorARGB: colorARGB)
    }

    public static func line(name: String, start: CGPoint, end: CGPoint, width: Double = 1.5, colorARGB: UInt32 = 0xFFFACC15) -> ImageJROI {
        let minX = min(start.x, end.x), minY = min(start.y, end.y)
        let maxX = max(start.x, end.x), maxY = max(start.y, end.y)
        return ImageJROI(
            name: name, type: .line,
            bounds: CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY)),
            points: [start, end], lineStart: start, lineEnd: end,
            strokeWidth: width, strokeColorARGB: colorARGB
        )
    }

    public static func polygon(name: String, points: [CGPoint], closed: Bool = true, colorARGB: UInt32 = 0xFFF472B6) -> ImageJROI {
        let bbox = Self.boundingBox(of: points)
        return ImageJROI(name: name, type: closed ? .polygon : .polyline, bounds: bbox, points: points, strokeColorARGB: colorARGB)
    }

    public static func multiPoint(name: String, points: [CGPoint], colorARGB: UInt32 = 0xFFFACC15) -> ImageJROI {
        let bbox = Self.boundingBox(of: points)
        return ImageJROI(name: name, type: .point, bounds: bbox, points: points, strokeColorARGB: colorARGB)
    }

    public static func cellCounter(
        classIndex: Int,
        name: String? = nil,
        points: [CGPoint] = [],
        colorARGB: UInt32? = nil
    ) -> ImageJROI {
        let clampedClass = max(1, min(8, classIndex))
        let trimmedCustom = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let customLabel: String? = (trimmedCustom?.isEmpty == false) ? trimmedCustom : nil
        let resolvedName = customLabel ?? CellCounterClassSummary.defaultClassName(forClass: clampedClass)
        let resolvedColor = colorARGB ?? CellCounterClassSummary.defaultColorARGB(forClass: clampedClass)
        return ImageJROI(
            name: resolvedName,
            type: .point,
            bounds: Self.boundingBox(of: points),
            points: points,
            strokeColorARGB: resolvedColor,
            counterClass: clampedClass,
            counterClassName: customLabel
        )
    }

    /// Aggregates all Multi-Class Cell Counter ROIs (`counterClass != nil`) and optional classified mask cells
    /// (`maskCellClasses`, skipping `excludedCellIDs`) into sorted per-class counts and fractions.
    public static func summarizeCellCounter(
        rois: [ImageJROI],
        maskCellClasses: [UInt32: Int] = [:],
        excludedCellIDs: Set<UInt32> = [],
        customClassNames: [Int: String] = [:]
    ) -> [CellCounterClassSummary] {
        struct ClassBucket {
            var count: Int = 0
            var roiCount: Int = 0
            var explicitName: String? = nil
            var uniformROIName: String? = nil
            var roiNamesMatch: Bool = true
            var colorARGB: UInt32 = 0
        }

        var buckets: [Int: ClassBucket] = [:]
        for roi in rois {
            guard let cls = roi.counterClass else { continue }
            var bucket = buckets[cls] ?? ClassBucket()
            let contribution: Int
            switch roi.type {
            case .point:
                contribution = roi.points.count
            case .noRoi:
                contribution = 0
            default:
                contribution = 1
            }
            bucket.count += contribution
            bucket.roiCount += 1

            if bucket.explicitName == nil,
               let custom = roi.counterClassName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !custom.isEmpty {
                bucket.explicitName = custom
            }
            let trimmedROIName = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if bucket.roiCount == 1 {
                bucket.uniformROIName = trimmedROIName.isEmpty ? nil : trimmedROIName
            } else if bucket.uniformROIName != trimmedROIName {
                bucket.roiNamesMatch = false
            }
            if bucket.colorARGB == 0 && roi.strokeColorARGB != 0 {
                bucket.colorARGB = roi.strokeColorARGB
            }
            buckets[cls] = bucket
        }

        for (cellID, rawCls) in maskCellClasses {
            guard !excludedCellIDs.contains(cellID) else { continue }
            let cls = max(1, min(8, rawCls))
            var bucket = buckets[cls] ?? ClassBucket()
            bucket.count += 1
            buckets[cls] = bucket
        }

        let sortedClasses = buckets.keys.sorted()
        let totalCount = buckets.values.reduce(0) { $0 + $1.count }

        return sortedClasses.map { cls in
            let bucket = buckets[cls]!
            let customOverride: String? = {
                guard let raw = customClassNames[cls]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !raw.isEmpty else { return nil }
                return raw
            }()
            let resolvedName: String
            if let customOverride {
                resolvedName = customOverride
            } else if let explicit = bucket.explicitName {
                resolvedName = explicit
            } else if bucket.roiNamesMatch, let uniform = bucket.uniformROIName {
                resolvedName = uniform
            } else {
                resolvedName = CellCounterClassSummary.defaultClassName(forClass: cls)
            }
            let resolvedColor = bucket.colorARGB != 0
                ? bucket.colorARGB
                : CellCounterClassSummary.defaultColorARGB(forClass: cls)
            let fraction = totalCount > 0 ? Double(bucket.count) / Double(totalCount) : 0.0
            return CellCounterClassSummary(
                classIndex: cls,
                name: resolvedName,
                colorARGB: resolvedColor,
                count: bucket.count,
                fractionOfTotal: fraction
            )
        }
    }

    /// Formats precomputed Multi-Class Cell Counter summaries as tidy TSV (default) or CSV (pass `delimiter: ","`).
    public static func formatCellCounterTSV(summaries: [CellCounterClassSummary], delimiter: String = "\t") -> String {
        CellCounterClassSummary.formatTable(summaries, delimiter: delimiter)
    }

    /// Formats Multi-Class Cell Counter summaries as tidy TSV (default) or CSV (pass `delimiter: ","`).
    public static func formatCellCounterTSV(rois: [ImageJROI], delimiter: String = "\t") -> String {
        formatCellCounterTSV(summaries: summarizeCellCounter(rois: rois), delimiter: delimiter)
    }

    /// Formats precomputed Multi-Class Cell Counter summaries as tidy CSV.
    public static func formatCellCounterCSV(summaries: [CellCounterClassSummary]) -> String {
        formatCellCounterTSV(summaries: summaries, delimiter: ",")
    }

    /// Formats Multi-Class Cell Counter summaries as tidy CSV.
    public static func formatCellCounterCSV(rois: [ImageJROI]) -> String {
        formatCellCounterTSV(rois: rois, delimiter: ",")
    }

    public static func boundingBox(of pts: [CGPoint]) -> CGRect {
        let finite = pts.filter { $0.x.isFinite && $0.y.isFinite }
        guard let first = finite.first else { return .zero }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for p in finite.dropFirst() {
            if p.x < minX { minX = p.x }
            if p.x > maxX { maxX = p.x }
            if p.y < minY { minY = p.y }
            if p.y > maxY { maxY = p.y }
        }
        let spanX = maxX - minX
        let spanY = maxY - minY
        return CGRect(
            x: minX,
            y: minY,
            width: spanX.isFinite ? max(1, spanX) : 1,
            height: spanY.isFinite ? max(1, spanY) : 1
        )
    }

    public var centroid: CGPoint {
        if type == .line, let s = lineStart, let e = lineEnd {
            return CGPoint(x: (s.x + e.x) * 0.5, y: (s.y + e.y) * 0.5)
        }
        if !points.isEmpty {
            let sx = points.reduce(0.0) { $0 + $1.x }
            let sy = points.reduce(0.0) { $0 + $1.y }
            return CGPoint(x: sx / Double(points.count), y: sy / Double(points.count))
        }
        return CGPoint(x: bounds.midX, y: bounds.midY)
    }
}

// MARK: - Multi-Class Cell Counter Summary

public struct CellCounterClassSummary: Identifiable, Equatable, Sendable {
    public var id: Int { classIndex }
    public let classIndex: Int
    public let name: String
    public let colorARGB: UInt32
    public let count: Int
    public let fractionOfTotal: Double

    public var percentOfTotal: Double {
        fractionOfTotal * 100.0
    }

    public init(
        classIndex: Int,
        name: String,
        colorARGB: UInt32,
        count: Int,
        fractionOfTotal: Double
    ) {
        self.classIndex = classIndex
        self.name = name
        self.colorARGB = colorARGB
        self.count = count
        self.fractionOfTotal = fractionOfTotal
    }

    /// High-contrast 8-class palette (1-based classes `1...8`) for Multi-Class Cell Counter overlays.
    public static let defaultPaletteARGB: [UInt32] = [
        0xFF34D399, // Class 1: Emerald
        0xFFF472B6, // Class 2: Rose Pink
        0xFF38BDF8, // Class 3: Sky Cyan
        0xFFFACC15, // Class 4: Gold
        0xFFFB923C, // Class 5: Amber Orange
        0xFFA78BFA, // Class 6: Violet
        0xFF4ADE80, // Class 7: Lime
        0xFFF87171, // Class 8: Coral Red
    ]

    public static func defaultColorARGB(forClass classIndex: Int) -> UInt32 {
        let zeroBased = ((classIndex - 1) % defaultPaletteARGB.count + defaultPaletteARGB.count) % defaultPaletteARGB.count
        return defaultPaletteARGB[zeroBased]
    }

    public static func defaultClassName(forClass classIndex: Int) -> String {
        "Class \(classIndex)"
    }

    public static func resolvedClassName(forClass classIndex: Int, customClassNames: [Int: String] = [:]) -> String {
        let clamped = max(1, min(8, classIndex))
        if let custom = customClassNames[clamped]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return defaultClassName(forClass: clamped)
    }

    public static func summarize(
        rois: [ImageJROI],
        maskCellClasses: [UInt32: Int] = [:],
        excludedCellIDs: Set<UInt32> = [],
        customClassNames: [Int: String] = [:]
    ) -> [CellCounterClassSummary] {
        ImageJROI.summarizeCellCounter(
            rois: rois,
            maskCellClasses: maskCellClasses,
            excludedCellIDs: excludedCellIDs,
            customClassNames: customClassNames
        )
    }

    public static func formatTable(_ summaries: [CellCounterClassSummary], delimiter: String = "\t") -> String {
        func escape(_ value: String) -> String {
            if delimiter == "," {
                if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                    return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return value
            }
            return value
                .replacingOccurrences(of: delimiter, with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }

        let header = ["Class", "Name", "Count", "Fraction", "Percent"]
        var lines: [String] = [header.map(escape).joined(separator: delimiter)]
        lines.reserveCapacity(summaries.count + 1)
        for item in summaries {
            let cols = [
                String(item.classIndex),
                escape(item.name),
                String(item.count),
                item.fractionOfTotal.isFinite ? String(format: "%.4f", item.fractionOfTotal) : "",
                item.percentOfTotal.isFinite ? String(format: "%.2f", item.percentOfTotal) : "",
            ]
            lines.append(cols.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func formatTSV(rois: [ImageJROI], delimiter: String = "\t") -> String {
        ImageJROI.formatCellCounterTSV(rois: rois, delimiter: delimiter)
    }

    public static func formatCSV(rois: [ImageJROI]) -> String {
        ImageJROI.formatCellCounterCSV(rois: rois)
    }
}

public enum ImageJROIError: Error, LocalizedError, Sendable {
    case invalidHeader(String)
    case truncatedData
    case zipError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidHeader(let msg): return "Invalid ImageJ ROI: \(msg)"
        case .truncatedData: return "Truncated ImageJ ROI binary data"
        case .zipError(let msg): return "RoiSet.zip error: \(msg)"
        }
    }
}

// MARK: - Binary .roi (Iout v227) & RoiSet.zip Reader / Writer

public enum ImageJROICodec {
    private static let magic: [UInt8] = [0x49, 0x6F, 0x75, 0x74] // "Iout"
    private static let headerSize = 64
    private static let header2Size = 64
    private static let optSubPixel: UInt16 = 0x0080

    // MARK: Decode Single .roi

    public static func decodeROI(_ data: Data, fallbackName: String = "ROI") throws -> ImageJROI {
        guard data.count >= headerSize else { throw ImageJROIError.truncatedData }
        let bytes = [UInt8](data)
        guard bytes[0] == magic[0], bytes[1] == magic[1], bytes[2] == magic[2], bytes[3] == magic[3] else {
            throw ImageJROIError.invalidHeader("Missing 'Iout' signature")
        }

        func u16(_ off: Int) -> UInt16 {
            guard off + 1 < bytes.count else { return 0 }
            return (UInt16(bytes[off]) << 8) | UInt16(bytes[off + 1])
        }
        func i16(_ off: Int) -> Int16 { Int16(bitPattern: u16(off)) }
        func u32(_ off: Int) -> UInt32 {
            guard off + 3 < bytes.count else { return 0 }
            return (UInt32(bytes[off]) << 24) | (UInt32(bytes[off + 1]) << 16)
                 | (UInt32(bytes[off + 2]) << 8) | UInt32(bytes[off + 3])
        }
        func f32(_ off: Int) -> Float { Float(bitPattern: u32(off)) }

        let typeByte = bytes[6]
        let shape = ImageJROI.ShapeType(rawValue: typeByte) ?? .rect
        let top = Double(i16(8))
        let left = Double(i16(10))
        let bottom = Double(i16(12))
        let right = Double(i16(14))
        let nCoords = Int(u16(16))
        let x1 = f32(18), y1 = f32(22), x2 = f32(26), y2 = f32(30)
        let strokeW = Double(u16(34))
        let strokeCol = u32(40)
        let options = u16(50)
        let subpixel = (options & optSubPixel) != 0
        let hdr2Offset = Int(u32(60))

        var bounds = CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top))
        if subpixel && (shape == .rect || shape == .oval) {
            let sx = Double(x1), sy = Double(y1), sw = Double(x2), sh = Double(y2)
            if sw > 0 && sh > 0 && sx.isFinite && sy.isFinite {
                bounds = CGRect(x: sx, y: sy, width: sw, height: sh)
            }
        }

        var lineStart: CGPoint? = nil
        var lineEnd: CGPoint? = nil
        var points: [CGPoint] = []

        if shape == .line {
            let p1 = CGPoint(x: Double(x1), y: Double(y1))
            let p2 = CGPoint(x: Double(x2), y: Double(y2))
            lineStart = p1
            lineEnd = p2
            points = [p1, p2]
        } else if nCoords > 0 {
            let baseOff = headerSize
            let intCoordsEnd = baseOff + nCoords * 4
            if subpixel && intCoordsEnd + nCoords * 8 <= bytes.count {
                points.reserveCapacity(nCoords)
                for i in 0..<nCoords {
                    let fx = Double(f32(intCoordsEnd + i * 4))
                    let fy = Double(f32(intCoordsEnd + nCoords * 4 + i * 4))
                    points.append(CGPoint(x: fx, y: fy))
                }
            } else if intCoordsEnd <= bytes.count {
                points.reserveCapacity(nCoords)
                for i in 0..<nCoords {
                    let rx = Double(i16(baseOff + i * 2))
                    let ry = Double(i16(baseOff + nCoords * 2 + i * 2))
                    points.append(CGPoint(x: left + rx, y: top + ry))
                }
            }
        }

        var name = fallbackName
        var cPos = 0, zPos = 0, tPos = 0
        if hdr2Offset >= headerSize && hdr2Offset + 24 <= bytes.count {
            cPos = Int(u32(hdr2Offset + 4))
            zPos = Int(u32(hdr2Offset + 8))
            tPos = Int(u32(hdr2Offset + 12))
            let nameOff = Int(u32(hdr2Offset + 16))
            let nameLen = Int(u32(hdr2Offset + 20))
            if nameLen > 0 && nameOff >= headerSize && nameOff + nameLen * 2 <= bytes.count {
                var units: [UInt16] = []
                units.reserveCapacity(nameLen)
                for i in 0..<nameLen { units.append(u16(nameOff + i * 2)) }
                let decoded = String(decoding: units, as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if !decoded.isEmpty { name = decoded }
            }
        }

        return ImageJROI(
            name: name,
            type: shape,
            bounds: bounds,
            points: points,
            lineStart: lineStart,
            lineEnd: lineEnd,
            strokeWidth: strokeW > 0 ? strokeW : 1.5,
            strokeColorARGB: strokeCol != 0 ? strokeCol : 0xFF38BDF8,
            cPosition: cPos,
            zPosition: zPos,
            tPosition: tPos
        )
    }

    // MARK: Encode Single .roi

    private static func safeInt(_ value: Double, fallback: Int = 0) -> Int {
        guard value.isFinite else { return fallback }
        let clamped = min(max(value, Double(Int32.min)), Double(Int32.max))
        return Int(clamped)
    }

    private static func safeFloat(_ value: Double, fallback: Float = 0) -> Float {
        guard value.isFinite else { return fallback }
        let clamped = min(max(value, -Double(Float.greatestFiniteMagnitude)), Double(Float.greatestFiniteMagnitude))
        return Float(clamped)
    }

    public static func encodeROI(_ roi: ImageJROI) -> Data {
        @inline(__always)
        func isFinitePoint(_ p: CGPoint) -> Bool {
            p.x.isFinite && p.y.isFinite
        }

        var finitePoints = roi.points.filter(isFinitePoint)
        if roi.type == .point && finitePoints.isEmpty {
            let c = roi.centroid
            if isFinitePoint(c) {
                finitePoints = [c]
            }
        }

        let bboxMinX: Double
        let bboxMinY: Double
        let bboxMaxX: Double
        let bboxMaxY: Double
        if !finitePoints.isEmpty {
            let bbox = ImageJROI.boundingBox(of: finitePoints)
            bboxMinX = Double(bbox.minX)
            bboxMinY = Double(bbox.minY)
            bboxMaxX = Double(bbox.maxX)
            bboxMaxY = Double(bbox.maxY)
        } else {
            let rawRect = roi.bounds.isNull || roi.bounds.isInfinite ? .zero : roi.bounds.standardized
            let x0 = Double(rawRect.origin.x)
            let y0 = Double(rawRect.origin.y)
            let w = Double(rawRect.size.width)
            let h = Double(rawRect.size.height)
            bboxMinX = x0.isFinite ? x0 : 0.0
            bboxMinY = y0.isFinite ? y0 : 0.0
            let rawMaxX = (x0.isFinite && w.isFinite) ? (x0 + max(0.0, w)) : bboxMinX
            let rawMaxY = (y0.isFinite && h.isFinite) ? (y0 + max(0.0, h)) : bboxMinY
            bboxMaxX = rawMaxX.isFinite ? rawMaxX : bboxMinX
            bboxMaxY = rawMaxY.isFinite ? rawMaxY : bboxMinY
        }

        let left = Int16(clamping: safeInt(floor(bboxMinX)))
        let top = Int16(clamping: safeInt(floor(bboxMinY)))
        let right = Int16(clamping: safeInt(ceil(bboxMaxX)))
        let bottom = Int16(clamping: safeInt(ceil(bboxMaxY)))
        let usePoints = (roi.type != .rect && roi.type != .oval && roi.type != .line && !finitePoints.isEmpty)
        let nCoords = usePoints ? min(finitePoints.count, 65535) : 0
        let subpixel = true

        let coordsBytes = nCoords * 4 + (subpixel ? nCoords * 8 : 0)
        let hdr2Offset = headerSize + coordsBytes
        let nameUTF16 = Array(roi.name.utf16)
        let nameOffset = hdr2Offset + header2Size
        let totalSize = nameOffset + nameUTF16.count * 2

        var buf = [UInt8](repeating: 0, count: totalSize)
        func putU16(_ off: Int, _ v: UInt16) {
            buf[off] = UInt8((v >> 8) & 0xFF)
            buf[off + 1] = UInt8(v & 0xFF)
        }
        func putI16(_ off: Int, _ v: Int16) { putU16(off, UInt16(bitPattern: v)) }
        func putU32(_ off: Int, _ v: UInt32) {
            buf[off] = UInt8((v >> 24) & 0xFF)
            buf[off + 1] = UInt8((v >> 16) & 0xFF)
            buf[off + 2] = UInt8((v >> 8) & 0xFF)
            buf[off + 3] = UInt8(v & 0xFF)
        }
        func putF32(_ off: Int, _ v: Float) { putU32(off, v.bitPattern) }

        // Header 1 (64 bytes)
        buf[0] = magic[0]; buf[1] = magic[1]; buf[2] = magic[2]; buf[3] = magic[3]
        putU16(4, 227) // ImageJ ROI version 227
        buf[6] = roi.type.rawValue
        putI16(8, top)
        putI16(10, left)
        putI16(12, bottom)
        putI16(14, right)
        putU16(16, UInt16(nCoords))

        if roi.type == .line {
            let s = roi.lineStart.flatMap { isFinitePoint($0) ? $0 : nil }
                ?? finitePoints.first
                ?? CGPoint(x: bboxMinX, y: bboxMinY)
            let e = roi.lineEnd.flatMap { isFinitePoint($0) ? $0 : nil }
                ?? finitePoints.last
                ?? CGPoint(x: bboxMaxX, y: bboxMaxY)
            putF32(18, safeFloat(Double(s.x))); putF32(22, safeFloat(Double(s.y)))
            putF32(26, safeFloat(Double(e.x))); putF32(30, safeFloat(Double(e.y)))
        } else if roi.type == .rect || roi.type == .oval {
            putF32(18, safeFloat(bboxMinX)); putF32(22, safeFloat(bboxMinY))
            putF32(26, safeFloat(max(0.0, bboxMaxX - bboxMinX))); putF32(30, safeFloat(max(0.0, bboxMaxY - bboxMinY)))
        }
        let safeStroke = roi.strokeWidth.isFinite ? max(0.0, roi.strokeWidth) : 0.0
        putU16(34, UInt16(clamping: safeInt(safeStroke.rounded())))
        putU32(40, roi.strokeColorARGB)
        putU16(50, optSubPixel)
        putU32(60, UInt32(hdr2Offset))

        // Coordinates (int16 relative + float32 subpixel absolute)
        if usePoints {
            let base = headerSize
            let subOff = base + nCoords * 4
            for i in 0..<nCoords {
                let pt = finitePoints[i]
                putI16(base + i * 2, Int16(clamping: safeInt(Double(pt.x).rounded()) - Int(left)))
                putI16(base + nCoords * 2 + i * 2, Int16(clamping: safeInt(Double(pt.y).rounded()) - Int(top)))
                putF32(subOff + i * 4, safeFloat(Double(pt.x)))
                putF32(subOff + nCoords * 4 + i * 4, safeFloat(Double(pt.y)))
            }
        }

        // Header 2 (64 bytes)
        putU32(hdr2Offset + 4, UInt32(clamping: max(0, roi.cPosition)))
        putU32(hdr2Offset + 8, UInt32(clamping: max(0, roi.zPosition)))
        putU32(hdr2Offset + 12, UInt32(clamping: max(0, roi.tPosition)))
        if !nameUTF16.isEmpty {
            putU32(hdr2Offset + 16, UInt32(nameOffset))
            putU32(hdr2Offset + 20, UInt32(nameUTF16.count))
            for (i, unit) in nameUTF16.enumerated() {
                putU16(nameOffset + i * 2, unit)
            }
        }
        return Data(buf)
    }

    // MARK: Load / Save .roi or RoiSet.zip (Pure Swift ZIP Archive Support)

    public static func load(from url: URL) throws -> [ImageJROI] {
        let ext = url.pathExtension.lowercased()
        let data = try Data(contentsOf: url)
        if ext == "roi" {
            let stem = url.deletingPathExtension().lastPathComponent
            return [try decodeROI(data, fallbackName: stem)]
        }
        if ext == "zip" {
            return try decodeROIZip(data)
        }
        // Sniff magic bytes (`Iout` vs `PK\x03\x04`)
        if data.count >= 4 {
            let b = [UInt8](data.prefix(4))
            if b == magic {
                return [try decodeROI(data, fallbackName: url.deletingPathExtension().lastPathComponent)]
            }
            if b[0] == 0x50 && b[1] == 0x4B {
                return try decodeROIZip(data)
            }
        }
        throw ImageJROIError.invalidHeader("Unsupported ROI file extension: .\(ext)")
    }

    public static func save(_ rois: [ImageJROI], to url: URL) throws {
        let ext = url.pathExtension.lowercased()
        if ext == "roi", let first = rois.first {
            try encodeROI(first).write(to: url, options: .atomic)
            return
        }
        let zipData = try encodeROIZip(rois)
        try zipData.write(to: url, options: .atomic)
    }

    /// Decodes a standard Fiji `RoiSet.zip` archive (STORE method 0 and DEFLATE method 8).
    public static func decodeROIZip(_ data: Data) throws -> [ImageJROI] {
        let bytes = [UInt8](data)
        let n = bytes.count
        func le16(_ off: Int) -> UInt16 {
            guard off + 1 < n else { return 0 }
            return UInt16(bytes[off]) | (UInt16(bytes[off + 1]) << 8)
        }
        func le32(_ off: Int) -> UInt32 {
            guard off + 3 < n else { return 0 }
            return UInt32(bytes[off]) | (UInt32(bytes[off + 1]) << 8)
                 | (UInt32(bytes[off + 2]) << 16) | (UInt32(bytes[off + 3]) << 24)
        }

        // Locate End of Central Directory (EOCD: 0x06054b50)
        var eocd = -1
        let minPos = max(0, n - 65557)
        if n >= 22 {
            for pos in stride(from: n - 22, through: minPos, by: -1) {
                if bytes[pos] == 0x50 && bytes[pos + 1] == 0x4B && bytes[pos + 2] == 0x05 && bytes[pos + 3] == 0x06 {
                    eocd = pos
                    break
                }
            }
        }
        guard eocd >= 0 else { throw ImageJROIError.zipError("Missing ZIP End-of-Central-Directory signature") }
        let maxSingleEntryBytes = 64 * 1024 * 1024
        let maxTotalDecodedBytes = 256 * 1024 * 1024
        var totalDecodedBytes = 0

        let entryCount = Int(le16(eocd + 10))
        var cdOff = Int(le32(eocd + 16))
        var out: [ImageJROI] = []
        out.reserveCapacity(min(entryCount, 4096))

        for _ in 0..<entryCount {
            guard cdOff + 46 <= n, le32(cdOff) == 0x02014B50 else { break }
            let method = le16(cdOff + 10)
            let compSize = Int(le32(cdOff + 20))
            let uncompSize = Int(le32(cdOff + 24))
            let nameLen = Int(le16(cdOff + 28))
            let extraLen = Int(le16(cdOff + 30))
            let commentLen = Int(le16(cdOff + 32))
            let localOff = Int(le32(cdOff + 42))
            let nameStart = cdOff + 46
            let entryName = String(bytes: bytes[nameStart..<min(n, nameStart + nameLen)], encoding: .utf8) ?? "ROI"
            cdOff = nameStart + nameLen + extraLen + commentLen

            guard entryName.lowercased().hasSuffix(".roi"),
                  !entryName.hasPrefix("__MACOSX/"),
                  localOff >= 0,
                  localOff <= n - 30,
                  le32(localOff) == 0x04034B50 else { continue }

            let lNameLen = Int(le16(localOff + 26))
            let lExtraLen = Int(le16(localOff + 28))
            let payloadStart = localOff + 30 + lNameLen + lExtraLen
            guard payloadStart <= n, compSize >= 0, compSize <= n - payloadStart else { continue }
            let payloadEnd = payloadStart + compSize

            let rawEntry: Data
            if method == 0 {
                guard compSize <= maxSingleEntryBytes else {
                    throw ImageJROIError.zipError("ROI ZIP entry '\(entryName)' exceeds 64 MB maximum uncompressed size.")
                }
                guard totalDecodedBytes <= maxTotalDecodedBytes - compSize else {
                    throw ImageJROIError.zipError("ROI ZIP archive exceeds 256 MB maximum cumulative uncompressed size.")
                }
                totalDecodedBytes += compSize
                rawEntry = Data(bytes[payloadStart..<payloadEnd])
            } else if method == 8 {
                guard uncompSize >= 0, uncompSize <= maxSingleEntryBytes else {
                    throw ImageJROIError.zipError("ROI ZIP entry '\(entryName)' declares uncompressed size exceeding 64 MB limit.")
                }
                let dstCap = max(uncompSize, 64)
                guard dstCap <= maxSingleEntryBytes else {
                    throw ImageJROIError.zipError("ROI ZIP entry '\(entryName)' exceeds 64 MB maximum uncompressed size.")
                }
                guard totalDecodedBytes <= maxTotalDecodedBytes - dstCap else {
                    throw ImageJROIError.zipError("ROI ZIP archive exceeds 256 MB maximum cumulative uncompressed size.")
                }
                var dst = [UInt8](repeating: 0, count: dstCap)
                let decodedCount = bytes[payloadStart..<payloadEnd].withUnsafeBytes { srcRaw -> Int in
                    guard let sPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                    return compression_decode_buffer(&dst, dstCap, sPtr, compSize, nil, COMPRESSION_ZLIB)
                }
                guard decodedCount > 0 else { continue }
                guard decodedCount <= maxSingleEntryBytes, totalDecodedBytes <= maxTotalDecodedBytes - decodedCount else {
                    throw ImageJROIError.zipError("ROI ZIP archive exceeds 256 MB maximum cumulative uncompressed size.")
                }
                totalDecodedBytes += decodedCount
                rawEntry = Data(dst.prefix(decodedCount))
            } else {
                continue
            }
            let stem = URL(fileURLWithPath: entryName).deletingPathExtension().lastPathComponent
            if let roi = try? decodeROI(rawEntry, fallbackName: stem) {
                out.append(roi)
            }
        }
        return out
    }

    /// Encodes a standard Fiji-compatible `RoiSet.zip` archive (uncompressed STORE entries with valid CRC-32).
    public static func encodeROIZip(_ rois: [ImageJROI]) throws -> Data {
        guard rois.count <= Int(UInt16.max) else {
            throw ImageJROIError.zipError("RoiSet.zip supports at most \(UInt16.max) ROIs (got \(rois.count)).")
        }
        var archive = Data()
        var centralDir = Data()
        var usedNames = Set<String>()

        func appendLE16(_ d: inout Data, _ v: UInt16) {
            d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF))
        }
        func appendLE32(_ d: inout Data, _ v: UInt32) {
            d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF))
            d.append(UInt8((v >> 16) & 0xFF)); d.append(UInt8((v >> 24) & 0xFF))
        }

        for (idx, roi) in rois.enumerated() {
            var base = roi.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty { base = String(format: "ROI_%04d", idx + 1) }
            base = base.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
            var entryName = base.lowercased().hasSuffix(".roi") ? base : "\(base).roi"
            var suffix = 2
            while !usedNames.insert(entryName.lowercased()).inserted {
                entryName = "\(base)_\(suffix).roi"
                suffix += 1
            }

            let payload = encodeROI(roi)
            let nameBytes = Array(entryName.utf8)
            guard nameBytes.count <= Int(UInt16.max) else {
                throw ImageJROIError.zipError("ROI entry name exceeds ZIP \(UInt16.max)-byte limit (\(nameBytes.count) bytes).")
            }
            guard payload.count <= Int(UInt32.max) else {
                throw ImageJROIError.zipError("Encoded ROI payload exceeds ZIP32 4 GB entry limit.")
            }
            guard archive.count <= Int(UInt32.max) else {
                throw ImageJROIError.zipError("RoiSet.zip archive exceeds ZIP32 4 GB offset limit.")
            }
            let crc = crc32(payload)
            let localOffset = UInt32(archive.count)

            // Local file header (30 bytes + filename)
            appendLE32(&archive, 0x04034B50)
            appendLE16(&archive, 20) // version needed
            appendLE16(&archive, 0)  // flags
            appendLE16(&archive, 0)  // STORE
            appendLE16(&archive, 0); appendLE16(&archive, 0) // mod time/date
            appendLE32(&archive, crc)
            appendLE32(&archive, UInt32(payload.count))
            appendLE32(&archive, UInt32(payload.count))
            appendLE16(&archive, UInt16(nameBytes.count))
            appendLE16(&archive, 0)
            archive.append(contentsOf: nameBytes)
            archive.append(payload)

            // Central directory entry (46 bytes + filename)
            appendLE32(&centralDir, 0x02014B50)
            appendLE16(&centralDir, 20)
            appendLE16(&centralDir, 20)
            appendLE16(&centralDir, 0)
            appendLE16(&centralDir, 0) // STORE
            appendLE16(&centralDir, 0); appendLE16(&centralDir, 0)
            appendLE32(&centralDir, crc)
            appendLE32(&centralDir, UInt32(payload.count))
            appendLE32(&centralDir, UInt32(payload.count))
            appendLE16(&centralDir, UInt16(nameBytes.count))
            appendLE16(&centralDir, 0); appendLE16(&centralDir, 0)
            appendLE16(&centralDir, 0); appendLE16(&centralDir, 0)
            appendLE32(&centralDir, 0)
            appendLE32(&centralDir, localOffset)
            centralDir.append(contentsOf: nameBytes)
        }

        guard archive.count <= Int(UInt32.max), centralDir.count <= Int(UInt32.max) else {
            throw ImageJROIError.zipError("RoiSet.zip central directory exceeds ZIP32 4 GB limit.")
        }
        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDir.count)
        archive.append(centralDir)

        // End of Central Directory (22 bytes)
        appendLE32(&archive, 0x06054B50)
        appendLE16(&archive, 0); appendLE16(&archive, 0)
        appendLE16(&archive, UInt16(rois.count))
        appendLE16(&archive, UInt16(rois.count))
        appendLE32(&archive, cdSize)
        appendLE32(&archive, cdOffset)
        appendLE16(&archive, 0)
        return archive
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return ~crc
    }
}
