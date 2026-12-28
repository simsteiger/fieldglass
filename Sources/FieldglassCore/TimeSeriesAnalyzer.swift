import CoreGraphics
import Foundation

// MARK: - 5D Time-Series (T) Intensity Trajectory & Photobleaching Analyzer
//
// Reads DIPS `{stem}_photobleaching.json` sidecars when present OR computes live multi-channel mean/max
// fluorescence trajectories over T (`t = 0..<sizeT`) for the full image OR any active ROI — supporting
// photobleaching decay inspection, F/F0 normalization, and 1-click TSV copy into Prism / Excel / R!

public struct TimeSeriesChannelCurve: Identifiable, Sendable, Equatable {
    public var id: Int { channelIndex }
    public let channelIndex: Int
    public let label: String
    public let tint: ChannelTint
    /// Raw mean uint16 intensity at each timepoint `0..<sizeT`.
    public let meanByT: [Double]
    /// Normalized intensity `mean(t) / f0` (`F / F0`), where `f0` is the first positive baseline frame
    /// (all `0` when every frame is non-positive).
    public let normalizedByT: [Double]
    /// Fractional retention at last frame (`mean(T-1) / f0`, or `1.0` when every frame is non-positive).
    public let retentionFraction: Double
    /// Estimated photobleaching percent loss `(1 - retention) * 100`.
    public var bleachingPercent: Double { max(0.0, (1.0 - retentionFraction) * 100.0) }

    public init(channelIndex: Int, label: String, tint: ChannelTint, meanByT: [Double]) {
        self.channelIndex = channelIndex
        self.label = label
        self.tint = tint
        self.meanByT = meanByT
        if let f0 = meanByT.first(where: { $0.isFinite && $0 > 0 }) {
            self.normalizedByT = meanByT.map { $0.isFinite ? ($0 / f0) : Double.nan }
            let last = meanByT.last(where: { $0.isFinite }) ?? f0
            self.retentionFraction = last / f0
        } else {
            self.normalizedByT = meanByT.map { $0.isFinite ? 0.0 : Double.nan }
            self.retentionFraction = 1.0
        }
    }
}

public struct TimeSeriesProfile: Sendable, Equatable {
    public let sourceLabel: String
    public let scopeLabel: String
    public let frameCount: Int
    public let curves: [TimeSeriesChannelCurve]

