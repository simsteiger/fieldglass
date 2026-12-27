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
