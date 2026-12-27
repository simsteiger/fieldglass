import CoreGraphics
import Foundation

// MARK: - Native Fiji / ImageJ .lut Reader (768-byte binary, 800-byte NIH, and ASCII LUTs)

/// A 256-entry RGBA lookup table loaded directly from a Fiji/ImageJ `.lut` file or built-in scientific ramp.
public struct FijiLUT: Identifiable, Sendable, Equatable, Hashable {
    public let id: String
    public let name: String
    public let sourceURL: URL?
    /// Exactly `256 * 4 = 1024` bytes (`R, G, B, 255` for entries `0...255`).
    public let rgba256: [UInt8]

    public init(id: String, name: String, sourceURL: URL? = nil, rgba256: [UInt8]) {
        self.id = id
        self.name = name
        self.sourceURL = sourceURL
        if rgba256.count == 1024 {
            self.rgba256 = rgba256
        } else {
            var padded = [UInt8](repeating: 255, count: 1024)
            for i in 0..<min(1024, rgba256.count) { padded[i] = rgba256[i] }
            self.rgba256 = padded
        }
    }

    /// Evaluates the LUT at normalized `t ∈ [0, 1]` returning `(r, g, b)` in `[0, 1]`.
    public func sample(_ t: Float) -> SIMD3<Float> {
        let clamped = min(max(t, 0), 1)
        let idx = min(255, max(0, Int((clamped * 255.0).rounded())))
        let o = idx * 4
        return SIMD3(Float(rgba256[o]) / 255.0, Float(rgba256[o + 1]) / 255.0, Float(rgba256[o + 2]) / 255.0)
    }
}