    public static func formatTSV(_ profile: TimeSeriesProfile) -> String {
        var header = ["Frame_T"]
        for c in profile.curves {
            let safe = c.label.replacingOccurrences(of: " ", with: "_")
            header.append("\(safe)_Mean")
            header.append("\(safe)_F_over_F0")
        }
        var lines = [header.joined(separator: "\t")]
        for t in 0..<profile.frameCount {
            var cols = ["\(t + 1)"]
            for c in profile.curves {
                let m = t < c.meanByT.count ? c.meanByT[t] : Double.nan
                let n = t < c.normalizedByT.count ? c.normalizedByT[t] : Double.nan
                cols.append(m.isFinite ? String(format: "%.2f", m) : "NaN")
                cols.append(n.isFinite ? String(format: "%.4f", n) : "NaN")
            }
            lines.append(cols.joined(separator: "\t"))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

public enum TimeSeriesAnalyzer {
    /// Checks for a DIPS `{stem}_photobleaching.json` sidecar beside the active bundle.
    public static func loadPhotobleachingSidecar(for bundle: ChannelBundle) -> TimeSeriesProfile? {
        guard let first = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url else { return nil }
        let stem = DIPSInspector.tiffStem(of: first)
        let dir = bundle.sourceDirectory
        let candidates = [
            dir.appendingPathComponent("\(stem)_photobleaching.json"),
            dir.appendingPathComponent("photobleaching.json"),
            dir.deletingLastPathComponent().appendingPathComponent("\(stem)_photobleaching.json"),
        ]
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let data = try? Data(contentsOf: url),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        var curves: [TimeSeriesChannelCurve] = []
        var maxT = 0
        // Supports either `{"channels": {"488": [..], ...}}` or top-level channel keys mapping to float arrays
        let dict = (raw["channels"] as? [String: Any]) ?? (raw["means"] as? [String: Any]) ?? raw
        for (idx, ch) in bundle.channels.enumerated() {
            let keys = [ch.label, ch.wavelengthNm.map { "\($0)" }, ch.wavelengthNm.map { "\($0)nm" }, "ch\(idx)", "C\(idx + 1)"].compactMap { $0 }
            var found: [Double]? = nil
            for k in keys {
                if let arr = dict[k] as? [NSNumber] {
                    found = arr.map(\.doubleValue)
                    break
                } else if let sub = dict[k] as? [String: Any], let arr = (sub["mean"] ?? sub["means"] ?? sub["intensity"]) as? [NSNumber] {
                    found = arr.map(\.doubleValue)
                    break
                }
            }
            if let vals = found, vals.count >= 2 {
                maxT = max(maxT, vals.count)
                curves.append(TimeSeriesChannelCurve(channelIndex: idx, label: ch.label, tint: ch.display.tint, meanByT: vals))
            }
        }
        guard !curves.isEmpty, maxT >= 2 else { return nil }
        return TimeSeriesProfile(sourceLabel: url.lastPathComponent, scopeLabel: "Photobleaching JSON", frameCount: maxT, curves: curves)
    }

    /// Computes live per-channel mean intensity in native physical units over every timepoint `0..<sizeT`
    /// (for Full Image, a cropped `roiRect`, OR an exact rasterized `ImageJROI` oval/polygon/freehand interior)
    /// directly from the underlying multi-T `.ims` / OME-TIFF / OME-Zarr stack.
    /// Frames that fail to load are recorded as `Double.nan` rather than false zeros.
    public static func computeLiveTrajectory(
        bundle: ChannelBundle,
        zIndex: Int,
        isMIP: Bool,
        roiRect: CGRect? = nil,
        roi: ImageJROI? = nil,
        scopeLabel: String = "Full Image"
    ) -> TimeSeriesProfile? {
        guard let dims = bundle.stackDimensions, dims.sizeT >= 2 else { return nil }
        let urls = bundle.sourceURLs.isEmpty ? bundle.channels.map(\.plane.url) : bundle.sourceURLs
        let chCount = bundle.channels.count
        guard chCount > 0 else { return nil }

        let w = bundle.width, h = bundle.height
        let roiIndices: [Int]? = roi.map { ROIMeasurementEngine.samplePixelIndices(for: $0, width: w, height: h) }
        let x0 = roiRect.map { max(0, min(w - 1, Int(floor($0.minX)))) } ?? 0
        let y0 = roiRect.map { max(0, min(h - 1, Int(floor($0.minY)))) } ?? 0
        let x1 = roiRect.map { max(x0, min(w - 1, Int(ceil($0.maxX)) - 1)) } ?? (w - 1)
        let y1 = roiRect.map { max(y0, min(h - 1, Int(ceil($0.maxY)) - 1)) } ?? (h - 1)
        // Strided sampling on huge frames so 50+ frames stay responsive (~150 ms total!)
        let strideStep = max(1, Int(((Double((x1 - x0 + 1) * (y1 - y0 + 1)) / 250_000.0).squareRoot()).rounded(.down)))

        var perChannelMeans: [[Double]] = Array(repeating: [Double](repeating: Double.nan, count: dims.sizeT), count: chCount)
        for t in 0..<dims.sizeT {
            guard let frameBundle = try? ChannelLoader.load(urls: urls, zIndex: zIndex, tIndex: t, mip: isMIP, includeDIPSContext: false) else { continue }
            for c in 0..<min(chCount, frameBundle.channels.count) {
                let plane = frameBundle.channels[c].plane
                guard plane.width == w, plane.height == h else { continue }
                let cal = plane.intensityCalibration
                var sum: Double = 0
                var cnt = 0
                plane.pixels.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    if let roiIndices {
                        let step = max(1, roiIndices.count / 250_000)
                        var i = 0
                        while i < roiIndices.count {
                            let idx = roiIndices[i]
                            if idx >= 0 && idx < buf.count {
                                sum += cal.physicalValue(forUInt16: base[idx])
                                cnt += 1
                            }
                            i += step
                        }
                    } else {
                        var y = y0
                        while y <= y1 {
                            let row = y * w
                            var x = x0
                            while x <= x1 {
                                sum += cal.physicalValue(forUInt16: base[row + x])
                                cnt += 1
                                x += strideStep
                            }
                            y += strideStep
                        }
                    }
                }
                perChannelMeans[c][t] = cnt > 0 ? (sum / Double(cnt)) : Double.nan
            }
        }

        let curves = bundle.channels.enumerated().map { idx, ch in
            TimeSeriesChannelCurve(channelIndex: idx, label: ch.label, tint: ch.display.tint, meanByT: perChannelMeans[idx])
        }
        return TimeSeriesProfile(sourceLabel: "Live 5D Stack", scopeLabel: scopeLabel, frameCount: dims.sizeT, curves: curves)
    }

    // MARK: - Line × T Kymograph

    /// Builds a multi-channel `Line × T` space-time kymograph along a ruler segment `(startPx → endPx)`
    /// across all timepoints `0 ..< sizeT`, sampling uniform 1-px Euclidean intervals averaged across
    /// a `lineWidthPx`-wide perpendicular band (matching Fieldglass's live ruler profile).
    public static func computeKymograph(
        bundle: ChannelBundle,
        startPx: CGPoint,
        endPx: CGPoint,
        lineWidthPx: Int = 1,
        zIndex: Int = 0,
        isMIP: Bool = false,
        projectionKind: ZProjectionKind = .max,
        zRange: ClosedRange<Int>? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> KymographResult {
        guard !bundle.channels.isEmpty, bundle.width > 0, bundle.height > 0 else {
            throw FieldglassError.emptyInput
        }
        guard let dims = bundle.stackDimensions, dims.sizeT >= 2 else {
            throw FieldglassError.exportFailed("Kymograph requires a multi-frame time-series stack (T ≥ 2).")
        }

        let dx = Double(endPx.x - startPx.x)
        let dy = Double(endPx.y - startPx.y)
        let len = hypot(dx, dy)
        guard len.isFinite, len >= 1.0 else {
            throw FieldglassError.exportFailed("Ruler line must span at least 1 pixel to build a kymograph.")
        }

        let w = bundle.width
        let h = bundle.height
        let chCount = bundle.channels.count
        let timeFrames = dims.sizeT
        let clampedZ = min(max(0, zIndex), max(0, dims.sizeZ - 1))
        let lw = max(1, min(51, lineWidthPx))
        let steps = max(2, Int(len.rounded()) + 1)
        let nx = -dy / len
        let ny = dx / len
        let halfW = Double(lw - 1) * 0.5

        // Precompute exact flat pixel indices once for all T frames.
        var singleIndices = [Int](repeating: -1, count: steps)
        var bandIndices: [[Int]] = []
        if lw == 1 {
            for i in 0..<steps {
                let u = Double(i) / Double(steps - 1)
                let sx = Int((Double(startPx.x) + dx * u).rounded(.down))
                let sy = Int((Double(startPx.y) + dy * u).rounded(.down))
                if sx >= 0 && sx < w && sy >= 0 && sy < h {
                    singleIndices[i] = sy * w + sx
                }
            }
        } else {
            bandIndices.reserveCapacity(steps)
            for i in 0..<steps {
                let u = Double(i) / Double(steps - 1)
                let cx = Double(startPx.x) + dx * u
                let cy = Double(startPx.y) + dy * u
                var pts: [Int] = []
                pts.reserveCapacity(lw)
                for row in 0..<lw {
                    let off = Double(row) - halfW
                    let sx = Int((cx + nx * off).rounded(.down))
                    let sy = Int((cy + ny * off).rounded(.down))
                    if sx >= 0 && sx < w && sy >= 0 && sy < h {
                        pts.append(sy * w + sx)
                    }
                }
                bandIndices.append(pts)
            }
        }

        var channelRawU16: [[UInt16]] = Array(
            repeating: [UInt16](repeating: 0, count: timeFrames * steps),
            count: chCount
        )
        var channelPhysical: [[Double]] = Array(
            repeating: [Double](repeating: 0.0, count: timeFrames * steps),
            count: chCount
        )
        var channelCals: [[IntensityCalibration]] = Array(repeating: [], count: chCount)
        var channelIsFloat: [Bool] = Array(repeating: false, count: chCount)

        for t in 0..<timeFrames {
            try Task.checkCancellation()
            let frameBundle: ChannelBundle
            if !isMIP && !dims.isMIP && t == dims.currentT && clampedZ == dims.currentZ {
                frameBundle = bundle
            } else {
                frameBundle = try ChannelLoader.loadSlice(
                    of: bundle,
                    zIndex: clampedZ,
                    tIndex: t,
                    mip: isMIP,
                    projectionKind: projectionKind,
                    zRange: zRange
                )
            }

            let rowBase = t * steps
            for c in 0..<min(chCount, frameBundle.channels.count) {
                let plane = frameBundle.channels[c].plane
                guard plane.width == w, plane.height == h else { continue }
                let cal = plane.intensityCalibration
                channelCals[c].append(cal)
                if plane.metadata.isFloat32Source {
                    channelIsFloat[c] = true
                }
                plane.pixels.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    let count = buf.count
                    if lw == 1 {
                        for i in 0..<steps {
                            let idx = singleIndices[i]
                            if idx >= 0 && idx < count {
                                let u = base[idx]
                                channelRawU16[c][rowBase + i] = u
                                channelPhysical[c][rowBase + i] = cal.physicalValue(forUInt16: u)
                            } else {
                                channelRawU16[c][rowBase + i] = 0
                                channelPhysical[c][rowBase + i] = 0.0
                            }
                        }
                    } else {
                        for i in 0..<steps {
                            let pts = bandIndices[i]
                            guard !pts.isEmpty else {
                                channelRawU16[c][rowBase + i] = 0
                                channelPhysical[c][rowBase + i] = 0.0
                                continue
                            }
                            var sumU = 0
                            var sumPhys = 0.0
                            var valid = 0
                            for idx in pts where idx >= 0 && idx < count {
                                let u = base[idx]
                                sumU &+= Int(u)
                                sumPhys += cal.physicalValue(forUInt16: u)
                                valid &+= 1
                            }
                            channelRawU16[c][rowBase + i] = UInt16(clamping: valid > 0 ? (sumU / valid) : 0)
                            channelPhysical[c][rowBase + i] = valid > 0 ? (sumPhys / Double(valid)) : 0.0
                        }
                    }
                }
            }
            onProgress?(Double(t + 1) / Double(timeFrames))
        }

        var pixelStepUm: Double? = nil
        if bundle.hasValidCalibration,
           let sx = bundle.physicalSizeXUm,
           let sy = bundle.effectivePhysicalSizeYUm,
           sy.isFinite, sy > 0 {
            let totalUm = hypot(dx * sx, dy * sy)
            if totalUm.isFinite && totalUm > 0 {
                pixelStepUm = totalUm / Double(steps - 1)
            }
        }

        let frameIntervalSec = extractFrameIntervalSec(for: bundle)

        let kymoChannels: [KymographChannel] = bundle.channels.enumerated().map { idx, ch in
            let cals = channelCals[idx]
            let firstCal = cals.first ?? ch.plane.intensityCalibration
            let hasVaryingCal = cals.contains { $0 != firstCal }
            let allInverted = !cals.isEmpty && cals.allSatisfy(\.isInverted)
            let phys = channelPhysical[idx]

            let displayPixels: [UInt16]
            let sharedCal: IntensityCalibration
            let blackPoint: UInt16
            let whitePoint: UInt16

            if hasVaryingCal || channelIsFloat[idx] {
                var lo = Double.infinity
                var hi = -Double.infinity
                for v in phys where v.isFinite {
                    if v < lo { lo = v }
                    if v > hi { hi = v }
                }
                var u16 = [UInt16](repeating: 0, count: phys.count)
                if lo.isFinite && hi.isFinite {
                    let span = hi - lo
                    let invSpan = span > 0 ? (65535.0 / span) : 0.0
                    for i in 0..<phys.count {
                        let v = phys[i]
                        guard v.isFinite else {
                            u16[i] = 0
                            continue
                        }
                        let scaled = span > 0
                            ? UInt16(clamping: Int(min(65535.0, max(0.0, ((v - lo) * invSpan).rounded()))))
                            : 0
                        u16[i] = allInverted ? ~scaled : scaled
                    }
                    sharedCal = IntensityCalibration(
                        scale: span > 0 ? span / 65535.0 : 0.0,
                        offset: lo,
                        sourceType: firstCal.sourceType,
                        isInverted: allInverted
                    )
                } else {
                    sharedCal = IntensityCalibration(
                        scale: 0.0,
                        offset: 0.0,
                        sourceType: firstCal.sourceType,
                        isInverted: allInverted
                    )
                }
                displayPixels = u16
                let stats = HistogramMath.computeStats(pixels: u16)
                let win = HistogramMath.defaultWindow(for: stats)
                blackPoint = win.black
                whitePoint = max(win.white, win.black &+ 1)
            } else {
                displayPixels = channelRawU16[idx]
                sharedCal = firstCal
                blackPoint = ch.display.blackPoint
                whitePoint = ch.display.whitePoint
            }

            return KymographChannel(
                id: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                tintRGB: (Double(ch.display.tint.r), Double(ch.display.tint.g), Double(ch.display.tint.b)),
                pixels: displayPixels,
                blackPoint: blackPoint,
                whitePoint: whitePoint,
                gamma: Double(ch.display.gamma),
                lut: ch.display.lut,
                customLUTName: ch.display.customLUTName,
                customLUTPath: ch.display.customLUTPath,
                physicalValues: phys,
                intensityCalibration: sharedCal
            )
        }

        return KymographResult(
            lineSteps: steps,
            timeFrames: timeFrames,
            pixelStepUm: pixelStepUm,
            frameIntervalSec: frameIntervalSec,
            channels: kymoChannels
        )
    }

    /// Formats a single channel of a `KymographResult` as a CSV matrix (rows = time `T`, columns = space `X`).
    public static func formatKymographCSV(_ result: KymographResult, channelIndex: Int) -> String {
        result.formatCSV(channelIndex: channelIndex)
    }

    /// Extracts physical time-step interval (in seconds) from OME-XML, ImageJ, or Imaris HDF5 metadata when present.
    private static func extractFrameIntervalSec(for bundle: ChannelBundle) -> Double? {
        if let desc = bundle.channels.compactMap(\.plane.metadata.imageDescription).first {
            // 1. OME-XML `TimeIncrement="..."` (+ optional `TimeIncrementUnit="..."`)
            if desc.contains("TimeIncrement"),
               let valMatch = desc.firstMatch(of: /TimeIncrement="([^"]+)"/),
               let rawVal = Double(valMatch.1), rawVal.isFinite, rawVal > 0 {
                let unit = desc.firstMatch(of: /TimeIncrementUnit="([^"]+)"/).map { String($0.1) } ?? "s"
                if let scale = timeUnitToSeconds(unit) {
                    return rawVal * scale
                }
            }
            // 2. ImageJ `finterval=...`
            if desc.hasPrefix("ImageJ=") {
                var interval: Double?
                var unit: String?
                for line in desc.split(whereSeparator: \.isNewline) {
                    let pair = line.split(separator: "=", maxSplits: 1)
                    guard pair.count == 2 else { continue }
                    let k = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
                    let v = pair[1].trimmingCharacters(in: .whitespaces)
                    if k == "finterval", let d = Double(v), d.isFinite, d > 0 {
                        interval = d
                    } else if k == "tunit" {
                        unit = v
                    }
                }
                if let interval {
                    let scale = unit.flatMap(timeUnitToSeconds) ?? 1.0
                    return interval * scale
                }
            }
        }

        // 3. Imaris `.ims` `/DataSetInfo/TimeInfo` (`TimePoint1` / `TimePoint2` timestamps)
        if let url = bundle.sourceURLs.first, url.pathExtension.lowercased() == "ims" {
            let dt: Double? = try? HDF5Bindings.withLibrary(url) { h in
                let file = h.fileOpen(url.path, 0, 0)
                guard file >= 0 else { return nil }
                defer { _ = h.fileClose(file) }
                guard h.linkExists(file, "/DataSetInfo/TimeInfo", 0) > 0 else { return nil }
                let group = h.groupOpen(file, "/DataSetInfo/TimeInfo", 0)
                guard group >= 0 else { return nil }
                defer { _ = h.groupClose(group) }
                guard let t1Str = h.attribute(group, "TimePoint1"),
                      let t2Str = h.attribute(group, "TimePoint2"),
                      let d1 = parseImarisTimestamp(t1Str),
                      let d2 = parseImarisTimestamp(t2Str) else { return nil }
                let diff = d2.timeIntervalSince(d1)
                return (diff.isFinite && diff > 0) ? diff : nil
            }
            if let dt { return dt }
        }
        return nil
    }

