import Foundation

// MARK: - Pure Swift 6 2D DoG + Radial Symmetry Subpixel Spot Caller (RS-FISH)

/// Parameters for Fieldglass's built-in 2D Difference-of-Gaussians (DoG) + Radial Symmetry
/// subpixel spot caller (inspired by Bahry et al., *Nature Methods* 2022 & Parthasarathy 2012).
public struct RadialSymmetryParams: Sendable, Equatable, Codable {
    /// Inner Gaussian σ in pixels (typical PSF range `0.8...5.0`).
    public var sigmaSpot: Double
    /// Outer background Gaussian σ in pixels (typically `1.6 * sigmaSpot`).
    public var sigmaBackground: Double
    /// Explicit DoG response threshold.
    /// - When `<= 0` (default): automatic robust threshold `mean + snrMultiplier * madSigma` inside the active region.
    /// - When `0 < dogThreshold < 1.0`: RS-FISH normalized `[0, 1]` dynamic-range DoG threshold.
    /// - When `>= 1.0`: raw 16-bit ADU DoG response threshold.
    public var dogThreshold: Double
    /// Auto-threshold sensitivity in robust MAD σ units when `dogThreshold <= 0` (default `5.0`).
    public var snrMultiplier: Double
    /// Non-maximum suppression radius in pixels (`(2r+1)×(2r+1)` neighborhood).
    public var minDistancePx: Int
    /// Half-window radius around each integer peak used for radial-symmetry gradient intersection localization.
    public var supportRadiusPx: Int
    /// Maximum spots retained per channel (highest DoG response kept first).
    public var maxSpots: Int

    public init(
        sigmaSpot: Double = 1.5,
        sigmaBackground: Double = 2.4,
        dogThreshold: Double = 0.0,
        snrMultiplier: Double = 5.0,
        minDistancePx: Int = 2,
        supportRadiusPx: Int = 2,
        maxSpots: Int = 50_000
    ) {
        self.sigmaSpot = sigmaSpot
        self.sigmaBackground = sigmaBackground
        self.dogThreshold = dogThreshold
        self.snrMultiplier = snrMultiplier
        self.minDistancePx = minDistancePx
        self.supportRadiusPx = supportRadiusPx
        self.maxSpots = maxSpots
    }
}

/// Detailed detection result from `RadialSymmetrySpotCaller.detectWithMetadata(...)`
/// surfacing per-channel cap truncation telemetry so callers and UI know immediately when detections were capped.
public struct RadialSymmetryDetectionResult: Sendable, Equatable {
    public let dataset: SpotiflowDataset
    /// `true` when at least one channel exceeded `maxSpotsPerChannelLimit` and lower-DoG candidates were discarded.
    public let isTruncated: Bool
    /// Active per-channel detection cap applied during this run (`params.maxSpots`, default `50_000`).
    public let maxSpotsPerChannelLimit: Int
    /// Pre-truncation candidate counts keyed by channel label for every channel that hit `maxSpotsPerChannelLimit`.
    public let truncatedChannels: [String: Int]
    /// Total number of detected candidates discarded across all channels due to `maxSpotsPerChannelLimit`.
    public let discardedSpotCount: Int

    public init(
        dataset: SpotiflowDataset,
        isTruncated: Bool = false,
        maxSpotsPerChannelLimit: Int = 50_000,
        truncatedChannels: [String: Int] = [:],
        discardedSpotCount: Int = 0
    ) {
        self.dataset = dataset
        self.isTruncated = isTruncated
        self.maxSpotsPerChannelLimit = maxSpotsPerChannelLimit
        self.truncatedChannels = truncatedChannels
        self.discardedSpotCount = discardedSpotCount
    }
}

/// Pure Swift 6 (`Sendable`, zero external dependencies) 2D Difference-of-Gaussians (DoG) +
/// Radial Symmetry Subpixel Spot Caller running directly on loaded `TIFFPlane` buffers,
/// with exact Rect, Oval, and Polygon `[ROIScopeGeometry]` scoping and RS-FISH CSV round-tripping.
public enum RadialSymmetrySpotCaller {

    /// Detects diffraction-limited fluorescence spots across `channelIndices` of `bundle`,
    /// returning a standard `SpotiflowDataset` enriched with mask Cell IDs, 16-bit peak intensities,
    /// SNR-derived sigmoid confidence scores `p ∈ (0, 1]`, and dense cluster metadata.
    public static func detect(
        bundle: ChannelBundle,
        channelIndices: [Int],
        params: RadialSymmetryParams = .init(),
        showRaw: Bool = false,
        rois: [ROIScopeGeometry] = [],
        maskPlane: TIFFPlane? = nil,
        maskPlane32: MaskPlane? = nil
    ) -> SpotiflowDataset {
        detectWithMetadata(
            bundle: bundle,
            channelIndices: channelIndices,
            params: params,
            showRaw: showRaw,
            rois: rois,
            maskPlane: maskPlane,
            maskPlane32: maskPlane32
        ).dataset
    }

