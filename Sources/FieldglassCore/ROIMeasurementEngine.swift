import CoreGraphics
import Foundation

// MARK: - Multi-Channel ROI Measurement Engine (Fiji / ImageJ Measure Parity)

public struct ChannelROIMeasurement: Identifiable, Sendable, Equatable {
    public var id: String { "\(isPartner ? "P" : "C")\(channelIndex)" }
    public let channelIndex: Int
    public let channelLabel: String
    public let isPartner: Bool
    public let pixelCount: Int
    public let mean: Double
    public let stdDev: Double
    public let median: Double
    public let minValue: UInt16
    public let maxValue: UInt16
    /// Integrated Density: `Area_um2 * Mean` (or `Area_px * Mean` when uncalibrated), matching ImageJ `IntDen`.
    public let intDen: Double
    /// Raw Integrated Density: exact sum of all raw uint16 pixel counts inside the ROI, matching ImageJ `RawIntDen`.
    public let rawIntDen: Double
    /// Passing spot detections falling inside this ROI and belonging specifically to this channel (`nil` when no spots loaded).
    public let spotCount: Int?

    public init(
        channelIndex: Int,
        channelLabel: String,
        isPartner: Bool = false,
        pixelCount: Int,
        mean: Double,
        stdDev: Double,
        median: Double,
        minValue: UInt16,
        maxValue: UInt16,
        intDen: Double,
        rawIntDen: Double,
        spotCount: Int? = nil
    ) {
        self.channelIndex = channelIndex
        self.channelLabel = channelLabel
        self.isPartner = isPartner
        self.pixelCount = pixelCount
        self.mean = mean
        self.stdDev = stdDev
        self.median = median
        self.minValue = minValue
        self.maxValue = maxValue
        self.intDen = intDen
        self.rawIntDen = rawIntDen
        self.spotCount = spotCount
    }
}

public struct ROIMeasurementResult: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let roiID: UUID
    public let roiName: String
    public let roiType: ImageJROI.ShapeType
    public let pixelCount: Int
    /// Physical area in µm² (`nil` when image is uncalibrated or ROI is not a closed area).
    public let areaUm2: Double?
    /// Perimeter (or line length for Line ROIs) in pixels.
    public let perimeterPx: Double
    /// Perimeter (or line length) in µm (`nil` when uncalibrated).
    public let perimeterUm: Double?
    public let centroidX: Double
    public let centroidY: Double
    /// Unique non-zero segmented cell IDs overlapping this ROI (when a Cellpose or spatial mask is loaded).
    public let cellCount: Int?
    /// Passing Spotiflow spot detections falling inside this ROI (when Spotiflow is loaded).
    public let spotCount: Int?
    public let channels: [ChannelROIMeasurement]
    /// Non-destructive QC flag mirrored from the source `ImageJROI.isFlagged`.
    public let isFlagged: Bool

    public init(
        id: UUID = UUID(),
        roiID: UUID,
        roiName: String,
        roiType: ImageJROI.ShapeType,
        pixelCount: Int,
        areaUm2: Double?,
        perimeterPx: Double,
        perimeterUm: Double?,
        centroidX: Double,
        centroidY: Double,
        cellCount: Int? = nil,
        spotCount: Int? = nil,
        channels: [ChannelROIMeasurement],
        isFlagged: Bool = false
    ) {
        self.id = id
        self.roiID = roiID
        self.roiName = roiName
        self.roiType = roiType
        self.pixelCount = pixelCount
        self.areaUm2 = areaUm2
        self.perimeterPx = perimeterPx
        self.perimeterUm = perimeterUm
        self.centroidX = centroidX
        self.centroidY = centroidY
        self.cellCount = cellCount
        self.spotCount = spotCount
        self.channels = channels
        self.isFlagged = isFlagged
    }
}

public enum ROIMeasurementEngine {

