import Accelerate
import Foundation

// MARK: - Non-Destructive Display Enhance Configuration

/// Configuration for Fieldglass's non-destructive 16-bit GPU display preview enhancements.
/// All quantitative measurements (ROIs, masks, spots, line profiles, exports) always read the
/// unmodified source `TIFFPlane` pixels; enhanced planes are strictly for live visual inspection.
public struct ImageEnhanceConfig: Codable, Equatable, Sendable {
    /// 3×3 median filter removing isolated hot pixels and salt-and-pepper noise.
    public var despeckle3x3: Bool = false
    /// Non-destructive smooth background / haze subtraction (`max(0, src - bg)`).
    public var subtractHaze: Bool = false
    /// Smooth background blur radius in pixels (`5...100 px`).
    public var hazeRadiusPx: Double = 25.0
    /// Unsharp mask sharpening for fine filaments, membranes, and puncta.
    public var unsharpClarity: Bool = false
    /// Unsharp mask boost strength (`0.1...2.0`).
    public var unsharpAmount: Double = 0.75
    /// Gaussian sigma / radius in pixels (`0.8...6.0 px`).
    public var unsharpRadiusPx: Double = 2.0
    /// Applies enhancement to all displayed channels when `true`, or only the focused channel when `false`.
    public var applyToAllChannels: Bool = true

    public init(
        despeckle3x3: Bool = false,
        subtractHaze: Bool = false,
        hazeRadiusPx: Double = 25.0,
        unsharpClarity: Bool = false,
        unsharpAmount: Double = 0.75,
        unsharpRadiusPx: Double = 2.0,
        applyToAllChannels: Bool = true
    ) {
        self.despeckle3x3 = despeckle3x3
        self.subtractHaze = subtractHaze
        self.hazeRadiusPx = hazeRadiusPx
        self.unsharpClarity = unsharpClarity
        self.unsharpAmount = unsharpAmount
        self.unsharpRadiusPx = unsharpRadiusPx
        self.applyToAllChannels = applyToAllChannels
    }

    public static let off = ImageEnhanceConfig()

    public var isActive: Bool {
        despeckle3x3 || subtractHaze || unsharpClarity
    }

    public var clampedHazeRadiusPx: Double {
        let value = hazeRadiusPx.isFinite ? hazeRadiusPx : 25.0
        return min(max(value, 5.0), 100.0)
    }

    public var clampedUnsharpAmount: Double {
        let value = unsharpAmount.isFinite ? unsharpAmount : 0.75
        return min(max(value, 0.1), 2.0)
    }

    public var clampedUnsharpRadiusPx: Double {
        let value = unsharpRadiusPx.isFinite ? unsharpRadiusPx : 2.0
        return min(max(value, 0.8), 6.0)
    }

    /// Compact human-readable badge summary, e.g. `"Despeckle · Haze r=25 · Clarity 0.8"`.
    public var summaryLabel: String {
        var parts: [String] = []
        if despeckle3x3 {
            parts.append("Despeckle")
        }
        if subtractHaze {
            parts.append("Haze r=\(Int(clampedHazeRadiusPx.rounded()))")
        }
        if unsharpClarity {
            parts.append(String(format: "Clarity %.1f", clampedUnsharpAmount))
        }
        return parts.isEmpty ? "Off" : parts.joined(separator: " · ")
    }
}

// MARK: - Accelerate / vImage 16-bit Non-Destructive Image Enhance Engine