    private static func timeUnitToSeconds(_ unit: String) -> Double? {
        switch unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "s", "sec", "secs", "second", "seconds": return 1.0
        case "ms", "msec", "millisecond", "milliseconds": return 1e-3
        case "us", "µs", "μs", "usec", "microsecond", "microseconds": return 1e-6
        case "ns", "nanosecond", "nanoseconds": return 1e-9
        case "min", "mins", "minute", "minutes": return 60.0
        case "h", "hr", "hrs", "hour", "hours": return 3600.0
        default: return nil
        }
    }

    private static func parseImarisTimestamp(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for fmt in ["yyyy-MM-dd HH:mm:ss.SSS", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd'T'HH:mm:ss.SSS", "yyyy-MM-dd'T'HH:mm:ss"] {
            formatter.dateFormat = fmt
            if let d = formatter.date(from: trimmed) { return d }
        }
        return nil
    }
}

// MARK: - Kymograph Data Types

public struct KymographChannel: Identifiable, Sendable {
    public let id: Int
    public let label: String
    public let wavelengthNm: Int?
    public let tintRGB: (Double, Double, Double)
    /// Row-major `(timeFrames × lineSteps)` UInt16 matrix (`pixels[t * lineSteps + x]`).
    public let pixels: [UInt16]
    /// Optional row-major `(timeFrames × lineSteps)` native physical-unit intensity matrix.
    public let physicalValues: [Double]?
    /// Shared intensity calibration mapping display `pixels` back to native physical intensity units.
    public let intensityCalibration: IntensityCalibration
    public let blackPoint: UInt16
    public let whitePoint: UInt16
    public let gamma: Double
    public let lut: ChannelLUT
    public var customLUTName: String? = nil
    public var customLUTPath: String? = nil

