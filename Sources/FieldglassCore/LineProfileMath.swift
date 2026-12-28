import Foundation

// MARK: - 1D Ruler Line Profile Peak Detection & Half-Maximum FWHM Measurement

public struct LineProfilePeak: Identifiable, Equatable, Sendable {
    public let id: Int
    /// Subpixel parabolic peak position along the profile (px).
    public let index: Double
    public let peakValue: Double
    public let baselineValue: Double
    public let prominence: Double
    /// Full Width at Half Maximum in pixels (`rightHalfMaxPx - leftHalfMaxPx`).
    public let fwhmPx: Double?
    public let leftHalfMaxPx: Double?
    public let rightHalfMaxPx: Double?

    public init(
        id: Int,
        index: Double,
        peakValue: Double,
        baselineValue: Double,
        prominence: Double,
        fwhmPx: Double?,
        leftHalfMaxPx: Double?,
        rightHalfMaxPx: Double?
    ) {
        self.id = id
        self.index = index
        self.peakValue = peakValue
        self.baselineValue = baselineValue
        self.prominence = prominence
        self.fwhmPx = fwhmPx
        self.leftHalfMaxPx = leftHalfMaxPx
        self.rightHalfMaxPx = rightHalfMaxPx
    }
}

public struct ChannelLineProfileAnalysis: Equatable, Sendable {
    public let channelIndex: Int
    /// Top prominent local maxima sorted descending by prominence (up to `maxPeaks`).
    public let peaks: [LineProfilePeak]
    public let primaryPeak: LineProfilePeak?
    /// Distance in pixels between the two most prominent peaks (`nil` when fewer than 2 peaks).
    public let peakToPeakPx: Double?
    /// Primary peak FWHM converted to µm (`nil` when uncalibrated or no valid FWHM).
    public let fwhmUm: Double?
    /// Peak-to-peak distance converted to µm (`nil` when uncalibrated or fewer than 2 peaks).
    public let peakToPeakUm: Double?

    public init(
        channelIndex: Int,
        peaks: [LineProfilePeak],
        primaryPeak: LineProfilePeak?,
        peakToPeakPx: Double?,
        fwhmUm: Double?,
        peakToPeakUm: Double?
    ) {
        self.channelIndex = channelIndex
        self.peaks = peaks
        self.primaryPeak = primaryPeak
        self.peakToPeakPx = peakToPeakPx
        self.fwhmUm = fwhmUm
        self.peakToPeakUm = peakToPeakUm
    }
}

public enum LineProfileMath {