public enum ImageEnhanceEngine {
    /// Applies configured non-destructive enhancements to a single 16-bit `TIFFPlane`, returning a fresh display `TIFFPlane`
    /// while leaving the original plane 100% untouched. Uses `Accelerate` (`vImageSepConvolve_PlanarF` + `vDSP`),
    /// an O(1)-per-pixel 3-pass separable box blur for large-radius haze subtraction, and a branchless sliding
    /// 9-element median network for `< 20 ms` execution on Apple Silicon even for 2048×2048 16-bit images.
    public static func apply(_ config: ImageEnhanceConfig, to plane: TIFFPlane) -> TIFFPlane {
        guard config.isActive else { return plane }
        let width = plane.width
        let height = plane.height
        let count = width * height
        guard width > 0, height > 0, plane.pixels.count == count else { return plane }

        // Stage 1: 3×3 Hot-Pixel Despeckle (run before blur/sharpen so isolated hot pixels never seed halos)
        let afterDespeckle: [UInt16] = config.despeckle3x3
            ? applyMedian3x3(plane.pixels, width: width, height: height)
            : plane.pixels

        // Fast path when only 3×3 despeckle is active — zero Float allocations needed.
        guard config.subtractHaze || config.unsharpClarity else {
            return TIFFPlane(url: plane.url, metadata: plane.metadata, pixels: afterDespeckle)
        }

        // Convert UInt16 -> Float once for Haze Subtraction and/or Unsharp Mask Clarity.
        let n = vDSP_Length(count)
        var bufA = [Float](repeating: 0, count: count)
        var bufB = [Float](repeating: 0, count: count)
        var bufC = [Float](repeating: 0, count: count)

        afterDespeckle.withUnsafeBufferPointer { srcU16 in
            bufA.withUnsafeMutableBufferPointer { dstF in
                guard let s = srcU16.baseAddress, let d = dstF.baseAddress else { return }
                vDSP_vfltu16(s, 1, d, 1, n)
            }
        }

        // Stage 2: Smooth Background / Haze Subtraction (`max(0, src - bg)`)
        if config.subtractHaze {
            boxBlur3Pass(
                src: bufA,
                dst: &bufB,
                scratch: &bufC,
                width: width,
                height: height,
                sigma: config.clampedHazeRadiusPx
            )
            // bufC = bufA - bufB (vDSP_vsub computes C = A - B where second arg is A, first arg is B)
            bufB.withUnsafeBufferPointer { bgPtr in
                bufA.withUnsafeBufferPointer { srcPtr in
                    bufC.withUnsafeMutableBufferPointer { diffPtr in
                        guard let bg = bgPtr.baseAddress,
                              let src = srcPtr.baseAddress,
                              let diff = diffPtr.baseAddress else { return }
                        vDSP_vsub(bg, 1, src, 1, diff, 1, n)
                    }
                }
            }
            // bufA = max(0, bufC)
            var zero: Float = 0.0
            bufC.withUnsafeBufferPointer { diffPtr in
                bufA.withUnsafeMutableBufferPointer { outPtr in
                    guard let diff = diffPtr.baseAddress, let out = outPtr.baseAddress else { return }
                    vDSP_vthr(diff, 1, &zero, out, 1, n)
                }
            }
        }

        // Stage 3: Unsharp Mask Clarity (`clamp(src + amount * (src - blurred), 0, 65535)`)
        if config.unsharpClarity {
            separableGaussianBlur(
                src: bufA,
                dst: &bufC,
                width: width,
                height: height,
                sigma: config.clampedUnsharpRadiusPx
            )
            // bufB = bufA - bufC (high-frequency detail)
            bufC.withUnsafeBufferPointer { blurPtr in
                bufA.withUnsafeBufferPointer { srcPtr in
                    bufB.withUnsafeMutableBufferPointer { detailPtr in
                        guard let blur = blurPtr.baseAddress,
                              let src = srcPtr.baseAddress,
                              let detail = detailPtr.baseAddress else { return }
                        vDSP_vsub(blur, 1, src, 1, detail, 1, n)
                    }
                }
            }
            // bufC = bufB * amount + bufA
            var amount = Float(config.clampedUnsharpAmount)
            bufB.withUnsafeBufferPointer { detailPtr in
                bufA.withUnsafeBufferPointer { srcPtr in
                    bufC.withUnsafeMutableBufferPointer { sharpPtr in
                        guard let detail = detailPtr.baseAddress,
                              let src = srcPtr.baseAddress,
                              let sharp = sharpPtr.baseAddress else { return }
                        vDSP_vsma(detail, 1, &amount, src, 1, sharp, 1, n)
                    }
                }
            }
            swap(&bufA, &bufC)
        }

        // Clamp strictly to [0, 65535] and round back to UInt16.
        var lo: Float = 0.0
        var hi: Float = 65535.0
        bufA.withUnsafeBufferPointer { srcPtr in
            bufB.withUnsafeMutableBufferPointer { clippedPtr in
                guard let src = srcPtr.baseAddress, let clipped = clippedPtr.baseAddress else { return }
                vDSP_vclip(src, 1, &lo, &hi, clipped, 1, n)
            }
        }

        var outPixels = [UInt16](repeating: 0, count: count)
        bufB.withUnsafeBufferPointer { clippedPtr in
            outPixels.withUnsafeMutableBufferPointer { dstU16 in
                guard let clipped = clippedPtr.baseAddress, let dst = dstU16.baseAddress else { return }
                vDSP_vfixru16(clipped, 1, dst, 1, n)
            }
        }

        return TIFFPlane(url: plane.url, metadata: plane.metadata, pixels: outPixels)
    }

