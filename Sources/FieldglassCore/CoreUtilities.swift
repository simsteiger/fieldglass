import CoreGraphics
import Foundation

// MARK: - Color Hex Parsing & Formatting

/// Canonical parser and formatter for hex color strings (`#RRGGBB`, `RRGGBB`, `#AARRGGBB`,
/// `AARRGGBB`, `0xRRGGBB`, `0xAARRGGBB`) returning packed `0xAARRGGBB` `UInt32` values.
public enum ColorHexParser: Sendable {
    /// Parses a 6-digit RGB (opaque, alpha = `0xFF`) or 8-digit ARGB hex color string.
    /// Accepts optional `#`, `0x`, or `0X` prefixes and trims surrounding whitespace/newlines.
    public static func parseARGB(_ raw: String) -> UInt32? {
        var hex = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !hex.isEmpty else { return nil }
        if hex.hasPrefix("#") {
            hex.removeFirst()
        } else if hex.hasPrefix("0x") || hex.hasPrefix("0X") {
            hex.removeFirst(2)
        }
        guard hex.count == 6 || hex.count == 8 else { return nil }
        let isASCIIHex = hex.unicodeScalars.allSatisfy { s in
            (s.value >= 0x30 && s.value <= 0x39)     // 0-9
                || (s.value >= 0x41 && s.value <= 0x46) // A-F
                || (s.value >= 0x61 && s.value <= 0x66) // a-f
        }
        guard isASCIIHex, let value = UInt32(hex, radix: 16) else { return nil }
        return hex.count == 6 ? (0xFF00_0000 | value) : value
    }

    /// Formats the RGB components of a packed `0xAARRGGBB` color as uppercase `#RRGGBB`.
    public static func formatRGBHex(_ argb: UInt32) -> String {
        String(format: "#%06X", argb & 0x00FF_FFFF)
    }

    /// Formats a packed `0xAARRGGBB` color as uppercase `#AARRGGBB`.
    public static func formatARGBHex(_ argb: UInt32) -> String {
        String(format: "#%08X", argb)
    }
}

// MARK: - Cross-Platform Filename Slugification

/// Produces safe, bounded, cross-platform filesystem slugs (`a-zA-Z0-9._-`) with collision-free
/// case-insensitive uniqueness tracking.
public enum FilenameSlugifier: Sendable {
    /// Sanitizes `raw` into a safe cross-platform filesystem slug restricted to ASCII `a-zA-Z0-9._-`,
    /// collapsing runs of `_` and `..`, trimming leading/trailing `._-`, bounding to `maxLength`,
    /// and guaranteeing a non-empty fallback.
    public static func slug(
        from raw: String,
        fallback: String = "item",
        maxLength: Int = 48
    ) -> String {
        let limit = max(1, maxLength)
        let primary = sanitizeCore(raw, maxLength: limit)
        if !primary.isEmpty { return primary }
        let fb = sanitizeCore(fallback, maxLength: limit)
        if !fb.isEmpty { return fb }
        return String("item".prefix(limit))
    }

    /// Returns a filesystem-safe slug guaranteed unique case-insensitively against `used`
    /// (`slug`, `slug_2`, `slug_3`, ...), recording the chosen slug into `used`.
    public static func uniqueSlug(
        from raw: String,
        fallback: String = "item",
        used: inout Set<String>,
        maxLength: Int = 48
    ) -> String {
        let limit = max(1, maxLength)
        let base = slug(from: raw, fallback: fallback, maxLength: limit)
        let baseLower = base.lowercased()
        if !containsCaseInsensitive(base, lowerKey: baseLower, in: used) {
            used.insert(baseLower)
            return base
        }

        var n = 2
        while true {
            let suffix = "_\(n)"
            let allowedPrefix = max(1, limit - suffix.count)
            var prefix = base
            if prefix.count > allowedPrefix {
                prefix = trimEdgeSeparators(String(prefix.prefix(allowedPrefix)))
                if prefix.isEmpty {
                    prefix = String(base.prefix(allowedPrefix))
                }
            }
            let candidate = "\(prefix)\(suffix)"
            let candidateLower = candidate.lowercased()
            if !containsCaseInsensitive(candidate, lowerKey: candidateLower, in: used) {
                used.insert(candidateLower)
                return candidate
            }
            n += 1
        }
    }

