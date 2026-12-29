import Foundation

// MARK: - Folder Lightbox Triage Sidecar Store (`.fieldglass_triage.json`)

public enum FOVTriageFlag: String, Codable, CaseIterable, Sendable, Equatable, Hashable {
    case none, picked, rejected
}

public struct FOVTriageEntry: Codable, Equatable, Sendable {
    public var flag: FOVTriageFlag = .none
    public var rating: Int = 0          // 0...5 stars
    public var condition: String? = nil // e.g. "Control", "Treated", "KO"
    public var replicate: String? = nil // e.g. "Rep1", "Exp1", "Well A01"
    public var notes: String? = nil

    public init(
        flag: FOVTriageFlag = .none,
        rating: Int = 0,
        condition: String? = nil,
        notes: String? = nil,
        replicate: String? = nil
    ) {
        self.flag = flag
        self.rating = min(5, max(0, rating))
        self.condition = condition
        self.replicate = replicate
        self.notes = notes
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.flag = try container.decodeIfPresent(FOVTriageFlag.self, forKey: .flag) ?? .none
        let rawRating = try container.decodeIfPresent(Int.self, forKey: .rating) ?? 0
        self.rating = min(5, max(0, rawRating))
        self.condition = try container.decodeIfPresent(String.self, forKey: .condition)
        self.replicate = try container.decodeIfPresent(String.self, forKey: .replicate)
        self.notes = try container.decodeIfPresent(String.self, forKey: .notes)
    }