    /// Detects diffraction-limited fluorescence spots across `channelIndices` of `bundle` and returns
    /// both the `SpotiflowDataset` and truncation telemetry (`isTruncated`, `maxSpotsPerChannelLimit`).
    public static func detectWithMetadata(
        bundle: ChannelBundle,
        channelIndices: [Int],
        params: RadialSymmetryParams = .init(),
        showRaw: Bool = false,
        rois: [ROIScopeGeometry] = [],
        maskPlane: TIFFPlane? = nil,
        maskPlane32: MaskPlane? = nil
    ) -> RadialSymmetryDetectionResult {
        let width = bundle.width
        let height = bundle.height

        var seenChannels = Set<Int>()
        let validIndices = channelIndices.filter {
            $0 >= 0 && $0 < bundle.channels.count && seenChannels.insert($0).inserted
        }

        let sigma1 = min(max(params.sigmaSpot, 0.8), 5.0)
        let sigma2 = params.sigmaBackground > sigma1 * 1.05
            ? min(params.sigmaBackground, 15.0)
            : sigma1 * 1.6
        let minDist = max(1, min(params.minDistancePx, 32))
        let supportR = max(1, min(params.supportRadiusPx, 10))
        let snrMult = max(0.5, params.snrMultiplier)
        let maxPerChannel = max(1, params.maxSpots)
        let modelTag = String(format: "RS-FISH (DoG+RS σ=%.1f)", sigma1)

        guard width > 0, height > 0, !validIndices.isEmpty else {
            return RadialSymmetryDetectionResult(
                dataset: SpotiflowDataset(
                    sourceDirectory: bundle.sourceDirectory,
                    channels: [],
                    spots: [],
                    defaultThreshold: 0.5,
                    modelName: modelTag
                ),
                isTruncated: false,
                maxSpotsPerChannelLimit: maxPerChannel
            )
        }

        let kernel1 = makeGaussianKernel(sigma: sigma1)
        let kernel2 = makeGaussianKernel(sigma: sigma2)
        let maxKernelRadius = max(kernel1.count - 1, kernel2.count - 1)
        let zeroPadRadius = max(3, Int(ceil(2.0 * sigma2)))
        let ringRadius = max(2, Int(ceil(1.5 * sigma1)))
        let rawEdgeMargin = max(6, Int(ceil(2.5 * sigma2)), minDist + 1, supportR + 1)
        let minDim = min(width, height)
        let edgeMargin = minDim < 24
            ? min(rawEdgeMargin, max(0, minDim / 4))
            : min(rawEdgeMargin, max(0, (minDim - 1) / 2))

        // Compute tight padded crop window when scoped to ROIs so localized ROI runs stay instant.
        let cropX0: Int
        let cropY0: Int
        let cropW: Int
        let cropH: Int
        let scanMinX: Int
        let scanMaxX: Int
        let scanMinY: Int
        let scanMaxY: Int
        let activeMask: [UInt8]?

        if rois.isEmpty {
            cropX0 = 0
            cropY0 = 0
            cropW = width
            cropH = height
            scanMinX = 0
            scanMaxX = width - 1
            scanMinY = 0
            scanMaxY = height - 1
            activeMask = nil
        } else {
            var uMinX = width
            var uMinY = height
            var uMaxX = 0
            var uMaxY = 0
            for roi in rois {
                let rx0 = max(0, min(width, roi.x))
                let ry0 = max(0, min(height, roi.y))
                let rx1 = max(rx0, min(width, roi.x + roi.width))
                let ry1 = max(ry0, min(height, roi.y + roi.height))
                if rx1 > rx0 && ry1 > ry0 {
                    if rx0 < uMinX { uMinX = rx0 }
                    if ry0 < uMinY { uMinY = ry0 }
                    if rx1 > uMaxX { uMaxX = rx1 }
                    if ry1 > uMaxY { uMaxY = ry1 }
                }
            }
            guard uMaxX > uMinX, uMaxY > uMinY else {
                return RadialSymmetryDetectionResult(
                    dataset: SpotiflowDataset(
                        sourceDirectory: bundle.sourceDirectory,
                        channels: [],
                        spots: [],
                        defaultThreshold: 0.5,
                        modelName: modelTag
                    ),
                    isTruncated: false,
                    maxSpotsPerChannelLimit: maxPerChannel
                )
            }
            let pad = max(maxKernelRadius, zeroPadRadius, ringRadius) + max(minDist, supportR) + 2
            cropX0 = max(0, uMinX - pad)
            cropY0 = max(0, uMinY - pad)
            let cropX1 = min(width, uMaxX + pad)
            let cropY1 = min(height, uMaxY + pad)
            cropW = cropX1 - cropX0
            cropH = cropY1 - cropY0
            scanMinX = max(0, (uMinX - 1) - cropX0)
            scanMaxX = min(cropW - 1, uMaxX - cropX0)
            scanMinY = max(0, (uMinY - 1) - cropY0)
            scanMaxY = min(cropH - 1, uMaxY - cropY0)

            var mask = [UInt8](repeating: 0, count: cropW * cropH)
            var activeCount = 0
            for ly in scanMinY...scanMaxY {
                let gy = Double(cropY0 + ly) + 0.5
                let rowOff = ly * cropW
                for lx in scanMinX...scanMaxX {
                    let gx = Double(cropX0 + lx) + 0.5
                    if pointInAnyROI(x: gx, y: gy, rois: rois) {
                        mask[rowOff + lx] = 1
                        activeCount += 1
                    }
                }
            }
            guard activeCount > 0 else {
                return RadialSymmetryDetectionResult(
                    dataset: SpotiflowDataset(
                        sourceDirectory: bundle.sourceDirectory,
                        channels: [],
                        spots: [],
                        defaultThreshold: 0.5,
                        modelName: modelTag
                    ),
                    isTruncated: false,
                    maxSpotsPerChannelLimit: maxPerChannel
                )
            }
            activeMask = mask
        }

        let effectiveMask32: MaskPlane? = {
            if let m32 = maskPlane32, m32.width == width, m32.height == height { return m32 }
            if maskPlane == nil, let bm32 = bundle.maskPlane32, bm32.width == width, bm32.height == height {
                return bm32
            }
            return nil
        }()
        let effectiveMask16: TIFFPlane? = {
            guard effectiveMask32 == nil else { return nil }
            let candidate = maskPlane ?? bundle.maskPlane
            if let m = candidate, m.width == width, m.height == height { return m }
            return nil
        }()
        let hasEffectiveMask = (effectiveMask32 != nil || effectiveMask16 != nil)

        let zCoordinate: Double? = {
            guard let dims = bundle.stackDimensions, dims.hasZ, !dims.isMIP else { return nil }
            return Double(dims.currentZ)
        }()

        // Reusable Float buffers across all selected channels to minimize heap allocations.
        let count = cropW * cropH
        var srcBuf = [Float](repeating: 0, count: count)
        var scratchBuf = [Float](repeating: 0, count: count)
        var g1Buf = [Float](repeating: 0, count: count)
        var dogBuf = [Float](repeating: 0, count: count)

        var allSpots: [SpotiflowSpot] = []
        var summaries: [SpotiflowChannelSummary] = []
        var nextID = 1
        var isTruncated = false
        var truncatedChannels: [String: Int] = [:]
        var discardedSpotCount = 0

        for chIdx in validIndices {
            let ch = bundle.channels[chIdx]
            let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
            guard plane.width == width, plane.height == height, plane.pixels.count == width * height else { continue }

            // 1. Copy cropped plane into contiguous Float buffer, track active intensity range,
            //    and detect whether exact-0 padded borders (CA-shift / stitched wedges) are present.
            var minVal: Float = .greatestFiniteMagnitude
            var nonZeroMinVal: Float = .greatestFiniteMagnitude
            var maxVal: Float = -.greatestFiniteMagnitude
            var zeroCount = 0
            var nonZeroCount = 0
            let nzSampleStride = max(1, count / 32_768)
            var nonZeroSamples: [Float] = []
            nonZeroSamples.reserveCapacity(min(count, 32_768 + 16))

            plane.pixels.withUnsafeBufferPointer { pBuf in
                srcBuf.withUnsafeMutableBufferPointer { sBuf in
                    guard let pBase = pBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                    if let activeMask {
                        activeMask.withUnsafeBufferPointer { mBuf in
                            let mBase = mBuf.baseAddress!
                            for ly in 0..<cropH {
                                let srcRow = pBase + (cropY0 + ly) * width + cropX0
                                let dstRow = sBase + ly * cropW
                                let mRow = mBase + ly * cropW
                                for lx in 0..<cropW {
                                    let v = Float(srcRow[lx])
                                    dstRow[lx] = v
                                    if v == 0 {
                                        zeroCount += 1
                                    } else {
                                        if nonZeroCount % nzSampleStride == 0 {
                                            nonZeroSamples.append(v)
                                        }
                                        nonZeroCount += 1
                                    }
                                    if mRow[lx] != 0 {
                                        if v < minVal { minVal = v }
                                        if v > 0 && v < nonZeroMinVal { nonZeroMinVal = v }
                                        if v > maxVal { maxVal = v }
                                    }
                                }
                            }
                        }
                    } else {
                        for ly in 0..<cropH {
                            let srcRow = pBase + (cropY0 + ly) * width + cropX0
                            let dstRow = sBase + ly * cropW
                            for lx in 0..<cropW {
                                let v = Float(srcRow[lx])
                                dstRow[lx] = v
                                if v == 0 {
                                    zeroCount += 1
                                } else {
                                    if nonZeroCount % nzSampleStride == 0 {
                                        nonZeroSamples.append(v)
                                    }
                                    nonZeroCount += 1
                                }
                                if v < minVal { minVal = v }
                                if v > 0 && v < nonZeroMinVal { nonZeroMinVal = v }
                                if v > maxVal { maxVal = v }
                            }
                        }
                    }
                }
            }

            let nonZeroMedian: Double = {
                guard !nonZeroSamples.isEmpty else { return 0.0 }
                nonZeroSamples.sort()
                return Double(nonZeroSamples[nonZeroSamples.count / 2])
            }()
            // Only treat exact-0 pixels as invalid zero-padding when >50% of the plane has a positive
            // baseline (>= 5 ADU) and exact zeros exist; synthetic zero-background images stay untouched.
            let hasZeroPadding = nonZeroCount > (count / 2) && zeroCount > 0 && nonZeroMedian >= 5.0
            let effectiveMin = (hasZeroPadding && nonZeroMinVal < .greatestFiniteMagnitude) ? nonZeroMinVal : minVal
            let span = Double(max(0, maxVal - effectiveMin))
            guard span > 0 else { continue }

            // Exact O(W*H) separable Chebyshev dilation marking pixels within zeroPadRadius of any exact-0 border pixel.
            let zeroNearMask: [UInt8]? = hasZeroPadding
                ? buildZeroProximityMask(src: srcBuf, width: cropW, height: cropH, radius: zeroPadRadius)
                : nil

            // 2. Separable 1D Gaussian blurs -> DoG = G(sigma1) - G(sigma2)
            separableGaussianBlur(src: srcBuf, width: cropW, height: cropH, kernel: kernel1, scratch: &scratchBuf, dst: &g1Buf)
            separableGaussianBlur(src: srcBuf, width: cropW, height: cropH, kernel: kernel2, scratch: &scratchBuf, dst: &dogBuf)

            g1Buf.withUnsafeBufferPointer { g1Ptr in
                dogBuf.withUnsafeMutableBufferPointer { dPtr in
                    guard let a = g1Ptr.baseAddress, let b = dPtr.baseAddress else { return }
                    for i in 0..<count {
                        b[i] = a[i] - b[i]
                    }
                }
            }

            // 3. Robust active-region DoG statistics (excluding border-margin & zero-padded overshoot pixels)
            let stats = computeActiveDoGStats(
                dog: dogBuf,
                width: cropW,
                height: cropH,
                cropX0: cropX0,
                cropY0: cropY0,
                fullWidth: width,
                fullHeight: height,
                edgeMargin: edgeMargin,
                activeMask: activeMask,
                zeroNearMask: zeroNearMask
            )
            guard stats.maxDoG > 1e-6 else { continue }

            let effectiveSigma: Double = {
                if stats.madSigma >= 1e-6 * max(1.0, span) {
                    return stats.madSigma
                }
                // Noiseless / synthetic constant-background fallback so float rounding ripples never trigger false spots.
                return max(1e-4, 0.001 * span)
            }()

            let threshold: Double
            if params.dogThreshold <= 0 {
                threshold = max(1e-5, stats.mean + snrMult * effectiveSigma)
            } else if params.dogThreshold < 1.0 {
                // RS-FISH normalized [0, 1] dynamic-range threshold
                threshold = max(1e-5, params.dogThreshold * span)
            } else {
                // Explicit raw 16-bit ADU DoG threshold
                threshold = params.dogThreshold
            }
            let thresholdF = Float(threshold)
            let snrThreshold = max(1.0, (threshold - stats.mean) / effectiveSigma)
            let minCurvatureRatio = 0.22 / (sigma1 * sigma1)
            let maxEdgeX = width - edgeMargin
            let maxEdgeY = height - edgeMargin
            let minRefinedX = Double(edgeMargin) - 0.5
            let maxRefinedX = Double(max(edgeMargin, width - 1 - edgeMargin)) + 0.5
            let minRefinedY = Double(edgeMargin) - 0.5
            let maxRefinedY = Double(max(edgeMargin, height - 1 - edgeMargin)) + 0.5

            // 4. Non-Maximum Suppression + Border/Zero-Pad/Hessian/Ring-Contrast Validation + Radial Symmetry Subpixel
            struct Candidate {
                let x: Double
                let y: Double
                let dog: Float
            }
            var candidates: [Candidate] = []
            candidates.reserveCapacity(min(maxPerChannel, 2048))
            var ringVals: [Float] = []
            ringVals.reserveCapacity(8 * ringRadius + 4)
            var ringDevs: [Float] = []
            ringDevs.reserveCapacity(8 * ringRadius + 4)

            dogBuf.withUnsafeBufferPointer { dBuf in
                srcBuf.withUnsafeBufferPointer { sBuf in
                    guard let dBase = dBuf.baseAddress, let sBase = sBuf.baseAddress else { return }
                    for ly in scanMinY...scanMaxY {
                        let gyInt = cropY0 + ly
                        if gyInt < edgeMargin || gyInt >= maxEdgeY { continue }
                        if ly < 1 || ly + 1 >= cropH { continue }
                        let rowOff = ly * cropW
                        for lx in scanMinX...scanMaxX {
                            let gxInt = cropX0 + lx
                            if gxInt < edgeMargin || gxInt >= maxEdgeX { continue }
                            if lx < 1 || lx + 1 >= cropW { continue }

                            let idx = rowOff + lx
                            let val = dBase[idx]
                            if val < thresholdF { continue }

                            // Reject exact-0 pixels and any pixel within zeroPadRadius of a zero-padded border.
                            if let zeroNearMask, zeroNearMask[idx] != 0 { continue }

                            // Fast 4-neighbor rejection before full (2r+1)x(2r+1) NMS window.
                            if dBase[idx - 1] >= val { continue }
                            if dBase[idx + 1] > val { continue }
                            if dBase[idx - cropW] >= val { continue }
                            if dBase[idx + cropW] > val { continue }

                            // Full (2*minDist+1)x(2*minDist+1) non-maximum suppression with deterministic tie-break.
                            let ny0 = max(0, ly - minDist)
                            let ny1 = min(cropH - 1, ly + minDist)
                            let nx0 = max(0, lx - minDist)
                            let nx1 = min(cropW - 1, lx + minDist)
                            var isMax = true
                            outer: for ny in ny0...ny1 {
                                let nRow = ny * cropW
                                for nx in nx0...nx1 {
                                    if nx == lx && ny == ly { continue }
                                    let nv = dBase[nRow + nx]
                                    if nv > val || (nv == val && (ny < ly || (ny == ly && nx < lx))) {
                                        isMax = false
                                        break outer
                                    }
                                }
                            }
                            if !isMax { continue }

                            // 2D Hessian concavity, isotropy (step-edge / ridge / corner rejection) & relative DoG sharpness.
                            let fC = Double(val)
                            let dxx = Double(dBase[idx - 1]) - 2.0 * fC + Double(dBase[idx + 1])
                            let dyy = Double(dBase[idx - cropW]) - 2.0 * fC + Double(dBase[idx + cropW])
                            if dxx >= 0.0 || dyy >= 0.0 { continue }
                            let dxy = 0.25 * (
                                Double(dBase[idx + cropW + 1])
                                - Double(dBase[idx + cropW - 1])
                                - Double(dBase[idx - cropW + 1])
                                + Double(dBase[idx - cropW - 1])
                            )
                            let detH = dxx * dyy - dxy * dxy
                            if detH <= 0.0 { continue }
                            let traceH = dxx + dyy
                            if traceH * traceH > 14.0 * detH { continue }
                            if -traceH < minCurvatureRatio * fC { continue }

                            // Local raw ring prominence & MAD check in srcBuf (rejects flat plateau corners,
                            // diffuse background/cytoplasm haze ripples, and shot-noise clusters inside bright cells).
                            ringVals.removeAll(keepingCapacity: true)
                            let ry0 = ly - ringRadius
                            let ry1 = ly + ringRadius
                            let rx0 = lx - ringRadius
                            let rx1 = lx + ringRadius
                            if ry0 >= 0 && ry1 < cropH && rx0 >= 0 && rx1 < cropW {
                                let topRow = ry0 * cropW
                                let botRow = ry1 * cropW
                                for rx in rx0...rx1 {
                                    let vt = sBase[topRow + rx]
                                    if !hasZeroPadding || vt > 0 { ringVals.append(vt) }
                                    let vb = sBase[botRow + rx]
                                    if !hasZeroPadding || vb > 0 { ringVals.append(vb) }
                                }
                                if ry0 + 1 <= ry1 - 1 {
                                    for ry in (ry0 + 1)..<ry1 {
                                        let rRow = ry * cropW
                                        let vl = sBase[rRow + rx0]
                                        if !hasZeroPadding || vl > 0 { ringVals.append(vl) }
                                        let vr = sBase[rRow + rx1]
                                        if !hasZeroPadding || vr > 0 { ringVals.append(vr) }
                                    }
                                }
                            } else {
                                let cRy0 = max(0, ry0)
                                let cRy1 = min(cropH - 1, ry1)
                                let cRx0 = max(0, rx0)
                                let cRx1 = min(cropW - 1, rx1)
                                for rx in cRx0...cRx1 {
                                    let vt = sBase[cRy0 * cropW + rx]
                                    if !hasZeroPadding || vt > 0 { ringVals.append(vt) }
                                    if cRy1 != cRy0 {
                                        let vb = sBase[cRy1 * cropW + rx]
                                        if !hasZeroPadding || vb > 0 { ringVals.append(vb) }
                                    }
                                }
                                if cRy0 + 1 <= cRy1 - 1 {
                                    for ry in (cRy0 + 1)..<cRy1 {
                                        let rRow = ry * cropW
                                        let vl = sBase[rRow + cRx0]
                                        if !hasZeroPadding || vl > 0 { ringVals.append(vl) }
                                        if cRx1 != cRx0 {
                                            let vr = sBase[rRow + cRx1]
                                            if !hasZeroPadding || vr > 0 { ringVals.append(vr) }
                                        }
                                    }
                                }
                            }
                            guard !ringVals.isEmpty else { continue }
                            ringVals.sort()
                            let ringMedF = ringVals[ringVals.count / 2]
                            let centerRaw = Double(sBase[idx])
                            let prominence = centerRaw - Double(ringMedF)
                            if prominence <= 0.0 { continue }

                            ringDevs.removeAll(keepingCapacity: true)
                            for rv in ringVals {
                                ringDevs.append(abs(rv - ringMedF))
                            }
                            ringDevs.sort()
                            let localRingMAD = 1.4826 * Double(ringDevs[ringDevs.count / 2])
                            if prominence <= max(2.5 * localRingMAD, 0.35 * threshold) { continue }

                            // Radial-symmetry subpixel center refinement (clamped to ±0.85 px of integer peak).
                            let (dx, dy) = refineRadialSymmetryCenter(
                                field: dBase,
                                width: cropW,
                                height: cropH,
                                px: lx,
                                py: ly,
                                supportRadius: supportR
                            )
                            let gx = min(max(Double(gxInt) + dx, 0.0), Double(width - 1))
                            let gy = min(max(Double(gyInt) + dy, 0.0), Double(height - 1))
                            if gx < minRefinedX || gx > maxRefinedX || gy < minRefinedY || gy > maxRefinedY {
                                continue
                            }

                            if !rois.isEmpty && !pointInAnyROI(x: gx, y: gy, rois: rois) {
                                continue
                            }
                            candidates.append(Candidate(x: gx, y: gy, dog: val))
                        }
                    }
                }
            }

            if candidates.count > maxPerChannel {
                let rawCount = candidates.count
                isTruncated = true
                truncatedChannels[ch.label] = rawCount
                discardedSpotCount += (rawCount - maxPerChannel)
                candidates.sort { $0.dog > $1.dog }
                candidates.removeSubrange(maxPerChannel..<candidates.count)
            }

            // 5. Convert candidates to SpotiflowSpot with SNR sigmoid probability, Cell ID, & 16-bit peak.
            var chProbs: [Double] = []
            chProbs.reserveCapacity(candidates.count)
            var inCells = 0
            var outCells = 0

            for cand in candidates {
                let snr = (Double(cand.dog) - stats.mean) / effectiveSigma
                let z = (snr - snrThreshold) / max(1.0, snrThreshold * 0.5)
                let prob = min(1.0, max(1e-6, 1.0 / (1.0 + exp(-(z + 0.2)))))

                let ix = min(max(Int(cand.x.rounded()), 0), width - 1)
                let iy = min(max(Int(cand.y.rounded()), 0), height - 1)
                let rawCell: UInt32
                if let m32 = effectiveMask32 {
                    rawCell = m32.maskLabel32(atX: ix, y: iy)
                } else if let m16 = effectiveMask16 {
                    rawCell = m16.maskLabel32(atX: ix, y: iy)
                } else {
                    rawCell = 0
                }
                let cellID: UInt32? = rawCell > 0 ? rawCell : nil
                let peak = sampleLocalPeak(plane: plane, cx: ix, cy: iy)

                allSpots.append(SpotiflowSpot(
                    id: nextID,
                    xPx: cand.x,
                    yPx: cand.y,
                    zPx: zCoordinate,
                    probability: prob,
                    wavelengthNm: ch.wavelengthNm,
                    channelLabel: ch.label,
                    cellID: cellID,
                    peakIntensity: peak
                ))
                nextID += 1
                chProbs.append(prob)
                if cellID != nil {
                    inCells += 1
                } else if hasEffectiveMask {
                    outCells += 1
                }
            }

            chProbs.sort()
            let medianP = chProbs.isEmpty ? 0 : chProbs[chProbs.count / 2]
            let meanP = chProbs.isEmpty ? 0 : chProbs.reduce(0, +) / Double(chProbs.count)
            summaries.append(SpotiflowChannelSummary(
                id: ch.wavelengthNm.map { "nm-\($0)" } ?? "lbl-\(ch.label)",
                wavelengthNm: ch.wavelengthNm,
                label: ch.label,
                csvURL: ch.plane.url,
                heatmapURL: nil,
                totalSpots: chProbs.count,
                medianProbability: medianP,
                meanProbability: meanP,
                spotsInCells: inCells,
                spotsOutsideCells: outCells
            ))
        }

        // Per-cell counts + dense 64×64 cluster finder (matches SpotiflowReader conventions).
        var perCell: [UInt32: [Int: Int]] = [:]
        var totalPerCell: [UInt32: Int] = [:]
        let binSize = 64.0
        var bins: [Int64: (count: Int, sumX: Double, sumY: Double)] = [:]

        for spot in allSpots {
            if let cid = spot.cellID, cid > 0 {
                let key = spot.wavelengthNm ?? 0
                perCell[cid, default: [:]][key, default: 0] += 1
                totalPerCell[cid, default: 0] += 1
            }
            let bx = Int64(floor(spot.xPx / binSize))
            let by = Int64(floor(spot.yPx / binSize))
            let bKey = (bx << 32) ^ (by & 0xFFFF_FFFF)
            var entry = bins[bKey] ?? (0, 0, 0)
            entry.count += 1
            entry.sumX += spot.xPx
            entry.sumY += spot.yPx
            bins[bKey] = entry
        }

        let denseCluster: SpotiflowCluster? = bins.values.max { $0.count < $1.count }.map { best in
            SpotiflowCluster(
                xPx: best.sumX / Double(max(1, best.count)),
                yPx: best.sumY / Double(max(1, best.count)),
                count: best.count
            )
        }

        let finalModelTag = isTruncated
            ? String(format: "RS-FISH (DoG+RS σ=%.1f, capped at %d/ch)", sigma1, maxPerChannel)
            : modelTag
        let dataset = SpotiflowDataset(
            sourceDirectory: bundle.sourceDirectory,
            channels: summaries.sorted { ($0.wavelengthNm ?? 9999) < ($1.wavelengthNm ?? 9999) },
            spots: allSpots,
            defaultThreshold: 0.5,
            spotsPerCell: perCell,
            totalSpotsPerCell: totalPerCell,
            denseCluster: denseCluster,
            modelName: finalModelTag
        )
        return RadialSymmetryDetectionResult(
            dataset: dataset,
            isTruncated: isTruncated,
            maxSpotsPerChannelLimit: maxPerChannel,
            truncatedChannels: truncatedChannels,
            discardedSpotCount: discardedSpotCount
        )
    }

