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

// MARK: - Smart Additive Fluorescence Color Palettes

/// Optical hint describing a fluorescence or transmitted-light channel so `ColorHarmonyPalette`
/// can assign non-colliding additive hues regardless of channel order in the stack.
public struct ChannelOpticalHint: Sendable, Equatable {
    public let label: String
    public let wavelengthNm: Int?

    public init(label: String, wavelengthNm: Int?) {
        self.label = label
        self.wavelengthNm = wavelengthNm
    }
}

public enum ColorHarmonyPalette: String, CaseIterable, Sendable, Identifiable {
    case nuclearGrayCYM = "Nuclear Gray + C·Y·M"
    case nuclearGrayGMO = "Nuclear Gray + G·O·M"
    case classicConfocal = "Confocal Standard"
    case publicationCYMG = "Publication C-Y-M-G"
    case okabeItoColorblind = "Colorblind-Safe (Okabe-Ito)"
    case highContrastMultiplex = "High-Contrast Multiplex"
    case allGrayscale = "All Grayscale (Split / Print)"

    public var id: String { rawValue }

    /// Full user-facing title for palette popovers and menus.
    public var displayName: String {
        switch self {
        case .nuclearGrayCYM: return "Nuclear Gray + C·Y·M"
        case .nuclearGrayGMO: return "Nuclear Gray + G·O·M"
        case .classicConfocal: return "Confocal Additive (B·G·O·M)"
        case .publicationCYMG: return "Publication (Gray·G·M·C)"
        case .okabeItoColorblind: return "Colorblind-Safe (B·C·Y·M)"
        case .highContrastMultiplex: return "High-Contrast (B·G·Y·M)"
        case .allGrayscale: return "All Grayscale"
        }
    }

    public var shortLabel: String {
        switch self {
        case .nuclearGrayCYM: return "Nuclear Gray + C·Y·M"
        case .nuclearGrayGMO: return "Nuclear Gray + G·O·M"
        case .classicConfocal: return "Confocal Additive"
        case .publicationCYMG: return "Publication (Gray·G·M·C)"
        case .okabeItoColorblind: return "CB-Safe (B·C·Y·M)"
        case .highContrastMultiplex: return "High-Contrast (B·G·Y·M)"
        case .allGrayscale: return "All Grayscale"
        }
    }

    /// Concise optical summary displayed below the palette name in UI pickers.
    public var subtitle: String {
        switch self {
        case .nuclearGrayCYM: return "Gray DAPI · Cyan · Yellow · Magenta · CB-Safe"
        case .nuclearGrayGMO: return "Gray DAPI · Green · Orange · Magenta"
        case .classicConfocal: return "Blue DAPI · Green · Orange · Magenta"
        case .publicationCYMG: return "Gray DAPI · Green · Magenta · Cyan"
        case .okabeItoColorblind: return "Blue · Cyan · Yellow · Magenta · No Y+O clash"
        case .highContrastMultiplex: return "Blue · Green · Yellow · Magenta · Max sep."
        case .allGrayscale: return "Neutral Gray for split views & print"
        }
    }

    /// True when this palette maps nuclear / DAPI (`< 450 nm`) channels to Neutral Gray by default,
    /// eliminating additive Blue + Green → Cyan washout.
    public var usesNeutralNuclearByDefault: Bool {
        switch self {
        case .nuclearGrayCYM, .nuclearGrayGMO, .publicationCYMG, .allGrayscale:
            return true
        case .classicConfocal, .okabeItoColorblind, .highContrastMultiplex:
            return false
        }
    }

    /// True when this palette avoids red-green confusion and preserves perceptual separation for color-vision deficiency.
    public var isColorblindFriendly: Bool {
        switch self {
        case .nuclearGrayCYM, .okabeItoColorblind, .allGrayscale:
            return true
        case .nuclearGrayGMO, .classicConfocal, .publicationCYMG, .highContrastMultiplex:
            return false
        }
    }

