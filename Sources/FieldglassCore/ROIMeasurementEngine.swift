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
    /// Calibrated physical minimum intensity (equals `Double(minValue)` for identity uint16 calibration).
    public let minPhysical: Double
    /// Calibrated physical maximum intensity (equals `Double(maxValue)` for identity uint16 calibration).
    public let maxPhysical: Double
    /// Integrated Density: `Area_um2 * Mean` (or `Area_px * Mean` when uncalibrated), matching ImageJ `IntDen`.
    public let intDen: Double
    /// Raw Integrated Density: exact sum of physical intensities inside the ROI, matching ImageJ `RawIntDen`.
    public let rawIntDen: Double
    /// Passing spot detections falling inside this ROI and belonging specifically to this channel (`nil` when no spots loaded).
    public let spotCount: Int?
    /// Human-readable partner registration transform summary when `isPartner == true`.
    public let partnerTransformSummary: String?
    /// Area-weighted per-channel background mean computed from visible `isBackground` ROIs (`nil` when none active).
    public let backgroundMean: Double?
    /// Background-subtracted mean intensity (`mean - backgroundMean`), or `nil` when no background ROI is active.
    public let correctedMean: Double?
    /// Corrected Total Cell Fluorescence (`rawIntDen - Double(pixelCount) * backgroundMean`) in physical intensity units.
    /// `nil` when no background ROI is active or on background ROIs themselves so they never pollute foreground CTCF summaries.
    public let ctcf: Double?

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
        spotCount: Int? = nil,
        minPhysical: Double? = nil,
        maxPhysical: Double? = nil,
        partnerTransformSummary: String? = nil,
        backgroundMean: Double? = nil,
        correctedMean: Double? = nil,
        ctcf: Double? = nil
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
        self.minPhysical = minPhysical ?? Double(minValue)
        self.maxPhysical = maxPhysical ?? Double(maxValue)
        self.intDen = intDen
        self.rawIntDen = rawIntDen
        self.spotCount = spotCount
        self.partnerTransformSummary = partnerTransformSummary
        self.backgroundMean = backgroundMean
        self.correctedMean = correctedMean
        self.ctcf = ctcf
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
    /// Registration transform used to sample partner channels (`nil` when no partner bundle was measured).
    public let partnerTransformSummary: String?
    /// Background reference flag mirrored from the source `ImageJROI.isBackground`.
    public let isBackground: Bool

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
        isFlagged: Bool = false,
        partnerTransformSummary: String? = nil,
        isBackground: Bool = false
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
        self.partnerTransformSummary = partnerTransformSummary
        self.isBackground = isBackground
    }
}

public enum ROIMeasurementEngine {