public enum FijiLUTLibrary {
    /// Parses a binary ImageJ `.lut` (768 bytes = 256 R + 256 G + 256 B; or 800-byte NIH-Image with 32-byte header)
    /// OR an ASCII text `.lut` (`R G B` or `Index R G B` rows).
    public static func parse(data: Data, name: String, sourceURL: URL? = nil) -> FijiLUT? {
        let bytes = [UInt8](data)
        if bytes.count == 768 || bytes.count == 800 {
            let off = bytes.count == 800 ? 32 : 0
            var rgba = [UInt8](repeating: 255, count: 1024)
            for i in 0..<256 {
                rgba[i * 4 + 0] = bytes[off + i]
                rgba[i * 4 + 1] = bytes[off + 256 + i]
                rgba[i * 4 + 2] = bytes[off + 512 + i]
                rgba[i * 4 + 3] = 255
            }
            return FijiLUT(id: sourceURL?.path ?? "builtin:\(name)", name: name, sourceURL: sourceURL, rgba256: rgba)
        }
        // Fallback: ASCII text LUT (whitespace/comma-delimited 3 or 4 numeric columns,
        // supporting both [0, 255] integer and [0.0, 1.0] normalized floating-point RGB tables).
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else { return nil }
        var rawRows: [(Double, Double, Double)] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix("//") { continue }
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "," || $0 == ";" })
            guard parts.count >= 3 else { continue }
            let offset = parts.count >= 4 ? 1 : 0
            guard let r = Double(parts[offset]), let g = Double(parts[offset + 1]), let b = Double(parts[offset + 2]),
                  r.isFinite, g.isFinite, b.isFinite else { continue }
            rawRows.append((r, g, b))
        }
        guard rawRows.count >= 2 else { return nil }
        let maxVal = rawRows.reduce(0.0) { acc, row in max(acc, max(row.0, max(row.1, row.2))) }
        let scale: Double = (maxVal > 0.0 && maxVal <= 1.0 + 1e-6) ? 255.0 : 1.0
        let scaledRows: [(Double, Double, Double)] = rawRows.map { row in
            (
                min(255.0, max(0.0, row.0 * scale)),
                min(255.0, max(0.0, row.1 * scale)),
                min(255.0, max(0.0, row.2 * scale))
            )
        }
        var rgba = [UInt8](repeating: 255, count: 1024)
        if scaledRows.count == 256 {
            for i in 0..<256 {
                rgba[i * 4 + 0] = UInt8(clamping: Int(scaledRows[i].0.rounded()))
                rgba[i * 4 + 1] = UInt8(clamping: Int(scaledRows[i].1.rounded()))
                rgba[i * 4 + 2] = UInt8(clamping: Int(scaledRows[i].2.rounded()))
                rgba[i * 4 + 3] = 255
            }
        } else {
            let lastIdx = Double(scaledRows.count - 1)
            for i in 0..<256 {
                let pos = (Double(i) / 255.0) * lastIdx
                let lo = Int(floor(pos))
                let hi = min(scaledRows.count - 1, lo + 1)
                let frac = pos - Double(lo)
                let r = scaledRows[lo].0 * (1.0 - frac) + scaledRows[hi].0 * frac
                let g = scaledRows[lo].1 * (1.0 - frac) + scaledRows[hi].1 * frac
                let b = scaledRows[lo].2 * (1.0 - frac) + scaledRows[hi].2 * frac
                rgba[i * 4 + 0] = UInt8(clamping: Int(r.rounded()))
                rgba[i * 4 + 1] = UInt8(clamping: Int(g.rounded()))
                rgba[i * 4 + 2] = UInt8(clamping: Int(b.rounded()))
                rgba[i * 4 + 3] = 255
            }
        }
        return FijiLUT(id: sourceURL?.path ?? "builtin:\(name)", name: name, sourceURL: sourceURL, rgba256: rgba)
    }

    public static func load(from url: URL) -> FijiLUT? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        return parse(data: data, name: name, sourceURL: url)
    }

    /// Discovers installed Fiji `.lut` files from `/Applications/Fiji.app/luts/` + user custom LUTs
    /// in `~/Library/Application Support/Fieldglass/LUTs/`, sorted cleanly by display name.
    public static func discoverInstalledLUTs() -> [FijiLUT] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let dirs = [
            home.appendingPathComponent("Library/Application Support/Fieldglass/LUTs", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Fiji.app/luts", isDirectory: true),
            URL(fileURLWithPath: "/Applications/Fiji/Fiji.app/luts", isDirectory: true),
            home.appendingPathComponent("Applications/Fiji.app/luts", isDirectory: true),
        ]
        var seen = Set<String>()
        var found: [FijiLUT] = []
        for dir in dirs where fm.fileExists(atPath: dir.path) {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for item in items where item.pathExtension.lowercased() == "lut" && !item.lastPathComponent.hasPrefix("._") {
                let key = item.deletingPathExtension().lastPathComponent.lowercased()
                guard seen.insert(key).inserted, let lut = load(from: item) else { continue }
                found.append(lut)
            }
        }
        return found.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private final class CacheBox: @unchecked Sendable {
        let lock = NSLock()
        var discovered: [FijiLUT]?
        var byPath: [String: FijiLUT] = [:]
        var missingPaths: Set<String> = []
    }

    private static let cache = CacheBox()
    private static let maxNegativeCacheEntries = 256

    /// Cached list of installed Fiji & user LUTs (refreshed on demand via `reloadInstalledLUTs()`).
    public static func installedLUTs() -> [FijiLUT] {
        cache.lock.lock()
        if let cached = cache.discovered {
            cache.lock.unlock()
            return cached
        }
        cache.lock.unlock()
        let fresh = discoverInstalledLUTs()
        cache.lock.lock()
        cache.discovered = fresh
        for l in fresh {
            if let p = l.sourceURL?.path {
                cache.byPath[p] = l
                cache.missingPaths.remove(p)
            }
        }
        cache.lock.unlock()
        return fresh
    }

    public static func reloadInstalledLUTs() -> [FijiLUT] {
        let fresh = discoverInstalledLUTs()
        cache.lock.lock()
        cache.discovered = fresh
        cache.missingPaths.removeAll()
        for l in fresh {
            if let p = l.sourceURL?.path { cache.byPath[p] = l }
        }
        cache.lock.unlock()
        return fresh
    }

    /// Clears all cached LUT discovery entries, path hits, and negative missing-path entries.
    public static func clearCache() {
        cache.lock.lock()
        cache.discovered = nil
        cache.byPath.removeAll()
        cache.missingPaths.removeAll()
        cache.lock.unlock()
    }

    /// Fast lookup of a custom Fiji LUT by path or case-insensitive name.
    public static func lookup(name: String?, path: String? = nil) -> FijiLUT? {
        if let path, !path.isEmpty {
            cache.lock.lock()
            let hit = cache.byPath[path]
            let isKnownMissing = (hit == nil) && cache.missingPaths.contains(path)
            cache.lock.unlock()
            if let hit { return hit }
            if !isKnownMissing {
                if let loaded = load(from: URL(fileURLWithPath: path)) {
                    cache.lock.lock()
                    cache.byPath[path] = loaded
                    cache.missingPaths.remove(path)
                    cache.lock.unlock()
                    return loaded
                } else {
                    cache.lock.lock()
                    if cache.missingPaths.count >= maxNegativeCacheEntries {
                        cache.missingPaths.removeAll()
                    }
                    cache.missingPaths.insert(path)
                    cache.lock.unlock()
                }
            }
        }
        guard let name, !name.isEmpty else { return nil }
        let lower = name.lowercased()
        return installedLUTs().first { $0.name.lowercased() == lower }
    }

    /// Copies a user-provided `.lut` file into `~/Library/Application Support/Fieldglass/LUTs/` and refreshes the cache.
    public static func installUserLUT(from sourceURL: URL) throws -> FijiLUT {
        guard let parsed = load(from: sourceURL) else {
            throw FieldglassError.fileUnreadable(sourceURL, "Not a valid ImageJ/Fiji .lut file (expected 768-byte binary or RGB ASCII).")
        }
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Fieldglass/LUTs", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dest = dir.appendingPathComponent(sourceURL.lastPathComponent)
        if sourceURL.standardizedFileURL != dest.standardizedFileURL {
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.copyItem(at: sourceURL, to: dest)
        }
        _ = reloadInstalledLUTs()
        return load(from: dest) ?? parsed
    }
}