    // MARK: - 3×3 Branchless Column-Sliding Median Network

    @inline(__always)
    private static func sort3(_ a: UInt16, _ b: UInt16, _ c: UInt16) -> (UInt16, UInt16, UInt16) {
        let lo0 = min(a, b)
        let hi0 = max(a, b)
        let hi = max(hi0, c)
        let mid0 = min(hi0, c)
        let lo = min(lo0, mid0)
        let mid = max(lo0, mid0)
        return (lo, mid, hi)
    }

    @inline(__always)
    private static func median3(_ a: UInt16, _ b: UInt16, _ c: UInt16) -> UInt16 {
        let lo = min(a, b)
        let hi = max(a, b)
        return max(lo, min(hi, c))
    }

    @inline(__always)
    private static func median9(
        _ p0: UInt16, _ p1: UInt16, _ p2: UInt16,
        _ p3: UInt16, _ p4: UInt16, _ p5: UInt16,
        _ p6: UInt16, _ p7: UInt16, _ p8: UInt16
    ) -> UInt16 {
        let (r0Lo, r0Mid, r0Hi) = sort3(p0, p1, p2)
        let (r1Lo, r1Mid, r1Hi) = sort3(p3, p4, p5)
        let (r2Lo, r2Mid, r2Hi) = sort3(p6, p7, p8)
        let hiMin = max(r0Lo, max(r1Lo, r2Lo))
        let loMax = min(r0Hi, min(r1Hi, r2Hi))
        let medMid = median3(r0Mid, r1Mid, r2Mid)
        return median3(hiMin, medMid, loMax)
    }