    /// Rasterizes any `ImageJROI` into flat row-major pixel indices `(y * width + x)` inside `[0..<width, 0..<height]`.
    public static func samplePixelIndices(for roi: ImageJROI, width: Int, height: Int) -> [Int] {
        guard width > 0, height > 0 else { return [] }
        switch roi.type {
        case .rect:
            // Half-open pixel-center inclusion: pixel (x, y) is included iff
            // minX <= x + 0.5 < maxX and minY <= y + 0.5 < maxY (agrees 100% with 4-vertex .polygon).
            let b = roi.bounds.standardized
            let x0 = max(0, min(width, Int(ceil(b.minX - 0.5))))
            let y0 = max(0, min(height, Int(ceil(b.minY - 0.5))))
            let x1 = max(x0, min(width, Int(ceil(b.maxX - 0.5))))
            let y1 = max(y0, min(height, Int(ceil(b.maxY - 0.5))))
            var indices: [Int] = []
            indices.reserveCapacity(max(0, (x1 - x0) * (y1 - y0)))
            for y in y0..<y1 {
                let row = y * width
                for x in x0..<x1 { indices.append(row + x) }
            }
            return indices

        case .oval:
            let b = roi.bounds.standardized
            let cx = b.midX
            let cy = b.midY
            let rx = max(0.5, b.width * 0.5)
            let ry = max(0.5, b.height * 0.5)
            let invRx2 = 1.0 / (rx * rx)
            let invRy2 = 1.0 / (ry * ry)
            let x0 = max(0, min(width, Int(floor(b.minX))))
            let y0 = max(0, min(height, Int(floor(b.minY))))
            let x1 = max(x0, min(width, Int(ceil(b.maxX))))
            let y1 = max(y0, min(height, Int(ceil(b.maxY))))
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
            let y0 = max(0, min(height, Int(ceil(bb.minY - 0.5))))
            let y1 = max(y0, min(height, Int(ceil(bb.maxY - 0.5))))
            guard y0 < y1 else { return [] }
            var indices: [Int] = []
            var intersections: [Double] = []
            intersections.reserveCapacity(pts.count)
            let n = pts.count
            for y in y0..<y1 {
                let py = Double(y) + 0.5
                intersections.removeAll(keepingCapacity: true)
                var j = n - 1
                for i in 0..<n {
                    let yi = Double(pts[i].y), yj = Double(pts[j].y)
                    // Standard half-open Y-edge test prevents double-counting shared vertices/edges.
                    if (yi <= py && py < yj) || (yj <= py && py < yi) {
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
                    // Strict half-open pixel-center interval [ceil(xL - 0.5), ceil(xR - 0.5)):
                    // pixel x is included iff xL <= x + 0.5 < xR (0 shared pixels across diagonal edges!).
                    let sx0 = max(0, Int(ceil(intersections[k] - 0.5)))
                    let sx1 = min(width, Int(ceil(intersections[k + 1] - 0.5)))
                    if sx0 < sx1 {
                        for x in sx0..<sx1 { indices.append(row + x) }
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
                guard p.x.isFinite, p.y.isFinite else { continue }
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
            guard a.x.isFinite, a.y.isFinite, b.x.isFinite, b.y.isFinite else { continue }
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

    private static func distancePointToSegment(p: CGPoint, a: CGPoint, b: CGPoint) -> Double {
        let dx = Double(b.x - a.x)
        let dy = Double(b.y - a.y)
        let len2 = dx * dx + dy * dy
        if len2 <= 1e-18 {
            return hypot(Double(p.x - a.x), Double(p.y - a.y))
        }
        let t = max(0.0, min(1.0, (Double(p.x - a.x) * dx + Double(p.y - a.y) * dy) / len2))
        let projX = Double(a.x) + t * dx
        let projY = Double(a.y) + t * dy
        return hypot(Double(p.x) - projX, Double(p.y) - projY)
    }

    /// Returns true if continuous image coordinate `(x, y)` lies inside (or within stroke tolerance of) `roi`.
    public static func contains(point: CGPoint, in roi: ImageJROI) -> Bool {
        let tol = max(1.0, roi.strokeWidth * 0.5)
        switch roi.type {
        case .rect:
            return roi.bounds.standardized.contains(point)
        case .oval:
            let b = roi.bounds.standardized
            let rx = max(0.5, b.width * 0.5)
            let ry = max(0.5, b.height * 0.5)
            let dx = (point.x - b.midX) / rx
            let dy = (point.y - b.midY) / ry
            return dx * dx + dy * dy <= 1.0
        case .polygon, .freehand, .traced:
            let pts = roi.points
            guard pts.count >= 3 else {
                return roi.bounds.standardized.contains(point)
            }
            guard ImageJROI.boundingBox(of: pts).contains(point) else { return false }
            var inside = false
            var j = pts.count - 1
            for i in 0..<pts.count {
                let yi = Double(pts[i].y), yj = Double(pts[j].y)
                let py = Double(point.y)
                if (yi <= py && py < yj) || (yj <= py && py < yi) {
                    let xInt = Double(pts[i].x) + (py - yi) * Double(pts[j].x - pts[i].x) / (yj - yi)
                    if Double(point.x) < xInt { inside.toggle() }
                }
                j = i
            }
            return inside
        case .line:
            let a = roi.lineStart ?? roi.points.first ?? CGPoint(x: roi.bounds.minX, y: roi.bounds.minY)
            let b = roi.lineEnd ?? roi.points.last ?? CGPoint(x: roi.bounds.maxX, y: roi.bounds.maxY)
            return distancePointToSegment(p: point, a: a, b: b) <= tol
        case .polyline, .freeline, .angle:
            let pts = roi.points
            guard pts.count >= 2 else {
                guard let only = pts.first else { return false }
                return hypot(Double(point.x - only.x), Double(point.y - only.y)) <= tol
            }
            for i in 0..<(pts.count - 1) {
                if distancePointToSegment(p: point, a: pts[i], b: pts[i + 1]) <= tol {
                    return true
                }
            }
            return false
        case .point:
            let pts = roi.points.isEmpty ? [CGPoint(x: roi.bounds.midX, y: roi.bounds.midY)] : roi.points
            for p in pts {
                if hypot(Double(point.x - p.x), Double(point.y - p.y)) <= tol {
                    return true
                }
            }
            return false
        case .noRoi:
            return false
        }
    }

    /// Computes the area-weighted per-channel physical background mean (`sum(rawIntDen) / sum(pixelCount)`)
    /// across all visible `isBackground == true` ROIs in `rois`, keyed by `LoadedChannel.index`.
    /// Returns an empty dictionary when no visible background ROIs cover valid pixels.
    public static func computeBackgroundMeans(
        rois: [ImageJROI],
        bundle: ChannelBundle,
        useRaw: Bool = false
    ) -> [Int: Double] {
        let bgROIs = rois.filter { $0.isBackground && $0.isVisible }
        guard !bgROIs.isEmpty, bundle.width > 0, bundle.height > 0 else { return [:] }

        let baseIndexSets = bgROIs.compactMap { roi -> [Int]? in
            let indices = samplePixelIndices(for: roi, width: bundle.width, height: bundle.height)
            return indices.isEmpty ? nil : indices
        }
        guard !baseIndexSets.isEmpty else { return [:] }

        var means: [Int: Double] = [:]
        means.reserveCapacity(bundle.channels.count)

        for ch in bundle.channels {
            let plane = useRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
            guard plane.width > 0, plane.height > 0, !plane.pixels.isEmpty else { continue }
            let indexSets: [[Int]]
            if plane.width == bundle.width && plane.height == bundle.height {
                indexSets = baseIndexSets
            } else {
                indexSets = bgROIs.compactMap { roi in
                    let indices = samplePixelIndices(for: roi, width: plane.width, height: plane.height)
                    return indices.isEmpty ? nil : indices
                }
            }
            guard !indexSets.isEmpty else { continue }

            let cal = plane.intensityCalibration
            let calIsIdentity = cal.isIdentity
            var sumRawIntDen = 0.0
            var totalPixels = 0

            plane.pixels.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let total = buf.count
                for indices in indexSets {
                    for idx in indices where idx >= 0 && idx < total {
                        let v = base[idx]
                        sumRawIntDen += calIsIdentity ? Double(v) : cal.physicalValue(forUInt16: v)
                        totalPixels += 1
                    }
                }
            }

            if totalPixels > 0 {
                let bgMean = sumRawIntDen / Double(totalPixels)
                if bgMean.isFinite {
                    means[ch.index] = bgMean
                }
            }
        }
        return means
    }

    /// Measures exact calibrated physical intensity statistics for `rois` across every channel of `bundle`
    /// (and optional registered `partner` sampled through `partnerTransform`), plus optional segmented mask
    /// cell counts and Spotiflow spot counts inside each ROI.
    public static func measure(
        rois: [ImageJROI],
        in bundle: ChannelBundle,
        partner: ChannelBundle? = nil,
        showRaw: Bool = false,
        maskPlane: TIFFPlane? = nil,
        mask32: MaskPlane? = nil,
        spots: [SpotiflowSpot]? = nil,
        partnerTransform: PartnerSamplingTransform = .identity
    ) -> [ROIMeasurementResult] {
        let pxX = bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil
        let rawPxY = bundle.hasValidCalibration ? (bundle.effectivePhysicalSizeYUm ?? pxX) : nil
        let pxY = (rawPxY != nil && rawPxY!.isFinite && rawPxY! > 0) ? rawPxY : pxX
        let pxAreaUm2: Double? = (pxX != nil && pxY != nil) ? (pxX! * pxY!) : nil
        let effectiveMask16: TIFFPlane? = maskPlane ?? (bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane)

        let hasValidPartner: Bool = {
            guard let partner else { return false }
            return partner.width > 0 && partner.height > 0 && !partner.channels.isEmpty
        }()
        let partnerTransformDesc: String? = hasValidPartner ? partnerTransform.summaryDescription : nil
        let hasPartnerTaggedSpots: Bool = spots?.contains(where: {
            $0.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("partner:")
        }) ?? false
        let primaryChannelCount = bundle.channels.count

        let rawResults: [ROIMeasurementResult] = rois.map { roi in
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

            // Spot-to-ROI containment uses pixel-center canvas coordinates (xPx + 0.5, yPx + 0.5)
            // matching RadialSymmetrySpotCaller / MaskStatsEngine nearest-pixel convention.
            let roiSpots: [SpotiflowSpot]? = spots.map { list in
                var matched: [SpotiflowSpot] = []
                let pad = CGFloat(max(2.0, roi.strokeWidth * 0.5 + 1.0))
                let bb = roi.bounds.standardized.insetBy(dx: -pad, dy: -pad)
                for s in list {
                    guard s.xPx.isFinite, s.yPx.isFinite else { continue }
                    let pt = CGPoint(x: s.xPx + 0.5, y: s.yPx + 0.5)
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
                    plane, indices: indices,
                    channelIndex: ch.index, label: ch.label, isPartner: false,
                    areaForIntDen: areaForIntDen,
                    spotCount: chSpotCount,
                    partnerTransformSummary: nil
                ))
            }

            if hasValidPartner, let partner {
                let partnerChannelCount = partner.channels.count
                let directIdentity = (partnerTransform == .identity
                    && partner.width == bundle.width
                    && partner.height == bundle.height)

                // Precompute in-bounds moving partner coordinates once per ROI across all partner channels.
                let validMovingCoords: [(mx: Double, my: Double)]? = {
                    guard !directIdentity else { return nil }
                    var coords: [(mx: Double, my: Double)] = []
                    coords.reserveCapacity(indices.count)
                    let fw = bundle.width
                    let fh = bundle.height
                    let pw = partner.width
                    let ph = partner.height
                    for idx in indices {
                        let fx = Double(idx % fw)
                        let fy = Double(idx / fw)
                        if let mc = RegisteredPartnerSampler.movingCoord(
                            forFixedX: fx,
                            fixedY: fy,
                            fixedWidth: fw,
                            fixedHeight: fh,
                            partnerWidth: pw,
                            partnerHeight: ph,
                            transform: partnerTransform
                        ) {
                            coords.append(mc)
                        }
                    }
                    return coords
                }()

                for ch in partner.channels {
                    let partnerPlane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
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

                    if directIdentity {
                        chResults.append(measurePlane(
                            partnerPlane, indices: indices,
                            channelIndex: ch.index, label: "Partner: \(ch.label)", isPartner: true,
                            areaForIntDen: areaForIntDen,
                            spotCount: partnerSpotCount,
                            partnerTransformSummary: partnerTransformDesc
                        ))
                    } else if let coords = validMovingCoords {
                        let partnerAreaForIntDen: Double = (roi.type.isClosedArea ? pxAreaUm2.map { Double(coords.count) * $0 } : nil) ?? Double(coords.count)
                        chResults.append(measurePartnerPlane(
                            partnerPlane,
                            movingCoords: coords,
                            channelIndex: ch.index,
                            label: "Partner: \(ch.label)",
                            areaForIntDen: partnerAreaForIntDen,
                            spotCount: partnerSpotCount,
                            partnerTransformSummary: partnerTransformDesc
                        ))
                    }
                }
            }
            return ROIMeasurementResult(
                roiID: roi.id, roiName: roi.name, roiType: roi.type,
                pixelCount: count, areaUm2: areaUm2,
                perimeterPx: perimPx, perimeterUm: perimUm,
                centroidX: cx, centroidY: cy,
                cellCount: cellCount, spotCount: spotCount,
                channels: chResults,
                isFlagged: roi.isFlagged,
                partnerTransformSummary: partnerTransformDesc,
                isBackground: roi.isBackground
            )
        }

        // Compute area-weighted per-channel background means across all visible `isBackground == true` ROIs
        // (covers both primary and registered partner channels with zero redundant pixel sampling).
        struct BGChannelKey: Hashable {
            let isPartner: Bool
            let channelIndex: Int
        }
        var bgAccum: [BGChannelKey: (sumRawIntDen: Double, sumPixels: Int)] = [:]
        for (roi, res) in zip(rois, rawResults) where roi.isBackground && roi.isVisible {
            for ch in res.channels where ch.pixelCount > 0 && ch.rawIntDen.isFinite {
                let key = BGChannelKey(isPartner: ch.isPartner, channelIndex: ch.channelIndex)
                var acc = bgAccum[key] ?? (0.0, 0)
                acc.sumRawIntDen += ch.rawIntDen
                acc.sumPixels += ch.pixelCount
                bgAccum[key] = acc
            }
        }
        guard !bgAccum.isEmpty else { return rawResults }

        var bgMeanByKey: [BGChannelKey: Double] = [:]
        bgMeanByKey.reserveCapacity(bgAccum.count)
        for (key, acc) in bgAccum where acc.sumPixels > 0 {
            let bgMean = acc.sumRawIntDen / Double(acc.sumPixels)
            if bgMean.isFinite {
                bgMeanByKey[key] = bgMean
            }
        }
        guard !bgMeanByKey.isEmpty else { return rawResults }

        return zip(rois, rawResults).map { roi, res in
            let updatedChannels = res.channels.map { ch -> ChannelROIMeasurement in
                let key = BGChannelKey(isPartner: ch.isPartner, channelIndex: ch.channelIndex)
                guard let bgMean = bgMeanByKey[key] else { return ch }
                let corrMean: Double? = ch.pixelCount > 0 ? (ch.mean - bgMean) : nil
                let ctcfVal: Double? = (!roi.isBackground && ch.pixelCount > 0)
                    ? (ch.rawIntDen - Double(ch.pixelCount) * bgMean)
                    : nil
                return ChannelROIMeasurement(
                    channelIndex: ch.channelIndex,
                    channelLabel: ch.channelLabel,
                    isPartner: ch.isPartner,
                    pixelCount: ch.pixelCount,
                    mean: ch.mean,
                    stdDev: ch.stdDev,
                    median: ch.median,
                    minValue: ch.minValue,
                    maxValue: ch.maxValue,
                    intDen: ch.intDen,
                    rawIntDen: ch.rawIntDen,
                    spotCount: ch.spotCount,
                    minPhysical: ch.minPhysical,
                    maxPhysical: ch.maxPhysical,
                    partnerTransformSummary: ch.partnerTransformSummary,
                    backgroundMean: bgMean,
                    correctedMean: corrMean,
                    ctcf: ctcfVal
                )
            }
            return ROIMeasurementResult(
                id: res.id,
                roiID: res.roiID,
                roiName: res.roiName,
                roiType: res.roiType,
                pixelCount: res.pixelCount,
                areaUm2: res.areaUm2,
                perimeterPx: res.perimeterPx,
                perimeterUm: res.perimeterUm,
                centroidX: res.centroidX,
                centroidY: res.centroidY,
                cellCount: res.cellCount,
                spotCount: res.spotCount,
                channels: updatedChannels,
                isFlagged: res.isFlagged,
                partnerTransformSummary: res.partnerTransformSummary,
                isBackground: res.isBackground
            )
        }
    }

    private static func measurePlane(
        _ plane: TIFFPlane,
        indices: [Int],
        channelIndex: Int,
        label: String,
        isPartner: Bool,
        areaForIntDen: Double,
        spotCount: Int? = nil,
        partnerTransformSummary: String? = nil
    ) -> ChannelROIMeasurement {
        let pixels = plane.pixels
        let cal = plane.intensityCalibration
        let n = indices.count
        guard n > 0 else {
            return ChannelROIMeasurement(
                channelIndex: channelIndex, channelLabel: label, isPartner: isPartner,
                pixelCount: 0, mean: 0, stdDev: 0, median: 0,
                minValue: 0, maxValue: 0, intDen: 0, rawIntDen: 0,
                spotCount: spotCount, minPhysical: 0, maxPhysical: 0,
                partnerTransformSummary: partnerTransformSummary
            )
        }
        let actualN: Int
        var sum = 0.0
        var lo: UInt16 = .max
        var hi: UInt16 = 0
        var minPhys = Double.infinity
        var maxPhys = -Double.infinity
        let mean: Double
        let variance: Double
        let median: Double

        if n > 4_096 {
            // Fast single-pass O(N + 65536) 16-bit histogram: avoids multi-MB pixel copy and O(N log N) sort
            // while preserving exact physical calibration, exact centered sample variance, and exact median.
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
                    spotCount: spotCount, minPhysical: 0, maxPhysical: 0,
                    partnerTransformSummary: partnerTransformSummary
                )
            }
            let rank1 = (actualN % 2 == 1) ? (actualN / 2 + 1) : (actualN / 2)
            let rank2 = actualN / 2 + 1
            var cumulative = 0
            var med1 = Int(lo)
            var med2 = Int(lo)
            var found1 = false
            var found2 = false
            hist.withUnsafeBufferPointer { hBuf in
                guard let hPtr = hBuf.baseAddress else { return }
                for level in Int(lo)...Int(hi) {
                    let c = hPtr[level]
                    if c == 0 { continue }
                    let pv = cal.physicalValue(forUInt16: UInt16(level))
                    sum += Double(c) * pv
                    if pv < minPhys { minPhys = pv }
                    if pv > maxPhys { maxPhys = pv }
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
            mean = sum / Double(actualN)
            var m2 = 0.0
            hist.withUnsafeBufferPointer { hBuf in
                guard let hPtr = hBuf.baseAddress else { return }
                for level in Int(lo)...Int(hi) {
                    let c = hPtr[level]
                    if c == 0 { continue }
                    let d = cal.physicalValue(forUInt16: UInt16(level)) - mean
                    m2 += Double(c) * d * d
                }
            }
            variance = actualN > 1 ? max(0.0, m2 / Double(actualN - 1)) : 0.0
            let pMed1 = cal.physicalValue(forUInt16: UInt16(med1))
            let pMed2 = cal.physicalValue(forUInt16: UInt16(med2))
            median = (rank1 == rank2) ? pMed1 : 0.5 * (pMed1 + pMed2)
        } else {
            var values = [UInt16]()
            values.reserveCapacity(n)
            pixels.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                let total = buf.count
                for idx in indices where idx >= 0 && idx < total {
                    let v = base[idx]
                    values.append(v)
                    let pv = cal.physicalValue(forUInt16: v)
                    sum += pv
                    if v < lo { lo = v }
                    if v > hi { hi = v }
                    if pv < minPhys { minPhys = pv }
                    if pv > maxPhys { maxPhys = pv }
                }
            }
            actualN = values.count
            guard actualN > 0 else {
                return ChannelROIMeasurement(
                    channelIndex: channelIndex, channelLabel: label, isPartner: isPartner,
                    pixelCount: 0, mean: 0, stdDev: 0, median: 0,
                    minValue: 0, maxValue: 0, intDen: 0, rawIntDen: 0,
                    spotCount: spotCount, minPhysical: 0, maxPhysical: 0,
                    partnerTransformSummary: partnerTransformSummary
                )
            }
            mean = sum / Double(actualN)
            var m2 = 0.0
            for v in values {
                let d = cal.physicalValue(forUInt16: v) - mean
                m2 += d * d
            }
            variance = actualN > 1 ? max(0.0, m2 / Double(actualN - 1)) : 0.0
            values.sort()
            median = actualN % 2 == 1
                ? cal.physicalValue(forUInt16: values[actualN / 2])
                : 0.5 * (cal.physicalValue(forUInt16: values[actualN / 2 - 1]) + cal.physicalValue(forUInt16: values[actualN / 2]))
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
            spotCount: spotCount,
            minPhysical: minPhys.isFinite ? minPhys : Double(lo),
            maxPhysical: maxPhys.isFinite ? maxPhys : Double(hi),
            partnerTransformSummary: partnerTransformSummary
        )
    }

    /// Measures bilinearly sampled in-bounds partner coordinates in physical intensity space (strictly excluding out-of-field pixels).
    private static func measurePartnerPlane(
        _ plane: TIFFPlane,
        movingCoords: [(mx: Double, my: Double)],
        channelIndex: Int,
        label: String,
        areaForIntDen: Double,
        spotCount: Int?,
        partnerTransformSummary: String?
    ) -> ChannelROIMeasurement {
        let n = movingCoords.count
        guard n > 0 else {
            return ChannelROIMeasurement(
                channelIndex: channelIndex, channelLabel: label, isPartner: true,
                pixelCount: 0, mean: 0, stdDev: 0, median: 0,
                minValue: 0, maxValue: 0, intDen: 0, rawIntDen: 0,
                spotCount: spotCount, minPhysical: 0, maxPhysical: 0,
                partnerTransformSummary: partnerTransformSummary
            )
        }
        var physValues = [Double]()
        physValues.reserveCapacity(n)
        var sum = 0.0
        var mean = 0.0
        var m2 = 0.0
        var loRaw = Int.max
        var hiRaw = Int.min
        var minPhys = Double.infinity
        var maxPhys = -Double.infinity

        for (i, mc) in movingCoords.enumerated() {
            let sample = RegisteredPartnerSampler.sampleBilinearWithRaw(plane: plane, movingX: mc.mx, movingY: mc.my)
            let pv = sample.physical
            let rv = Int(sample.rawUInt16)
            physValues.append(pv)
            sum += pv
            let delta = pv - mean
            mean += delta / Double(i + 1)
            m2 += delta * (pv - mean)
            if rv < loRaw { loRaw = rv }
            if rv > hiRaw { hiRaw = rv }
            if pv < minPhys { minPhys = pv }
            if pv > maxPhys { maxPhys = pv }
        }

        let variance = n > 1 ? max(0.0, m2 / Double(n - 1)) : 0.0
        physValues.sort()
        let median = n % 2 == 1
            ? physValues[n / 2]
            : 0.5 * (physValues[n / 2 - 1] + physValues[n / 2])
        let loU16 = loRaw == Int.max ? UInt16(0) : UInt16(clamping: loRaw)
        let hiU16 = hiRaw == Int.min ? UInt16(0) : UInt16(clamping: hiRaw)

        return ChannelROIMeasurement(
            channelIndex: channelIndex,
            channelLabel: label,
            isPartner: true,
            pixelCount: n,
            mean: mean,
            stdDev: sqrt(variance),
            median: median,
            minValue: loU16,
            maxValue: hiU16,
            intDen: areaForIntDen * mean,
            rawIntDen: sum,
            spotCount: spotCount,
            minPhysical: minPhys.isFinite ? minPhys : Double(loU16),
            maxPhysical: maxPhys.isFinite ? maxPhys : Double(hiU16),
            partnerTransformSummary: partnerTransformSummary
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
        let includeCTCF = results.contains { $0.channels.contains { $0.ctcf != nil } }
        var headerCols = [
            "ROI", "Type", "Flagged", "Channel", "Pixels", "Area_um2", "Perim_px", "Perim_um",
            "Centroid_X", "Centroid_Y", "Mean", "StdDev", "Median", "Min", "Max", "IntDen", "RawIntDen",
        ]
        if includeCTCF {
            headerCols.append("CorrMean")
            headerCols.append("CTCF")
        }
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
            let perimUmStr = r.perimeterUm.map { fmt($0, "%.4f") } ?? ""
            for ch in r.channels {
                let effectiveAreaUm2: Double? = r.areaUm2.map { area in
                    if ch.pixelCount == r.pixelCount { return area }
                    return r.pixelCount > 0 ? area * (Double(ch.pixelCount) / Double(r.pixelCount)) : 0.0
                }
                let areaStr = effectiveAreaUm2.map { fmt($0, "%.4f") } ?? ""
                let hasPixels = ch.pixelCount > 0
                let minStr = hasPixels
                    ? (abs(ch.minPhysical - Double(ch.minValue)) > 1e-6
                        ? fmt(ch.minPhysical, "%.3f")
                        : String(ch.minValue))
                    : ""
                let maxStr = hasPixels
                    ? (abs(ch.maxPhysical - Double(ch.maxValue)) > 1e-6
                        ? fmt(ch.maxPhysical, "%.3f")
                        : String(ch.maxValue))
                    : ""
                var cols = [
                    escape(r.roiName),
                    escape(r.roiType.displayName),
                    r.isFlagged ? "1" : "0",
                    escape(ch.channelLabel),
                    String(ch.pixelCount),
                    areaStr,
                    fmt(r.perimeterPx, "%.2f"),
                    perimUmStr,
                    fmt(r.centroidX, "%.2f"),
                    fmt(r.centroidY, "%.2f"),
                    hasPixels ? fmt(ch.mean, "%.3f") : "",
                    hasPixels ? fmt(ch.stdDev, "%.3f") : "",
                    hasPixels ? fmt(ch.median, "%.1f") : "",
                    minStr,
                    maxStr,
                    hasPixels ? fmt(ch.intDen, "%.2f") : "",
                    hasPixels ? fmt(ch.rawIntDen, "%.0f") : "",
                ]
                if includeCTCF {
                    cols.append(ch.correctedMean.map { fmt($0, "%.3f") } ?? "")
                    cols.append(ch.ctcf.map { fmt($0, "%.2f") } ?? "")
                }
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