    /// Formats detected spots in standard Fiji RS-FISH CSV format (`x,y,z,t,c,intensity`)
    /// for direct round-tripping with Fiji RS-FISH, Big-FISH, and Python analysis pipelines.
    /// When `channelIndexByLabel` is supplied (mapping channel label to 1-based bundle channel index),
    /// `c` uses that true hyperstack channel index and falls back to deterministic 1-based ordering otherwise.
    public static func formatRSFishCSV(
        spots: [SpotiflowSpot],
        zIndex: Int = 0,
        channelIndexByLabel: [String: Int] = [:],
        overviewScaleX: Double = 1.0,
        overviewScaleY: Double = 1.0
    ) -> String {
        var fallbackMap: [String: Int] = [:]
        var nextChannel = 1
        let reserved = Set(channelIndexByLabel.values.filter { $0 > 0 })
        func allocateFallbackIndex() -> Int {
            while reserved.contains(nextChannel) { nextChannel += 1 }
            let idx = nextChannel
            nextChannel += 1
            return idx
        }
        for s in spots {
            if let mapped = channelIndexByLabel[s.channelLabel], mapped > 0 { continue }
            let key = s.wavelengthNm.map { "nm:\($0)" } ?? "lbl:\(s.channelLabel)"
            if fallbackMap[key] == nil {
                fallbackMap[key] = allocateFallbackIndex()
            }
        }

        var lines: [String] = []
        lines.reserveCapacity(spots.count + 1)
        lines.append("x,y,z,t,c,intensity")

        let defaultZ = Double(zIndex)
        let sx = (overviewScaleX.isFinite && overviewScaleX > 0) ? overviewScaleX : 1.0
        let sy = (overviewScaleY.isFinite && overviewScaleY > 0) ? overviewScaleY : 1.0
        for s in spots {
            let c: Int
            if let mapped = channelIndexByLabel[s.channelLabel], mapped > 0 {
                c = mapped
            } else {
                let key = s.wavelengthNm.map { "nm:\($0)" } ?? "lbl:\(s.channelLabel)"
                c = fallbackMap[key] ?? 1
            }
            let z = s.zPx ?? defaultZ
            let intensity = s.peakIntensity.map(Double.init) ?? s.probability
            let xOut = sx == 1.0 ? s.xPx : ((s.xPx + 0.5) * sx - 0.5)
            let yOut = sy == 1.0 ? s.yPx : ((s.yPx + 0.5) * sy - 0.5)
            lines.append(String(format: "%.4f,%.4f,%.4f,1,%d,%.4f", xOut, yOut, z, c, intensity))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports detected spots in standard Fiji RS-FISH CSV format (`x,y,z,t,c,intensity`)
    /// for direct round-tripping with Fiji RS-FISH, Big-FISH, and Python analysis pipelines.
    public static func exportRSFishCSV(
        spots: [SpotiflowSpot],
        to url: URL,
        zIndex: Int = 0,
        channelIndexByLabel: [String: Int] = [:],
        overviewScaleX: Double = 1.0,
        overviewScaleY: Double = 1.0
    ) throws {
        let csv = formatRSFishCSV(
            spots: spots,
            zIndex: zIndex,
            channelIndexByLabel: channelIndexByLabel,
            overviewScaleX: overviewScaleX,
            overviewScaleY: overviewScaleY
        )
        let parentDir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try csv.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Separable 1D Gaussian Kernel & Blur

    private static func makeGaussianKernel(sigma: Double) -> [Float] {
        let s = max(0.3, sigma)
        let radius = max(1, Int(ceil(3.0 * s)))
        var half = [Double](repeating: 0, count: radius + 1)
        let invTwoSigmaSq = 1.0 / (2.0 * s * s)
        half[0] = 1.0
        var sum = 1.0
        for d in 1...radius {
            let w = exp(-Double(d * d) * invTwoSigmaSq)
            half[d] = w
            sum += 2.0 * w
        }
        let invSum = 1.0 / sum
        return half.map { Float($0 * invSum) }
    }

    private static func separableGaussianBlur(
        src: [Float],
        width: Int,
        height: Int,
        kernel: [Float],
        scratch: inout [Float],
        dst: inout [Float]
    ) {
        guard width > 0, height > 0, !kernel.isEmpty else { return }
        let radius = kernel.count - 1
        let k0 = kernel[0]

        // Horizontal pass: src -> scratch (clamped boundary + symmetric interior)
        let interiorStart = min(radius, width)
        let interiorEnd = max(interiorStart, width - radius)
        src.withUnsafeBufferPointer { sBuf in
            scratch.withUnsafeMutableBufferPointer { tBuf in
                guard let sBase = sBuf.baseAddress, let tBase = tBuf.baseAddress else { return }
                for y in 0..<height {
                    let sRow = sBase + y * width
                    let tRow = tBase + y * width
                    for x in 0..<interiorStart {
                        var acc = sRow[x] * k0
                        for d in 1...radius {
                            let xm = x >= d ? (x - d) : 0
                            let xp = (x + d) < width ? (x + d) : (width - 1)
                            acc += kernel[d] * (sRow[xm] + sRow[xp])
                        }
                        tRow[x] = acc
                    }
                    if interiorStart < interiorEnd {
                        for x in interiorStart..<interiorEnd {
                            var acc = sRow[x] * k0
                            for d in 1...radius {
                                acc += kernel[d] * (sRow[x - d] + sRow[x + d])
                            }
                            tRow[x] = acc
                        }
                    }
                    for x in interiorEnd..<width {
                        var acc = sRow[x] * k0
                        for d in 1...radius {
                            let xm = x >= d ? (x - d) : 0
                            let xp = (x + d) < width ? (x + d) : (width - 1)
                            acc += kernel[d] * (sRow[xm] + sRow[xp])
                        }
                        tRow[x] = acc
                    }
                }
            }
        }

        // Vertical pass: scratch -> dst (row-wise contiguous accumulation for L1 cache + SIMD)
        scratch.withUnsafeBufferPointer { sBuf in
            dst.withUnsafeMutableBufferPointer { dBuf in
                guard let sBase = sBuf.baseAddress, let dBase = dBuf.baseAddress else { return }
                for y in 0..<height {
                    let dRow = dBase + y * width
                    let sCenter = sBase + y * width
                    for x in 0..<width {
                        dRow[x] = sCenter[x] * k0
                    }
                    for d in 1...radius {
                        let kd = kernel[d]
                        let ym = y >= d ? (y - d) : 0
                        let yp = (y + d) < height ? (y + d) : (height - 1)
                        let sUp = sBase + ym * width
                        let sDown = sBase + yp * width
                        for x in 0..<width {
                            dRow[x] += kd * (sUp[x] + sDown[x])
                        }
                    }
                }
            }
        }
    }

    // MARK: - Zero-Padding Proximity Mask & Robust DoG Background Statistics

    /// Exact O(W*H) separable Chebyshev dilation: marks `1` at every pixel `(x, y)` whose
    /// `(2*radius+1) x (2*radius+1)` neighborhood in `src` contains at least one exact-0 pixel.
    private static func buildZeroProximityMask(src: [Float], width: Int, height: Int, radius: Int) -> [UInt8] {
        let count = width * height
        guard count > 0, radius >= 0 else { return [] }
        var horiz = [UInt8](repeating: 0, count: count)
        let negInf = -1_000_000
        let posInf = 1_000_000

        src.withUnsafeBufferPointer { sBuf in
            horiz.withUnsafeMutableBufferPointer { hBuf in
                guard let sBase = sBuf.baseAddress, let hBase = hBuf.baseAddress else { return }
                for y in 0..<height {
                    let rowOff = y * width
                    var lastZero = negInf
                    for x in 0..<width {
                        if sBase[rowOff + x] == 0 { lastZero = x }
                        if x - lastZero <= radius { hBase[rowOff + x] = 1 }
                    }
                    lastZero = posInf
                    var x = width - 1
                    while x >= 0 {
                        if sBase[rowOff + x] == 0 { lastZero = x }
                        if lastZero - x <= radius { hBase[rowOff + x] = 1 }
                        x -= 1
                    }
                }
            }
        }

        var dilated = [UInt8](repeating: 0, count: count)
        var lastZeroY = [Int](repeating: negInf, count: width)
        horiz.withUnsafeBufferPointer { hBuf in
            dilated.withUnsafeMutableBufferPointer { dBuf in
                guard let hBase = hBuf.baseAddress, let dBase = dBuf.baseAddress else { return }
                for y in 0..<height {
                    let rowOff = y * width
                    for x in 0..<width {
                        if hBase[rowOff + x] != 0 { lastZeroY[x] = y }
                        if y - lastZeroY[x] <= radius { dBase[rowOff + x] = 1 }
                    }
                }
                for x in 0..<width { lastZeroY[x] = posInf }
                var y = height - 1
                while y >= 0 {
                    let rowOff = y * width
                    for x in 0..<width {
                        if hBase[rowOff + x] != 0 { lastZeroY[x] = y }
                        if lastZeroY[x] - y <= radius { dBase[rowOff + x] = 1 }
                    }
                    y -= 1
                }
            }
        }
        return dilated
    }

    private struct ActiveDoGStats {
        let mean: Double
        let median: Double
        let madSigma: Double
        let maxDoG: Double
    }

    private static func computeActiveDoGStats(
        dog: [Float],
        width: Int,
        height: Int,
        cropX0: Int,
        cropY0: Int,
        fullWidth: Int,
        fullHeight: Int,
        edgeMargin: Int,
        activeMask: [UInt8]?,
        zeroNearMask: [UInt8]?
    ) -> ActiveDoGStats {
        let n = dog.count
        guard n > 0, width > 0, height > 0 else {
            return ActiveDoGStats(mean: 0, median: 0, madSigma: 0, maxDoG: 0)
        }

        let targetSamples = 131_072
        let lxMin = max(0, edgeMargin - cropX0)
        let lxMax = min(width - 1, fullWidth - edgeMargin - 1 - cropX0)
        let lyMin = max(0, edgeMargin - cropY0)
        let lyMax = min(height - 1, fullHeight - edgeMargin - 1 - cropY0)
        guard lxMin <= lxMax, lyMin <= lyMax else {
            return ActiveDoGStats(mean: 0, median: 0, madSigma: 0, maxDoG: 0)
        }

        var sum = 0.0
        var activeCount = 0
        var maxVal: Float = -.greatestFiniteMagnitude

        // First pass: exact mean, max, and active count (excluding edgeMargin borders & zero-padded zones).
        dog.withUnsafeBufferPointer { dBuf in
            guard let dBase = dBuf.baseAddress else { return }
            for ly in lyMin...lyMax {
                let rowOff = ly * width
                for lx in lxMin...lxMax {
                    let idx = rowOff + lx
                    if let activeMask, activeMask[idx] == 0 { continue }
                    if let zeroNearMask, zeroNearMask[idx] != 0 { continue }
                    let v = dBase[idx]
                    sum += Double(v)
                    if v > maxVal { maxVal = v }
                    activeCount += 1
                }
            }
        }

        guard activeCount > 0 else { return ActiveDoGStats(mean: 0, median: 0, madSigma: 0, maxDoG: 0) }
        let mean = sum / Double(activeCount)

        // Second pass: collect exact or deterministic stride-sampled valid values for median & MAD.
        let strideStep = max(1, activeCount / targetSamples)
        var samples: [Float] = []
        samples.reserveCapacity(min(activeCount, targetSamples + 16))
        dog.withUnsafeBufferPointer { dBuf in
            guard let dBase = dBuf.baseAddress else { return }
            var seen = 0
            for ly in lyMin...lyMax {
                let rowOff = ly * width
                for lx in lxMin...lxMax {
                    let idx = rowOff + lx
                    if let activeMask, activeMask[idx] == 0 { continue }
                    if let zeroNearMask, zeroNearMask[idx] != 0 { continue }
                    if seen % strideStep == 0 {
                        samples.append(dBase[idx])
                    }
                    seen += 1
                }
            }
        }

        guard !samples.isEmpty else {
            return ActiveDoGStats(mean: mean, median: mean, madSigma: 0, maxDoG: Double(maxVal))
        }
        samples.sort()
        let medF = samples[samples.count / 2]
        var absDev = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            absDev[i] = abs(samples[i] - medF)
        }
        absDev.sort()
        let mad = Double(absDev[absDev.count / 2])
        return ActiveDoGStats(
            mean: mean,
            median: Double(medF),
            madSigma: 1.4826 * mad,
            maxDoG: Double(maxVal)
        )
    }

    // MARK: - 2D Radial Symmetry Subpixel Localization (Parthasarathy 2012 / RS-FISH)

    /// Closed-form 2×2 weighted least-squares intersection of intensity gradient lines around
    /// integer peak `(px, py)`, clamped to `±0.85 px` of the integer peak.
    private static func refineRadialSymmetryCenter(
        field: UnsafePointer<Float>,
        width: Int,
        height: Int,
        px: Int,
        py: Int,
        supportRadius: Int
    ) -> (dx: Double, dy: Double) {
        let ixMin = max(0, px - supportRadius)
        let ixMax = min(width - 2, px + supportRadius - 1)
        let iyMin = max(0, py - supportRadius)
        let iyMax = min(height - 2, py + supportRadius - 1)
        guard ixMin <= ixMax, iyMin <= iyMax else { return (0.0, 0.0) }

        var sXX = 0.0
        var sYY = 0.0
        var sXY = 0.0
        var bX = 0.0
        var bY = 0.0

        let dpx = Double(px)
        let dpy = Double(py)

        for j in iyMin...iyMax {
            let row0 = j * width
            let row1 = (j + 1) * width
            let v = (Double(j) + 0.5) - dpy
            let v2 = v * v
            for i in ixMin...ixMax {
                let f00 = Double(field[row0 + i])
                let f10 = Double(field[row0 + i + 1])
                let f01 = Double(field[row1 + i])
                let f11 = Double(field[row1 + i + 1])

                // Roberts-cross diagonal differences at half-pixel midpoint (i + 0.5, j + 0.5)
                let du = f11 - f00
                let dv = f01 - f10
                let gx = du - dv
                let gy = du + dv
                let g2 = gx * gx + gy * gy
                if g2 <= 1e-18 { continue }

                let u = (Double(i) + 0.5) - dpx
                // Distance-regularized gradient-squared weighting (Parthasarathy 2012):
                // g^2 cancels with the unit-normal denominator, leaving alpha = 1 / sqrt(u^2 + v^2 + 0.25).
                let alpha = 1.0 / (u * u + v2 + 0.25).squareRoot()
                let agx = alpha * gx
                let agy = alpha * gy

                sXX += agy * gy
                sYY += agx * gx
                sXY -= agx * gy

                let cross = gy * u - gx * v
                bX += agy * cross
                bY -= agx * cross
            }
        }

        let trace = sXX + sYY
        let det = sXX * sYY - sXY * sXY
        guard trace > 1e-12, det > 1e-12 * trace * trace else {
            return (0.0, 0.0)
        }

        let dx = (sYY * bX - sXY * bY) / det
        let dy = (sXX * bY - sXY * bX) / det
        guard dx.isFinite, dy.isFinite else { return (0.0, 0.0) }

        return (
            dx: min(0.85, max(-0.85, dx)),
            dy: min(0.85, max(-0.85, dy))
        )
    }

    // MARK: - ROI Interior & Local Peak Helpers

    private static func pointInAnyROI(x: Double, y: Double, rois: [ROIScopeGeometry]) -> Bool {
        for roi in rois {
            if pointInROI(x: x, y: y, roi: roi) { return true }
        }
        return false
    }

    private static func pointInROI(x: Double, y: Double, roi: ROIScopeGeometry) -> Bool {
        let minX = Double(roi.x)
        let minY = Double(roi.y)
        let maxX = Double(roi.x + roi.width)
        let maxY = Double(roi.y + roi.height)
        guard x >= minX, x <= maxX, y >= minY, y <= maxY else { return false }

        switch roi.shape.lowercased() {
        case "oval":
            let cx = minX + Double(roi.width) * 0.5
            let cy = minY + Double(roi.height) * 0.5
            let rx = max(0.5, Double(roi.width) * 0.5)
            let ry = max(0.5, Double(roi.height) * 0.5)
            let dx = (x - cx) / rx
            let dy = (y - cy) / ry
            return dx * dx + dy * dy <= 1.0

        case "polygon":
            guard let pts = roi.polygon, pts.count >= 3 else { return true }
            var inside = false
            let n = pts.count
            var j = n - 1
            for i in 0..<n {
                guard pts[i].count >= 2, pts[j].count >= 2 else { j = i; continue }
                let xi = pts[i][0]
                let yi = pts[i][1]
                let xj = pts[j][0]
                let yj = pts[j][1]
                if (yi > y) != (yj > y) {
                    let xInt = xi + (y - yi) * (xj - xi) / (yj - yi)
                    if x < xInt { inside.toggle() }
                }
                j = i
            }
            return inside

        default:
            return true
        }
    }

    private static func sampleLocalPeak(plane: TIFFPlane, cx: Int, cy: Int) -> UInt16 {
        var best: UInt16 = 0
        for dy in -1...1 {
            for dx in -1...1 {
                if let v = plane.sample(x: cx + dx, y: cy + dy), v > best { best = v }
            }
        }
        return best
    }
}

// MARK: - Subpixel 3×3 Quadratic Peak Refiner (Manual Spot Snapping)

/// Result of finding the brightest local pixel around a seed point and fitting a 3×3
/// quadratic (parabolic) subpixel peak along X and Y.
public struct RefinedPeakResult: Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let peakX: Int
    public let peakY: Int
    public let peakIntensity: UInt16

    public init(x: Double, y: Double, peakX: Int, peakY: Int, peakIntensity: UInt16) {
        self.x = x
        self.y = y
        self.peakX = peakX
        self.peakY = peakY
        self.peakIntensity = peakIntensity
    }
}

public enum SubpixelPeakRefiner: Sendable {
    /// Searches `±searchRadiusPx` around `(nearX, nearY)` in `plane` for the brightest local pixel,
    /// then applies 3×3 1D parabolic (quadratic) subpixel refinement `(dx, dy) ∈ [-0.5, 0.5]`.
    public static func refinePeak(
        in plane: TIFFPlane,
        nearX: Double,
        nearY: Double,
        searchRadiusPx: Int = 4
    ) -> RefinedPeakResult? {
        refinePeak(
            pixels: plane.pixels,
            width: plane.width,
            height: plane.height,
            nearX: nearX,
            nearY: nearY,
            searchRadiusPx: searchRadiusPx
        )
    }