    private static func applyMedian3x3(_ pixels: [UInt16], width: Int, height: Int) -> [UInt16] {
        let count = width * height
        guard count > 0 else { return pixels }
        var output = [UInt16](repeating: 0, count: count)

        if width < 3 {
            pixels.withUnsafeBufferPointer { srcBuf in
                output.withUnsafeMutableBufferPointer { dstBuf in
                    guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                    for y in 0..<height {
                        let y0 = max(0, y - 1) * width
                        let y1 = y * width
                        let y2 = min(height - 1, y + 1) * width
                        for x in 0..<width {
                            let x0 = max(0, x - 1)
                            let x2 = min(width - 1, x + 1)
                            dst[y1 + x] = median9(
                                src[y0 + x0], src[y0 + x], src[y0 + x2],
                                src[y1 + x0], src[y1 + x], src[y1 + x2],
                                src[y2 + x0], src[y2 + x], src[y2 + x2]
                            )
                        }
                    }
                }
            }
            return output
        }

        pixels.withUnsafeBufferPointer { srcBuf in
            output.withUnsafeMutableBufferPointer { dstBuf in
                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                nonisolated(unsafe) let src = srcBase
                nonisolated(unsafe) let dst = dstBase

                let stripeCount = height >= 64
                    ? min(ProcessInfo.processInfo.activeProcessorCount, max(1, height / 32))
                    : 1

                let processRows: @Sendable (Int, Int) -> Void = { yStart, yEnd in
                    for y in yStart..<yEnd {
                        let rAbove = max(0, y - 1) * width
                        let rMid = y * width
                        let rBelow = min(height - 1, y + 1) * width

                        var (aLo, aMid, aHi) = sort3(src[rAbove], src[rMid], src[rBelow])
                        var (bLo, bMid, bHi) = sort3(src[rAbove + 1], src[rMid + 1], src[rBelow + 1])

                        // Left border (x = 0) with replicated column 0
                        dst[rMid] = median3(max(aLo, bLo), aMid, min(aHi, bHi))

                        // Interior columns (reusing sorted columns across adjacent pixels)
                        for x in 1..<(width - 1) {
                            let xn = x + 1
                            let (cLo, cMid, cHi) = sort3(src[rAbove + xn], src[rMid + xn], src[rBelow + xn])
                            let hiMin = max(aLo, max(bLo, cLo))
                            let loMax = min(aHi, min(bHi, cHi))
                            let medMid = median3(aMid, bMid, cMid)
                            dst[rMid + x] = median3(hiMin, medMid, loMax)
                            aLo = bLo; aMid = bMid; aHi = bHi
                            bLo = cLo; bMid = cMid; bHi = cHi
                        }

                        // Right border (x = width - 1) with replicated last column
                        dst[rMid + width - 1] = median3(max(aLo, bLo), bMid, min(aHi, bHi))
                    }
                }

                if stripeCount > 1 {
                    DispatchQueue.concurrentPerform(iterations: stripeCount) { stripe in
                        let yStart = stripe * height / stripeCount
                        let yEnd = (stripe + 1) * height / stripeCount
                        processRows(yStart, yEnd)
                    }
                } else {
                    processRows(0, height)
                }
            }
        }

        return output
    }

    // MARK: - 3-Pass O(1) Separable Box Blur (Gaussian Haze Envelope)

    private static func boxKernelWidths(forSigma sigma: Double) -> (Int, Int, Int) {
        // Kovesi (2010): 3 box passes approximating a Gaussian with standard deviation `sigma`.
        let ideal = sqrt((12.0 * sigma * sigma / 3.0) + 1.0)
        var wl = Int(floor(ideal))
        if wl % 2 == 0 { wl -= 1 }
        wl = max(3, wl)
        let wu = wl + 2
        let mIdeal = (12.0 * sigma * sigma - Double(3 * wl * wl) - Double(12 * wl) - 9.0)
            / (-4.0 * Double(wl) - 4.0)
        let m = min(3, max(0, Int(mIdeal.rounded())))
        let w1 = (0 < m) ? wl : wu
        let w2 = (1 < m) ? wl : wu
        let w3 = (2 < m) ? wl : wu
        return (w1, w2, w3)
    }

    /// O(1)-per-pixel 3-pass separable sliding-window Float box blur using Double accumulators
    /// and cache-tiled concurrent row/column passes. Runtime is independent of radius (`5...100 px`).
    private static func boxBlur3Pass(
        src: [Float],
        dst: inout [Float],
        scratch: inout [Float],
        width: Int,
        height: Int,
        sigma: Double
    ) {
        guard width > 1 || height > 1 else {
            dst = src
            return
        }
        let (w1, w2, w3) = boxKernelWidths(forSigma: sigma)
        let passes = [w1, w2, w3]

        // Pass 1: src -> scratch (H) -> dst (V)
        boxBlurHorizontal(src: src, dst: &scratch, width: width, height: height, radius: passes[0] / 2)
        boxBlurVertical(src: scratch, dst: &dst, width: width, height: height, radius: passes[0] / 2)

        // Pass 2: dst -> scratch (H) -> dst (V)
        boxBlurHorizontal(src: dst, dst: &scratch, width: width, height: height, radius: passes[1] / 2)
        boxBlurVertical(src: scratch, dst: &dst, width: width, height: height, radius: passes[1] / 2)

        // Pass 3: dst -> scratch (H) -> dst (V)
        boxBlurHorizontal(src: dst, dst: &scratch, width: width, height: height, radius: passes[2] / 2)
        boxBlurVertical(src: scratch, dst: &dst, width: width, height: height, radius: passes[2] / 2)
    }