// MARK: - Channel Display Color & Gradient Helpers

extension ChannelDisplaySettings {
    /// True when this channel uses a multi-stop scientific ramp or custom Fiji `.lut` rather than a flat single tint.
    public var usesGradientLUT: Bool {
        if let name = customLUTName, !name.isEmpty { return true }
        if let path = customLUTPath, !path.isEmpty { return true }
        switch lut {
        case .fire, .viridis, .cyanHot, .invertedGray:
            return true
        case .tint, .grayscale:
            return false
        }
    }

    /// Representative sRGB triple for dots, text labels, and badges — honors custom Fiji `.lut` and built-in scientific ramps.
    public func representativeRGB() -> (r: CGFloat, g: CGFloat, b: CGFloat) {
        if let custom = FijiLUTLibrary.lookup(name: customLUTName, path: customLUTPath) {
            let c = custom.sample(0.72)
            return (CGFloat(c.x), CGFloat(c.y), CGFloat(c.z))
        }
        switch lut {
        case .tint:
            return (CGFloat(tint.r), CGFloat(tint.g), CGFloat(tint.b))
        case .grayscale, .invertedGray:
            return (0.92, 0.92, 0.95)
        case .fire:
            return (1.0, 0.64, 0.18)
        case .viridis:
            return (0.28, 0.88, 0.56)
        case .cyanHot:
            return (0.20, 0.90, 1.0)
        }
    }

    /// True sampled RGB gradient stops (`0.0 ... 1.0`) for mini gradient swatches in Export Channel Legends and Split Grid badges.
    public func gradientStopsRGB(count: Int = 8) -> [(r: CGFloat, g: CGFloat, b: CGFloat)] {
        let n = max(2, count)
        let custom = FijiLUTLibrary.lookup(name: customLUTName, path: customLUTPath)
        return (0..<n).map { i in
            let t = Float(i) / Float(n - 1)
            if let custom {
                let c = custom.sample(t)
                return (CGFloat(c.x), CGFloat(c.y), CGFloat(c.z))
            }
            switch lut {
            case .tint:
                let k = CGFloat(t)
                return (CGFloat(tint.r) * k, CGFloat(tint.g) * k, CGFloat(tint.b) * k)
            case .grayscale:
                let k = CGFloat(t)
                return (k, k, k)
            case .invertedGray:
                let k = CGFloat(1.0 - t)
                return (k, k, k)
            case .fire:
                let c = ChannelLUT.evaluateFire(t)
                return (CGFloat(c.x), CGFloat(c.y), CGFloat(c.z))
            case .viridis:
                let c = ChannelLUT.evaluateViridis(t)
                return (CGFloat(c.x), CGFloat(c.y), CGFloat(c.z))
            case .cyanHot:
                let c = ChannelLUT.evaluateCyanHot(t)
                return (CGFloat(c.x), CGFloat(c.y), CGFloat(c.z))
            }
        }
    }
}