    public var isEmpty: Bool {
        flag == .none
            && rating == 0
            && (condition?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (replicate?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            && (notes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }
}

public struct FolderTriageManifest: Codable, Equatable, Sendable {
    public var version: Int = 1
    public var entries: [String: FOVTriageEntry] = [:] // keyed by relative path (or standardized path); legacy filename-only keys supported on lookup

    public init(version: Int = 1, entries: [String: FOVTriageEntry] = [:]) {
        self.version = version
        self.entries = entries
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.entries = try container.decodeIfPresent([String: FOVTriageEntry].self, forKey: .entries) ?? [:]
    }

    public func entry(forFilename filename: String) -> FOVTriageEntry {
        entries[filename] ?? FOVTriageEntry()
    }

    public func entry(for url: URL, relativeTo folderURL: URL? = nil) -> FOVTriageEntry {
        let stdPath = FolderTriageStore.standardizedPath(for: url)
        if let exact = entries[stdPath] {
            return exact
        }
        let rawStdPath = url.standardizedFileURL.path
        if rawStdPath != stdPath, let exactRaw = entries[rawStdPath] {
            return exactRaw
        }
        if let folderURL {
            if let rel = FolderTriageStore.relativePath(for: url, relativeTo: folderURL) {
                if let relEntry = entries[rel] {
                    return relEntry
                }
                // Backwards-compatible fallback for legacy filename-only entries within the same folder tree.
                if let legacy = entries[url.lastPathComponent] {
                    return legacy
                }
            }
            return FOVTriageEntry()
        }
        // When `folderURL` is omitted, match relative-path keys (e.g. "ctrl/fov1.tif") against the URL path suffix.
        var bestRelativeMatch: (keyLength: Int, entry: FOVTriageEntry)? = nil
        for (key, value) in entries where key.contains("/") && !key.hasPrefix("/") {
            let suffix = "/" + key
            if stdPath.hasSuffix(suffix) || (rawStdPath != stdPath && rawStdPath.hasSuffix(suffix)) {
                if bestRelativeMatch == nil || key.count > bestRelativeMatch!.keyLength {
                    bestRelativeMatch = (key.count, value)
                }
            }
        }
        if let best = bestRelativeMatch {
            return best.entry
        }
        // Backwards-compatible fallback for legacy filename-only triage JSON files.
        return entry(forFilename: url.lastPathComponent)
    }

    public mutating func setEntry(
        _ entry: FOVTriageEntry,
        for url: URL,
        relativeTo folderURL: URL? = nil
    ) {
        let key = FolderTriageStore.entryKey(for: url, relativeTo: folderURL)
        if entry.isEmpty {
            entries.removeValue(forKey: key)
            let stdPath = FolderTriageStore.standardizedPath(for: url)
            if stdPath != key {
                entries.removeValue(forKey: stdPath)
            }
        } else {
            entries[key] = entry
        }
    }

    public func pruningEmptyEntries() -> FolderTriageManifest {
        FolderTriageManifest(
            version: version,
            entries: entries.filter { !$0.value.isEmpty }
        )
    }
}

public enum FolderTriageStore {
    public static let sidecarFilename = ".fieldglass_triage.json"

    public static func standardizedPath(for url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Returns the `/`-joined path of `url` relative to `folderURL` when `url` is inside `folderURL`, or `nil` otherwise.
    public static func relativePath(for url: URL, relativeTo folderURL: URL) -> String? {
        let baseComponents = folderURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let fileComponents = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard fileComponents.count > baseComponents.count else { return nil }
        for i in 0..<baseComponents.count {
            if fileComponents[i] != baseComponents[i] { return nil }
        }
        let rel = fileComponents.dropFirst(baseComponents.count).joined(separator: "/")
        return rel.isEmpty ? nil : rel
    }

    /// Canonical key for storing a triage entry: relative path when `url` is inside `folderURL`,
    /// or standardized absolute path otherwise. Never collides across duplicate filenames in different folders.
    public static func entryKey(for url: URL, relativeTo folderURL: URL? = nil) -> String {
        if let folderURL, let rel = relativePath(for: url, relativeTo: folderURL) {
            return rel
        }
        return standardizedPath(for: url)
    }

    public static func sidecarURL(forFolder folderURL: URL) -> URL {
        folderURL.appendingPathComponent(sidecarFilename, isDirectory: false)
    }

    /// Loads `.fieldglass_triage.json` from `folderURL`, returning an empty manifest if absent or unreadable.
    public static func load(forFolder folderURL: URL) -> FolderTriageManifest {
        let url = sidecarURL(forFolder: folderURL)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(FolderTriageManifest.self, from: data) else {
            return FolderTriageManifest()
        }
        return manifest
    }

    /// Atomically persists `manifest` to `.fieldglass_triage.json` inside `folderURL` without touching image files.
    public static func save(_ manifest: FolderTriageManifest, forFolder folderURL: URL) throws {
        let targetURL = sidecarURL(forFolder: folderURL)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        var sanitized = manifest
        for (key, value) in sanitized.entries {
            if value.rating < 0 || value.rating > 5 {
                var clamped = value
                clamped.rating = min(5, max(0, value.rating))
                sanitized.entries[key] = clamped
            }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(sanitized)
        try data.write(to: targetURL, options: .atomic)
    }

    /// Smart condition auto-inference from parent subfolder or filename tokens
    /// (e.g. `Control_01.tif` -> "Control", `WT_fov3.ims` -> "WT", `DrugA_10uM_02.tif` -> "DrugA_10uM"),
    /// stripping trailing `_fov01`, `_001`, `_pos2`, `_s03`, channel tags, pipeline stage suffixes, and dates.
    public static func inferCondition(for url: URL, relativeTo folderURL: URL? = nil) -> String {
        if let folderURL, let subfolder = meaningfulRelativeSubfolder(for: url, relativeTo: folderURL) {
            return subfolder
        }
        let stem = stripMicroscopyExtensions(from: url.lastPathComponent)
        let inferred = cleanFilenameStem(stem)
        if !inferred.isEmpty {
            return inferred
        }
        return "Default"
    }

    /// Infers a canonical biological replicate, experiment, plate, batch, or well identifier
    /// from parent directory components (between `folderURL` and `url`) and filename stem tokens.
    ///
    /// Recognizes explicit experiment/replicate tokens (`exp1`, `experiment_2`, `rep1`, `br2`,
    /// `biol_rep3`, `replicate-4`, `batch1`, `plate2`) and well identifiers (`well_a01`, `WellB4`,
    /// or standalone 96-well tokens `A01`–`H12`). Combines experiment/plate with replicate/well
    /// concisely (e.g. `"Exp1 · A01"`), or returns a single canonical tag (`"Rep1"`, `"Exp2"`,
    /// `"Well A01"`). Pure FOV/position/tile tokens (`fov01`, `pos02`, `site3`, `tile04`, `xy01`,
    /// `s01`) are never treated as biological replicates; returns `nil` when none are present.
    public static func inferReplicate(for url: URL, relativeTo folderURL: URL? = nil) -> String? {
        var segments: [String] = []
        if let folderURL {
            segments.append(contentsOf: relativeParentDirectories(for: url, relativeTo: folderURL))
        }
        let stem = stripMicroscopyExtensions(from: url.lastPathComponent)
        if !stem.isEmpty {
            segments.append(stem)
        }
        guard !segments.isEmpty else { return nil }

        var experimentTag: String? = nil // Exp#, Batch#
        var plateTag: String? = nil      // Plate#
        var repTag: String? = nil        // Rep#, BR#
        var wellCode: String? = nil      // e.g. "A01", "B04", "C12"

        for segment in segments {
            let tokens = splitAlphanumericTokens(segment)
            var idx = 0
            while idx < tokens.count {
                let raw = tokens[idx]
                let lower = raw.lowercased()

                // 2- or 3-token: "biol" / "biological" + "rep" / "replicate" (+ digits)
                if (lower == "biol" || lower == "bio" || lower == "biological"),
                   idx + 1 < tokens.count {
                    let nextLower = tokens[idx + 1].lowercased()
                    if (nextLower == "rep" || nextLower == "replicate"),
                       idx + 2 < tokens.count,
                       let num = parseReplicateIndex(tokens[idx + 2]) {
                        if repTag == nil { repTag = "Rep\(num)" }
                        idx += 3
                        continue
                    }
                    if let num = matchPrefixDigits(nextLower, prefixes: ["replicate", "rep"]) {
                        if repTag == nil { repTag = "Rep\(num)" }
                        idx += 2
                        continue
                    }
                }

                // 2-token: "exp"/"experiment" + digits
                if (lower == "exp" || lower == "experiment"),
                   idx + 1 < tokens.count,
                   let num = parseReplicateIndex(tokens[idx + 1]) {
                    if experimentTag == nil { experimentTag = "Exp\(num)" }
                    idx += 2
                    continue
                }

                // 2-token: "batch" + digits
                if lower == "batch",
                   idx + 1 < tokens.count,
                   let num = parseReplicateIndex(tokens[idx + 1]) {
                    if experimentTag == nil { experimentTag = "Batch\(num)" }
                    idx += 2
                    continue
                }

                // 2-token: "plate" + digits
                if lower == "plate",
                   idx + 1 < tokens.count,
                   let num = parseReplicateIndex(tokens[idx + 1]) {
                    if plateTag == nil { plateTag = "Plate\(num)" }
                    idx += 2
                    continue
                }

                // 2-token: "rep"/"replicate"/"biolrep" + digits
                if (lower == "rep" || lower == "replicate" || lower == "biolrep"),
                   idx + 1 < tokens.count,
                   let num = parseReplicateIndex(tokens[idx + 1]) {
                    if repTag == nil { repTag = "Rep\(num)" }
                    idx += 2
                    continue
                }

                // 2-token: "br" + digits
                if lower == "br",
                   idx + 1 < tokens.count,
                   let num = parseReplicateIndex(tokens[idx + 1]) {
                    if repTag == nil { repTag = "BR\(num)" }
                    idx += 2
                    continue
                }

                // 2-token: "well" + [a-h]\d{1,2} (case-insensitive)
                if lower == "well",
                   idx + 1 < tokens.count,
                   let parsedWell = parseExplicitWellCode(tokens[idx + 1]) {
                    if wellCode == nil { wellCode = parsedWell }
                    idx += 2
                    continue
                }

                // 1-token matches
                if let num = matchPrefixDigits(lower, prefixes: ["experiment", "exp"]) {
                    if experimentTag == nil { experimentTag = "Exp\(num)" }
                } else if let num = matchPrefixDigits(lower, prefixes: ["batch"]) {
                    if experimentTag == nil { experimentTag = "Batch\(num)" }
                } else if let num = matchPrefixDigits(lower, prefixes: ["plate"]) {
                    if plateTag == nil { plateTag = "Plate\(num)" }
                } else if let num = matchPrefixDigits(lower, prefixes: ["biolrep", "replicate", "rep"]) {
                    if repTag == nil { repTag = "Rep\(num)" }
                } else if let num = matchPrefixDigits(lower, prefixes: ["br"]) {
                    if repTag == nil { repTag = "BR\(num)" }
                } else if lower.hasPrefix("well"),
                          let parsedWell = parseExplicitWellCode(String(raw.dropFirst(4))) {
                    if wellCode == nil { wellCode = parsedWell }
                } else if let standaloneWell = parseStandalone96WellCode(raw) {
                    if wellCode == nil { wellCode = standaloneWell }
                }

                idx += 1
            }
        }

        var parts: [String] = []
        if let exp = experimentTag { parts.append(exp) }
        if let plate = plateTag { parts.append(plate) }
        if let rep = repTag { parts.append(rep) }
        if let well = wellCode {
            if parts.isEmpty {
                return "Well \(well)"
            }
            parts.append(well)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: - Subfolder & Filename Token Parsing

    private static let compoundExtensions: [String] = [
        ".ome.tiff", ".ome.tif", ".tiff", ".tif", ".btf", ".tf8", ".qptiff", ".svs",
        ".ims", ".zarr", ".png", ".jpeg", ".jpg", ".webp", ".heic", ".heif",
        ".bmp", ".jp2", ".npy", ".nrrd", ".czi", ".nd2", ".lif", ".lsm",
        ".oib", ".oif", ".vsi"
    ]

    private static let genericFolderNames: Set<String> = [
        "raw", "tiffs", "tiff", "tif", "images", "image", "img", "ims", "data",
        "output", "outputs", "results", "exports", "export", "stacks", "stack",
        "fov", "fovs", "tiles", "tile", "channels", "channel", "masks", "mask",
        "spots", "stats", "statistics", "qc", "preview", "previews", "thumbnails",
        "_raw", "_uncorrected", "_corrected", "_denoised", "_registered",
        "_illumination", "_stitched", "_masks", "_spots", "_statistics",
        "uncorrected", "corrected", "denoised", "registered", "stitched",
        "maxproj", "mip", "zproj", "projection", "projections"
    ]

    private static let trailingPipelineTokens: Set<String> = [
        "corrected", "uncorrected", "denoised", "registered", "illumination",
        "raw", "stitched", "fused", "mosaic", "mip", "maxproj", "avgproj",
        "meanproj", "sumproj", "zproj", "proj", "flat", "ff", "ffc",
        "decon", "deconvolved", "norm", "normalized", "crop", "cropped",
        "masks", "mask", "seg", "segmented", "labels", "label",
        "merge", "merged", "composite", "rgb", "overlay", "preview", "thumb",
        "dapi", "hoechst", "gfp", "egfp", "fitc", "tritc", "cy3", "cy5", "cy7",
        "alexa488", "alexa568", "alexa647", "bf", "brightfield", "trans",
        "dic", "phase", "ph", "cp"
    ]

    private static func relativeParentDirectories(for url: URL, relativeTo folderURL: URL) -> [String] {
        let baseComponents = folderURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let parentComponents = url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().pathComponents
        guard parentComponents.count > baseComponents.count else { return [] }
        for i in 0..<baseComponents.count {
            if parentComponents[i] != baseComponents[i] { return [] }
        }
        return parentComponents.dropFirst(baseComponents.count).compactMap { dir in
            let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(".") else { return nil }
            return trimmed
        }
    }

    private static func splitAlphanumericTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for ch in text {
            if ch == "_" || ch == "-" || ch == " " || ch == "\t" || ch == "." || ch == "/" || ch == "(" || ch == ")" || ch == "[" || ch == "]" {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func parseReplicateIndex(_ token: String) -> Int? {
        guard !token.isEmpty, token.count <= 4,
              token.allSatisfy({ $0.isASCII && $0.isNumber }),
              !isDateOrTimestampToken(token),
              let val = Int(token), val >= 0 else {
            return nil
        }
        return val
    }

    private static func matchPrefixDigits(_ lowerToken: String, prefixes: [String]) -> Int? {
        for prefix in prefixes where lowerToken.hasPrefix(prefix) {
            let suffix = String(lowerToken.dropFirst(prefix.count))
            if let num = parseReplicateIndex(suffix) {
                return num
            }
        }
        return nil
    }

    private static func parseExplicitWellCode(_ token: String) -> String? {
        guard token.count == 2 || token.count == 3 else { return nil }
        guard let first = token.first, first.isASCII else { return nil }
        let upperRow = String(first).uppercased()
        guard upperRow >= "A" && upperRow <= "H" else { return nil }
        let digits = String(token.dropFirst())
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let col = Int(digits), (1...24).contains(col) else {
            return nil
        }
        let colStr = col < 10 ? "0\(col)" : "\(col)"
        return "\(upperRow)\(colStr)"
    }

    private static func parseStandalone96WellCode(_ rawToken: String) -> String? {
        guard rawToken.count == 3 else { return nil }
        let chars = Array(rawToken)
        let row = chars[0]
        guard row.isASCII && row >= "A" && row <= "H" else { return nil }
        let digits = String(chars[1...2])
        guard digits.allSatisfy({ $0.isASCII && $0.isNumber }),
              let col = Int(digits), (1...12).contains(col) else {
            return nil
        }
        return "\(row)\(digits)"
    }

    private static func meaningfulRelativeSubfolder(for url: URL, relativeTo folderURL: URL) -> String? {
        let baseComponents = folderURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let parentComponents = url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().pathComponents
        guard parentComponents.count > baseComponents.count else { return nil }
        for i in 0..<baseComponents.count {
            if parentComponents[i] != baseComponents[i] { return nil }
        }
        let relativeDirs = parentComponents.dropFirst(baseComponents.count)
        for dir in relativeDirs {
            let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix(".") else { continue }
            let lower = trimmed.lowercased()
            if lower.hasPrefix("_tif_") || genericFolderNames.contains(lower) { continue }
            if isWavelengthToken(trimmed) { continue }
            return trimmed
        }
        return nil
    }

    private static func stripMicroscopyExtensions(from filename: String) -> String {
        let lower = filename.lowercased()
        for suffix in compoundExtensions where lower.hasSuffix(suffix) {
            return String(filename.dropLast(suffix.count))
        }
        return (filename as NSString).deletingPathExtension
    }

    private static func cleanFilenameStem(_ rawStem: String) -> String {
        var text = rawStem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        // Strip trailing parenthesized/bracketed counters like " (1)" or " [02]"
        while let range = text.range(of: #"(?:\s*[\(\[]\s*\d+\s*[\)\]]|\s*#\d+)$"#, options: .regularExpression) {
            let prefix = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix.isEmpty { break }
            text = prefix
        }

        // Strip leading multi-part ISO dates/timestamps like "2025-03-14_", "2025_03_14_123045_"
        text = stripLeadingDatePrefix(text)
        // Strip trailing multi-part ISO dates/timestamps like "_2025-03-14", "_2025_03_14_123045"
        text = stripTrailingDateSuffix(text)

        var pieces = tokenizePreservingSeparators(text)
        guard !pieces.isEmpty else { return "" }

        // Strip leading pure date tokens (e.g. "20250314_Control_01")
        while pieces.count > 1, isDateOrTimestampToken(pieces[0].token) {
            pieces.removeFirst()
            pieces[0].separator = ""
        }

        // Iteratively strip trailing acquisition / FOV / channel / pipeline / date / index tokens.
        while !pieces.isEmpty {
            let candidate = pieces[pieces.count - 1].token
            if shouldStripTrailingToken(candidate) {
                pieces.removeLast()
            } else {
                break
            }
        }

        // Re-check trailing multi-part date if uncovered by stripping trailing FOV indices
        // (e.g. "Control_2025-03-14_fov01" -> "Control_2025-03-14" -> "Control").
        var joined = pieces.map { $0.separator + $0.token }.joined()
        let strippedAfter = stripTrailingDateSuffix(joined)
        if strippedAfter != joined {
            joined = strippedAfter
            var rePieces = tokenizePreservingSeparators(joined)
            while !rePieces.isEmpty, shouldStripTrailingToken(rePieces[rePieces.count - 1].token) {
                rePieces.removeLast()
            }
            joined = rePieces.map { $0.separator + $0.token }.joined()
        }

        return joined.trimmingCharacters(in: CharacterSet(charactersIn: " _-.\t"))
    }

    private struct SeparatedToken {
        var separator: String
        var token: String
    }

    private static func tokenizePreservingSeparators(_ text: String) -> [SeparatedToken] {
        var result: [SeparatedToken] = []
        var currentSep = ""
        var currentTok = ""

        for ch in text {
            if ch == "_" || ch == "-" || ch == " " || ch == "\t" {
                if !currentTok.isEmpty {
                    result.append(SeparatedToken(separator: currentSep, token: currentTok))
                    currentTok = ""
                    currentSep = String(ch)
                } else {
                    currentSep.append(ch)
                }
            } else {
                currentTok.append(ch)
            }
        }
        if !currentTok.isEmpty {
            result.append(SeparatedToken(separator: result.isEmpty ? "" : currentSep, token: currentTok))
        }
        return result
    }

    private static func stripLeadingDatePrefix(_ text: String) -> String {
        let pattern = #"^(?:19|20)\d{2}[-_.]?(?:0[1-9]|1[0-2])[-_.]?(?:0[1-9]|[12]\d|3[01])(?:[T _-]?\d{6})?[-_.\s]+"#
        guard let range = text.range(of: pattern, options: .regularExpression) else { return text }
        let remainder = String(text[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " _-."))
        return remainder.isEmpty ? text : remainder
    }

    private static func stripTrailingDateSuffix(_ text: String) -> String {
        let patterns = [
            #"[-_.\s]+(?:19|20)\d{2}[-_.](?:0[1-9]|1[0-2])[-_.](?:0[1-9]|[12]\d|3[01])(?:[T _-]?\d{6})?$"#,
            #"[-_.\s]+(?:0[1-9]|[12]\d|3[01])[-_.](?:0[1-9]|1[0-2])[-_.](?:19|20)\d{2}$"#
        ]
        var current = text
        var changed = true
        while changed {
            changed = false
            for pattern in patterns {
                if let range = current.range(of: pattern, options: .regularExpression) {
                    let prefix = String(current[..<range.lowerBound]).trimmingCharacters(in: CharacterSet(charactersIn: " _-."))
                    if !prefix.isEmpty {
                        current = prefix
                        changed = true
                    }
                }
            }
        }
        return current
    }

    private static func shouldStripTrailingToken(_ token: String) -> Bool {
        let lower = token.lowercased()
        guard !lower.isEmpty else { return true }

        // Pure numeric counters: "_01", "_001", "_2", "_20250314"
        if lower.allSatisfy(\.isNumber) {
            return true
        }

        if isDateOrTimestampToken(lower) {
            return true
        }

        if trailingPipelineTokens.contains(lower) {
            return true
        }

        if isWavelengthToken(token) {
            return true
        }

        // Standard microscopy acquisition / position / replicate suffixes:
        // fov01, field2, pos2, position03, s03, series01, scene2, tile04, site1,
        // xy02, z05, w1, img01, image2, frame03, roi1, region2, stack1, scan2, rep1,
        // ch1, plus zero-padded single-letter indices (f01, p02, t001, c00, r01, m01)
        // that never collide with biological labels like p53, M1/M2, T1, or 500nM.
        let indexedPatterns = [
            #"^(?:fov|field|pos|position|series|scene|tile|site|xy|img|image|frame|roi|region|stack|scan|rep|ch|chan|channel)\d+$"#,
            #"^[szw]\d{1,4}$"#,
            #"^[fcptrm]0\d+$"#,
            #"^c0$"#
        ]
        for pattern in indexedPatterns {
            if lower.range(of: pattern, options: .regularExpression) != nil {
                return true
            }
        }

        return false
    }

    private static func isWavelengthToken(_ rawToken: String) -> Bool {
        // Distinguish nanomolar concentrations (e.g. "500nM") from wavelengths ("488nm").
        if rawToken.hasSuffix("nM") { return false }
        let lower = rawToken.lowercased()
        if let match = lower.wholeMatch(of: /^(\d{3})\s*nm$/),
           let nm = Int(match.1), (350...850).contains(nm) {
            return true
        }
        if let match = lower.wholeMatch(of: /^ch?(\d{3})$/),
           let nm = Int(match.1), (350...850).contains(nm) {
            return true
        }
        return false
    }

    private static func isDateOrTimestampToken(_ token: String) -> Bool {
        let lower = token.lowercased()
        // YYYYMMDD
        if lower.range(of: #"^(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])$"#, options: .regularExpression) != nil {
            return true
        }
        // YYYYMMDDTHHMMSS
        if lower.range(of: #"^(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])t\d{6}$"#, options: .regularExpression) != nil {
            return true
        }
        // YYMMDD (6 digits with valid MM/DD, year 15..39)
        if lower.range(of: #"^(?:1[5-9]|2\d|3\d)(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])$"#, options: .regularExpression) != nil {
            return true
        }
        // Time-only token like T143022
        if lower.range(of: #"^t(?:[01]\d|2[0-3])[0-5]\d[0-5]\d$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }
}