    /// Fast (< 0.1 ms) 1D peak detection and FWHM measurement along a ruler intensity profile.
    ///
    /// Algorithm:
    /// 1. 10th-percentile baseline and robust 2nd-difference / lower-half noise estimate.
    /// 2. Interior local maxima detection (including flat-top plateaus) filtered by topographic
    ///    prominence `>= max(0.10 * dynamicRange, 3 * noise)`.
    /// 3. 3-point quadratic subpixel peak position refinement.
    /// 4. Linear half-maximum crossing interpolation on both flanks (`fwhmPx = right - left`).
    /// 5. Peak-to-peak distance between the two most prominent peaks.
    public static func analyze(
        values: [Double],
        channelIndex: Int,
        pixelStepUm: Double? = nil,
        maxPeaks: Int = 5
    ) -> ChannelLineProfileAnalysis {
        let validStepUm: Double? = pixelStepUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let n = values.count
        guard n >= 3, maxPeaks > 0 else {
            return ChannelLineProfileAnalysis(
                channelIndex: channelIndex,
                peaks: [],
                primaryPeak: nil,
                peakToPeakPx: nil,
                fwhmUm: nil,
                peakToPeakUm: nil
            )
        }

        // Sanitize any non-finite samples so sorting, differences, and interpolation never produce NaN.
        var finiteValues: [Double] = []
        finiteValues.reserveCapacity(n)
        for v in values where v.isFinite { finiteValues.append(v) }
        guard finiteValues.count >= 3 else {
            return ChannelLineProfileAnalysis(
                channelIndex: channelIndex,
                peaks: [],
                primaryPeak: nil,
                peakToPeakPx: nil,
                fwhmUm: nil,
                peakToPeakUm: nil
            )
        }

        finiteValues.sort()
        let fCount = finiteValues.count
        let baseline = percentile(sorted: finiteValues, fraction: 0.10)
        let maxVal = finiteValues[fCount - 1]
        let dynamicRange = maxVal - baseline
        guard dynamicRange > 1e-12 else {
            return ChannelLineProfileAnalysis(
                channelIndex: channelIndex,
                peaks: [],
                primaryPeak: nil,
                peakToPeakPx: nil,
                fwhmUm: nil,
                peakToPeakUm: nil
            )
        }

        let clean: [Double] = values.map { $0.isFinite ? $0 : baseline }
        let noise = estimateNoiseSigma(clean: clean, sorted: finiteValues)
        let minProminence = max(0.10 * dynamicRange, 3.0 * noise)

        // Discover interior local maxima, collapsing flat-top plateaus into single candidate peaks.
        struct Candidate {
            let subpixelIndex: Double
            let peakValue: Double
            let prominence: Double
            let leftIdx: Int
            let rightIdx: Int
        }

        var candidates: [Candidate] = []
        var idx = 1
        while idx < n - 1 {
            let v = clean[idx]
            if v > clean[idx - 1] {
                var right = idx
                while right + 1 < n - 1 && clean[right + 1] == v {
                    right += 1
                }
                if v > clean[right + 1] {
                    // Exact topographic prominence: drop to deepest valley before meeting a strictly taller peak.
                    var leftMin = v
                    var i = idx - 1
                    while i >= 0 {
                        let lv = clean[i]
                        if lv < leftMin { leftMin = lv }
                        if lv > v { break }
                        i -= 1
                    }
                    var rightMin = v
                    var j = right + 1
                    while j < n {
                        let rv = clean[j]
                        if rv < rightMin { rightMin = rv }
                        if rv > v { break }
                        j += 1
                    }
                    let keyCol = max(leftMin, rightMin)
                    let prominence = v - keyCol

                    if prominence >= minProminence && v > baseline {
                        let subpixelPos: Double
                        if idx == right {
                            let yL = clean[idx - 1]
                            let y0 = v
                            let yR = clean[idx + 1]
                            let denom = yL - 2.0 * y0 + yR
                            if denom < -1e-12 {
                                let delta = min(0.5, max(-0.5, 0.5 * (yL - yR) / denom))
                                subpixelPos = Double(idx) + delta
                            } else {
                                subpixelPos = Double(idx)
                            }
                        } else {
                            subpixelPos = 0.5 * Double(idx + right)
                        }
                        candidates.append(Candidate(
                            subpixelIndex: subpixelPos,
                            peakValue: v,
                            prominence: prominence,
                            leftIdx: idx,
                            rightIdx: right
                        ))
                    }
                }
                idx = right + 1
            } else {
                idx += 1
            }
        }

        guard !candidates.isEmpty else {
            return ChannelLineProfileAnalysis(
                channelIndex: channelIndex,
                peaks: [],
                primaryPeak: nil,
                peakToPeakPx: nil,
                fwhmUm: nil,
                peakToPeakUm: nil
            )
        }

        candidates.sort { a, b in
            if a.prominence != b.prominence { return a.prominence > b.prominence }
            if a.peakValue != b.peakValue { return a.peakValue > b.peakValue }
            return a.subpixelIndex < b.subpixelIndex
        }

        let topCandidates = candidates.prefix(maxPeaks)
        var peaks: [LineProfilePeak] = []
        peaks.reserveCapacity(topCandidates.count)

        for (rank, cand) in topCandidates.enumerated() {
            let halfMax = baseline + 0.5 * (cand.peakValue - baseline)

            // Left flank linear crossing interpolation (stop if signal rises above this peak first).
            var leftCross: Double? = nil
            var li = cand.leftIdx - 1
            while li >= 0 {
                let lv = clean[li]
                if lv > cand.peakValue { break }
                if lv <= halfMax {
                    let rv = clean[li + 1]
                    let span = rv - lv
                    let frac = span > 1e-12 ? (halfMax - lv) / span : 0.0
                    leftCross = Double(li) + min(1.0, max(0.0, frac))
                    break
                }
                li -= 1
            }

            // Right flank linear crossing interpolation (stop if signal rises above this peak first).
            var rightCross: Double? = nil
            var ri = cand.rightIdx + 1
            while ri < n {
                let rv = clean[ri]
                if rv > cand.peakValue { break }
                if rv <= halfMax {
                    let lv = clean[ri - 1]
                    let span = lv - rv
                    let frac = span > 1e-12 ? (lv - halfMax) / span : 0.0
                    rightCross = Double(ri - 1) + min(1.0, max(0.0, frac))
                    break
                }
                ri += 1
            }

            let fwhmPx: Double?
            if let l = leftCross, let r = rightCross, r > l {
                fwhmPx = r - l
            } else {
                fwhmPx = nil
            }

            peaks.append(LineProfilePeak(
                id: rank,
                index: cand.subpixelIndex,
                peakValue: cand.peakValue,
                baselineValue: baseline,
                prominence: cand.prominence,
                fwhmPx: fwhmPx,
                leftHalfMaxPx: leftCross,
                rightHalfMaxPx: rightCross
            ))
        }

        let primary = peaks.first
        let peakToPeakPx: Double? = peaks.count >= 2 ? abs(peaks[0].index - peaks[1].index) : nil
        let fwhmUm: Double? = {
            guard let f = primary?.fwhmPx, let step = validStepUm else { return nil }
            return f * step
        }()
        let peakToPeakUm: Double? = {
            guard let p2p = peakToPeakPx, let step = validStepUm else { return nil }
            return p2p * step
        }()

        return ChannelLineProfileAnalysis(
            channelIndex: channelIndex,
            peaks: peaks,
            primaryPeak: primary,
            peakToPeakPx: peakToPeakPx,
            fwhmUm: fwhmUm,
            peakToPeakUm: peakToPeakUm
        )
    }