    public init(
        id: Int,
        label: String,
        wavelengthNm: Int?,
        tintRGB: (Double, Double, Double),
        pixels: [UInt16],
        blackPoint: UInt16,
        whitePoint: UInt16,
        gamma: Double,
        lut: ChannelLUT,
        customLUTName: String? = nil,
        customLUTPath: String? = nil,
        physicalValues: [Double]? = nil,
        intensityCalibration: IntensityCalibration = .identity
    ) {
        self.id = id
        self.label = label
        self.wavelengthNm = wavelengthNm
        self.tintRGB = tintRGB
        self.pixels = pixels
        self.physicalValues = physicalValues
        self.intensityCalibration = intensityCalibration
        self.blackPoint = blackPoint
        self.whitePoint = whitePoint
        self.gamma = gamma
        self.lut = lut
        self.customLUTName = customLUTName
        self.customLUTPath = customLUTPath
    }
}

public struct KymographResult: Sendable {
    /// X axis: number of 1-px steps along the ruler line.
    public let lineSteps: Int
    /// Y axis: number of timepoints (`T`).
    public let timeFrames: Int
    /// Physical spacing (µm) per line step along the ruler (`nil` when uncalibrated).
    public let pixelStepUm: Double?
    /// Physical frame interval (seconds) between consecutive timepoints (`nil` when unavailable).
    public let frameIntervalSec: Double?
    public let channels: [KymographChannel]