    private static func containsCaseInsensitive(
        _ candidate: String,
        lowerKey: String,
        in used: Set<String>
    ) -> Bool {
        if used.contains(lowerKey) || used.contains(candidate) {
            return true
        }
        return used.contains { entry in
            entry.utf8.count == lowerKey.utf8.count && entry.lowercased() == lowerKey
        }
    }

    private static func sanitizeCore(_ text: String, maxLength: Int) -> String {
        let trimmedInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInput.isEmpty else { return "" }

        var chars: [Character] = []
        chars.reserveCapacity(min(trimmedInput.count, maxLength + 8))
        var prev: Character? = nil

        for scalar in trimmedInput.unicodeScalars {
            let v = scalar.value
            let isAlnum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            if isAlnum || v == 0x2D { // a-zA-Z0-9 and '-'
                let c = Character(scalar)
                chars.append(c)
                prev = c
            } else if v == 0x2E { // '.' — collapse consecutive dots to prevent '..' traversal
                if prev != "." {
                    chars.append(".")
                    prev = "."
                }
            } else { // '_' or any disallowed character — collapse runs into single '_'
                if prev != "_" {
                    chars.append("_")
                    prev = "_"
                }
            }
        }

        var result = trimEdgeSeparators(String(chars))
        guard !result.isEmpty else { return "" }
        if result.count > maxLength {
            result = trimEdgeSeparators(String(result.prefix(maxLength)))
        }
        return result
    }

    private static func trimEdgeSeparators(_ text: String) -> String {
        var start = text.startIndex
        var end = text.endIndex
        while start < end, isEdgeSeparator(text[start]) {
            start = text.index(after: start)
        }
        while end > start {
            let prev = text.index(before: end)
            if isEdgeSeparator(text[prev]) {
                end = prev
            } else {
                break
            }
        }
        return String(text[start..<end])
    }

    private static func isEdgeSeparator(_ ch: Character) -> Bool {
        ch == "." || ch == "_" || ch == "-"
    }
}

// MARK: - O(1) Derived Analysis Cache Revision Key

/// Compact value-type freshness key capturing the revision counters that invalidate derived
/// quantitative analyses (mask stats, spatial compartments, summary tables, ROI metrics).
public struct AnalysisRevisionKey: Hashable, Sendable {
    public var imagePixelGeneration: Int
    public var maskLayerVersion: Int
    public var roiGeometryRevision: Int
    public var spotRevision: Int
    public var showRaw: Bool

    public init(
        imagePixelGeneration: Int = 0,
        maskLayerVersion: Int = 0,
        roiGeometryRevision: Int = 0,
        spotRevision: Int = 0,
        showRaw: Bool = false
    ) {
        self.imagePixelGeneration = imagePixelGeneration
        self.maskLayerVersion = maskLayerVersion
        self.roiGeometryRevision = roiGeometryRevision
        self.spotRevision = spotRevision
        self.showRaw = showRaw
    }
}

// MARK: - Canonical 32-Bit MaskPlane Operations

/// Result of merging an incoming 32-bit `MaskPlane` into a base `MaskPlane` with collision-free
/// label offsetting.
public struct MaskMergeOutcome: Sendable, Equatable {
    public let plane: MaskPlane
    public let addedObjectCount: Int
    public let labelOffset: UInt32

    public init(plane: MaskPlane, addedObjectCount: Int, labelOffset: UInt32) {
        self.plane = plane
        self.addedObjectCount = addedObjectCount
        self.labelOffset = labelOffset
    }
}

/// Errors thrown by `MaskPlane.merged(with:)` when dimensions disagree or shifted labels overflow `UInt32.max`.
public enum MaskMergeError: Error, LocalizedError, Sendable, Equatable {
    case dimensionMismatch(expected: (Int, Int), actual: (Int, Int))
    case labelOverflow(baseMax: UInt32, incomingMax: UInt32)