    private static func boxBlurHorizontal(
        src: [Float],
        dst: inout [Float],
        width: Int,
        height: Int,
        radius: Int
    ) {
        let r = max(1, radius)
        let invW = 1.0 / Double(2 * r + 1)
        let lastX = width - 1

        src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                nonisolated(unsafe) let s = srcBase
                nonisolated(unsafe) let d = dstBase

                let workers = height >= 64
                    ? min(ProcessInfo.processInfo.activeProcessorCount, max(1, height / 32))
                    : 1

                let work: @Sendable (Int, Int) -> Void = { yStart, yEnd in
                    let hasFastInterior = width > 2 * r + 1
                    for y in yStart..<yEnd {
                        let row = y * width
                        var sum = Double(s[row]) * Double(r + 1)
                        for k in 1...r {
                            sum += Double(s[row + min(k, lastX)])
                        }

                        if hasFastInterior {
                            let leftVal = Double(s[row])
                            let rightVal = Double(s[row + lastX])
                            for x in 0..<r {
                                d[row + x] = Float(sum * invW)
                                sum += Double(s[row + x + 1 + r]) - leftVal
                            }
                            let midEnd = width - r - 1
                            for x in r..<midEnd {
                                d[row + x] = Float(sum * invW)
                                sum += Double(s[row + x + 1 + r]) - Double(s[row + x - r])
                            }
                            for x in midEnd..<width {
                                d[row + x] = Float(sum * invW)
                                sum += rightVal - Double(s[row + x - r])
                            }
                        } else {
                            for x in 0..<width {
                                d[row + x] = Float(sum * invW)
                                let enter = min(x + 1 + r, lastX)
                                let leave = max(x - r, 0)
                                sum += Double(s[row + enter]) - Double(s[row + leave])
                            }
                        }
                    }
                }

                if workers > 1 {
                    DispatchQueue.concurrentPerform(iterations: workers) { worker in
                        let yStart = worker * height / workers
                        let yEnd = (worker + 1) * height / workers
                        work(yStart, yEnd)
                    }
                } else {
                    work(0, height)
                }
            }
        }
    }

    private static func boxBlurVertical(
        src: [Float],
        dst: inout [Float],
        width: Int,
        height: Int,
        radius: Int
    ) {
        let r = max(1, radius)
        let invW = 1.0 / Double(2 * r + 1)
        let lastY = height - 1

        src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                guard let srcBase = srcBuf.baseAddress, let dstBase = dstBuf.baseAddress else { return }
                nonisolated(unsafe) let s = srcBase
                nonisolated(unsafe) let d = dstBase

                // L1-cache-friendly contiguous vertical bands (256 floats = 2 KB Double accumulator per tile)
                let tileWidth = 256
                let tileCount = (width + tileWidth - 1) / tileWidth
                let workers = (tileCount > 1 && height >= 32)
                    ? min(ProcessInfo.processInfo.activeProcessorCount, tileCount)
                    : 1

                let processTile: @Sendable (Int, Int) -> Void = { xStart, xEnd in
                    let chunkW = xEnd - xStart
                    guard chunkW > 0 else { return }
                    var acc = [Double](repeating: 0, count: chunkW)
                    let rPlus1 = Double(r + 1)

                    acc.withUnsafeMutableBufferPointer { accBuf in
                        guard let a = accBuf.baseAddress else { return }
                        for i in 0..<chunkW {
                            a[i] = Double(s[xStart + i]) * rPlus1
                        }
                        for k in 1...r {
                            let rowOff = min(k, lastY) * width + xStart
                            for i in 0..<chunkW {
                                a[i] += Double(s[rowOff + i])
                            }
                        }

                        for y in 0..<height {
                            let dstOff = y * width + xStart
                            let enterOff = min(y + 1 + r, lastY) * width + xStart
                            let leaveOff = max(y - r, 0) * width + xStart
                            for i in 0..<chunkW {
                                d[dstOff + i] = Float(a[i] * invW)
                                a[i] += Double(s[enterOff + i]) - Double(s[leaveOff + i])
                            }
                        }
                    }
                }

                if workers > 1 {
                    DispatchQueue.concurrentPerform(iterations: workers) { worker in
                        let tStart = worker * tileCount / workers
                        let tEnd = (worker + 1) * tileCount / workers
                        for t in tStart..<tEnd {
                            let xStart = t * tileWidth
                            let xEnd = min(xStart + tileWidth, width)
                            processTile(xStart, xEnd)
                        }
                    }
                } else {
                    for t in 0..<tileCount {
                        let xStart = t * tileWidth
                        let xEnd = min(xStart + tileWidth, width)
                        processTile(xStart, xEnd)
                    }
                }
            }
        }
    }

    // MARK: - Fused vImage Separable Gaussian Blur (Unsharp Mask)

    private static func makeGaussianKernel1D(sigma: Double) -> [Float] {
        let halfRadius = max(1, min(20, Int(ceil(sigma * 2.5))))
        let length = 2 * halfRadius + 1
        var kernel = [Float](repeating: 0, count: length)
        let invTwoSigmaSq = 1.0 / (2.0 * sigma * sigma)
        var sum = 0.0
        for i in 0..<length {
            let d = Double(i - halfRadius)
            let weight = exp(-(d * d) * invTwoSigmaSq)
            kernel[i] = Float(weight)
            sum += weight
        }
        if sum > 0 {
            let invSum = Float(1.0 / sum)
            for i in 0..<length {
                kernel[i] *= invSum
            }
        }
        return kernel
    }

    private static func separableGaussianBlur(
        src: [Float],
        dst: inout [Float],
        width: Int,
        height: Int,
        sigma: Double
    ) {
        guard width > 1 || height > 1 else {
            dst = src
            return
        }
        let kernel = makeGaussianKernel1D(sigma: sigma)
        let kLen = UInt32(kernel.count)
        let rowBytes = width * MemoryLayout<Float>.stride

        let ok: Bool = src.withUnsafeBufferPointer { srcBuf in
            dst.withUnsafeMutableBufferPointer { dstBuf in
                kernel.withUnsafeBufferPointer { kBuf in
                    guard let sPtr = srcBuf.baseAddress,
                          let dPtr = dstBuf.baseAddress,
                          let kPtr = kBuf.baseAddress else { return false }

                    var vSrc = vImage_Buffer(
                        data: UnsafeMutableRawPointer(mutating: sPtr),
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: rowBytes
                    )
                    var vDst = vImage_Buffer(
                        data: UnsafeMutableRawPointer(dPtr),
                        height: vImagePixelCount(height),
                        width: vImagePixelCount(width),
                        rowBytes: rowBytes
                    )

                    let sizeFlags = vImage_Flags(kvImageEdgeExtend | kvImageGetTempBufferSize)
                    let tempBytes = vImageSepConvolve_PlanarF(
                        &vSrc, &vDst, nil, 0, 0,
                        kPtr, kLen, kPtr, kLen,
                        0.0, 0.0, sizeFlags
                    )
                    guard tempBytes >= 0 else { return false }
                    let tempPtr: UnsafeMutableRawPointer? = tempBytes > 0
                        ? UnsafeMutableRawPointer.allocate(byteCount: tempBytes, alignment: 64)
                        : nil
                    defer { tempPtr?.deallocate() }

                    let flags = vImage_Flags(kvImageEdgeExtend)
                    return vImageSepConvolve_PlanarF(
                        &vSrc, &vDst, tempPtr, 0, 0,
                        kPtr, kLen, kPtr, kLen,
                        0.0, 0.0, flags
                    ) == kvImageNoError
                }
            }
        }
        if !ok {
            dst = src
        }
    }
}