// MARK: - Smart Color Harmony Stack Presets

public enum ColorHarmonyPalette: String, CaseIterable, Sendable, Identifiable {
    case classicConfocal = "Confocal Standard"
    case okabeItoColorblind = "Colorblind-Safe (Okabe-Ito)"
    case publicationCYMG = "Publication C-Y-M-G"
    case highContrastMultiplex = "High-Contrast Multiplex"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .classicConfocal: return "Confocal"
        case .okabeItoColorblind: return "Okabe-Ito (CB-Safe)"
        case .publicationCYMG: return "Publication C-Y-M-G"
        case .highContrastMultiplex: return "High-Contrast"
        }
    }

    public var orderedTints: [ChannelTint] {
        switch self {
        case .classicConfocal:
            return [.blue, .green, .orange, .magenta, .cyan, .yellow, .teal, .violet, .coral, .lime, .rose, .gray]
        case .okabeItoColorblind:
            return [.cyan, .yellow, .magenta, .orange, .blue, .teal, .rose, .gray, .violet, .lime, .coral, .green]
        case .publicationCYMG:
            return [.cyan, .yellow, .magenta, .gray, .lime, .orange, .violet, .coral, .teal, .blue, .rose, .green]
        case .highContrastMultiplex:
            return [.blue, .lime, .rose, .cyan, .yellow, .violet, .coral, .teal, .magenta, .orange, .green, .gray]
        }
    }

    public var previewTints: [ChannelTint] {
        Array(orderedTints.prefix(4))
    }

    /// Assigns `count` distinct, non-colliding `ChannelTint` values harmonized for this palette,
    /// optionally aligning standard fluorescence emission/excitation wavelengths when available.
    public func tints(count: Int, wavelengths: [Int?] = []) -> [ChannelTint] {
        guard count > 0 else { return [] }
        let baseOrder = orderedTints
        var used = Set<ChannelTint>()

        func claimFirst(_ candidates: [ChannelTint]) -> ChannelTint {
            for c in candidates where !used.contains(c) {
                used.insert(c)
                return c
            }
            for c in baseOrder where !used.contains(c) {
                used.insert(c)
                return c
            }
            for c in ChannelTint.presets where !used.contains(c) {
                used.insert(c)
                return c
            }
            return baseOrder[used.count % baseOrder.count]
        }

        let hasAnyWavelength = wavelengths.prefix(count).contains { $0 != nil }
        if !hasAnyWavelength {
            return (0..<count).map { idx in
                if idx < baseOrder.count {
                    used.insert(baseOrder[idx])
                    return baseOrder[idx]
                }
                return baseOrder[idx % baseOrder.count]
            }
        }

        var result: [ChannelTint] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let nm = i < wavelengths.count ? wavelengths[i] : nil
            if let nm {
                let preferred: [ChannelTint]
                switch self {
                case .classicConfocal:
                    if nm < 450 { preferred = [.blue, .cyan, .violet] }
                    else if nm < 530 { preferred = [.green, .lime, .teal] }
                    else if nm < 610 { preferred = [.orange, .coral, .yellow] }
                    else { preferred = [.magenta, .rose, .violet] }
                case .okabeItoColorblind:
                    if nm < 450 { preferred = [.cyan, .blue, .teal] }
                    else if nm < 530 { preferred = [.yellow, .teal, .cyan] }
                    else if nm < 610 { preferred = [.orange, .yellow, .rose] }
                    else { preferred = [.magenta, .rose, .gray] }
                case .publicationCYMG:
                    if nm < 450 { preferred = [.cyan, .blue, .gray] }
                    else if nm < 530 { preferred = [.yellow, .lime, .cyan] }
                    else if nm < 610 { preferred = [.magenta, .orange, .coral] }
                    else { preferred = [.gray, .magenta, .violet] }
                case .highContrastMultiplex:
                    if nm < 450 { preferred = [.blue, .cyan, .violet] }
                    else if nm < 530 { preferred = [.lime, .cyan, .teal] }
                    else if nm < 610 { preferred = [.coral, .yellow, .orange] }
                    else { preferred = [.rose, .magenta, .violet] }
                }
                result.append(claimFirst(preferred))
            } else {
                result.append(claimFirst(baseOrder))
            }
        }
        return result
    }
}