    public static func == (lhs: MaskMergeError, rhs: MaskMergeError) -> Bool {
        switch (lhs, rhs) {
        case let (.dimensionMismatch(e1, a1), .dimensionMismatch(e2, a2)):
            return e1.0 == e2.0 && e1.1 == e2.1 && a1.0 == a2.0 && a1.1 == a2.1
        case let (.labelOverflow(b1, i1), .labelOverflow(b2, i2)):
            return b1 == b2 && i1 == i2
        default:
            return false
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .dimensionMismatch(expected, actual):
            return "Mask dimension mismatch: expected \(expected.0)×\(expected.1), got \(actual.0)×\(actual.1)."
        case let .labelOverflow(baseMax, incomingMax):
            return "Cannot merge masks: combined label IDs (\(baseMax) + \(incomingMax)) exceed the 32-bit UInt32 limit."
        }
    }
}

extension MaskPlane {
    /// Returns `self` in O(1) when `excludedCellIDs` is empty, otherwise zeroes every excluded
    /// 32-bit label in a single tight unsafe-buffer pass.
    public func applyingExclusions(_ excludedCellIDs: Set<UInt32>) -> MaskPlane {
        guard !excludedCellIDs.isEmpty else { return self }
        var filtered = labels
        var didModify = false
        filtered.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for i in 0..<buf.count {
                let v = ptr[i]
                if v > 0 && excludedCellIDs.contains(v) {
                    ptr[i] = 0
                    didModify = true
                }
            }
        }
        guard didModify else { return self }
        return MaskPlane(
            url: url,
            width: width,
            height: height,
            labels: filtered,
            sourceFormat: sourceFormat
        )
    }

    /// Computes the exact pixel bounding rectangle of `cellID` (returning `nil` if `cellID == 0`
    /// or absent), optionally expanded by `padPx` and clamped to `0..<width` and `0..<height`.
    public func boundingRect(of cellID: UInt32, padPx: Int = 0) -> CGRect? {
        guard cellID > 0, width > 0, height > 0, labels.count >= width * height else { return nil }
        let w = width
        let h = height
        var minX = w
        var maxX = -1
        var minY = h
        var maxY = -1
        labels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for y in 0..<h {
                let row = y * w
                for x in 0..<w where base[row + x] == cellID {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let pad = max(0, min(padPx, max(w, h)))
        let x0 = max(0, minX - pad)
        let y0 = max(0, minY - pad)
        let x1 = min(w, maxX + 1 + pad)
        let y1 = min(h, maxY + 1 + pad)
        return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
    }

    /// Merges `incoming` positive labels onto `self`, offsetting incoming IDs by `self.maxLabelID`
    /// so every incoming object receives a collision-free 32-bit instance ID.
    ///
    /// Matches Fieldglass's canonical merge priority: incoming non-zero pixels overwrite base pixels
    /// with `inc + self.maxLabelID`, while base pixels are preserved wherever `incoming == 0`.
    public func merged(with incoming: MaskPlane) throws -> MaskMergeOutcome {
        guard width == incoming.width, height == incoming.height else {
            throw MaskMergeError.dimensionMismatch(
                expected: (width, height),
                actual: (incoming.width, incoming.height)
            )
        }
        let pxCount = width * height
        guard width >= 0, height >= 0, labels.count == pxCount, incoming.labels.count == pxCount else {
            throw MaskMergeError.dimensionMismatch(
                expected: (width, height),
                actual: (incoming.width, incoming.height)
            )
        }

        let baseMax = self.maxLabelID
        let incomingMax = incoming.maxLabelID
        let combinedMax64 = UInt64(baseMax) + UInt64(incomingMax)
        guard combinedMax64 <= UInt64(UInt32.max) else {
            throw MaskMergeError.labelOverflow(baseMax: baseMax, incomingMax: incomingMax)
        }

        if incomingMax == 0 {
            return MaskMergeOutcome(plane: self, addedObjectCount: 0, labelOffset: baseMax)
        }

        var mergedLabels = self.labels
        mergedLabels.withUnsafeMutableBufferPointer { dst in
            incoming.labels.withUnsafeBufferPointer { src in
                guard let dp = dst.baseAddress, let sp = src.baseAddress else { return }
                for i in 0..<pxCount {
                    let inc = sp[i]
                    if inc > 0 {
                        dp[i] = inc + baseMax
                    }
                }
            }
        }

        let mergedFormat = combinedMax64 > UInt64(UInt16.max) ? "tiff32" : sourceFormat
        let mergedPlane = MaskPlane(
            url: url,
            width: width,
            height: height,
            labels: mergedLabels,
            sourceFormat: mergedFormat
        )
        return MaskMergeOutcome(
            plane: mergedPlane,
            addedObjectCount: incoming.uniqueCellCount,
            labelOffset: baseMax
        )
    }
}

// MARK: - Locale-Safe Number Parsing

/// Deterministic, thread-safe numeric parser accepting `.` or `,` decimal separators,
/// optional thousands separators (`.`, `,`, ASCII space, NBSP, thin/narrow spaces),
/// and scientific notation (`1e-4`, `1,5e-4`) while rejecting non-finite and malformed tokens.
public enum LocaleSafeNumberParser: Sendable {
    /// Parses floating-point numbers accepting `.` or `,` decimal separators
    /// and optional thousands separators (`"0,40"` -> `0.4`, `"1.500,25"` -> `1500.25`, `"1,500.25"` -> `1500.25`, `"-1,5"` -> `-1.5`).
    public static func parseDouble(_ raw: String) -> Double? {
        parse(raw, preferThousandsForSingleThreeDigitGroup: false)
    }

    /// Parses numeric intensity/count fields where a single `.` or `,` followed by
    /// exactly 3 digits (e.g. `"1.500"`, `"12.000"`, `"1,500"`) is a thousands separator,
    /// while `"1500,5"` or `"0,40"` is a decimal (`1500.5`, `0.4`).
    public static func parseDoublePreferringThousands(_ raw: String) -> Double? {
        parse(raw, preferThousandsForSingleThreeDigitGroup: true)
    }

    private static func isASCIIDigit(_ s: UnicodeScalar) -> Bool {
        s.value >= 0x30 && s.value <= 0x39
    }

    private static func isGroupingSpace(_ c: Character) -> Bool {
        c == " " || c == "\u{00A0}" || c == "\u{2007}" || c == "\u{2009}" || c == "\u{202F}"
    }

    private static func isValidThousandsGroups(_ groups: [Substring]) -> Bool {
        guard groups.count >= 2,
              let first = groups.first,
              (1...3).contains(first.count),
              first.unicodeScalars.allSatisfy(isASCIIDigit),
              first.first != "0" else {
            return false
        }
        for group in groups.dropFirst() {
            guard group.count == 3, group.unicodeScalars.allSatisfy(isASCIIDigit) else {
                return false
            }
        }
        return true
    }

    private static func parseIntegerPart(_ slice: Substring, allowSpaces: Bool) -> String? {
        if slice.contains(where: isGroupingSpace) {
            guard allowSpaces else { return nil }
            let groups = slice.split(whereSeparator: isGroupingSpace)
            // Reject leading/trailing/consecutive spaces by checking exact reconstructed length.
            let spaceCount = slice.filter(isGroupingSpace).count
            guard groups.count == spaceCount + 1, isValidThousandsGroups(groups) else {
                return nil
            }
            return groups.joined()
        }
        guard !slice.isEmpty, slice.unicodeScalars.allSatisfy(isASCIIDigit) else { return nil }
        return String(slice)
    }

    private static func parse(_ raw: String, preferThousandsForSingleThreeDigitGroup: Bool) -> Double? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var signPrefix = ""
        if let first = text.first {
            if first == "+" {
                text.removeFirst()
            } else if first == "-" || first == "\u{2212}" {
                signPrefix = "-"
                text.removeFirst()
            }
        }
        guard !text.isEmpty else { return nil }

        let mantissaPart: Substring
        let exponentPart: String?
        if let eIdx = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissaPart = text[..<eIdx]
            var expSlice = text[text.index(after: eIdx)...]
            guard !mantissaPart.isEmpty, !expSlice.isEmpty else { return nil }
            var expSign = ""
            if let ef = expSlice.first, ef == "+" || ef == "-" || ef == "\u{2212}" {
                expSign = (ef == "-" || ef == "\u{2212}") ? "-" : "+"
                expSlice = expSlice.dropFirst()
            }
            guard !expSlice.isEmpty, expSlice.unicodeScalars.allSatisfy(isASCIIDigit) else {
                return nil
            }
            exponentPart = "e\(expSign)\(expSlice)"
        } else {
            mantissaPart = text[...]
            exponentPart = nil
        }

        // Reject any unexpected characters in mantissa before separator classification.
        var dotCount = 0
        var commaCount = 0
        var hasSpace = false
        for ch in mantissaPart {
            if ch == "." {
                dotCount += 1
            } else if ch == "," {
                commaCount += 1
            } else if isGroupingSpace(ch) {
                hasSpace = true
            } else if ch.unicodeScalars.count == 1, let sc = ch.unicodeScalars.first, isASCIIDigit(sc) {
                continue
            } else {
                return nil
            }
        }

        let normalizedMantissa: String
        if dotCount == 0 && commaCount == 0 {
            guard let intStr = parseIntegerPart(mantissaPart, allowSpaces: exponentPart == nil) else {
                return nil
            }
            normalizedMantissa = intStr
        } else if dotCount > 0 && commaCount > 0 {
            guard !hasSpace,
                  let lastDot = mantissaPart.lastIndex(of: "."),
                  let lastComma = mantissaPart.lastIndex(of: ",") else {
                return nil
            }
            if lastComma > lastDot {
                guard commaCount == 1 else { return nil }
                let intPart = mantissaPart[..<lastComma]
                let fracPart = mantissaPart[mantissaPart.index(after: lastComma)...]
                guard !fracPart.isEmpty, fracPart.unicodeScalars.allSatisfy(isASCIIDigit) else { return nil }
                let groups = intPart.split(separator: ".", omittingEmptySubsequences: false)
                guard isValidThousandsGroups(groups) else { return nil }
                normalizedMantissa = "\(groups.joined()).\(fracPart)"
            } else {
                guard dotCount == 1 else { return nil }
                let intPart = mantissaPart[..<lastDot]
                let fracPart = mantissaPart[mantissaPart.index(after: lastDot)...]
                guard !fracPart.isEmpty, fracPart.unicodeScalars.allSatisfy(isASCIIDigit) else { return nil }
                let groups = intPart.split(separator: ",", omittingEmptySubsequences: false)
                guard isValidThousandsGroups(groups) else { return nil }
                normalizedMantissa = "\(groups.joined()).\(fracPart)"
            }
        } else if dotCount > 1 || commaCount > 1 {
            guard !hasSpace, exponentPart == nil else { return nil }
            let sep: Character = dotCount > 1 ? "." : ","
            let groups = mantissaPart.split(separator: sep, omittingEmptySubsequences: false)
            guard isValidThousandsGroups(groups) else { return nil }
            normalizedMantissa = groups.joined()
        } else {
            let sep: Character = dotCount == 1 ? "." : ","
            guard let sepIdx = mantissaPart.firstIndex(of: sep) else { return nil }
            let lhs = mantissaPart[..<sepIdx]
            let rhs = mantissaPart[mantissaPart.index(after: sepIdx)...]
            guard !rhs.contains(where: isGroupingSpace),
                  rhs.unicodeScalars.allSatisfy(isASCIIDigit) else {
                return nil
            }
            if hasSpace {
                guard exponentPart == nil,
                      !rhs.isEmpty,
                      let intStr = parseIntegerPart(lhs, allowSpaces: true) else {
                    return nil
                }
                normalizedMantissa = "\(intStr).\(rhs)"
            } else {
                guard lhs.unicodeScalars.allSatisfy(isASCIIDigit),
                      !(lhs.isEmpty && rhs.isEmpty) else {
                    return nil
                }
                if preferThousandsForSingleThreeDigitGroup,
                   exponentPart == nil,
                   (1...3).contains(lhs.count),
                   lhs.first != "0",
                   rhs.count == 3 {
                    normalizedMantissa = "\(lhs)\(rhs)"
                } else {
                    let safeLHS = lhs.isEmpty ? "0" : String(lhs)
                    normalizedMantissa = rhs.isEmpty ? safeLHS : "\(safeLHS).\(rhs)"
                }
            }
        }

        let combined = "\(signPrefix)\(normalizedMantissa)\(exponentPart ?? "")"
        guard let value = Double(combined), value.isFinite else { return nil }
        return value
    }
}