    /// Rasterizes any `ImageJROI` into flat row-major pixel indices `(y * width + x)` inside `[0..<width, 0..<height]`.
    public static func samplePixelIndices(for roi: ImageJROI, width: Int, height: Int) -> [Int] {
        guard width > 0, height > 0 else { return [] }
        switch roi.type {
        case .rect:
            let x0 = max(0, min(width, Int(floor(roi.bounds.minX))))
            let y0 = max(0, min(height, Int(floor(roi.bounds.minY))))
            let x1 = max(x0, min(width, Int(ceil(roi.bounds.maxX))))
            let y1 = max(y0, min(height, Int(ceil(roi.bounds.maxY))))
            var indices: [Int] = []
            indices.reserveCapacity(max(0, (x1 - x0) * (y1 - y0)))
            for y in y0..<y1 {
                let row = y * width
                for x in x0..<x1 { indices.append(row + x) }
            }
            return indices

        case .oval:
            let cx = roi.bounds.midX
            let cy = roi.bounds.midY
            let rx = max(0.5, roi.bounds.width * 0.5)
            let ry = max(0.5, roi.bounds.height * 0.5)
            let invRx2 = 1.0 / (rx * rx)
            let invRy2 = 1.0 / (ry * ry)
            let x0 = max(0, min(width, Int(floor(roi.bounds.minX))))
            let y0 = max(0, min(height, Int(floor(roi.bounds.minY))))
            let x1 = max(x0, min(width, Int(ceil(roi.bounds.maxX))))
            let y1 = max(y0, min(height, Int(ceil(roi.bounds.maxY))))
            var indices: [Int] = []
            indices.reserveCapacity(max(0, (x1 - x0) * (y1 - y0)))
            for y in y0..<y1 {
                let dy = (Double(y) + 0.5) - cy
                let dy2 = dy * dy * invRy2
                if dy2 > 1.0 { continue }
                let row = y * width
                for x in x0..<x1 {
                    let dx = (Double(x) + 0.5) - cx
                    if dx * dx * invRx2 + dy2 <= 1.0 {
                        indices.append(row + x)
                    }
                }
            }
            return indices

        case .polygon, .freehand, .traced:
            let pts = roi.points
            guard pts.count >= 3 else {
                return samplePixelIndices(for: ImageJROI.rectangle(name: roi.name, rect: roi.bounds), width: width, height: height)
            }
            let bb = ImageJROI.boundingBox(of: pts)
            let y0 = max(0, min(height - 1, Int(floor(bb.minY))))
            let y1 = max(y0, min(height - 1, Int(ceil(bb.maxY))))
            var indices: [Int] = []
            var intersections: [Double] = []
            intersections.reserveCapacity(pts.count)
            let n = pts.count
            for y in y0...y1 {
                let py = Double(y) + 0.5
                intersections.removeAll(keepingCapacity: true)
                var j = n - 1
                for i in 0..<n {
                    let yi = Double(pts[i].y), yj = Double(pts[j].y)
                    if (yi > py) != (yj > py) {
                        let xi = Double(pts[i].x), xj = Double(pts[j].x)
                        let xInt = xi + (py - yi) * (xj - xi) / (yj - yi)
                        intersections.append(xInt)
                    }
                    j = i
                }
                if intersections.count < 2 { continue }
                intersections.sort()
                let row = y * width
                var k = 0
                while k + 1 < intersections.count {
                    let sx0 = max(0, Int(ceil(intersections[k] - 0.5)))
                    let sx1 = min(width - 1, Int(floor(intersections[k + 1] - 0.5)))
                    if sx0 <= sx1 {
                        for x in sx0...sx1 { indices.append(row + x) }
                    }
                    k += 2
                }
            }
            return indices

        case .line:
            let a = roi.lineStart ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY)
            let b = roi.lineEnd ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY)
            return samplePolyline([a, b], width: width, height: height)

        case .polyline, .freeline, .angle:
            return samplePolyline(roi.points, width: width, height: height)

        case .point:
            var seen = Set<Int>()
            var out: [Int] = []
            let pts = roi.points.isEmpty ? [CGPoint(x: roi.bounds.midX, y: roi.bounds.midY)] : roi.points
            for p in pts {
                let x = Int(floor(p.x))
                let y = Int(floor(p.y))
                guard x >= 0, x < width, y >= 0, y < height else { continue }
                let idx = y * width + x
                if seen.insert(idx).inserted { out.append(idx) }
            }
            return out

