import CoreGraphics
import Foundation

// MARK: - Stitched Black Border Remover (Boundary-Connected Zero Flood-Fill + Exact Max Interior Rectangle)

/// Result of analyzing a stitched image for outer zero-padded black margins left by inward-shifted border tiles.
public struct BorderCropAnalysis: Sendable, Equatable {
    public let originalWidth: Int
    public let originalHeight: Int
    public let cropRect: ExportCropRect
    public let topTrim: Int
    public let bottomTrim: Int
    public let leftTrim: Int
    public let rightTrim: Int

    public var hasBlackBorders: Bool {
        topTrim > 0 || bottomTrim > 0 || leftTrim > 0 || rightTrim > 0
    }

    public var retainedAreaPercent: Double {
        let total = originalWidth * originalHeight
        guard total > 0 else { return 100.0 }
        return (Double(cropRect.width * cropRect.height) / Double(total)) * 100.0
    }

    public var summaryText: String {
        guard hasBlackBorders else { return "No black stitch borders detected" }
        return String(
            format: "T:%d B:%d L:%d R:%d px -> %d×%d (%.1f%% retained)",
            topTrim, bottomTrim, leftTrim, rightTrim,
            cropRect.width, cropRect.height, retainedAreaPercent
        )
    }
}

/// Detects the largest axis-aligned interior rectangle free of boundary-connected zero-padded stitch borders.
///
/// Uses a 4-connected flood-fill seeded strictly along the four outer edges of the image so isolated interior
/// dead pixels (`0`) never trigger false cropping, followed by an exact `O(W × H)` largest-rectangle-in-histogram
/// pass that trims every edge until the first complete signal-containing row and column while maximizing preserved area.
public enum StitchBorderCropper {

    /// Returns sorted, unique, evenly-spaced Z indices across `[0, sizeZ/4, sizeZ/2, 3*sizeZ/4, sizeZ-1]`
    /// plus `currentZ` so Z-stack border detection never clips tissue present on other focal planes.
    public static func sampledZIndices(sizeZ: Int, currentZ: Int) -> [Int] {
        guard sizeZ > 1 else { return sizeZ == 1 ? [0] : [] }
        let clampedCurrent = min(max(0, currentZ), sizeZ - 1)
        let candidates = [
            0,
            sizeZ / 4,
            sizeZ / 2,
            (3 * sizeZ) / 4,
            sizeZ - 1,
            clampedCurrent,
        ]
        return Array(Set(candidates.map { min(max(0, $0), sizeZ - 1) })).sorted()
    }

    /// Analyzes all channels in `bundle` jointly so the returned crop removes black border wedges in EVERY channel.
    public static func analyze(bundle: ChannelBundle, showRaw: Bool = false) -> BorderCropAnalysis {
        let planes = bundle.channels.map { ch -> [UInt16] in
            let p = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            return p.pixels
        }
        return analyze(planes: planes, width: bundle.width, height: bundle.height)
    }

    /// Z-stack-safe overload: analyzes `bundle` together with additional sampled Z-planes (`additionalPlanes[z][ch]`).
    /// When `additionalPlanes` is non-empty, a pixel is treated as empty ONLY if it is zero across ALL channels AND
    /// ALL provided Z-planes, preventing dark out-of-focus edges on one Z slice from clipping tissue on other Z slices.
    public static func analyze(
        bundle: ChannelBundle,
        showRaw: Bool = false,
        additionalPlanes: [[TIFFPlane]]
    ) -> BorderCropAnalysis {
        guard !additionalPlanes.isEmpty else {
            return analyze(bundle: bundle, showRaw: showRaw)
        }
        let width = bundle.width
        let height = bundle.height
        let expectedCount = width * height
        var allPlanes: [[UInt16]] = bundle.channels.compactMap { ch in
            let p = (showRaw ? ch.rawPlane : nil) ?? ch.plane
            return p.pixels.count == expectedCount ? p.pixels : nil
        }
        for slicePlanes in additionalPlanes {
            for plane in slicePlanes where plane.width == width && plane.height == height && plane.pixels.count == expectedCount {
                allPlanes.append(plane.pixels)
            }
        }
        return analyzeAllEmpty(planes: allPlanes, width: width, height: height)
    }