    public init(
        lineSteps: Int,
        timeFrames: Int,
        pixelStepUm: Double?,
        frameIntervalSec: Double?,
        channels: [KymographChannel]
    ) {
        self.lineSteps = lineSteps
        self.timeFrames = timeFrames
        self.pixelStepUm = pixelStepUm
        self.frameIntervalSec = frameIntervalSec
        self.channels = channels
    }

    /// Computes displacement and velocity along a drawn segment `(x0, t0) → (x1, t1)` on the kymograph.
    public func velocity(
        from p0: CGPoint,
        to p1: CGPoint
    ) -> (
        dxPx: Double,
        dxUm: Double?,
        dtFrames: Double,
        dtSec: Double?,
        pxPerFrame: Double?,
        umPerSec: Double?
    ) {
        let dxPx = Double(p1.x - p0.x)
        let dtFrames = Double(p1.y - p0.y)
        let dxUm: Double? = pixelStepUm.flatMap { ($0.isFinite && $0 > 0) ? dxPx * $0 : nil }
        let dtSec: Double? = frameIntervalSec.flatMap { ($0.isFinite && $0 > 0) ? dtFrames * $0 : nil }
        let pxPerFrame: Double? = abs(dtFrames) > 1e-9 ? (dxPx / dtFrames) : nil
        let umPerSec: Double? = {
            guard let dxUm, let dtSec, abs(dtSec) > 1e-12 else { return nil }
            return dxUm / dtSec
        }()
        return (dxPx: dxPx, dxUm: dxUm, dtFrames: dtFrames, dtSec: dtSec, pxPerFrame: pxPerFrame, umPerSec: umPerSec)
    }

