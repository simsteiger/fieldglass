import Foundation

// MARK: - Fiji bUnwarpJ Transform Codec (Raw Dense & Cubic B-Spline)

/// Specific decoding errors raised by `BUnwarpJCodec` when transform dimensions disagree with target/source images.
public enum BUnwarpJCodecError: Error, LocalizedError, Sendable, Equatable {
    case dimensionMismatch(
        expectedWidth: Int,
        expectedHeight: Int,
        actualWidth: Int,
        actualHeight: Int,
        detail: String
    )

    public var errorDescription: String? {
        switch self {
        case let .dimensionMismatch(ew, eh, aw, ah, detail):
            return "bUnwarpJ dimension mismatch (transform \(aw)×\(ah) vs image \(ew)×\(eh)): \(detail)"
        }
    }
}

/// Pure-Swift codec for Fiji `bUnwarpJ` transformation `.txt` files (`*_direct_transf.txt` / `*_inverse_transf.txt`).
///
/// Supports both official `bUnwarpJ` serialization formats:
/// 1. **Raw dense transformation** (`MiscTools.saveRawTransformation`):
///    `Width=`, `Height=`, `X Transformation` / `X Trans -----` matrix, `Y Transformation` / `Y Trans -----` matrix.
/// 2. **Elastic cubic B-spline transformation** (`MiscTools.saveElasticTransformation`):
///    `Source size:` / `Source Width=` + `Source Height=`,
///    `Target size:` / `Target Width=` + `Target Height=`,
///    `Intervals:` / `Intervals=`,
///    `X Coeffs` / `cx` `(M+3)×(M+3)` matrix, `Y Coeffs` / `cy` `(M+3)×(M+3)` matrix.
public enum BUnwarpJCodec {
    public enum Format: String, Sendable, Equatable {
        case rawDense
        case cubicBSpline
    }

    public struct DecodedTransform: Sendable, Equatable {
        public let format: Format
        public let sourceWidth: Int
        public let sourceHeight: Int
        public let targetWidth: Int
        public let targetHeight: Int
        public let intervals: Int?
        public let field: WarpDisplacementField
    }

