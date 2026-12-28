import Accelerate
import Darwin
import Foundation

// MARK: - Single-Image Multi-Channel QC & Searchable Raw Metadata Engine

public struct ChannelQCReport: Identifiable, Equatable, Sendable {
    public let id: Int
    public let label: String
    public let wavelengthNm: Int?
    public let estimatedSNR: Double
    public let bgMode: Double
    public let bgSigma: Double
    public let saturatedPercent: Double
    public let dynamicRangeUsedPct: Double
    /// Outer-corners / center ratio on the upper signal envelope (`1.0` = flat; `< 0.75` = vignetted).
    public let radialVignettingRatio: Double
    /// Subpixel shift `(dx, dy)` relative to the reference channel (`nil` for the reference channel).
    public let shiftFromRefPx: (dx: Double, dy: Double)?
    /// Calibrated shift magnitude `hypot(dx * pxX, dy * pxY) * 1000` in nm (`nil` when ref or uncalibrated).
    public let shiftFromRefNm: Double?
    /// Summary status chip: `"Healthy"`, `"Clipped"`, `"Low SNR"`, `"Vignetted"`, or `"Shift"`.
    public let statusLabel: String

    public init(
        id: Int,
        label: String,
        wavelengthNm: Int?,
        estimatedSNR: Double,
        bgMode: Double,
        bgSigma: Double,
        saturatedPercent: Double,
        dynamicRangeUsedPct: Double,
        radialVignettingRatio: Double,
        shiftFromRefPx: (dx: Double, dy: Double)?,
        shiftFromRefNm: Double?,
        statusLabel: String
    ) {
        self.id = id
        self.label = label
        self.wavelengthNm = wavelengthNm
        self.estimatedSNR = estimatedSNR
        self.bgMode = bgMode
        self.bgSigma = bgSigma
        self.saturatedPercent = saturatedPercent
        self.dynamicRangeUsedPct = dynamicRangeUsedPct
        self.radialVignettingRatio = radialVignettingRatio
        self.shiftFromRefPx = shiftFromRefPx
        self.shiftFromRefNm = shiftFromRefNm
        self.statusLabel = statusLabel
    }

    public static func == (lhs: ChannelQCReport, rhs: ChannelQCReport) -> Bool {
        let sameShift: Bool = switch (lhs.shiftFromRefPx, rhs.shiftFromRefPx) {
        case (.none, .none): true
        case (.some(let a), .some(let b)): a.dx == b.dx && a.dy == b.dy
        default: false
        }
        return lhs.id == rhs.id
            && lhs.label == rhs.label
            && lhs.wavelengthNm == rhs.wavelengthNm
            && lhs.estimatedSNR == rhs.estimatedSNR
            && lhs.bgMode == rhs.bgMode
            && lhs.bgSigma == rhs.bgSigma
            && lhs.saturatedPercent == rhs.saturatedPercent
            && lhs.dynamicRangeUsedPct == rhs.dynamicRangeUsedPct
            && lhs.radialVignettingRatio == rhs.radialVignettingRatio
            && sameShift
            && lhs.shiftFromRefNm == rhs.shiftFromRefNm
            && lhs.statusLabel == rhs.statusLabel
    }
}

public struct FocusCurveResult: Equatable, Sendable {
    public let channelIndex: Int
    /// Normalized Tenengrad sharpness per Z slice (`0 ..< sizeZ`), scaled to `[0, 1]`.
    public let scores: [Double]
    public let bestZIndex: Int
    public let peakToMedianRatio: Double

    public init(
        channelIndex: Int,
        scores: [Double],
        bestZIndex: Int,
        peakToMedianRatio: Double
    ) {
        self.channelIndex = channelIndex
        self.scores = scores
        self.bestZIndex = bestZIndex
        self.peakToMedianRatio = peakToMedianRatio
    }
}

public struct RawMetadataEntry: Identifiable, Equatable, Sendable {
    public let id: String
    /// Section bucket: `"TIFF Tags"`, `"OME-XML"`, `"ImageJ"`, `"Imaris HDF5"`, `"OME-Zarr"`, or `"Calibration"`.
    public let section: String
    public let key: String
    public let value: String

    public init(id: String, section: String, key: String, value: String) {
        self.id = id
        self.section = section
        self.key = key
        self.value = value
    }
}

public enum ImageQCEngine {

    // MARK: - 1. Best-Focus Z (Strided Tenengrad Sharpness)