    /// Z-stack-safe overload over `planesPerChannel[channel][zSlice]`.
    /// A pixel is treated as empty ONLY if it is zero across ALL channels AND ALL provided Z-planes.
    public static func analyze(planesPerChannel: [[TIFFPlane]]) -> BorderCropAnalysis {
        let flat = planesPerChannel.flatMap { $0 }
        guard let first = flat.first else {
            return BorderCropAnalysis(
                originalWidth: 0, originalHeight: 0,
                cropRect: ExportCropRect(x: 0, y: 0, width: 0, height: 0),
                topTrim: 0, bottomTrim: 0, leftTrim: 0, rightTrim: 0
            )
        }
        let width = first.width
        let height = first.height
        let expectedCount = width * height
        let validPixels = flat.compactMap { plane -> [UInt16]? in
            guard plane.width == width, plane.height == height, plane.pixels.count == expectedCount else { return nil }
            return plane.pixels
        }
        return analyzeAllEmpty(planes: validPixels, width: width, height: height)
    }

    /// Analyzes one or more equal-dimension `width × height` uint16 planes jointly.
    /// For single-Z 2D multi-channel images, marks pixels that are 0 in ANY channel (catching CA-warp & stitch wedges).
    public static func analyze(planes: [[UInt16]], width: Int, height: Int) -> BorderCropAnalysis {
        let full = fullAnalysis(width: width, height: height)
        let n = width * height
        guard width > 0, height > 0, !planes.isEmpty else { return full }
        for p in planes where p.count != n { return full }

        // 1. Mark pixels that are 0 in ANY channel (e.g., stitched border shift or CA warp edge).
        var isZero = [UInt8](repeating: 0, count: n)
        isZero.withUnsafeMutableBufferPointer { zBuf in
            let zPtr = zBuf.baseAddress!
            for plane in planes {
                plane.withUnsafeBufferPointer { pBuf in
                    let pPtr = pBuf.baseAddress!
                    for i in 0..<n {
                        if pPtr[i] == 0 { zPtr[i] = 1 }
                    }
                }
            }
        }

        return solveMaxInteriorRectangle(isZero: isZero, width: width, height: height, full: full)
    }

    /// Analyzes planes across channels and Z-slices jointly: a pixel is empty ONLY if it is 0 in ALL provided planes.
    public static func analyzeAllEmpty(planes: [[UInt16]], width: Int, height: Int) -> BorderCropAnalysis {
        let full = fullAnalysis(width: width, height: height)
        let n = width * height
        guard width > 0, height > 0, !planes.isEmpty else { return full }
        for p in planes where p.count != n { return full }

        // A pixel remains empty (`1`) strictly if every channel on every sampled Z plane is 0.
        var isZero = [UInt8](repeating: 1, count: n)
        isZero.withUnsafeMutableBufferPointer { zBuf in
            let zPtr = zBuf.baseAddress!
            for plane in planes {
                plane.withUnsafeBufferPointer { pBuf in
                    let pPtr = pBuf.baseAddress!
                    for i in 0..<n {
                        if pPtr[i] != 0 { zPtr[i] = 0 }
                    }
                }
            }
        }

        return solveMaxInteriorRectangle(isZero: isZero, width: width, height: height, full: full)
    }

    private static func fullAnalysis(width: Int, height: Int) -> BorderCropAnalysis {
        BorderCropAnalysis(
            originalWidth: width,
            originalHeight: height,
            cropRect: ExportCropRect(x: 0, y: 0, width: max(0, width), height: max(0, height)),
            topTrim: 0, bottomTrim: 0, leftTrim: 0, rightTrim: 0
        )
    }