    /// Loads a Fiji `bUnwarpJ` `.txt` transform file and resamples it onto a GPU-ready `gridSize × gridSize`
    /// `WarpDisplacementField` mapping fixed pixel `(fx, fy)` to moving pixel `(mx, my)`.
    public static func loadWarpField(
        from url: URL,
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int = 96
    ) throws -> WarpDisplacementField {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw FieldglassError.fileUnreadable(url, error.localizedDescription)
        }
        return try parse(
            text,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            movingWidth: movingWidth,
            movingHeight: movingHeight,
            gridSize: gridSize,
            sourceLabel: "bUnwarpJ (\(url.lastPathComponent))",
            sourceURL: url
        )
    }

    /// Parses Fiji `bUnwarpJ` `.txt` contents directly into a GPU-ready `WarpDisplacementField`.
    public static func parse(
        _ text: String,
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int = 96,
        sourceLabel: String = "bUnwarpJ",
        sourceURL: URL? = nil
    ) throws -> WarpDisplacementField {
        try decode(
            text,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            movingWidth: movingWidth,
            movingHeight: movingHeight,
            gridSize: gridSize,
            sourceLabel: sourceLabel,
            sourceURL: sourceURL
        ).field
    }

    /// Full decode returning parsed header metadata alongside the resampled `WarpDisplacementField`.
    public static func decode(
        _ text: String,
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int = 96,
        sourceLabel: String = "bUnwarpJ",
        sourceURL: URL? = nil
    ) throws -> DecodedTransform {
        let errURL = sourceURL ?? URL(fileURLWithPath: "bunwarpj_transform.txt")
        guard fixedWidth > 0, fixedHeight > 0, movingWidth > 0, movingHeight > 0 else {
            throw FieldglassError.fileUnreadable(errURL, "Fixed and moving image dimensions must be positive.")
        }

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        // Detect raw dense format (`X Transformation`/`X Trans`, `Y Transformation`/`Y Trans`) vs cubic B-spline (`X Coeffs`/`cx`, `Y Coeffs`/`cy`).
        let hasXTrans = lines.contains { isSectionHeader($0, matching: ["x transformation", "x trans"]) }
        let hasYTrans = lines.contains { isSectionHeader($0, matching: ["y transformation", "y trans"]) }
        if hasXTrans && hasYTrans {
            return try decodeRawDense(
                lines: lines,
                fixedWidth: fixedWidth,
                fixedHeight: fixedHeight,
                movingWidth: movingWidth,
                movingHeight: movingHeight,
                gridSize: gridSize,
                sourceLabel: sourceLabel,
                errURL: errURL
            )
        }

        let hasXCoeff = lines.contains { isSectionHeader($0, matching: ["x coeffs", "x_coeffs", "cx"]) }
        let hasYCoeff = lines.contains { isSectionHeader($0, matching: ["y coeffs", "y_coeffs", "cy"]) }
        if hasXCoeff && hasYCoeff {
            return try decodeCubicBSpline(
                lines: lines,
                fixedWidth: fixedWidth,
                fixedHeight: fixedHeight,
                movingWidth: movingWidth,
                movingHeight: movingHeight,
                gridSize: gridSize,
                sourceLabel: sourceLabel,
                errURL: errURL
            )
        }

        throw FieldglassError.fileUnreadable(
            errURL,
            "Unrecognized bUnwarpJ transform format: expected either 'X Transformation' / 'X Trans' + 'Y Transformation' / 'Y Trans' (raw) or 'X Coeffs' / 'Y Coeffs' (B-spline)."
        )
    }

    // MARK: - Raw Dense Format

    private static func decodeRawDense(
        lines: [String],
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int,
        sourceLabel: String,
        errURL: URL
    ) throws -> DecodedTransform {
        var headerW: Int?
        var headerH: Int?
        var srcW: Int?
        var srcH: Int?

        enum Section { case header, xTrans, yTrans }
        var section: Section = .header
        var xRows: [[Double]] = []
        var yRows: [[Double]] = []
        var pendingSizeKey: String?

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") {
                continue
            }
            if isSectionHeader(trimmed, matching: ["x transformation", "x trans"]) {
                section = .xTrans
                pendingSizeKey = nil
                continue
            }
            if isSectionHeader(trimmed, matching: ["y transformation", "y trans"]) {
                section = .yTrans
                pendingSizeKey = nil
                continue
            }

            switch section {
            case .header:
                if let pending = pendingSizeKey {
                    let ints = parseInts(trimmed)
                    if ints.count >= 2 {
                        if pending == "source" { srcW = ints[0]; srcH = ints[1] }
                        else if pending == "target" { headerW = ints[0]; headerH = ints[1] }
                    }
                    pendingSizeKey = nil
                    continue
                }
                let lower = trimmed.lowercased()
                if lower.hasPrefix("source size") {
                    let ints = parseInts(afterDelimiter(trimmed))
                    if ints.count >= 2 { srcW = ints[0]; srcH = ints[1] }
                    else { pendingSizeKey = "source" }
                } else if lower.hasPrefix("target size") {
                    let ints = parseInts(afterDelimiter(trimmed))
                    if ints.count >= 2 { headerW = ints[0]; headerH = ints[1] }
                    else { pendingSizeKey = "target" }
                } else if let (key, val) = parseKeyInt(trimmed) {
                    switch key {
                    case "width", "target width", "target_width":
                        headerW = val
                    case "height", "target height", "target_height":
                        headerH = val
                    case "source width", "source_width":
                        srcW = val
                    case "source height", "source_height":
                        srcH = val
                    default:
                        break
                    }
                }
            case .xTrans:
                let vals = try parseDoubles(trimmed, url: errURL)
                if !vals.isEmpty { xRows.append(vals) }
            case .yTrans:
                let vals = try parseDoubles(trimmed, url: errURL)
                if !vals.isEmpty { yRows.append(vals) }
            }
        }

        let flatX = xRows.flatMap { $0 }
        let flatY = yRows.flatMap { $0 }
        let rawW = headerW ?? xRows.first?.count ?? 0
        let rawH = headerH ?? (rawW > 0 ? flatX.count / rawW : 0)

        guard rawW > 0, rawH > 0, flatX.count >= rawW * rawH, flatY.count >= rawW * rawH else {
            throw FieldglassError.fileUnreadable(
                errURL,
                "Raw bUnwarpJ transform has invalid grid dimensions (\(rawW)×\(rawH), X=\(flatX.count), Y=\(flatY.count))."
            )
        }

        let hasExplicitSource = (srcW != nil && srcW! > 0 && srcH != nil && srcH! > 0)
        let hasExplicitTarget = (headerW != nil && headerW! > 0 && headerH != nil && headerH! > 0)

        if hasExplicitSource && hasExplicitTarget {
            // Both source and target scale metadata are explicitly declared: scale cleanly.
        } else {
            if rawW != fixedWidth || rawH != fixedHeight {
                throw BUnwarpJCodecError.dimensionMismatch(
                    expectedWidth: fixedWidth,
                    expectedHeight: fixedHeight,
                    actualWidth: rawW,
                    actualHeight: rawH,
                    detail: "Raw bUnwarpJ transform grid \(rawW)×\(rawH) does not match target image \(fixedWidth)×\(fixedHeight) and lacks both explicit Source and Target size metadata for safe coordinate scaling."
                )
            }
            if hasExplicitSource {
                if srcW! != movingWidth || srcH! != movingHeight {
                    throw BUnwarpJCodecError.dimensionMismatch(
                        expectedWidth: movingWidth,
                        expectedHeight: movingHeight,
                        actualWidth: srcW!,
                        actualHeight: srcH!,
                        detail: "Raw bUnwarpJ transform source size \(srcW!)×\(srcH!) does not match moving image \(movingWidth)×\(movingHeight) and lacks explicit Target size metadata."
                    )
                }
            } else if rawW != movingWidth || rawH != movingHeight {
                throw BUnwarpJCodecError.dimensionMismatch(
                    expectedWidth: movingWidth,
                    expectedHeight: movingHeight,
                    actualWidth: rawW,
                    actualHeight: rawH,
                    detail: "Raw bUnwarpJ transform grid \(rawW)×\(rawH) does not match moving image \(movingWidth)×\(movingHeight) and lacks explicit Source size metadata."
                )
            }
        }

        let scaleX: Double = (hasExplicitSource && srcW! != movingWidth)
            ? (srcW! > 1 ? Double(movingWidth - 1) / Double(srcW! - 1) : 1.0)
            : 1.0
        let scaleY: Double = (hasExplicitSource && srcH! != movingHeight)
            ? (srcH! > 1 ? Double(movingHeight - 1) / Double(srcH! - 1) : 1.0)
            : 1.0

        let gw = max(2, gridSize)
        let gh = max(2, gridSize)
        var packed = [Float](repeating: 0, count: gw * gh * 2)
        let denomFixedX = Double(max(1, fixedWidth - 1))
        let denomFixedY = Double(max(1, fixedHeight - 1))
        let maxRawX = Double(max(0, rawW - 1))
        let maxRawY = Double(max(0, rawH - 1))

        for gy in 0..<gh {
            let fy = Double(gy) * Double(max(0, fixedHeight - 1)) / Double(gh - 1)
            let ry = fixedHeight > 1 ? (fy / denomFixedY) * maxRawY : 0.0
            let y0 = min(max(0, Int(floor(ry))), rawH - 1)
            let y1 = min(rawH - 1, y0 + 1)
            let wy = ry - Double(y0)
            let row0 = y0 * rawW
            let row1 = y1 * rawW

            for gx in 0..<gw {
                let fx = Double(gx) * Double(max(0, fixedWidth - 1)) / Double(gw - 1)
                let rx = fixedWidth > 1 ? (fx / denomFixedX) * maxRawX : 0.0
                let x0 = min(max(0, Int(floor(rx))), rawW - 1)
                let x1 = min(rawW - 1, x0 + 1)
                let wx = rx - Double(x0)

                let mx0 = flatX[row0 + x0] * (1.0 - wx) + flatX[row0 + x1] * wx
                let mx1 = flatX[row1 + x0] * (1.0 - wx) + flatX[row1 + x1] * wx
                let mx = (mx0 * (1.0 - wy) + mx1 * wy) * scaleX

                let my0 = flatY[row0 + x0] * (1.0 - wx) + flatY[row0 + x1] * wx
                let my1 = flatY[row1 + x0] * (1.0 - wx) + flatY[row1 + x1] * wx
                let my = (my0 * (1.0 - wy) + my1 * wy) * scaleY

                let outIdx = (gy * gw + gx) * 2
                packed[outIdx] = Float(mx)
                packed[outIdx + 1] = Float(my)
            }
        }

        let field = WarpDisplacementField(
            gridWidth: gw,
            gridHeight: gh,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            movingWidth: movingWidth,
            movingHeight: movingHeight,
            sourceLabel: sourceLabel,
            packedRG32: packed
        )
        return DecodedTransform(
            format: .rawDense,
            sourceWidth: srcW ?? movingWidth,
            sourceHeight: srcH ?? movingHeight,
            targetWidth: rawW,
            targetHeight: rawH,
            intervals: nil,
            field: field
        )
    }

    // MARK: - Elastic Cubic B-Spline Format

    private static func decodeCubicBSpline(
        lines: [String],
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int,
        sourceLabel: String,
        errURL: URL
    ) throws -> DecodedTransform {
        var srcW: Int?
        var srcH: Int?
        var tgtW: Int?
        var tgtH: Int?
        var intervals: Int?

        enum Section { case header, xCoeffs, yCoeffs, other }
        var section: Section = .header
        var xVals: [Double] = []
        var yVals: [Double] = []
        var pendingMultiLineKey: String?

        for rawLine in lines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") {
                continue
            }
            if isSectionHeader(trimmed, matching: ["x coeffs", "x_coeffs", "cx"]) {
                section = .xCoeffs
                pendingMultiLineKey = nil
                continue
            }
            if isSectionHeader(trimmed, matching: ["y coeffs", "y_coeffs", "cy"]) {
                section = .yCoeffs
                pendingMultiLineKey = nil
                continue
            }
            if trimmed.lowercased().contains("affine") {
                section = .other
                pendingMultiLineKey = nil
                continue
            }

            switch section {
            case .header:
                if let pending = pendingMultiLineKey {
                    let ints = parseInts(trimmed)
                    if pending == "source", ints.count >= 2 {
                        srcW = ints[0]; srcH = ints[1]
                    } else if pending == "target", ints.count >= 2 {
                        tgtW = ints[0]; tgtH = ints[1]
                    } else if pending == "intervals", let iv = ints.first {
                        intervals = iv
                    }
                    pendingMultiLineKey = nil
                    continue
                }
                let lower = trimmed.lowercased()
                if lower.hasPrefix("source size") {
                    let ints = parseInts(afterDelimiter(trimmed))
                    if ints.count >= 2 { srcW = ints[0]; srcH = ints[1] }
                    else { pendingMultiLineKey = "source" }
                } else if lower.hasPrefix("target size") {
                    let ints = parseInts(afterDelimiter(trimmed))
                    if ints.count >= 2 { tgtW = ints[0]; tgtH = ints[1] }
                    else { pendingMultiLineKey = "target" }
                } else if lower.hasPrefix("intervals") && !lower.contains("=") {
                    let ints = parseInts(afterDelimiter(trimmed))
                    if let iv = ints.first { intervals = iv }
                    else { pendingMultiLineKey = "intervals" }
                } else if let (key, val) = parseKeyInt(trimmed) {
                    switch key {
                    case "intervals", "interval":
                        intervals = val
                    case "source width", "source_width":
                        srcW = val
                    case "source height", "source_height":
                        srcH = val
                    case "target width", "target_width", "width":
                        tgtW = val
                    case "target height", "target_height", "height":
                        tgtH = val
                    default:
                        break
                    }
                }
            case .xCoeffs:
                let vals = try parseDoubles(trimmed, url: errURL)
                if !vals.isEmpty { xVals.append(contentsOf: vals) }
            case .yCoeffs:
                let vals = try parseDoubles(trimmed, url: errURL)
                if !vals.isEmpty { yVals.append(contentsOf: vals) }
            case .other:
                continue
            }
        }

        let resolvedIntervals: Int = {
            if let iv = intervals, iv >= 1 { return iv }
            let side = Int(round(sqrt(Double(xVals.count))))
            return side >= 4 ? (side - 3) : 0
        }()
        let coeffSide = resolvedIntervals + 3
        let expectedCount = coeffSide * coeffSide

        guard resolvedIntervals >= 1,
              xVals.count >= expectedCount,
              yVals.count >= expectedCount else {
            throw FieldglassError.fileUnreadable(
                errURL,
                "bUnwarpJ B-spline transform expects \(expectedCount) coefficients for Intervals=\(resolvedIntervals), got X=\(xVals.count), Y=\(yVals.count)."
            )
        }

        let hasExplicitSource = (srcW != nil && srcW! > 0 && srcH != nil && srcH! > 0)
        let hasExplicitTarget = (tgtW != nil && tgtW! > 0 && tgtH != nil && tgtH! > 0)

        if hasExplicitSource && hasExplicitTarget {
            // Both source and target dimensions are explicitly declared: scale cleanly.
        } else if hasExplicitSource {
            if srcW! != fixedWidth || srcH! != fixedHeight || srcW! != movingWidth || srcH! != movingHeight {
                throw BUnwarpJCodecError.dimensionMismatch(
                    expectedWidth: fixedWidth,
                    expectedHeight: fixedHeight,
                    actualWidth: srcW!,
                    actualHeight: srcH!,
                    detail: "Cubic B-spline transform specifies source size \(srcW!)×\(srcH!) without explicit Target size metadata matching fixed \(fixedWidth)×\(fixedHeight) and moving \(movingWidth)×\(movingHeight)."
                )
            }
        } else if hasExplicitTarget {
            if tgtW! != fixedWidth || tgtH! != fixedHeight || tgtW! != movingWidth || tgtH! != movingHeight {
                throw BUnwarpJCodecError.dimensionMismatch(
                    expectedWidth: fixedWidth,
                    expectedHeight: fixedHeight,
                    actualWidth: tgtW!,
                    actualHeight: tgtH!,
                    detail: "Cubic B-spline transform specifies target size \(tgtW!)×\(tgtH!) without explicit Source size metadata matching fixed \(fixedWidth)×\(fixedHeight) and moving \(movingWidth)×\(movingHeight)."
                )
            }
        } else if fixedWidth != movingWidth || fixedHeight != movingHeight {
            throw BUnwarpJCodecError.dimensionMismatch(
                expectedWidth: fixedWidth,
                expectedHeight: fixedHeight,
                actualWidth: movingWidth,
                actualHeight: movingHeight,
                detail: "Cubic B-spline transform lacks both Source and Target size metadata while fixed (\(fixedWidth)×\(fixedHeight)) and moving (\(movingWidth)×\(movingHeight)) dimensions differ."
            )
        }

        let resolvedSrcW = srcW ?? movingWidth
        let resolvedSrcH = srcH ?? movingHeight
        let resolvedTgtW = tgtW ?? fixedWidth
        let resolvedTgtH = tgtH ?? fixedHeight
        let scaleX: Double = (hasExplicitSource && resolvedSrcW > 0 && resolvedSrcW != movingWidth)
            ? (resolvedSrcW > 1 ? Double(movingWidth - 1) / Double(resolvedSrcW - 1) : 1.0)
            : 1.0
        let scaleY: Double = (hasExplicitSource && resolvedSrcH > 0 && resolvedSrcH != movingHeight)
            ? (resolvedSrcH > 1 ? Double(movingHeight - 1) / Double(resolvedSrcH - 1) : 1.0)
            : 1.0

        let gw = max(2, gridSize)
        let gh = max(2, gridSize)
        var packed = [Float](repeating: 0, count: gw * gh * 2)
        let denomFixedX = Double(max(1, fixedWidth - 1))
        let denomFixedY = Double(max(1, fixedHeight - 1))

        for gy in 0..<gh {
            let fy = Double(gy) * Double(max(0, fixedHeight - 1)) / Double(gh - 1)
            let v = (fixedHeight > 1 ? (fy / denomFixedY) : 0.0) * Double(resolvedIntervals)
            let iy = min(resolvedIntervals - 1, max(0, Int(floor(v))))
            let ty = v - Double(iy)
            let wy = cubicBSplineWeights(ty)

            for gx in 0..<gw {
                let fx = Double(gx) * Double(max(0, fixedWidth - 1)) / Double(gw - 1)
                let u = (fixedWidth > 1 ? (fx / denomFixedX) : 0.0) * Double(resolvedIntervals)
                let ix = min(resolvedIntervals - 1, max(0, Int(floor(u))))
                let tx = u - Double(ix)
                let wx = cubicBSplineWeights(tx)

                var mx = 0.0
                var my = 0.0
                for a in 0..<4 {
                    let rowOff = (iy + a) * coeffSide + ix
                    let wya = Self.weightAt(wy, a)
                    let rowX =
                        wx.0 * xVals[rowOff + 0]
                        + wx.1 * xVals[rowOff + 1]
                        + wx.2 * xVals[rowOff + 2]
                        + wx.3 * xVals[rowOff + 3]
                    let rowY =
                        wx.0 * yVals[rowOff + 0]
                        + wx.1 * yVals[rowOff + 1]
                        + wx.2 * yVals[rowOff + 2]
                        + wx.3 * yVals[rowOff + 3]
                    mx += wya * rowX
                    my += wya * rowY
                }

                let outIdx = (gy * gw + gx) * 2
                packed[outIdx] = Float(mx * scaleX)
                packed[outIdx + 1] = Float(my * scaleY)
            }
        }

        let field = WarpDisplacementField(
            gridWidth: gw,
            gridHeight: gh,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            movingWidth: movingWidth,
            movingHeight: movingHeight,
            sourceLabel: sourceLabel,
            packedRG32: packed
        )
        return DecodedTransform(
            format: .cubicBSpline,
            sourceWidth: resolvedSrcW,
            sourceHeight: resolvedSrcH,
            targetWidth: resolvedTgtW,
            targetHeight: resolvedTgtH,
            intervals: resolvedIntervals,
            field: field
        )
    }

    // MARK: - Uniform Cubic B-Spline Basis

    @inline(__always)
    private static func cubicBSplineWeights(_ t: Double) -> (Double, Double, Double, Double) {
        let om = 1.0 - t
        let t2 = t * t
        let t3 = t2 * t
        let w0 = (om * om * om) / 6.0
        let w1 = (4.0 - 6.0 * t2 + 3.0 * t3) / 6.0
        let w2 = (1.0 + 3.0 * t + 3.0 * t2 - 3.0 * t3) / 6.0
        let w3 = t3 / 6.0
        return (w0, w1, w2, w3)
    }

    // MARK: - Line Parsing Helpers

    private static func isSectionHeader(_ line: String, matching prefixes: [String]) -> Bool {
        let cleaned = line
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "-=: "))
        for p in prefixes {
            if cleaned == p || cleaned.hasPrefix(p + " ") || cleaned.hasPrefix(p + "-") || cleaned.hasPrefix(p + ":") {
                return true
            }
        }
        return false
    }

    private static func afterDelimiter(_ line: String) -> String {
        if let idx = line.firstIndex(of: "=") {
            return String(line[line.index(after: idx)...])
        }
        if let idx = line.firstIndex(of: ":") {
            return String(line[line.index(after: idx)...])
        }
        return ""
    }

    private static func parseKeyInt(_ line: String) -> (String, Int)? {
        let sep: Character? = line.contains("=") ? "=" : (line.contains(":") ? ":" : nil)
        guard let sep, let idx = line.firstIndex(of: sep) else { return nil }
        let key = line[..<idx]
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let valStr = line[line.index(after: idx)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstToken = valStr.split(whereSeparator: { $0.isWhitespace || $0 == "," }).first,
              let val = Int(firstToken) else { return nil }
        return (key, val)
    }

    private static func parseInts(_ text: String) -> [Int] {
        text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" })
            .compactMap { Int($0) }
    }

    private static func parseDoubles(_ text: String, url: URL) throws -> [Double] {
        var result: [Double] = []
        for token in text.split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == ";" }) {
            let lower = token.lowercased()
            if lower.contains("nan") || lower.contains("inf") {
                throw FieldglassError.fileUnreadable(
                    url,
                    "Non-finite token '\(token)' in bUnwarpJ transform matrix."
                )
            }
            if let v = Double(token) {
                guard v.isFinite else {
                    throw FieldglassError.fileUnreadable(
                        url,
                        "Non-finite value '\(token)' in bUnwarpJ transform matrix."
                    )
                }
                result.append(v)
            }
        }
        return result
    }
    @inline(__always)
    private static func weightAt(_ w: (Double, Double, Double, Double), _ idx: Int) -> Double {
        switch idx {
        case 0: return w.0
        case 1: return w.1
        case 2: return w.2
        default: return w.3
        }
    }
}