    /// Fast strided Tenengrad sharpness (`mean(gx^2 + gy^2)` using 3×3 Sobel operators) on a single plane.
    public static func focusSharpness(of plane: TIFFPlane) -> Double {
        let w = plane.width
        let h = plane.height
        guard w >= 3, h >= 3, plane.pixels.count >= w * h else { return 0.0 }

        let interiorCount = (w - 2) * (h - 2)
        let step = max(1, Int((Double(interiorCount) / 250_000.0).squareRoot().rounded(.down)))

        var sum = 0.0
        var count = 0
        plane.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var y = 1
            let yLimit = h - 1
            let xLimit = w - 1
            while y < yLimit {
                let rPrev = (y - 1) * w
                let rCurr = y * w
                let rNext = (y + 1) * w
                var x = 1
                while x < xLimit {
                    let p00 = Double(base[rPrev + x - 1])
                    let p01 = Double(base[rPrev + x])
                    let p02 = Double(base[rPrev + x + 1])
                    let p10 = Double(base[rCurr + x - 1])
                    let p12 = Double(base[rCurr + x + 1])
                    let p20 = Double(base[rNext + x - 1])
                    let p21 = Double(base[rNext + x])
                    let p22 = Double(base[rNext + x + 1])

                    let gx = (-p00 + p02) + 2.0 * (-p10 + p12) + (-p20 + p22)
                    let gy = (-p00 - 2.0 * p01 - p02) + (p20 + 2.0 * p21 + p22)
                    sum += gx * gx + gy * gy
                    count &+= 1
                    x += step
                }
                y += step
            }
        }
        return count > 0 ? (sum / Double(count)) : 0.0
    }

    /// Computes normalized Tenengrad sharpness across all Z slices of a multi-Z stack (`TIFF` / `.ims` / `OME-Zarr`)
    /// and identifies `bestZIndex` and `peakToMedianRatio`.
    public static func computeFocusCurve(
        bundle: ChannelBundle,
        channelIndex: Int,
        tIndex: Int = 0
    ) async -> FocusCurveResult? {
        guard let dims = bundle.stackDimensions,
              dims.sizeZ >= 2,
              bundle.channels.indices.contains(channelIndex) else {
            return nil
        }

        let sizeZ = dims.sizeZ
        let clampedT = min(max(0, tIndex), max(0, dims.sizeT - 1))
        let urls = bundle.sourceURLs
        var rawScores = [Double](repeating: 0.0, count: sizeZ)
        var loadedAny = false

        if bundle.fileFormat == "IMS", let imsURL = urls.first,
           let idx = try? IMSReader.inspectStack(url: imsURL),
           channelIndex < idx.sizeC, clampedT < idx.sizeT {
            for z in 0..<min(sizeZ, idx.sizeZ) {
                if Task.isCancelled { return nil }
                if let plane = try? IMSReader.readPlane(index: idx, channel: channelIndex, zIndex: z, tIndex: clampedT, mip: false) {
                    rawScores[z] = focusSharpness(of: plane)
                    loadedAny = true
                }
            }
        } else if bundle.fileFormat == "OME-Zarr", let zarrURL = urls.first {
            for z in 0..<sizeZ {
                if Task.isCancelled { return nil }
                if let sliceBundle = try? OMEZarrReader.load(url: zarrURL, zIndex: z, tIndex: clampedT),
                   channelIndex < sliceBundle.channels.count {
                    rawScores[z] = focusSharpness(of: sliceBundle.channels[channelIndex].plane)
                    loadedAny = true
                }
            }
        } else if bundle.fileFormat != "NumPy .npy", !urls.isEmpty {
            if urls.count == 1, let idx = try? TIFFReader.inspectStack(url: urls[0]), idx.sizeZ >= 2 {
                let effectiveC = min(channelIndex, max(0, idx.sizeC - 1))
                for z in 0..<min(sizeZ, idx.sizeZ) {
                    if Task.isCancelled { return nil }
                    let page = idx.pageIndex(c: effectiveC, z: z, t: clampedT)
                    if page >= 0, let plane = try? TIFFReader.readPlane(index: idx, pageIndex: page) {
                        rawScores[z] = focusSharpness(of: plane)
                        loadedAny = true
                    }
                }
            } else {
                let chURL = bundle.channels[channelIndex].plane.url
                if let idx = try? TIFFReader.inspectStack(url: chURL), idx.sizeZ >= 2 {
                    for z in 0..<min(sizeZ, idx.sizeZ) {
                        if Task.isCancelled { return nil }
                        let page = idx.pageIndex(c: 0, z: z, t: clampedT)
                        if page >= 0, let plane = try? TIFFReader.readPlane(index: idx, pageIndex: page) {
                            rawScores[z] = focusSharpness(of: plane)
                            loadedAny = true
                        }
                    }
                }
            }
        }

        // Generic fallback (e.g. NumPy 3D stacks or unsupported direct-slice containers)
        if !loadedAny {
            for z in 0..<sizeZ {
                if Task.isCancelled { return nil }
                if let sliceBundle = try? ChannelLoader.loadSlice(of: bundle, zIndex: z, tIndex: clampedT, mip: false),
                   channelIndex < sliceBundle.channels.count {
                    rawScores[z] = focusSharpness(of: sliceBundle.channels[channelIndex].plane)
                    loadedAny = true
                }
            }
        }

        guard loadedAny else { return nil }

        var bestZ = 0
        var maxScore = rawScores[0]
        for z in 1..<sizeZ {
            if rawScores[z] > maxScore {
                maxScore = rawScores[z]
                bestZ = z
            }
        }

        let normalized: [Double] = maxScore > 0
            ? rawScores.map { $0 / maxScore }
            : [Double](repeating: 0.0, count: sizeZ)

        let sorted = rawScores.sorted()
        let mid = sorted.count / 2
        let medianScore = (sorted.count % 2 == 0)
            ? 0.5 * (sorted[mid - 1] + sorted[mid])
            : sorted[mid]
        let peakToMedian: Double
        if medianScore > 1e-12 {
            peakToMedian = maxScore / medianScore
        } else {
            peakToMedian = maxScore > 0 ? maxScore : 1.0
        }

        return FocusCurveResult(
            channelIndex: channelIndex,
            scores: normalized,
            bestZIndex: bestZ,
            peakToMedianRatio: peakToMedian
        )
    }

    // MARK: - 2. Radial Illumination Vignetting

    /// Compares the 95th-percentile upper signal envelope in the 4 outer corners (median across corners)
    /// against the central 25% region (`1.0` = flat illumination; `< 0.75` = vignetted roll-off).
    public static func radialVignettingRatio(of plane: TIFFPlane) -> Double {
        let w = plane.width
        let h = plane.height
        guard w >= 16, h >= 16, plane.pixels.count >= w * h else { return 1.0 }

        // Detect detached border zero-padding (e.g. rotated stitch margins) so empty padding doesn't fake vignetting.
        let skipZeros = hasDetachedZeroBorder(plane: plane)

        // Central 25% area: [w/4 ..< 3w/4] × [h/4 ..< 3h/4]
        let cx0 = w / 4
        let cx1 = w - cx0
        let cy0 = h / 4
        let cy1 = h - cy0
        let centerEnvelope = regionPercentile95(
            plane: plane, x0: cx0, x1: cx1, y0: cy0, y1: cy1, skipZeros: skipZeros
        )
        guard centerEnvelope > 1e-9 else { return 1.0 }

        // 4 outer corners (each 1/6th width × 1/6th height along the extreme optical corners)
        let cw = max(4, w / 6)
        let ch = max(4, h / 6)
        var corners = [
            regionPercentile95(plane: plane, x0: 0, x1: cw, y0: 0, y1: ch, skipZeros: skipZeros),
            regionPercentile95(plane: plane, x0: w - cw, x1: w, y0: 0, y1: ch, skipZeros: skipZeros),
            regionPercentile95(plane: plane, x0: 0, x1: cw, y0: h - ch, y1: h, skipZeros: skipZeros),
            regionPercentile95(plane: plane, x0: w - cw, x1: w, y0: h - ch, y1: h, skipZeros: skipZeros),
        ]
        corners.sort()
        // Median of the 4 corner envelopes ignores a single off-tissue corner while capturing true radial roll-off.
        let cornerEnvelope = 0.5 * (corners[1] + corners[2])
        return max(0.0, cornerEnvelope / centerEnvelope)
    }

    private static func hasDetachedZeroBorder(plane: TIFFPlane) -> Bool {
        let n = plane.pixels.count
        guard n > 0 else { return false }
        let strideStep = max(1, n / 16_384)
        var zeros = 0
        var nonZeros = 0
        var minNonZero: UInt16 = .max
        plane.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var i = 0
            while i < n {
                let v = base[i]
                if v == 0 {
                    zeros &+= 1
                } else {
                    nonZeros &+= 1
                    if v < minNonZero { minNonZero = v }
                }
                i += strideStep
            }
        }
        let sampled = zeros + nonZeros
        return zeros > 0 && nonZeros > 0 && zeros < max(1, sampled / 5) && minNonZero > 32
    }

    private static func regionPercentile95(
        plane: TIFFPlane,
        x0: Int,
        x1: Int,
        y0: Int,
        y1: Int,
        skipZeros: Bool
    ) -> Double {
        let rw = x1 - x0
        let rh = y1 - y0
        guard rw > 0, rh > 0 else { return 0.0 }
        let area = rw * rh
        let step = max(1, Int((Double(area) / 65_536.0).squareRoot().rounded(.down)))
        let w = plane.width

        var samples: [UInt16] = []
        samples.reserveCapacity(min(area, 65_536))
        plane.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            var y = y0
            while y < y1 {
                let row = y * w
                var x = x0
                while x < x1 {
                    let v = base[row + x]
                    if !skipZeros || v != 0 {
                        samples.append(v)
                    }
                    x += step
                }
                y += step
            }
        }
        guard !samples.isEmpty else { return 0.0 }
        samples.sort()
        let idx = min(samples.count - 1, max(0, Int((0.95 * Double(samples.count - 1)).rounded())))
        return Double(samples[idx])
    }

    // MARK: - 3. Inter-Channel Chromatic Shift (vDSP 2D FFT Phase Correlation)

    /// Measures subpixel lateral chromatic shift `(dx, dy)` of `moving` relative to `reference`
    /// via `Accelerate` (`vDSP`) 2D FFT phase correlation on a central `512×512` (or `256×256`) crop.
    /// Positive `(dx, dy)` means features in `moving` are shifted right/down relative to `reference`.
    public static func chromaticShiftPx(reference: TIFFPlane, moving: TIFFPlane) -> (dx: Double, dy: Double)? {
        let w = reference.width
        let h = reference.height
        guard w == moving.width, h == moving.height,
              reference.pixels.count >= w * h, moving.pixels.count >= w * h else {
            return nil
        }

        let minEdge = min(w, h)
        let log2n: Int
        if minEdge >= 512 { log2n = 9 }
        else if minEdge >= 256 { log2n = 8 }
        else if minEdge >= 128 { log2n = 7 }
        else if minEdge >= 64 { log2n = 6 }
        else if minEdge >= 32 { log2n = 5 }
        else { return nil }

        let n = 1 << log2n
        let count = n * n
        let x0 = (w - n) / 2
        let y0 = (h - n) / 2

        var refReal = [Float](repeating: 0, count: count)
        var movReal = [Float](repeating: 0, count: count)

        reference.pixels.withUnsafeBufferPointer { rBuf in
            moving.pixels.withUnsafeBufferPointer { mBuf in
                guard let rb = rBuf.baseAddress, let mb = mBuf.baseAddress else { return }
                for row in 0..<n {
                    let srcRow = (y0 + row) * w + x0
                    let dstRow = row * n
                    for col in 0..<n {
                        refReal[dstRow + col] = Float(rb[srcRow + col])
                        movReal[dstRow + col] = Float(mb[srcRow + col])
                    }
                }
            }
        }

        // Remove DC mean and verify non-flat signal in both crops.
        var refMean: Float = 0
        var movMean: Float = 0
        vDSP_meanv(refReal, 1, &refMean, vDSP_Length(count))
        vDSP_meanv(movReal, 1, &movMean, vDSP_Length(count))
        var negRefMean = -refMean
        var negMovMean = -movMean
        vDSP_vsadd(refReal, 1, &negRefMean, &refReal, 1, vDSP_Length(count))
        vDSP_vsadd(movReal, 1, &negMovMean, &movReal, 1, vDSP_Length(count))

        var refSqSum: Float = 0
        var movSqSum: Float = 0
        vDSP_svesq(refReal, 1, &refSqSum, vDSP_Length(count))
        vDSP_svesq(movReal, 1, &movSqSum, vDSP_Length(count))
        guard refSqSum > 1e-4, movSqSum > 1e-4 else { return nil }

        // Apply separable 2D Hann window to suppress crop-border FFT leakage.
        var win1D = [Float](repeating: 0, count: n)
        let denomWin = Float(max(1, n - 1))
        for k in 0..<n {
            win1D[k] = 0.5 * (1.0 - cosf(2.0 * Float.pi * Float(k) / denomWin))
        }
        for row in 0..<n {
            let wy = win1D[row]
            let off = row * n
            for col in 0..<n {
                let w2d = wy * win1D[col]
                refReal[off + col] *= w2d
                movReal[off + col] *= w2d
            }
        }

        guard let fftSetup = vDSP_create_fftsetup(vDSP_Length(log2n), FFTRadix(kFFTRadix2)) else {
            return nil
        }
        defer { vDSP_destroy_fftsetup(fftSetup) }

        var refImag = [Float](repeating: 0, count: count)
        var movImag = [Float](repeating: 0, count: count)

        refReal.withUnsafeMutableBufferPointer { rr in
            refImag.withUnsafeMutableBufferPointer { ri in
                var split = DSPSplitComplex(realp: rr.baseAddress!, imagp: ri.baseAddress!)
                vDSP_fft2d_zip(
                    fftSetup, &split, 1, 0,
                    vDSP_Length(log2n), vDSP_Length(log2n),
                    FFTDirection(kFFTDirection_Forward)
                )
            }
        }
        movReal.withUnsafeMutableBufferPointer { mr in
            movImag.withUnsafeMutableBufferPointer { mi in
                var split = DSPSplitComplex(realp: mr.baseAddress!, imagp: mi.baseAddress!)
                vDSP_fft2d_zip(
                    fftSetup, &split, 1, 0,
                    vDSP_Length(log2n), vDSP_Length(log2n),
                    FFTDirection(kFFTDirection_Forward)
                )
            }
        }

        // Cross-power spectrum: C = conj(F_ref) * F_mov, normalized with mild noise regularization.
        var crossReal = [Float](repeating: 0, count: count)
        var crossImag = [Float](repeating: 0, count: count)
        var mags = [Float](repeating: 0, count: count)
        var maxMag: Float = 0

        for i in 0..<count {
            let rr = refReal[i], ri = refImag[i]
            let mr = movReal[i], mi = movImag[i]
            let cr = rr * mr + ri * mi
            let ci = rr * mi - ri * mr
            let mag = hypotf(cr, ci)
            crossReal[i] = cr
            crossImag[i] = ci
            mags[i] = mag
            if mag > maxMag { maxMag = mag }
        }
        guard maxMag > 0 && maxMag.isFinite else { return nil }

        let eps = max(1e-6, maxMag * 1e-3)
        for i in 0..<count {
            let inv = 1.0 / (mags[i] + eps)
            crossReal[i] *= inv
            crossImag[i] *= inv
        }

        // Inverse 2D FFT back to spatial correlation surface.
        crossReal.withUnsafeMutableBufferPointer { pr in
            crossImag.withUnsafeMutableBufferPointer { pi in
                var split = DSPSplitComplex(realp: pr.baseAddress!, imagp: pi.baseAddress!)
                vDSP_fft2d_zip(
                    fftSetup, &split, 1, 0,
                    vDSP_Length(log2n), vDSP_Length(log2n),
                    FFTDirection(kFFTDirection_Inverse)
                )
            }
        }

        // Locate correlation peak and check peak-to-noise significance.
        var peakVal: Float = -.infinity
        var peakIdx: vDSP_Length = 0
        vDSP_maxvi(crossReal, 1, &peakVal, &peakIdx, vDSP_Length(count))
        guard peakVal.isFinite, peakVal > 0 else { return nil }

        var corrMean: Float = 0
        vDSP_meanv(crossReal, 1, &corrMean, vDSP_Length(count))
        var corrVarSum: Float = 0
        for i in 0..<count {
            let d = crossReal[i] - corrMean
            corrVarSum += d * d
        }
        let corrStd = sqrtf(corrVarSum / Float(count))
        if corrStd > 0 && (peakVal - corrMean) / corrStd < 3.5 {
            return nil
        }

        let pIdx = Int(peakIdx)
        let px = pIdx % n
        let py = pIdx / n
        let halfN = n / 2

        var shiftX = px <= halfN ? Double(px) : Double(px - n)
        var shiftY = py <= halfN ? Double(py) : Double(py - n)

        // 3-point parabolic subpixel peak refinement (wrapping modulo N across shift=0).
        let xL = (px - 1 + n) % n
        let xR = (px + 1) % n
        let vXL = Double(crossReal[py * n + xL])
        let vX0 = Double(peakVal)
        let vXR = Double(crossReal[py * n + xR])
        let denomX = vXL - 2.0 * vX0 + vXR
        if denomX < -1e-12 {
            shiftX += min(0.5, max(-0.5, 0.5 * (vXL - vXR) / denomX))
        }

        let yU = (py - 1 + n) % n
        let yD = (py + 1) % n
        let vYU = Double(crossReal[yU * n + px])
        let vYD = Double(crossReal[yD * n + px])
        let denomY = vYU - 2.0 * vX0 + vYD
        if denomY < -1e-12 {
            shiftY += min(0.5, max(-0.5, 0.5 * (vYU - vYD) / denomY))
        }

        guard shiftX.isFinite, shiftY.isFinite else { return nil }
        return (dx: shiftX, dy: shiftY)
    }

    // MARK: - 4. Full Single-Image Multi-Channel QC Summary

    /// Runs a complete single-image multi-channel QC audit (SNR, saturation, dynamic range,
    /// radial vignetting, and inter-channel chromatic shift relative to DAPI or channel 0).
    public static func analyzeBundle(_ bundle: ChannelBundle, useRaw: Bool = false) -> [ChannelQCReport] {
        guard !bundle.channels.isEmpty else { return [] }

        let refIdx: Int = bundle.channels.firstIndex { ch in
            if let nm = ch.wavelengthNm, (350...449).contains(nm) { return true }
            let lower = ch.label.lowercased()
            return lower.contains("dapi") || lower.contains("hoechst") || lower.contains("405")
        } ?? 0

        let refCh = bundle.channels[refIdx]
        let refPlane = (useRaw ? refCh.rawPlane : nil) ?? refCh.plane
        let pxX = bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil
        let pxY = bundle.hasValidCalibration ? bundle.effectivePhysicalSizeYUm : nil

        var reports: [ChannelQCReport] = []
        reports.reserveCapacity(bundle.channels.count)

        for (idx, ch) in bundle.channels.enumerated() {
            let plane = (useRaw ? ch.rawPlane : nil) ?? ch.plane
            let stats: ChannelStats = (useRaw && ch.rawPlane != nil)
                ? HistogramMath.computeStats(pixels: plane.pixels)
                : ch.stats

            let satPct = stats.clippedHighFraction * 100.0
            let drPct = min(100.0, max(0.0, Double(Int(stats.maxValue) - Int(stats.minValue)) / 65535.0 * 100.0))
            let vig = radialVignettingRatio(of: plane)

            let shiftPx: (dx: Double, dy: Double)? = (idx == refIdx)
                ? nil
                : chromaticShiftPx(reference: refPlane, moving: plane)

            let shiftNm: Double? = {
                guard let s = shiftPx,
                      let sx = pxX, let sy = pxY,
                      sx.isFinite, sx > 0, sy.isFinite, sy > 0 else { return nil }
                return hypot(s.dx * sx, s.dy * sy) * 1000.0
            }()

            let status: String
            if satPct >= 0.1 {
                status = "Clipped"
            } else if stats.estimatedSNR < 3.0 {
                status = "Low SNR"
            } else if vig < 0.75 {
                status = "Vignetted"
            } else if let s = shiftPx, hypot(s.dx, s.dy) >= 1.5 {
                status = "Shift"
            } else {
                status = "Healthy"
            }

            reports.append(ChannelQCReport(
                id: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                estimatedSNR: stats.estimatedSNR,
                bgMode: stats.bgMode,
                bgSigma: stats.bgSigma,
                saturatedPercent: satPct,
                dynamicRangeUsedPct: drPct,
                radialVignettingRatio: vig,
                shiftFromRefPx: shiftPx,
                shiftFromRefNm: shiftNm,
                statusLabel: status
            ))
        }
        return reports
    }

    // MARK: - 5. Comprehensive Searchable Raw Metadata Dumper

    /// Dumps structured, searchable raw metadata across Calibration, TIFF IFD tags, OME-XML,
    /// ImageJ headers, Imaris HDF5 `/DataSetInfo/*`, and OME-Zarr `.zattrs`/`.zarray`.
    public static func dumpRawMetadata(for bundle: ChannelBundle) -> [RawMetadataEntry] {
        var entries: [RawMetadataEntry] = []
        var counter = 0

        func add(_ section: String, _ key: String, _ value: String) {
            let trimmedVal = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !trimmedVal.isEmpty else { return }
            counter += 1
            entries.append(RawMetadataEntry(
                id: "\(section)::\(key)::\(counter)",
                section: section,
                key: key,
                value: trimmedVal
            ))
        }

        // 1. Calibration & Bundle Summary
        add("Calibration", "Title", bundle.title)
        if let fmt = bundle.fileFormat { add("Calibration", "Format", fmt) }
        add("Calibration", "Dimensions (XY)", "\(bundle.width) × \(bundle.height) px")
        add("Calibration", "Channels", "\(bundle.channels.count)")
        if bundle.overviewDownsampleFactor > 1 {
            add("Calibration", "Overview Downsample", "\(bundle.overviewDownsampleFactor)×")
            if let ow = bundle.originalWidth, let oh = bundle.originalHeight {
                add("Calibration", "Native Dimensions", "\(ow) × \(oh) px")
            }
        }
        if let sx = bundle.physicalSizeXUm {
            add("Calibration", "Physical Size X", String(format: "%.6g µm/px", sx))
        }
        if let sy = bundle.effectivePhysicalSizeYUm {
            add("Calibration", "Physical Size Y", String(format: "%.6g µm/px", sy))
        }
        if let dims = bundle.stackDimensions {
            add("Calibration", "Stack Dimensions (C×Z×T)", "\(dims.sizeC) × \(dims.sizeZ) × \(dims.sizeT)")
            add("Calibration", "Active Z / T", "Z \(dims.currentZ + 1)/\(dims.sizeZ) · T \(dims.currentT + 1)/\(dims.sizeT)\(dims.isMIP ? " (MIP)" : "")")
            if let dz = dims.spacingZUm {
                add("Calibration", "Z Spacing", String(format: "%.6g µm", dz))
            }
        }
        if let info = bundle.dipsInfo {
            if let v = info.objective { add("Calibration", "Objective", v) }
            if let v = info.camera { add("Calibration", "Camera", v) }
            if let v = info.binning { add("Calibration", "Binning", v) }
            if let v = info.projectionMethod { add("Calibration", "Projection", v) }
            if let v = info.stageName { add("Calibration", "Pipeline Stage", v) }
            if let v = info.stitchGrid { add("Calibration", "Stitch Grid", v) }
            if let v = info.stitchStrategy { add("Calibration", "Stitch Strategy", v) }
            if let v = info.stitchQuality { add("Calibration", "Stitch Quality", v) }
            if let v = info.denoiseQCSeverity { add("Calibration", "Denoise QC", v) }
        }
        for ch in bundle.channels {
            let prefix = "Channel \(ch.index + 1) (\(ch.label))"
            var parts: [String] = ["\(ch.plane.metadata.bitsPerSample)-bit", ch.plane.intensityCalibration.summaryDescription]
            if let nm = ch.wavelengthNm { parts.append("\(nm) nm") }
            parts.append(String(format: "SNR %.1f (bg %.0f ± %.1f)", ch.stats.estimatedSNR, ch.stats.bgMode, ch.stats.bgSigma))
            add("Calibration", prefix, parts.joined(separator: " · "))
        }

        let primaryURL = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url
        let ext = primaryURL?.pathExtension.lowercased() ?? ""

        // 2. Imaris HDF5 `/DataSetInfo/*` attributes
        if bundle.fileFormat == "IMS" || ext == "ims", let imsURL = primaryURL {
            dumpImarisHDF5Metadata(url: imsURL, emit: add)
        }

        // 3. OME-Zarr `.zgroup`, `.zattrs`, `.zarray`
        if let zarrURL = primaryURL,
           bundle.fileFormat == "OME-Zarr" || OMEZarrReader.isOMEZarrDirectory(zarrURL) {
            dumpOMEZarrMetadata(url: zarrURL, emit: add)
        }

        // 4. TIFF IFD Tags + OME-XML / ImageJ / tifffile JSON descriptions
        let tiffExtensions: Set<String> = ["tif", "tiff", "btf", "tf8", "qptiff", "svs"]
        let isTIFF = tiffExtensions.contains(ext)
            || bundle.fileFormat == "TIFF"
            || bundle.fileFormat == "OME-TIFF"
            || bundle.fileFormat == "ImageJ"
            || bundle.fileFormat == "RGB TIFF"

        var descriptionText = bundle.channels.compactMap(\.plane.metadata.imageDescription).first

        if isTIFF, let tiffURL = primaryURL {
            let parsedTags = readRawTIFFIFD0Tags(url: tiffURL)
            if !parsedTags.isEmpty {
                for tag in parsedTags {
                    if tag.code == 270 {
                        if descriptionText == nil { descriptionText = tag.rawString }
                        let summary: String
                        if let raw = tag.rawString {
                            if raw.contains("Pixels") && raw.contains("OME") {
                                summary = "OME-XML (\(raw.count) chars — parsed in OME-XML section)"
                            } else if raw.hasPrefix("ImageJ=") {
                                summary = "ImageJ metadata (\(raw.count) chars — parsed in ImageJ section)"
                            } else if raw.first == "{" && raw.last == "}" {
                                summary = "JSON metadata (\(raw.count) chars)"
                            } else {
                                summary = raw.count > 400 ? String(raw.prefix(400)) + "…" : raw
                            }
                            add("TIFF Tags", "\(tag.name) (\(tag.code))", summary)
                        }
                    } else {
                        add("TIFF Tags", "\(tag.name) (\(tag.code))", tag.formattedValue)
                    }
                }
            } else if let meta = bundle.channels.first?.plane.metadata {
                // Fallback to decoded TIFFMetadata when file isn't directly readable on disk.
                add("TIFF Tags", "ImageWidth (256)", "\(meta.width)")
                add("TIFF Tags", "ImageLength (257)", "\(meta.height)")
                add("TIFF Tags", "BitsPerSample (258)", "\(meta.bitsPerSample)")
                add("TIFF Tags", "Compression (259)", compressionName(Int(meta.compression)))
                add("TIFF Tags", "PhotometricInterpretation (262)", photometricName(Int(meta.photometricInterpretation)))
                add("TIFF Tags", "SamplesPerPixel (277)", "\(meta.samplesPerPixel)")
                add("TIFF Tags", "ByteOrder", meta.isBigEndian ? "Big-Endian (MM)" : "Little-Endian (II)")
                add("TIFF Tags", "IFD0 Offset", "\(meta.ifdOffset)")
                add("TIFF Tags", "Total Pages", "\(meta.totalPages)")
            }

            if let levels = try? TIFFReader.inspectPyramidLevels(url: tiffURL), levels.count > 1 {
                let desc = levels.map { "L\($0.levelIndex): \($0.width)×\($0.height)" }.joined(separator: ", ")
                add("TIFF Tags", "Pyramid Levels", desc)
            }
        }

        // 5. Parse embedded ImageDescription (OME-XML / ImageJ / tifffile JSON)
        if let desc = descriptionText, !desc.isEmpty {
            if desc.contains("Pixels") && desc.contains("OME") {
                dumpOMEXML(desc, emit: add)
            } else if desc.hasPrefix("ImageJ=") {
                for line in desc.split(whereSeparator: \.isNewline) {
                    let pair = line.split(separator: "=", maxSplits: 1)
                    if pair.count == 2 {
                        add("ImageJ", String(pair[0]).trimmingCharacters(in: .whitespaces), String(pair[1]))
                    } else {
                        let raw = String(line).trimmingCharacters(in: .whitespaces)
                        if !raw.isEmpty { add("ImageJ", "Note", raw) }
                    }
                }
            } else if let data = desc.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: data) {
                flattenJSON(json, section: "TIFF Tags", prefix: "Description", depth: 0, emit: add)
            }
        }

        return entries
    }

    // MARK: - Imaris HDF5 Dumper

    private static func dumpImarisHDF5Metadata(
        url: URL,
        emit: (String, String, String) -> Void
    ) {
        _ = try? HDF5Bindings.withLibrary(url) { h in
            let file = h.fileOpen(url.path, 0, 0)
            guard file >= 0 else { return }
            defer { _ = h.fileClose(file) }

            // Enumerate ALL subgroups under `/DataSetInfo` (Image, Channel 0..N, TimeInfo, Microscope, Log, ...)
            let infoGroups = h.childObjectNames(file, path: "/DataSetInfo")
            for groupName in infoGroups {
                let path = "/DataSetInfo/\(groupName)"
                guard h.linkExists(file, path, 0) > 0 else { continue }
                let grp = h.groupOpen(file, path, 0)
                guard grp >= 0 else { continue }
                defer { _ = h.groupClose(grp) }
                for (k, v) in h.allAttributes(grp) {
                    emit("Imaris HDF5", "\(groupName).\(k)", v)
                }
            }

            // Root-level file attributes if any
            for (k, v) in h.allAttributes(file) {
                emit("Imaris HDF5", "Root.\(k)", v)
            }

            // Pyramid resolution levels under `/DataSet`
            let levels = h.indices(file, path: "/DataSet", prefix: "ResolutionLevel ")
            if !levels.isEmpty {
                emit("Imaris HDF5", "DataSet.ResolutionLevels", levels.map { "Level \($0)" }.joined(separator: ", "))
            }
        }
    }

    // MARK: - OME-Zarr Dumper

    private static func dumpOMEZarrMetadata(
        url: URL,
        emit: (String, String, String) -> Void
    ) {
        let fm = FileManager.default
        let zgroupURL = url.appendingPathComponent(".zgroup")
        if let data = try? Data(contentsOf: zgroupURL),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            flattenJSON(obj, section: "OME-Zarr", prefix: ".zgroup", depth: 0, emit: emit)
        }

        var datasetPaths: [String] = []
        let zattrsURL = url.appendingPathComponent(".zattrs")
        if let data = try? Data(contentsOf: zattrsURL),
           let obj = try? JSONSerialization.jsonObject(with: data) {
            flattenJSON(obj, section: "OME-Zarr", prefix: ".zattrs", depth: 0, emit: emit)
            if let dict = obj as? [String: Any],
               let multiscales = dict["multiscales"] as? [[String: Any]] {
                for ms in multiscales {
                    if let datasets = ms["datasets"] as? [[String: Any]] {
                        for ds in datasets {
                            if let p = ds["path"] as? String, !datasetPaths.contains(p) {
                                datasetPaths.append(p)
                            }
                        }
                    }
                }
            }
        }

        if datasetPaths.isEmpty {
            for fallback in ["", "0"] {
                let candidate = (fallback.isEmpty ? url : url.appendingPathComponent(fallback))
                    .appendingPathComponent(".zarray")
                if fm.fileExists(atPath: candidate.path) {
                    datasetPaths.append(fallback)
                }
            }
        }

        for relPath in datasetPaths.prefix(16) {
            let dir = relPath.isEmpty ? url : url.appendingPathComponent(relPath)
            let labelPrefix = relPath.isEmpty ? ".zarray" : "\(relPath)/.zarray"
            if let data = try? Data(contentsOf: dir.appendingPathComponent(".zarray")),
               let obj = try? JSONSerialization.jsonObject(with: data) {
                flattenJSON(obj, section: "OME-Zarr", prefix: labelPrefix, depth: 0, emit: emit)
            }
            if !relPath.isEmpty,
               let data = try? Data(contentsOf: dir.appendingPathComponent(".zattrs")),
               let obj = try? JSONSerialization.jsonObject(with: data) {
                flattenJSON(obj, section: "OME-Zarr", prefix: "\(relPath)/.zattrs", depth: 0, emit: emit)
            }
        }
    }

    private static func flattenJSON(
        _ value: Any,
        section: String,
        prefix: String,
        depth: Int,
        emit: (String, String, String) -> Void
    ) {
        guard depth <= 8 else { return }
        if let dict = value as? [String: Any] {
            for key in dict.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                let nextKey = prefix.isEmpty ? key : "\(prefix).\(key)"
                if let child = dict[key] {
                    flattenJSON(child, section: section, prefix: nextKey, depth: depth + 1, emit: emit)
                }
            }
        } else if let arr = value as? [Any] {
            if arr.isEmpty {
                emit(section, prefix, "[]")
            } else if arr.allSatisfy({ !($0 is [String: Any]) && !($0 is [Any]) }) {
                let formatted = arr.prefix(16).map(stringifyJSONScalar).joined(separator: ", ")
                let suffix = arr.count > 16 ? ", … (\(arr.count) items)" : ""
                emit(section, prefix, "[\(formatted)\(suffix)]")
            } else {
                for (i, elem) in arr.prefix(24).enumerated() {
                    flattenJSON(elem, section: section, prefix: "\(prefix)[\(i)]", depth: depth + 1, emit: emit)
                }
                if arr.count > 24 {
                    emit(section, "\(prefix).count", "\(arr.count) entries (showing first 24)")
                }
            }
        } else {
            emit(section, prefix, stringifyJSONScalar(value))
        }
    }

    private static func stringifyJSONScalar(_ value: Any) -> String {
        if let s = value as? String { return s }
        if let b = value as? Bool { return b ? "true" : "false" }
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        }
        if value is NSNull { return "null" }
        return String(describing: value)
    }

    // MARK: - OME-XML Dumper

    private final class OMEXMLDumpParser: NSObject, XMLParserDelegate {
        var rows: [(key: String, value: String)] = []
        private var elementCounts: [String: Int] = [:]
        private var currentTextElement: String?
        private var textBuffer = ""

        private static let indexedElements: Set<String> = [
            "Image", "Channel", "Plane", "Objective", "Detector",
            "Laser", "LightSource", "Filter", "FilterSet", "TiffData"
        ]
        private static let cappedElements: [String: Int] = [
            "Plane": 32,
            "TiffData": 32
        ]
        private static let textCaptureElements: Set<String> = [
            "AcquisitionDate", "Description"
        ]

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String]
        ) {
            let localName = elementName.split(separator: ":").last.map(String.init) ?? elementName
            let idx = elementCounts[localName, default: 0]
            elementCounts[localName] = idx + 1

            if let cap = Self.cappedElements[localName], idx >= cap {
                return
            }

            let prefix = Self.indexedElements.contains(localName) ? "\(localName)[\(idx)]" : localName
            for key in attributeDict.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                if let val = attributeDict[key], !val.isEmpty {
                    rows.append((key: "\(prefix).\(key)", value: val))
                }
            }

            if Self.textCaptureElements.contains(localName) {
                currentTextElement = prefix
                textBuffer = ""
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if currentTextElement != nil {
                textBuffer.append(string)
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            if let el = currentTextElement {
                let trimmed = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    rows.append((key: el, value: trimmed))
                }
                currentTextElement = nil
                textBuffer = ""
            }
        }
    }

    private static func dumpOMEXML(
        _ xml: String,
        emit: (String, String, String) -> Void
    ) {
        let delegate = OMEXMLDumpParser()
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        _ = parser.parse()
        for row in delegate.rows {
            emit("OME-XML", row.key, row.value)
        }
    }

    // MARK: - Lightweight Positional TIFF / BigTIFF IFD #0 Tag Reader

    private struct RawTIFFTag {
        let code: Int
        let name: String
        let formattedValue: String
        let rawString: String?
    }

    private static func readRawTIFFIFD0Tags(url: URL) -> [RawTIFFTag] {
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return [] }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= 8 else { return [] }
        let fileSize = Int(st.st_size)

        func readBytes(at offset: Int, count: Int) -> [UInt8]? {
            guard offset >= 0, count > 0, offset <= fileSize - count else { return nil }
            var buf = [UInt8](repeating: 0, count: count)
            var done = 0
            while done < count {
                let n = buf.withUnsafeMutableBytes { raw in
                    Darwin.pread(fd, raw.baseAddress! + done, count - done, off_t(offset + done))
                }
                if n <= 0 { return nil }
                done += n
            }
            return buf
        }

        guard let header = readBytes(at: 0, count: min(16, fileSize)) else { return [] }
        let bigEndian: Bool
        if header[0] == 0x49 && header[1] == 0x49 { bigEndian = false }
        else if header[0] == 0x4D && header[1] == 0x4D { bigEndian = true }
        else { return [] }

        func readUInt(_ bytes: [UInt8], _ offset: Int, _ width: Int) -> UInt64 {
            var v: UInt64 = 0
            if bigEndian {
                for i in 0..<width { v = (v << 8) | UInt64(bytes[offset + i]) }
            } else {
                for i in stride(from: width - 1, through: 0, by: -1) { v = (v << 8) | UInt64(bytes[offset + i]) }
            }
            return v
        }

        let magic = readUInt(header, 2, 2)
        let isBigTIFF: Bool
        let ifd0Offset: Int
        if magic == 42 {
            isBigTIFF = false
            ifd0Offset = Int(readUInt(header, 4, 4))
        } else if magic == 43, header.count >= 16, readUInt(header, 4, 2) == 8, readUInt(header, 6, 2) == 0 {
            isBigTIFF = true
            let rawOff = readUInt(header, 8, 8)
            guard rawOff <= UInt64(Int.max) else { return [] }
            ifd0Offset = Int(rawOff)
        } else {
            return []
        }

        let countWidth = isBigTIFF ? 8 : 2
        let entrySize = isBigTIFF ? 20 : 12
        let slotSize = isBigTIFF ? 8 : 4

        guard let countBytes = readBytes(at: ifd0Offset, count: countWidth) else { return [] }
        let entryCount = Int(min(readUInt(countBytes, 0, countWidth), 512))
        guard entryCount > 0,
              let dirBytes = readBytes(at: ifd0Offset + countWidth, count: entryCount * entrySize) else {
            return []
        }

        var tags: [RawTIFFTag] = []
        tags.reserveCapacity(entryCount + 1)
        tags.append(RawTIFFTag(
            code: 0,
            name: "Container",
            formattedValue: "\(isBigTIFF ? "BigTIFF" : "Classic TIFF") (\(bigEndian ? "Big-Endian MM" : "Little-Endian II"))",
            rawString: nil
        ))

        for i in 0..<entryCount {
            let base = i * entrySize
            let tagCode = Int(readUInt(dirBytes, base, 2))
            let typeCode = Int(readUInt(dirBytes, base + 2, 2))
            let rawCount = readUInt(dirBytes, base + 4, slotSize)
            guard rawCount > 0, rawCount <= UInt64(Int.max) else { continue }
            let count = Int(rawCount)

            let elemSize: Int
            switch typeCode {
            case 1, 2, 6, 7: elemSize = 1
            case 3, 8: elemSize = 2
            case 4, 9, 11, 13: elemSize = 4
            case 5, 10, 12, 16, 17, 18: elemSize = 8
            default: continue
            }

            let totalBytes = count <= (1_048_576 / elemSize) ? count * elemSize : (min(count, 8) * elemSize)
            let inlineCapacity = slotSize
            let valueBytes: [UInt8]?
            if count * elemSize <= inlineCapacity {
                valueBytes = Array(dirBytes[(base + 4 + slotSize)..<(base + 4 + slotSize + count * elemSize)])
            } else {
                let rawOff = readUInt(dirBytes, base + 4 + slotSize, slotSize)
                guard rawOff <= UInt64(Int.max) else { continue }
                let readCap = (tagCode == 270 && typeCode == 2) ? min(count, 524_288) : min(totalBytes, 65_536)
                valueBytes = readBytes(at: Int(rawOff), count: readCap)
            }

            guard let payload = valueBytes else { continue }
            let name = tiffTagName(tagCode)

            if typeCode == 2 {
                let trimmedBytes = payload.prefix { $0 != 0 }
                let text = String(decoding: trimmedBytes, as: UTF8.self)
                tags.append(RawTIFFTag(code: tagCode, name: name, formattedValue: text, rawString: text))
                continue
            }

            let formatted = formatTIFFTagValue(
                tagCode: tagCode,
                typeCode: typeCode,
                count: count,
                elemSize: elemSize,
                bytes: payload,
                readUInt: readUInt
            )
            tags.append(RawTIFFTag(code: tagCode, name: name, formattedValue: formatted, rawString: nil))
        }

        return tags
    }

    private static func formatTIFFTagValue(
        tagCode: Int,
        typeCode: Int,
        count: Int,
        elemSize: Int,
        bytes: [UInt8],
        readUInt: ([UInt8], Int, Int) -> UInt64
    ) -> String {
        let available = bytes.count / elemSize
        let shown = min(available, 8)
        guard shown > 0 else { return "(\(count) values)" }

        var parts: [String] = []
        parts.reserveCapacity(shown)
        for i in 0..<shown {
            let off = i * elemSize
            switch typeCode {
            case 1, 3, 4, 13, 16, 18:
                let v = readUInt(bytes, off, elemSize)
                if count == 1 {
                    if tagCode == 259 { return compressionName(Int(clamping: v)) }
                    if tagCode == 262 { return photometricName(Int(clamping: v)) }
                    if tagCode == 296 { return resolutionUnitName(Int(clamping: v)) }
                    if tagCode == 339 { return sampleFormatName(Int(clamping: v)) }
                    if tagCode == 284 { return v == 2 ? "2 (Planar / Separate)" : "1 (Chunky / Contiguous)" }
                }
                parts.append("\(v)")
            case 6:
                parts.append("\(Int8(bitPattern: bytes[off]))")
            case 8:
                parts.append("\(Int16(bitPattern: UInt16(truncatingIfNeeded: readUInt(bytes, off, 2))))")
            case 9:
                parts.append("\(Int32(bitPattern: UInt32(truncatingIfNeeded: readUInt(bytes, off, 4))))")
            case 17:
                parts.append("\(Int64(bitPattern: readUInt(bytes, off, 8)))")
            case 5:
                let num = readUInt(bytes, off, 4)
                let den = readUInt(bytes, off + 4, 4)
                if den > 0 {
                    parts.append(String(format: "%llu/%llu (%.6g)", num, den, Double(num) / Double(den)))
                } else {
                    parts.append("\(num)/\(den)")
                }
            case 10:
                let num = Int32(bitPattern: UInt32(truncatingIfNeeded: readUInt(bytes, off, 4)))
                let den = Int32(bitPattern: UInt32(truncatingIfNeeded: readUInt(bytes, off + 4, 4)))
                if den != 0 {
                    parts.append(String(format: "%d/%d (%.6g)", num, den, Double(num) / Double(den)))
                } else {
                    parts.append("\(num)/\(den)")
                }
            case 11:
                let f = Float(bitPattern: UInt32(truncatingIfNeeded: readUInt(bytes, off, 4)))
                parts.append(String(format: "%.6g", f))
            case 12:
                let d = Double(bitPattern: readUInt(bytes, off, 8))
                parts.append(String(format: "%.6g", d))
            case 7:
                parts.append(String(format: "0x%02X", bytes[off]))
            default:
                parts.append("\(readUInt(bytes, off, elemSize))")
            }
        }
        if count == 1 { return parts[0] }
        let suffix = count > shown ? ", … (\(count) total)" : ""
        return "[\(parts.joined(separator: ", "))\(suffix)]"
    }

    private static func tiffTagName(_ code: Int) -> String {
        switch code {
        case 254: return "NewSubfileType"
        case 255: return "SubfileType"
        case 256: return "ImageWidth"
        case 257: return "ImageLength"
        case 258: return "BitsPerSample"
        case 259: return "Compression"
        case 262: return "PhotometricInterpretation"
        case 269: return "DocumentName"
        case 270: return "ImageDescription"
        case 271: return "Make"
        case 272: return "Model"
        case 273: return "StripOffsets"
        case 274: return "Orientation"
        case 277: return "SamplesPerPixel"
        case 278: return "RowsPerStrip"
        case 279: return "StripByteCounts"
        case 280: return "MinSampleValue"
        case 281: return "MaxSampleValue"
        case 282: return "XResolution"
        case 283: return "YResolution"
        case 284: return "PlanarConfiguration"
        case 285: return "PageName"
        case 286: return "XPosition"
        case 287: return "YPosition"
        case 296: return "ResolutionUnit"
        case 297: return "PageNumber"
        case 305: return "Software"
        case 306: return "DateTime"
        case 315: return "Artist"
        case 316: return "HostComputer"
        case 317: return "Predictor"
        case 322: return "TileWidth"
        case 323: return "TileLength"
        case 324: return "TileOffsets"
        case 325: return "TileByteCounts"
        case 330: return "SubIFDs"
        case 338: return "ExtraSamples"
        case 339: return "SampleFormat"
        case 340: return "SMinSampleValue"
        case 341: return "SMaxSampleValue"
        case 33432: return "Copyright"
        case 50838: return "IJMetadataByteCounts"
        case 50839: return "IJMetadata"
        default: return "Tag \(code)"
        }
    }

    private static func compressionName(_ code: Int) -> String {
        switch code {
        case 1: return "1 (Uncompressed)"
        case 5: return "5 (LZW)"
        case 7: return "7 (JPEG)"
        case 8, 32946: return "\(code) (Deflate / zlib)"
        case 32773: return "32773 (PackBits)"
        case 33003, 33005, 34712: return "\(code) (JPEG 2000)"
        case 50000: return "50000 (Zstd)"
        default: return "\(code)"
        }
    }

    private static func photometricName(_ code: Int) -> String {
        switch code {
        case 0: return "0 (WhiteIsZero)"
        case 1: return "1 (BlackIsZero)"
        case 2: return "2 (RGB)"
        case 3: return "3 (Palette Color)"
        default: return "\(code)"
        }
    }

    private static func resolutionUnitName(_ code: Int) -> String {
        switch code {
        case 1: return "1 (None)"
        case 2: return "2 (Inch)"
        case 3: return "3 (Centimeter)"
        default: return "\(code)"
        }
    }

    private static func sampleFormatName(_ code: Int) -> String {
        switch code {
        case 1: return "1 (Unsigned Int)"
        case 2: return "2 (Signed Int)"
        case 3: return "3 (IEEE Float)"
        default: return "\(code)"
        }
    }
}