    /// Renders an additive sRGB composite `CGImage` (`width = lineSteps`, `height = timeFrames`)
    /// honoring each channel's `(blackPoint, whitePoint, gamma, lut, tintRGB)`.
    public func renderCompositeCGImage(visibleChannelIndices: Set<Int>? = nil) -> CGImage? {
        guard lineSteps > 0, timeFrames > 0 else { return nil }
        let total = lineSteps * timeFrames
        var accum = [SIMD3<Float>](repeating: .zero, count: total)

        let activeChannels: [KymographChannel]
        if let visible = visibleChannelIndices {
            activeChannels = channels.filter { visible.contains($0.id) }
        } else {
            activeChannels = channels
        }

        for ch in activeChannels {
            let lo = Float(ch.blackPoint)
            let invSpan = 1.0 / Float(max(1, Int(ch.whitePoint) - Int(ch.blackPoint)))
            let g = Float(max(0.05, ch.gamma))
            let isLinearGamma = abs(g - 1.0) < 1e-4
            let tint = SIMD3<Float>(Float(ch.tintRGB.0), Float(ch.tintRGB.1), Float(ch.tintRGB.2))
            let customLUT = FijiLUTLibrary.lookup(name: ch.customLUTName, path: ch.customLUTPath)
            let count = min(total, ch.pixels.count)

            ch.pixels.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                for i in 0..<count {
                    let norm = min(max((Float(base[i]) - lo) * invSpan, 0), 1)
                    let t = isLinearGamma ? norm : powf(norm, g)
                    let rgb: SIMD3<Float>
                    if let customLUT {
                        rgb = customLUT.sample(t)
                    } else {
                        rgb = switch ch.lut {
                        case .tint: tint * t
                        case .grayscale: SIMD3<Float>(t, t, t)
                        case .invertedGray: SIMD3<Float>(1 - t, 1 - t, 1 - t)
                        case .fire: ChannelLUT.evaluateFire(t)
                        case .viridis: ChannelLUT.evaluateViridis(t)
                        case .cyanHot: ChannelLUT.evaluateCyanHot(t)
                        }
                    }
                    accum[i] += rgb
                }
            }
        }

