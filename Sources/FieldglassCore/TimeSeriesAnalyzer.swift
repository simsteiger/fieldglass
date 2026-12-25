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
            self.normalizedByT = meanByT.map { $0 / f0 }
            let last = meanByT.last ?? f0
            self.retentionFraction = last / f0
        } else {
            self.normalizedByT = [Double](repeating: 0.0, count: meanByT.count)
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
                let m = t < c.meanByT.count ? c.meanByT[t] : 0
                let n = t < c.normalizedByT.count ? c.normalizedByT[t] : 0
                cols.append(String(format: "%.2f", m))
                cols.append(String(format: "%.4f", n))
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

    /// Computes live per-channel mean intensity over every timepoint `0..<sizeT` (for Full Image or a cropped ROI)
    /// directly from the underlying multi-T `.ims` / OME-TIFF stack!
    public static func computeLiveTrajectory(
        bundle: ChannelBundle,
        zIndex: Int,
        isMIP: Bool,
        roiRect: CGRect? = nil,
        scopeLabel: String = "Full Image"
    ) -> TimeSeriesProfile? {
        guard let dims = bundle.stackDimensions, dims.sizeT >= 2 else { return nil }
        let urls = bundle.sourceURLs.isEmpty ? bundle.channels.map(\.plane.url) : bundle.sourceURLs
        let chCount = bundle.channels.count
        guard chCount > 0 else { return nil }

        let w = bundle.width, h = bundle.height
        let x0 = roiRect.map { max(0, min(w - 1, Int(floor($0.minX)))) } ?? 0
        let y0 = roiRect.map { max(0, min(h - 1, Int(floor($0.minY)))) } ?? 0
        let x1 = roiRect.map { max(x0, min(w - 1, Int(ceil($0.maxX)) - 1)) } ?? (w - 1)
        let y1 = roiRect.map { max(y0, min(h - 1, Int(ceil($0.maxY)) - 1)) } ?? (h - 1)
        // Strided sampling on huge frames so 50+ frames stay responsive (~150 ms total!)
        let strideStep = max(1, Int(((Double((x1 - x0 + 1) * (y1 - y0 + 1)) / 250_000.0).squareRoot()).rounded(.down)))

        var perChannelMeans: [[Double]] = Array(repeating: [Double](repeating: 0, count: dims.sizeT), count: chCount)
        for t in 0..<dims.sizeT {
            guard let frameBundle = try? ChannelLoader.load(urls: urls, zIndex: zIndex, tIndex: t, mip: isMIP, includeDIPSContext: false) else { continue }
            for c in 0..<min(chCount, frameBundle.channels.count) {
                let plane = frameBundle.channels[c].plane
                guard plane.width == w, plane.height == h else { continue }
                var sum: Double = 0
                var cnt = 0
                plane.pixels.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    var y = y0
                    while y <= y1 {
                        let row = y * w
                        var x = x0
                        while x <= x1 {
                            sum += Double(base[row + x])
                            cnt += 1
                            x += strideStep
                        }
                        y += strideStep
                    }
                }
                perChannelMeans[c][t] = cnt > 0 ? (sum / Double(cnt)) : 0
            }
        }

        let curves = bundle.channels.enumerated().map { idx, ch in
            TimeSeriesChannelCurve(channelIndex: idx, label: ch.label, tint: ch.display.tint, meanByT: perChannelMeans[idx])
        }
        return TimeSeriesProfile(sourceLabel: "Live 5D Stack", scopeLabel: scopeLabel, frameCount: dims.sizeT, curves: curves)
    }
}