    private static func solveMaxInteriorRectangle(
        isZero: [UInt8],
        width: Int,
        height: Int,
        full: BorderCropAnalysis
    ) -> BorderCropAnalysis {
        let n = width * height

        // Fast path: check if ANY outer-edge pixel is zero before allocating BFS queues.
        var anyEdgeZero = false
        for x in 0..<width {
            if isZero[x] == 1 || isZero[(height - 1) * width + x] == 1 {
                anyEdgeZero = true
                break
            }
        }
        if !anyEdgeZero {
            for y in 0..<height {
                if isZero[y * width] == 1 || isZero[y * width + (width - 1)] == 1 {
                    anyEdgeZero = true
                    break
                }
            }
        }
        guard anyEdgeZero else { return full }

        // 2. 4-connected BFS flood-fill starting ONLY from the 4 outer edges.
        //    Interior isolated dead pixels (0 surrounded by >0) remain untouched (`borderZero == 0`).
        var borderZero = [UInt8](repeating: 0, count: n)
        var queue = [Int]()
        queue.reserveCapacity(min(n, (width + height) * 4))

        func seed(_ idx: Int) {
            if isZero[idx] == 1 && borderZero[idx] == 0 {
                borderZero[idx] = 1
                queue.append(idx)
            }
        }
        for x in 0..<width {
            seed(x)
            seed((height - 1) * width + x)
        }
        for y in 1..<(height - 1) {
            seed(y * width)
            seed(y * width + (width - 1))
        }

        var head = 0
        isZero.withUnsafeBufferPointer { zBuf in
            borderZero.withUnsafeMutableBufferPointer { bBuf in
                let zPtr = zBuf.baseAddress!
                let bPtr = bBuf.baseAddress!
                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    let x = cur % width
                    let y = cur / width
                    if x > 0 {
                        let ni = cur - 1
                        if zPtr[ni] == 1 && bPtr[ni] == 0 { bPtr[ni] = 1; queue.append(ni) }
                    }
                    if x + 1 < width {
                        let ni = cur + 1
                        if zPtr[ni] == 1 && bPtr[ni] == 0 { bPtr[ni] = 1; queue.append(ni) }
                    }
                    if y > 0 {
                        let ni = cur - width
                        if zPtr[ni] == 1 && bPtr[ni] == 0 { bPtr[ni] = 1; queue.append(ni) }
                    }
                    if y + 1 < height {
                        let ni = cur + width
                        if zPtr[ni] == 1 && bPtr[ni] == 0 { bPtr[ni] = 1; queue.append(ni) }
                    }
                }
            }
        }

        // If every single pixel is zero, do not produce an empty crop.
        if queue.count >= n { return full }

        // 3. Exact O(W * H) largest axis-aligned rectangle containing ZERO `borderZero` pixels.
        var heights = [Int](repeating: 0, count: width + 1) // sentinel 0 at index `width`
        var stack = [Int](repeating: 0, count: width + 2)
        var bestArea = 0
        var bestX0 = 0, bestY0 = 0, bestX1 = width, bestY1 = height

        borderZero.withUnsafeBufferPointer { bBuf in
            let bPtr = bBuf.baseAddress!
            heights.withUnsafeMutableBufferPointer { hBuf in
                let hPtr = hBuf.baseAddress!
                stack.withUnsafeMutableBufferPointer { sBuf in
                    let sPtr = sBuf.baseAddress!
                    for y in 0..<height {
                        let row = y * width
                        for x in 0..<width {
                            hPtr[x] = (bPtr[row + x] == 0) ? (hPtr[x] + 1) : 0
                        }
                        hPtr[width] = 0
                        var sp = 0
                        for x in 0...width {
                            let curH = hPtr[x]
                            while sp > 0 && hPtr[sPtr[sp - 1]] > curH {
                                sp -= 1
                                let rectH = hPtr[sPtr[sp]]
                                let left = sp == 0 ? 0 : (sPtr[sp - 1] + 1)
                                let rectW = x - left
                                let area = rectH * rectW
                                if area > bestArea {
                                    bestArea = area
                                    bestX0 = left
                                    bestX1 = x
                                    bestY1 = y + 1
                                    bestY0 = bestY1 - rectH
                                }
                            }
                            sPtr[sp] = x
                            sp += 1
                        }
                    }
                }
            }
        }

        guard bestArea > 0, bestX1 > bestX0, bestY1 > bestY0 else { return full }
        let crop = ExportCropRect(x: bestX0, y: bestY0, width: bestX1 - bestX0, height: bestY1 - bestY0)
        return BorderCropAnalysis(
            originalWidth: width,
            originalHeight: height,
            cropRect: crop,
            topTrim: bestY0,
            bottomTrim: height - bestY1,
            leftTrim: bestX0,
            rightTrim: width - bestX1
        )
    }
}