    public var orderedTints: [ChannelTint] {
        switch self {
        case .nuclearGrayCYM:
            return [.gray, .cyan, .yellow, .magenta, .orange, .teal, .violet, .coral, .lime, .rose, .green, .blue]
        case .nuclearGrayGMO:
            return [.gray, .green, .orange, .magenta, .cyan, .yellow, .violet, .teal, .coral, .lime, .rose, .blue]
        case .classicConfocal:
            return [.blue, .green, .orange, .magenta, .yellow, .violet, .coral, .teal, .lime, .rose, .cyan, .gray]
        case .publicationCYMG:
            return [.gray, .green, .magenta, .cyan, .yellow, .orange, .violet, .coral, .lime, .teal, .rose, .blue]
        case .okabeItoColorblind:
            return [.blue, .cyan, .yellow, .magenta, .gray, .teal, .orange, .rose, .violet, .coral, .lime, .green]
        case .highContrastMultiplex:
            return [.blue, .green, .yellow, .magenta, .orange, .violet, .teal, .coral, .lime, .rose, .cyan, .gray]
        case .allGrayscale:
            return [ChannelTint](repeating: .gray, count: 12)
        }
    }

    public var previewTints: [ChannelTint] {
        Array(orderedTints.prefix(4))
    }

    private enum OpticalChannelRole: Equatable {
        case brightfield
        case nuclear(Int)
        case wavelength(Int)
        case unknown

        var inferredWavelengthNm: Int? {
            switch self {
            case .nuclear(let nm), .wavelength(let nm): return nm
            case .brightfield, .unknown: return nil
            }
        }
    }