    /// Linearly interpolated quantile on a non-empty sorted array.
    private static func percentile(sorted: [Double], fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let f = min(1.0, max(0.0, fraction))
        let pos = f * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = min(sorted.count - 1, lo + 1)
        let frac = pos - Double(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }

    /// Robust 1D white-noise sigma estimator combining 2nd-difference MAD (`|v[i-1] - 2v[i] + v[i+1]| / sqrt(6)`)
    /// with lower-half spread (`(p50 - p16) / 0.9945`) so neither narrow noiseless peaks nor sloped fluorescence
    /// structures inflate the noise floor.
    private static func estimateNoiseSigma(clean: [Double], sorted: [Double]) -> Double {
        let n = clean.count
        guard n >= 5 else { return 0.0 }

        var absD2: [Double] = []
        absD2.reserveCapacity(n - 2)
        for i in 1..<(n - 1) {
            absD2.append(abs(clean[i - 1] - 2.0 * clean[i] + clean[i + 1]))
        }
        absD2.sort()
        let medD2 = percentile(sorted: absD2, fraction: 0.5)
        // For N(0, sigma^2), std(v[i-1] - 2v[i] + v[i+1]) = sqrt(6) * sigma,
        // and median(|Z|) = 0.67448975 * sqrt(6) * sigma = 1.65215567 * sigma.
        let sigmaD2 = medD2 / 1.6521556713167054

        let p50 = percentile(sorted: sorted, fraction: 0.50)
        let p16 = percentile(sorted: sorted, fraction: 0.16)
        let lowerHalfSigma = max(0.0, (p50 - p16) / 0.994457883209753)

        return min(sigmaD2, lowerHalfSigma)
    }
}