    /// Pure pixel-buffer overload for fast local peak search + 3×3 parabolic subpixel refinement.
    public static func refinePeak(
        pixels: [UInt16],
        width: Int,
        height: Int,
        nearX: Double,
        nearY: Double,
        searchRadiusPx: Int = 4
    ) -> RefinedPeakResult? {
        guard width > 0, height > 0, pixels.count >= width * height,
              nearX.isFinite, nearY.isFinite else {
            return nil
        }

        let r = max(0, searchRadiusPx)
        let cx = min(max(Int(nearX.rounded()), 0), width - 1)
        let cy = min(max(Int(nearY.rounded()), 0), height - 1)
        let x0 = max(0, cx - r)
        let x1 = min(width - 1, cx + r)
        let y0 = max(0, cy - r)
        let y1 = min(height - 1, cy + r)

        var bestX = cx
        var bestY = cy
        var bestVal = pixels[cy * width + cx]
        var bestDist2 = (Double(cx) - nearX) * (Double(cx) - nearX) + (Double(cy) - nearY) * (Double(cy) - nearY)

        for y in y0...y1 {
            let rowOff = y * width
            let dy = Double(y) - nearY
            for x in x0...x1 {
                let v = pixels[rowOff + x]
                if v > bestVal {
                    bestVal = v
                    bestX = x
                    bestY = y
                    let dx = Double(x) - nearX
                    bestDist2 = dx * dx + dy * dy
                } else if v == bestVal {
                    let dx = Double(x) - nearX
                    let d2 = dx * dx + dy * dy
                    if d2 < bestDist2 {
                        bestX = x
                        bestY = y
                        bestDist2 = d2
                    }
                }
            }
        }

        let cVal = Double(bestVal)
        let dx: Double = {
            guard bestX > 0 && bestX < width - 1 else { return 0.0 }
            let left = Double(pixels[bestY * width + (bestX - 1)])
            let right = Double(pixels[bestY * width + (bestX + 1)])
            let denom = left - 2.0 * cVal + right
            guard denom < -1e-9 else { return 0.0 }
            let raw = 0.5 * (left - right) / denom
            guard raw.isFinite else { return 0.0 }
            return min(max(raw, -0.5), 0.5)
        }()

        let dy: Double = {
            guard bestY > 0 && bestY < height - 1 else { return 0.0 }
            let top = Double(pixels[(bestY - 1) * width + bestX])
            let bottom = Double(pixels[(bestY + 1) * width + bestX])
            let denom = top - 2.0 * cVal + bottom
            guard denom < -1e-9 else { return 0.0 }
            let raw = 0.5 * (top - bottom) / denom
            guard raw.isFinite else { return 0.0 }
            return min(max(raw, -0.5), 0.5)
        }()

        let refinedX = min(max(Double(bestX) + dx, 0.0), Double(width - 1))
        let refinedY = min(max(Double(bestY) + dy, 0.0), Double(height - 1))
        return RefinedPeakResult(
            x: refinedX,
            y: refinedY,
            peakX: bestX,
            peakY: bestY,
            peakIntensity: bestVal
        )
    }
}