    private static func containsWavelengthNumber(_ text: String, _ target: Int) -> Bool {
        let needle = String(target)
        var searchStart = text.startIndex
        while let range = text.range(of: needle, range: searchStart..<text.endIndex) {
            let beforeOK: Bool = range.lowerBound == text.startIndex
                || !text[text.index(before: range.lowerBound)].isNumber
            let afterOK: Bool = range.upperBound == text.endIndex
                || !text[range.upperBound].isNumber
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func inferOpticalRole(for hint: ChannelOpticalHint) -> OpticalChannelRole {
        let lower = hint.label.lowercased()
        let tokens = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        let compact = String(lower.filter { $0.isLetter || $0.isNumber })

        // 1. Explicit brightfield / DIC / phase / transmitted light (when no fluorescence wavelength is set)
        let isExplicitBrightfield =
            lower.contains("brightfield")
            || lower.contains("bright field")
            || lower.contains("transmitted")
            || tokens.contains("bf")
            || tokens.contains("dic")
            || tokens.contains("phase")
            || tokens.contains("trans")
            || tokens.contains("tl")
        if isExplicitBrightfield && (hint.wavelengthNm == nil || hint.wavelengthNm == 0) {
            return .brightfield
        }

        // 2. Explicit numeric wavelength takes precedence (protects e.g. "Nucleolin 488" from nuclear match)
        if let nm = hint.wavelengthNm, nm > 0 {
            if nm < 450 { return .nuclear(nm) }
            return .wavelength(nm)
        }

        // 3. Explicit fluorescence wavelength numbers or fluorophore names in label text
        if containsWavelengthNumber(lower, 405)
            || lower.contains("dapi")
            || lower.contains("hoechst") {
            return .nuclear(405)
        }
        if containsWavelengthNumber(lower, 488)
            || compact.contains("alexa488")
            || compact.contains("af488")
            || lower.contains("gfp")
            || lower.contains("fitc") {
            return .wavelength(488)
        }
        if containsWavelengthNumber(lower, 555)
            || containsWavelengthNumber(lower, 561)
            || containsWavelengthNumber(lower, 568)
            || containsWavelengthNumber(lower, 594)
            || compact.contains("alexa555")
            || compact.contains("alexa568")
            || compact.contains("alexa594")
            || compact.contains("af555")
            || compact.contains("af568")
            || compact.contains("af594")
            || compact.contains("cy3")
            || lower.contains("tritc")
            || lower.contains("rfp")
            || lower.contains("mcherry")
            || lower.contains("tdtomato")
            || tokens.contains("tmr")
            || lower.contains("tamra") {
            return .wavelength(561)
        }
        if containsWavelengthNumber(lower, 633)
            || containsWavelengthNumber(lower, 637)
            || containsWavelengthNumber(lower, 640)
            || containsWavelengthNumber(lower, 647)
            || containsWavelengthNumber(lower, 650)
            || compact.contains("alexa647")
            || compact.contains("af647")
            || compact.contains("cy5")
            || compact.contains("farred") {
            return .wavelength(647)
        }

        // 4. Generic nuclear label fallback (excluding nucleolar proteins when not paired with 405)
        if lower.contains("nucle")
            && !lower.contains("nucleolin")
            && !lower.contains("nucleophosmin")
            && !lower.contains("nucleoporin") {
            return .nuclear(405)
        }

        if isExplicitBrightfield {
            return .brightfield
        }
        return .unknown
    }

    private func preferredTints(forWavelengthNm nm: Int) -> [ChannelTint] {
        switch self {
        case .nuclearGrayCYM:
            if nm < 450 { return [.gray, .blue] }
            if nm < 530 { return [.cyan, .teal, .green] }
            if nm < 610 { return [.yellow, .orange, .coral] }
            return [.magenta, .rose, .violet]
        case .nuclearGrayGMO:
            if nm < 450 { return [.gray, .blue] }
            if nm < 530 { return [.green, .lime, .cyan] }
            if nm < 610 { return [.orange, .yellow, .coral] }
            return [.magenta, .rose, .violet]
        case .classicConfocal:
            if nm < 450 { return [.blue, .violet, .gray] }
            if nm < 530 { return [.green, .lime, .teal] }
            if nm < 610 { return [.orange, .yellow, .coral] }
            return [.magenta, .rose, .cyan]
        case .publicationCYMG:
            if nm < 450 { return [.gray, .blue] }
            if nm < 530 { return [.green, .yellow, .lime] }
            if nm < 610 { return [.magenta, .orange, .rose] }
            return [.cyan, .yellow, .violet]
        case .okabeItoColorblind:
            if nm < 450 { return [.blue, .gray, .violet] }
            if nm < 530 { return [.cyan, .teal, .green] }
            if nm < 610 { return [.yellow, .orange, .coral] }
            return [.magenta, .rose, .gray]
        case .highContrastMultiplex:
            if nm < 450 { return [.blue, .gray, .violet] }
            if nm < 530 { return [.green, .lime, .cyan] }
            if nm < 610 { return [.yellow, .orange, .coral] }
            return [.magenta, .rose, .cyan]
        case .allGrayscale:
            return [.gray]
        }
    }

    /// Role- and wavelength-aware additive fluorescence tint assignment.
    ///
    /// Assigns brightfield & nuclear channels first so DAPI/Hoechst/405 nm always receives its optical role
    /// (Neutral Gray or Blue according to `neutralNuclear ?? usesNeutralNuclearByDefault`) regardless of
    /// channel order in the stack, and eliminates classic additive merge washouts (`Blue + Green = Cyan`).
    public func assignTints(
        for channels: [ChannelOpticalHint],
        neutralNuclear: Bool? = nil
    ) -> [ChannelTint] {
        guard !channels.isEmpty else { return [] }
        if self == .allGrayscale {
            return [ChannelTint](repeating: .gray, count: channels.count)
        }

        let roles = channels.map(Self.inferOpticalRole(for:))
        let useNeutralNuclear = neutralNuclear ?? usesNeutralNuclearByDefault
        let baseOrder = orderedTints

        // 2-channel non-nuclear, non-brightfield optimization: maximum-separation orthogonal pair!
        if channels.count == 2 {
            let hasStructural = roles.contains { role in
                if case .brightfield = role { return true }
                if case .nuclear = role { return true }
                return false
            }
            if !hasStructural {
                let coolTint: ChannelTint = (self == .nuclearGrayCYM || self == .okabeItoColorblind) ? .cyan : .green
                let warmTint: ChannelTint = .magenta
                if let nm0 = roles[0].inferredWavelengthNm,
                   let nm1 = roles[1].inferredWavelengthNm,
                   nm0 > nm1 {
                    return [warmTint, coolTint]
                }
                return [coolTint, warmTint]
            }
        }

        // Purely hintless multi-channel stack: preserve deterministic palette order
        let hasAnyHint = roles.contains { $0 != .unknown }
        if !hasAnyHint {
            return (0..<channels.count).map { idx in
                baseOrder[idx % baseOrder.count]
            }
        }

        var assigned = [ChannelTint?](repeating: nil, count: channels.count)
        var used = Set<ChannelTint>()

        func claimFirst(_ candidates: [ChannelTint], avoidCyanWithBlueGreen: Bool = false) -> ChannelTint {
            let blockCyan = avoidCyanWithBlueGreen && used.contains(.blue) && (used.contains(.green) || used.contains(.lime))
            for c in candidates where !used.contains(c) && !(blockCyan && c == .cyan) {
                used.insert(c)
                return c
            }
            for c in baseOrder where !used.contains(c) && !(blockCyan && c == .cyan) {
                used.insert(c)
                return c
            }
            for c in ChannelTint.presets where !used.contains(c) && !(blockCyan && c == .cyan) {
                used.insert(c)
                return c
            }
            for c in candidates where !used.contains(c) {
                used.insert(c)
                return c
            }
            return baseOrder[used.count % baseOrder.count]
        }

        // Pass 1a: Transmitted light / Brightfield / DIC / Phase always receives Neutral Gray.
        for i in channels.indices {
            if case .brightfield = roles[i] {
                assigned[i] = .gray
                used.insert(.gray)
            }
        }

        // Pass 1b: Nuclear / DAPI / Hoechst / <450 nm assigned BEFORE marker channels (order-independent!).
        for i in channels.indices where assigned[i] == nil {
            if case .nuclear = roles[i] {
                let candidates: [ChannelTint] = useNeutralNuclear
                    ? [.gray, .blue, .violet]
                    : [.blue, .violet, .gray]
                assigned[i] = claimFirst(candidates)
            }
        }

        // Pass 2: Fluorescence marker wavelengths (488 / 561 / 637-647 nm).
        for i in channels.indices where assigned[i] == nil {
            if case .wavelength(let nm) = roles[i] {
                let avoidCyan = (self == .classicConfocal && channels.count <= 4)
                assigned[i] = claimFirst(preferredTints(forWavelengthNm: nm), avoidCyanWithBlueGreen: avoidCyan)
            }
        }

        // Pass 3: Remaining unlabeled channels get distinct non-colliding palette tints.
        for i in channels.indices where assigned[i] == nil {
            assigned[i] = claimFirst(baseOrder, avoidCyanWithBlueGreen: true)
        }

        return assigned.map { $0 ?? .gray }
    }

    /// Assigns `count` distinct, non-colliding `ChannelTint` values harmonized for this palette,
    /// optionally aligning standard fluorescence emission/excitation wavelengths when available.
    public func tints(count: Int, wavelengths: [Int?] = []) -> [ChannelTint] {
        guard count > 0 else { return [] }
        let hints = (0..<count).map { i in
            ChannelOpticalHint(label: "", wavelengthNm: i < wavelengths.count ? wavelengths[i] : nil)
        }
        return assignTints(for: hints)
    }

    private static func canonicalTint(for tint: ChannelTint) -> ChannelTint {
        if ChannelTint.presets.contains(tint) { return tint }
        let r = Double(tint.r), g = Double(tint.g), b = Double(tint.b)
        let maxC = max(r, max(g, b))
        let minC = min(r, min(g, b))
        let delta = maxC - minC
        let sat = maxC > 1e-6 ? (delta / maxC) : 0.0
        if sat < 0.15 { return .gray }
        var hue: Double
        if delta < 1e-6 {
            hue = 0
        } else if maxC == r {
            hue = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
        } else if maxC == g {
            hue = 60.0 * (((b - r) / delta) + 2.0)
        } else {
            hue = 60.0 * (((r - g) / delta) + 4.0)
        }
        if hue < 0 { hue += 360.0 }
        switch hue {
        case 0..<18, 345...360: return .coral
        case 18..<45: return .orange
        case 45..<72: return .yellow
        case 72..<105: return .lime
        case 105..<155: return .green
        case 155..<175: return .teal
        case 175..<205: return .cyan
        case 205..<255: return .blue
        case 255..<290: return .violet
        case 290..<330: return .magenta
        default: return .rose
        }
    }

    /// Detects classic additive fluorescence merge pitfalls among currently visible channels and returns
    /// a concise, actionable 1-line optical tip — or `nil` when visible channel separation is clean.
    public static func detectMergeCollisionWarning(
        tints: [ChannelTint],
        visibleIndices: [Int]
    ) -> String? {
        let visibleCanonical: [ChannelTint] = visibleIndices.compactMap { idx in
            guard tints.indices.contains(idx) else { return nil }
            return canonicalTint(for: tints[idx])
        }
        guard visibleCanonical.count >= 2 else { return nil }

        // 1. Duplicate non-gray tint on two or more visible channels
        var counts: [ChannelTint: Int] = [:]
        for t in visibleCanonical { counts[t, default: 0] += 1 }
        if let dup = visibleCanonical.first(where: { $0 != .gray && (counts[$0] ?? 0) >= 2 }) {
            return "Two visible channels share \(dup.name) — channels will merge indistinguishably"
        }

        let present = Set(visibleCanonical)

        // 2. Classic additive primary+secondary washouts
        if present.contains(.blue)
            && (present.contains(.green) || present.contains(.lime))
            && (present.contains(.cyan) || present.contains(.teal)) {
            return "Blue + Green adds to Cyan — consider Nuclear Gray + C·Y·M"
        }
        if present.contains(.green)
            && (present.contains(.orange) || present.contains(.coral))
            && present.contains(.yellow) {
            return "Green + Orange adds to Yellow — consider Nuclear Gray + C·Y·M"
        }
        if present.contains(.blue) && present.contains(.coral) && present.contains(.magenta) {
            return "Blue + Coral adds to Magenta — consider Nuclear Gray + G·O·M"
        }

        // 3. Adjacent hue clashes with poor separation in fluorescence merges
        if present.contains(.yellow) && present.contains(.orange) {
            return "Yellow + Orange have low hue separation — try Nuclear Gray + C·Y·M"
        }
        if present.contains(.coral) && present.contains(.rose) {
            return "Coral + Rose have low hue separation — try Nuclear Gray + G·O·M"
        }
        if present.contains(.magenta) && present.contains(.rose) {
            return "Magenta + Rose have low hue separation — try Nuclear Gray + C·Y·M"
        }
        if present.contains(.green) && present.contains(.lime) {
            return "Green + Lime have low hue separation — try Nuclear Gray + G·O·M"
        }
        if present.contains(.cyan) && present.contains(.teal) {
            return "Cyan + Teal have low hue separation — try Nuclear Gray + C·Y·M"
        }

        // 4. All/multiple visible channels in Grayscale
        if visibleCanonical.allSatisfy({ $0 == .gray }) {
            return "All visible channels are Gray — best viewed in Split Grid"
        }
        if (counts[.gray] ?? 0) >= 2 {
            return "Multiple visible channels share Gray — channels will overlap in merge"
        }

        return nil
    }
}