        case .noRoi:
            return []
        }
    }

    private static func samplePolyline(_ pts: [CGPoint], width: Int, height: Int) -> [Int] {
        guard pts.count >= 2 else { return [] }
        var seen = Set<Int>()
        var out: [Int] = []
        for i in 0..<(pts.count - 1) {
            let a = pts[i], b = pts[i + 1]
            let dist = hypot(Double(b.x - a.x), Double(b.y - a.y))
            let steps = max(1, Int(ceil(dist)))
            for s in 0...steps {
                let t = Double(s) / Double(steps)
                let x = Int(floor(Double(a.x) + (Double(b.x) - Double(a.x)) * t))
                let y = Int(floor(Double(a.y) + (Double(b.y) - Double(a.y)) * t))
                guard x >= 0, x < width, y >= 0, y < height else { continue }
                let idx = y * width + x
                if seen.insert(idx).inserted { out.append(idx) }
            }
        }
        return out
    }

    public static func perimeterPixels(for roi: ImageJROI) -> Double {
        perimeter(for: roi, scaleX: 1.0, scaleY: 1.0)
    }

    public static func perimeterMicrons(for roi: ImageJROI, pixelSizeXUm: Double, pixelSizeYUm: Double) -> Double {
        perimeter(for: roi, scaleX: pixelSizeXUm, scaleY: pixelSizeYUm)
    }

    private static func perimeter(for roi: ImageJROI, scaleX: Double, scaleY: Double) -> Double {
        switch roi.type {
        case .rect:
            return 2.0 * (Double(roi.bounds.width) * scaleX + Double(roi.bounds.height) * scaleY)
        case .oval:
            // Ramanujan ellipse circumference approximation on scaled semi-axes (rx * scaleX, ry * scaleY)
            let a = Double(roi.bounds.width) * 0.5 * scaleX
            let b = Double(roi.bounds.height) * 0.5 * scaleY
            guard a + b > 0 else { return 0 }
            let h = pow(a - b, 2) / pow(a + b, 2)
            return Double.pi * (a + b) * (1.0 + (3.0 * h) / (10.0 + sqrt(max(0, 4.0 - 3.0 * h))))
        case .polygon, .freehand, .traced:
            let pts = roi.points
            guard pts.count >= 2 else { return 0 }
            var total = 0.0
            for i in 0..<pts.count {
                let next = pts[(i + 1) % pts.count]
                total += hypot(Double(next.x - pts[i].x) * scaleX, Double(next.y - pts[i].y) * scaleY)
            }
            return total
        case .line:
            let a = roi.lineStart ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY)
            let b = roi.lineEnd ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY)
            return hypot(Double(b.x - a.x) * scaleX, Double(b.y - a.y) * scaleY)
        case .polyline, .freeline, .angle:
            let pts = roi.points
            guard pts.count >= 2 else { return 0 }
            var total = 0.0
            for i in 0..<(pts.count - 1) {
                total += hypot(Double(pts[i + 1].x - pts[i].x) * scaleX, Double(pts[i + 1].y - pts[i].y) * scaleY)
            }
            return total
        case .point, .noRoi:
            return 0
        }
    }

    /// Returns true if continuous image coordinate `(x, y)` lies inside `roi`.
    public static func contains(point: CGPoint, in roi: ImageJROI) -> Bool {
        switch roi.type {
        case .rect:
            return roi.bounds.contains(point)
        case .oval:
            let rx = max(0.5, roi.bounds.width * 0.5)
            let ry = max(0.5, roi.bounds.height * 0.5)
            let dx = (point.x - roi.bounds.midX) / rx
            let dy = (point.y - roi.bounds.midY) / ry
            return dx * dx + dy * dy <= 1.0
        case .polygon, .freehand, .traced:
            guard roi.bounds.contains(point), roi.points.count >= 3 else { return false }
            var inside = false
            let pts = roi.points
            var j = pts.count - 1
            for i in 0..<pts.count {
                let yi = pts[i].y, yj = pts[j].y
                if (yi > point.y) != (yj > point.y) {
                    let xInt = pts[i].x + (point.y - yi) * (pts[j].x - pts[i].x) / (yj - yi)
                    if point.x < xInt { inside.toggle() }
                }
                j = i
            }
            return inside
        default:
            return roi.bounds.insetBy(dx: -2, dy: -2).contains(point)
        }
    }

    /// Measures exact raw 16-bit statistics for `rois` across every channel of `bundle` (and optional registered `partner`),
    /// plus optional segmented mask cell counts and Spotiflow spot counts inside each ROI.
    public static func measure(
        rois: [ImageJROI],
        in bundle: ChannelBundle,
        partner: ChannelBundle? = nil,
        showRaw: Bool = false,
        maskPlane: TIFFPlane? = nil,
        mask32: MaskPlane? = nil,
        spots: [SpotiflowSpot]? = nil
    ) -> [ROIMeasurementResult] {
        let pxX = bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil
        let rawPxY = bundle.hasValidCalibration ? (bundle.effectivePhysicalSizeYUm ?? pxX) : nil
        let pxY = (rawPxY != nil && rawPxY!.isFinite && rawPxY! > 0) ? rawPxY : pxX
        let pxAreaUm2: Double? = (pxX != nil && pxY != nil) ? (pxX! * pxY!) : nil
        let effectiveMask16: TIFFPlane? = maskPlane ?? (bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane)

        let hasValidPartner: Bool = {
            guard let partner else { return false }
            return partner.width == bundle.width && partner.height == bundle.height
        }()
        let hasPartnerTaggedSpots: Bool = spots?.contains(where: {
            $0.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("partner:")
        }) ?? false
        let primaryChannelCount = bundle.channels.count

        return rois.map { roi in
            let indices = samplePixelIndices(for: roi, width: bundle.width, height: bundle.height)
            let count = indices.count
            var sumX = 0.0, sumY = 0.0
            for idx in indices {
                sumX += Double(idx % bundle.width) + 0.5
                sumY += Double(idx / bundle.width) + 0.5
            }
            let cx = count > 0 ? sumX / Double(count) : Double(roi.bounds.midX)
            let cy = count > 0 ? sumY / Double(count) : Double(roi.bounds.midY)
            let areaUm2: Double? = roi.type.isClosedArea ? pxAreaUm2.map { Double(count) * $0 } : nil
            let perimPx = perimeterPixels(for: roi)
            let perimUm: Double? = (pxX != nil && pxY != nil)
                ? perimeterMicrons(for: roi, pixelSizeXUm: pxX!, pixelSizeYUm: pxY!)
                : nil
            let areaForIntDen = areaUm2 ?? Double(count)

            var cellCount: Int? = nil
            if let m32 = mask32, m32.width == bundle.width, m32.height == bundle.height {
                var seen = Set<UInt32>()
                m32.labels.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    let total = buf.count
                    for idx in indices where idx >= 0 && idx < total {
                        let lbl = base[idx]
                        if lbl > 0 { seen.insert(lbl) }
                    }
                }
                cellCount = seen.count
            } else if let m16 = effectiveMask16, m16.width == bundle.width, m16.height == bundle.height {
                var seen = Set<UInt16>()
                m16.pixels.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    let total = buf.count
                    for idx in indices where idx >= 0 && idx < total {
                        let lbl = base[idx]
                        if lbl > 0 { seen.insert(lbl) }
                    }
                }
                cellCount = seen.count
            }

            let roiSpots: [SpotiflowSpot]? = spots.map { list in
                var matched: [SpotiflowSpot] = []
                let bb = roi.bounds.insetBy(dx: -2, dy: -2)
                for s in list {
                    let pt = CGPoint(x: s.xPx, y: s.yPx)
                    if bb.contains(pt), contains(point: pt, in: roi) {
                        matched.append(s)
                    }
                }
                return matched
            }
            let spotCount: Int? = roiSpots?.count

            var chResults: [ChannelROIMeasurement] = []
            for ch in bundle.channels {
                let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
                let chSpotCount: Int? = roiSpots.map { inside in
                    inside.reduce(into: 0) { acc, s in
                        if hasValidPartner && s.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("partner:") {
                            return
                        }
                        if SpotiflowSpot.spot(
                            s,
                            matchesChannelIndex: ch.index,
                            label: ch.label,
                            wavelengthNm: ch.wavelengthNm,
                            totalChannelCount: primaryChannelCount
                        ) {
                            acc += 1
                        }
                    }
                }
                chResults.append(measurePlane(
                    plane.pixels, indices: indices,
                    channelIndex: ch.index, label: ch.label, isPartner: false,
                    areaForIntDen: areaForIntDen,
                    spotCount: chSpotCount
                ))
            }
            if hasValidPartner, let partner {
                let partnerChannelCount = partner.channels.count
                for ch in partner.channels {
                    let partnerSpotCount: Int?
                    if hasPartnerTaggedSpots, let inside = roiSpots {
                        let matched = inside.reduce(into: 0) { acc, s in
                            let isPartnerSpot = s.channelLabel
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                                .lowercased()
                                .hasPrefix("partner:")
                            guard isPartnerSpot else { return }
                            if SpotiflowSpot.spot(
                                s,
                                matchesChannelIndex: ch.index,
                                label: ch.label,
                                wavelengthNm: ch.wavelengthNm,
                                totalChannelCount: partnerChannelCount
                            ) {
                                acc += 1
                            }
                        }
                        partnerSpotCount = matched
                    } else {
                        partnerSpotCount = nil
                    }
                    chResults.append(measurePlane(
                        ch.plane.pixels, indices: indices,
                        channelIndex: ch.index, label: "Partner: \(ch.label)", isPartner: true,
                        areaForIntDen: areaForIntDen,
                        spotCount: partnerSpotCount
                    ))
                }
            }
            return ROIMeasurementResult(
                roiID: roi.id, roiName: roi.name, roiType: roi.type,
                pixelCount: count, areaUm2: areaUm2,
                perimeterPx: perimPx, perimeterUm: perimUm,
                centroidX: cx, centroidY: cy,
                cellCount: cellCount, spotCount: spotCount,
                channels: chResults,
                isFlagged: roi.isFlagged
            )
        }
    }

    private static func measurePlane(
        _ pixels: [UInt16],
        indices: [Int],
        channelIndex: Int,
        label: String,
        isPartner: Bool,
        areaForIntDen: Double,
        spotCount: Int? = nil
    ) -> ChannelROIMeasurement {
        let n = indices.count
        guard n > 0 else {
            return ChannelROIMeasurement(
                channelIndex: channelIndex, channelLabel: label, isPartner: isPartner,
                pixelCount: 0, mean: 0, stdDev: 0, median: 0,
                minValue: 0, maxValue: 0, intDen: 0, rawIntDen: 0,
                spotCount: spotCount
            )
        }
        let actualN: Int
        var sum = 0.0
        var lo: UInt16 = .max
        var hi: UInt16 = 0
        let mean: Double
        let variance: Double
        let median: Double

        if n > 4_096 {
            // Fast single-pass O(N + 65536) 16-bit histogram: avoids multi-MB pixel copy and O(N log N) sort
            // while preserving exact centered sample variance (zero catastrophic cancellation) and exact median.
            var hist = [UInt32](repeating: 0, count: 65_536)
            var count = 0
            pixels.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let total = buf.count
                hist.withUnsafeMutableBufferPointer { hBuf in
                    guard let hPtr = hBuf.baseAddress else { return }
                    for idx in indices where idx >= 0 && idx < total {
                        let v = base[idx]
                        hPtr[Int(v)] &+= 1
                        sum += Double(v)
                        if v < lo { lo = v }
                        if v > hi { hi = v }
                        count += 1
                    }
                }
            }
            actualN = count
            guard actualN > 0 else {
                return ChannelROIMeasurement(
                    channelIndex: channelIndex, channelLabel: label, isPartner: isPartner,
                    pixelCount: 0, mean: 0, stdDev: 0, median: 0,
                    minValue: 0, maxValue: 0, intDen: 0, rawIntDen: 0,
                    spotCount: spotCount
                )
            }
            mean = sum / Double(actualN)
            let rank1 = (actualN % 2 == 1) ? (actualN / 2 + 1) : (actualN / 2)
            let rank2 = actualN / 2 + 1
            var cumulative = 0
            var med1 = Int(lo)
            var med2 = Int(lo)
            var found1 = false
            var found2 = false
            var m2 = 0.0
            hist.withUnsafeBufferPointer { hBuf in
                guard let hPtr = hBuf.baseAddress else { return }
                for level in Int(lo)...Int(hi) {
                    let c = hPtr[level]
                    if c == 0 { continue }
                    let d = Double(level) - mean
                    m2 += Double(c) * d * d
                    cumulative += Int(c)
                    if !found1 && cumulative >= rank1 {
                        med1 = level
                        found1 = true
                    }
                    if !found2 && cumulative >= rank2 {
                        med2 = level
                        found2 = true
                    }
                }
            }
            variance = actualN > 1 ? max(0.0, m2 / Double(actualN - 1)) : 0.0
            median = (rank1 == rank2) ? Double(med1) : 0.5 * (Double(med1) + Double(med2))
        } else {
            var values = [UInt16]()
            values.reserveCapacity(n)
            pixels.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let total = buf.count
                for idx in indices where idx >= 0 && idx < total {
                    let v = base[idx]
                    values.append(v)
                    sum += Double(v)
                    if v < lo { lo = v }
                    if v > hi { hi = v }
                }
            }
            actualN = values.count
            guard actualN > 0 else {
                return ChannelROIMeasurement(
                    channelIndex: channelIndex, channelLabel: label, isPartner: isPartner,
                    pixelCount: 0, mean: 0, stdDev: 0, median: 0,
                    minValue: 0, maxValue: 0, intDen: 0, rawIntDen: 0,
                    spotCount: spotCount
                )
            }
            mean = sum / Double(actualN)
            var m2 = 0.0
            for v in values {
                let d = Double(v) - mean
                m2 += d * d
            }
            variance = actualN > 1 ? max(0.0, m2 / Double(actualN - 1)) : 0.0
            values.sort()
            median = actualN % 2 == 1
                ? Double(values[actualN / 2])
                : 0.5 * (Double(values[actualN / 2 - 1]) + Double(values[actualN / 2]))
        }
        return ChannelROIMeasurement(
            channelIndex: channelIndex,
            channelLabel: label,
            isPartner: isPartner,
            pixelCount: actualN,
            mean: mean,
            stdDev: sqrt(variance),
            median: median,
            minValue: lo,
            maxValue: hi,
            intDen: areaForIntDen * mean,
            rawIntDen: sum,
            spotCount: spotCount
        )
    }

    /// Formats measurement results as TSV (clipboard paste into Excel / Prism / R) or CSV.
    public static func formatTable(_ results: [ROIMeasurementResult], delimiter: String = "\t") -> String {
        func escape(_ value: String) -> String {
            if delimiter == "," {
                if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                    return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return value
            }
            return value.replacingOccurrences(of: delimiter, with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
        }
        let includeCells = results.contains { $0.cellCount != nil }
        let includeSpots = results.contains { $0.spotCount != nil || $0.channels.contains { $0.spotCount != nil } }
        var headerCols = [
            "ROI", "Type", "Flagged", "Channel", "Pixels", "Area_um2", "Perim_px", "Perim_um",
            "Centroid_X", "Centroid_Y", "Mean", "StdDev", "Median", "Min", "Max", "IntDen", "RawIntDen",
        ]
        if includeCells { headerCols.append("Mask_Cells") }
        if includeSpots {
            headerCols.append("Channel_Spots")
            headerCols.append("ROI_Total_Spots")
        }
        func fmt(_ v: Double, _ spec: String) -> String {
            v.isFinite ? String(format: spec, v) : ""
        }
        var lines = [headerCols.joined(separator: delimiter)]
        for r in results {
            let areaStr = r.areaUm2.map { fmt($0, "%.4f") } ?? ""
            let perimUmStr = r.perimeterUm.map { fmt($0, "%.4f") } ?? ""
            for ch in r.channels {
                var cols = [
                    escape(r.roiName),
                    escape(r.roiType.displayName),
                    r.isFlagged ? "1" : "0",
                    escape(ch.channelLabel),
                    String(r.pixelCount),
                    areaStr,
                    fmt(r.perimeterPx, "%.2f"),
                    perimUmStr,
                    fmt(r.centroidX, "%.2f"),
                    fmt(r.centroidY, "%.2f"),
                    fmt(ch.mean, "%.3f"),
                    fmt(ch.stdDev, "%.3f"),
                    fmt(ch.median, "%.1f"),
                    String(ch.minValue),
                    String(ch.maxValue),
                    fmt(ch.intDen, "%.2f"),
                    fmt(ch.rawIntDen, "%.0f"),
                ]
                if includeCells { cols.append(r.cellCount.map(String.init) ?? "") }
                if includeSpots {
                    cols.append(ch.spotCount.map(String.init) ?? "")
                    cols.append(r.spotCount.map(String.init) ?? "")
                }
                lines.append(cols.joined(separator: delimiter))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