        var rgba = [UInt8](repeating: 0, count: total * 4)
        for i in 0..<total {
            let c = accum[i]
            let p = i * 4
            rgba[p] = UInt8(min(255, max(0, Int((min(max(c.x, 0), 1) * 255).rounded()))))
            rgba[p + 1] = UInt8(min(255, max(0, Int((min(max(c.y, 0), 1) * 255).rounded()))))
            rgba[p + 2] = UInt8(min(255, max(0, Int((min(max(c.z, 0), 1) * 255).rounded()))))
            rgba[p + 3] = 255
        }

        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB() as CGColorSpace? else {
            return nil
        }
        return CGImage(
            width: lineSteps,
            height: timeFrames,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: lineSteps * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    /// Formats a single channel's `(timeFrames × lineSteps)` kymograph matrix as CSV.
    public func formatCSV(channelIndex: Int) -> String {
        guard let ch = channels.first(where: { $0.id == channelIndex })
            ?? (channels.indices.contains(channelIndex) ? channels[channelIndex] : nil),
              lineSteps > 0, timeFrames > 0 else {
            return ""
        }

        var header: [String] = ["frame_t"]
        let validDt = frameIntervalSec.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        if validDt != nil { header.append("time_s") }
        let validDx = pixelStepUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        for x in 0..<lineSteps {
            if let stepUm = validDx {
                header.append(String(format: "x_%d_%.3fum", x, Double(x) * stepUm))
            } else {
                header.append("x_\(x)_px")
            }
        }

        var lines: [String] = [header.joined(separator: ",")]
        lines.reserveCapacity(timeFrames + 1)
        for t in 0..<timeFrames {
            var cols: [String] = ["\(t)"]
            cols.reserveCapacity(header.count)
            if let dt = validDt {
                cols.append(String(format: "%.4f", Double(t) * dt))
            }
            let rowBase = t * lineSteps
            for x in 0..<lineSteps {
                let idx = rowBase + x
                if let phys = ch.physicalValues, idx < phys.count {
                    let v = phys[idx]
                    if !v.isFinite {
                        cols.append("NaN")
                    } else if ch.intensityCalibration.isIdentity && abs(v - v.rounded()) < 1e-9 {
                        cols.append("\(Int64(v.rounded()))")
                    } else {
                        cols.append(String(format: "%.8g", v))
                    }
                } else if idx < ch.pixels.count {
                    if ch.intensityCalibration.isIdentity {
                        cols.append("\(ch.pixels[idx])")
                    } else {
                        let v = ch.intensityCalibration.physicalValue(forUInt16: ch.pixels[idx])
                        cols.append(v.isFinite ? String(format: "%.8g", v) : "NaN")
                    }
                } else {
                    cols.append("0")
                }
            }
            lines.append(cols.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
