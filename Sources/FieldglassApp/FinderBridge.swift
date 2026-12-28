import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Finder selection

/// Reads Finder's current selection through a tiny AppleScript. Never throws: every failure
/// (no selection, Automation not yet granted, Finder not running) becomes a one-line hint.
@MainActor
enum FinderBridge {
    enum Selection {
        /// Selected TIFF / OME-TIFF / Imaris .ims files and/or folders.
        case items([URL])
        /// Nothing usable selected, but the front Finder window shows this folder.
        case frontFolder(URL)
        /// Nothing to show; the string is a human-readable hint.
        case unavailable(String)
    }

    private static let script = """
    tell application "Finder"
        set out to ""
        try
            set sel to selection as alias list
            repeat with i in sel
                set out to out & POSIX path of (i as alias) & linefeed
            end repeat
        end try
        if out is "" then
            try
                set out to "FOLDER:" & POSIX path of (target of front Finder window as alias)
            end try
        end if
        return out
    end tell
    """

    static func currentSelection() -> Selection {
        guard NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first != nil else {
            return .unavailable("Finder is not running")
        }
        var errorInfo: NSDictionary?
        guard let apple = NSAppleScript(source: script) else {
            return .unavailable("Could not prepare the Finder query")
        }
        let result = apple.executeAndReturnError(&errorInfo)
        if let errorInfo {
            let code = (errorInfo[NSAppleScript.errorNumber] as? Int) ?? 0
            if code == -1743 || code == -1744 {
                return .unavailable("Allow Fieldglass to control Finder: System Settings › Privacy & Security › Automation")
            }
            let message = (errorInfo[NSAppleScript.errorMessage] as? String) ?? "unknown error"
            return .unavailable("Finder query failed (\(code)): \(message)")
        }
        let text = result.stringValue ?? ""
        if text.hasPrefix("FOLDER:") {
            let path = String(text.dropFirst("FOLDER:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty else { return .unavailable("Select a .tif/.tiff/.ims file or folder in Finder first") }
            return .frontFolder(URL(fileURLWithPath: path, isDirectory: true))
        }
        let urls = text.split(whereSeparator: \.isNewline)
            .map { URL(fileURLWithPath: String($0)) }
            .filter(isTIFFOrFolder)
        guard !urls.isEmpty else {
            return .unavailable("Finder selection contains no .tif/.tiff/.ims file or folder")
        }
        return .items(urls)
    }

    static func isTIFFOrFolder(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return false }
        if isDir.boolValue { return true }
        let ext = url.pathExtension.lowercased()
        return ["tif", "tiff", "btf", "tf8", "qptiff", "svs", "ims", "png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "jp2", "npy", "nrrd", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "fgproject"].contains(ext)
    }
}

// MARK: - Bulletproof Fiji / ImageJ Handoff

/// Captures the exact loaded image files plus Fieldglass display state (B/W contrast, LUTs, Z slice, calibration)
/// so Fiji opens `.ims` via windowless Bio-Formats, merges separate single-channel TIFFs into a Composite stack,
/// and preserves Fieldglass contrast & LUTs instead of dropping Apple Events on macOS.
struct FijiOpenRequest: Sendable {
    struct ChannelSpec: Sendable {
        let black: UInt16
        let white: UInt16
        let lutName: String
        let mergeSlot: Int // ImageJ Merge Channels c1..c7 (1=Red,2=Green,3=Blue,4=Gray,5=Cyan,6=Magenta,7=Yellow)
        let isVisible: Bool
        let invertLUT: Bool

        init(black: UInt16, white: UInt16, lutName: String, mergeSlot: Int, isVisible: Bool, invertLUT: Bool = false) {
            self.black = black
            self.white = white
            self.lutName = lutName
            self.mergeSlot = mergeSlot
            self.isVisible = isVisible
            self.invertLUT = invertLUT
        }
    }

    let urls: [URL]
    let title: String
    let channels: [ChannelSpec]
    let physicalSizeXUm: Double?
    let currentZOneBased: Int?
    let isLabelMask: Bool
    /// Optional ImageJ `RoiSet.zip` or `.roi` path automatically loaded into Fiji's ROI Manager.
    let roiSetURL: URL?

    init(
        urls: [URL],
        title: String = "",
        channels: [ChannelSpec] = [],
        physicalSizeXUm: Double? = nil,
        currentZOneBased: Int? = nil,
        isLabelMask: Bool = false,
        roiSetURL: URL? = nil
    ) {
        // Always deduplicate file URLs preserving order (multi-channel OME-TIFF & .ims share one URL across channels).
        var seen = Set<String>()
        self.urls = urls.filter { $0.isFileURL && seen.insert($0.standardizedFileURL.path).inserted }
        self.title = title.isEmpty ? (self.urls.first?.lastPathComponent ?? "Image") : title
        self.channels = channels
        self.physicalSizeXUm = physicalSizeXUm
        self.currentZOneBased = currentZOneBased
        self.isLabelMask = isLabelMask
        self.roiSetURL = roiSetURL
    }

    static func lutInfo(for display: ChannelDisplaySettings) -> (name: String, mergeSlot: Int) {
        if let custom = display.customLUTName, !custom.isEmpty {
            return (custom, 4)
        }
        switch display.lut {
        case .grayscale:    return ("Grays", 4)
        case .fire:         return ("Fire", 7)
        case .viridis:      return ("mpl-viridis", 2)
        case .cyanHot:      return ("Cyan Hot", 5)
        case .invertedGray: return ("Grays", 4)
        case .tint:
            let n = display.tint.name.lowercased()
            if n.contains("blue")    { return ("Blue", 3) }
            if n.contains("green") || n.contains("lime") { return ("Green", 2) }
            if n.contains("magenta") || n.contains("violet") || n.contains("rose") { return ("Magenta", 6) }
            if n.contains("cyan") || n.contains("teal") { return ("Cyan", 5) }
            if n.contains("orange") || n.contains("coral") { return ("Orange Hot", 1) }
            if n.contains("yellow") || n.contains("amber") { return ("Yellow", 7) }
            if n.contains("red")     { return ("Red", 1) }
            return ("Grays", 4)
        }
    }
}

@MainActor
enum FijiBridge {
    static let bundleIdentifiers = ["sc.fiji", "sc.fiji.fiji"]

    static func fijiURL() -> URL? {
        for bid in bundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) { return url }
        }
        let candidates = [
            "/Applications/Fiji.app",
            "/Applications/Fiji/Fiji.app",
            (NSHomeDirectory() as NSString).appendingPathComponent("Applications/Fiji.app"),
        ]
        return candidates.map { URL(fileURLWithPath: $0) }
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    static func fijiExecutable(in appURL: URL) -> URL? {
        let fm = FileManager.default
        let candidates = [
            appURL.appendingPathComponent("Contents/MacOS/ImageJ-macosx"),
            appURL.appendingPathComponent("Contents/MacOS/fiji-macos"),
            appURL.appendingPathComponent("Contents/MacOS/fiji-macos-arm64"),
            appURL.appendingPathComponent("Contents/MacOS/fiji-macos-x64"),
            Bundle(url: appURL)?.executableURL
        ].compactMap { $0 }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// Resolves a Fiji LUT menu command that is guaranteed to exist in `Fiji.app` so macros never abort with
    /// `Unrecognized command`. Built-in ImageJ LUTs pass directly; others are verified against `Fiji.app/luts/`.
    static func safeFijiLUTCommand(_ rawName: String, fijiAppURL: URL? = nil) -> String {
        let lower = rawName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let aliases: [String: String] = [
            "viridis": "mpl-viridis",
            "inferno": "mpl-inferno",
            "magma": "mpl-magma",
            "plasma": "mpl-plasma",
            "gray": "Grays",
            "grey": "Grays",
            "grays": "Grays",
            "greys": "Grays",
        ]
        let candidate = aliases[lower] ?? rawName
        let builtIns: Set<String> = [
            "Red", "Green", "Blue", "Grays", "Cyan", "Magenta", "Yellow",
            "Fire", "Ice", "Spectrum", "3-3-2 RGB", "HiLo",
        ]
        if builtIns.contains(candidate) { return candidate }
        if let app = fijiAppURL ?? fijiURL() {
            let lutFile = app.appendingPathComponent("luts/\(candidate).lut")
            if FileManager.default.fileExists(atPath: lutFile.path) {
                return candidate
            }
        }
        // Standard Fiji bundled LUTs safe even without checking disk (e.g. unit tests)
        let standardFijiLUTs: Set<String> = [
            "mpl-viridis", "mpl-inferno", "mpl-magma", "mpl-plasma",
            "Cyan Hot", "Magenta Hot", "Orange Hot", "Red Hot", "Yellow Hot",
            "Green Fire Blue", "glasbey_on_dark", "glasbey", "Thermal", "Rainbow RGB", "phase", "physics",
        ]
        if standardFijiLUTs.contains(candidate) { return candidate }
        return "Grays"
    }

    private static let bioFormatsExtensions: Set<String> = [
        "ims", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "btf", "tf8", "qptiff", "svs", "zarr",
    ]

    private nonisolated static let fijiIncompatibleExtensions: Set<String> = [
        "npy", "nrrd", "heic", "heif", "webp", "zarr",
    ]

    /// Expands plain folders into their image files and stages Fiji-incompatible formats
    /// (`.npy`, `.nrrd`, `.heic`, `.heif`, `.webp`, `.zarr`) into lossless temporary 16-bit TIFFs so Fiji opens them cleanly.
    nonisolated static func stageFijiIncompatibleFiles(_ urls: [URL], expandDirectories: Bool = true) -> [URL] {
        let fm = FileManager.default
        var expanded: [URL] = []
        for url in urls {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if exists && isDir.boolValue && !OMEZarrReader.isOMEZarrDirectory(url) && url.pathExtension.lowercased() != "zarr" {
                if expandDirectories {
                    expanded.append(contentsOf: ChannelLoader.listTIFFsInDirectory(of: url.appendingPathComponent("_")))
                } else {
                    expanded.append(url)
                }
            } else {
                expanded.append(url)
            }
        }
        guard !expanded.isEmpty else { return [] }
        let handoffDir = fm.temporaryDirectory.appendingPathComponent("FieldglassFijiHandoff", isDirectory: true)
        var stagedList: [URL] = []
        for url in expanded {
            let ext = url.pathExtension.lowercased()
            let needsStaging = fijiIncompatibleExtensions.contains(ext) || OMEZarrReader.isOMEZarrDirectory(url)
            guard needsStaging else {
                stagedList.append(url)
                continue
            }
            if let loaded = try? ChannelLoader.load(urls: [url]) {
                try? fm.createDirectory(at: handoffDir, withIntermediateDirectories: true)
                let base = url.deletingPathExtension().lastPathComponent
                let clean = (base.isEmpty ? "image" : base)
                    .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
                let tag = UUID().uuidString.prefix(8)
                let stagedURL = handoffDir.appendingPathComponent("\(clean.isEmpty ? "image" : clean)_\(tag)_16bit.tif")
                if (try? HeadlessExporter.writeRaw16BitTIFF(bundle: loaded, to: stagedURL, showRaw: false, preserveAllChannels: true)) != nil {
                    stagedList.append(stagedURL)
                    continue
                }
            }
            stagedList.append(url)
        }
        return stagedList
    }

    /// Escapes a string for ImageJ double-quoted macro literals (including `\r` and `\n` to prevent macro injection).
    static func escapeMacroString(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Strips line breaks from text placed inside single-line `//` macro comments.
    static func sanitizeMacroComment(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    struct BracketSafePathResult: Sendable {
        let url: URL
        let warning: String?
    }

    /// ImageJ's `[...]` macro option parser terminates at the first literal `]` character (backslash escaping
    /// does not work). When a path passed inside `[...]` contains `]`, stages a clean temporary symlink
    /// without `]` (preferring a parent-directory symlink when the filename itself is clean so output files
    /// and multi-file formats resolve directly in the real folder).
    static func stageBracketSafeURL(_ url: URL, mustExist: Bool = true) -> BracketSafePathResult {
        let std = url.standardizedFileURL
        guard std.path.contains("]") else {
            return BracketSafePathResult(url: std, warning: nil)
        }
        let fm = FileManager.default
        let linksRoot = fm.temporaryDirectory.appendingPathComponent("FieldglassFijiLinks", isDirectory: true)
        do {
            try fm.createDirectory(at: linksRoot, withIntermediateDirectories: true)
            pruneOldBracketSymlinks(in: linksRoot, olderThanSeconds: 24 * 3600)
            let tag = UUID().uuidString.prefix(8)
            let fileName = std.lastPathComponent
            if !fileName.contains("]") {
                let parentDir = std.deletingLastPathComponent()
                let dirLink = linksRoot.appendingPathComponent("dir_\(tag)", isDirectory: false)
                try fm.createSymbolicLink(at: dirLink, withDestinationURL: parentDir)
                let mapped = dirLink.appendingPathComponent(fileName)
                if !mapped.path.contains("]") {
                    return BracketSafePathResult(url: mapped, warning: nil)
                }
            }
            if !mustExist && !fm.fileExists(atPath: std.path) {
                return BracketSafePathResult(
                    url: std,
                    warning: "Filename “\(fileName)” contains ']', which ImageJ bracket parameters cannot parse safely. Rename without ']'."
                )
            }
            let ext = std.pathExtension
            let rawStem = ext.isEmpty ? fileName : String(fileName.dropLast(ext.count + 1))
            let cleanStem = rawStem
                .replacingOccurrences(of: "]", with: "_")
                .replacingOccurrences(of: "[", with: "_")
            let cleanName = ext.isEmpty ? cleanStem : "\(cleanStem).\(ext)"
            let fileDir = linksRoot.appendingPathComponent("file_\(tag)", isDirectory: true)
            try fm.createDirectory(at: fileDir, withIntermediateDirectories: true)
            let fileLink = fileDir.appendingPathComponent(cleanName.isEmpty ? "file" : cleanName)
            try fm.createSymbolicLink(at: fileLink, withDestinationURL: std)
            if !fileLink.path.contains("]") {
                return BracketSafePathResult(url: fileLink, warning: nil)
            }
            return BracketSafePathResult(
                url: std,
                warning: "Could not stage a ']-free' temporary path for \(fileName); Fiji may fail to parse the bracket parameter."
            )
        } catch {
            return BracketSafePathResult(
                url: std,
                warning: "Could not stage temporary symlink for path containing ']' (\(std.lastPathComponent)): \(error.localizedDescription)"
            )
        }
    }

    private static func pruneOldBracketSymlinks(in root: URL, olderThanSeconds maxAge: TimeInterval) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-maxAge)
        for entry in entries {
            let vals = try? entry.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
            let stamp = vals?.contentModificationDate ?? vals?.creationDate ?? .distantPast
            if stamp < cutoff {
                try? fm.removeItem(at: entry)
            }
        }
    }

    /// Generates an ImageJ macro that opens TIFFs, OME-TIFFs, BigTIFFs, multi-file stacks, or Imaris `.ims`
    /// cleanly (using Bio-Formats windowless `series_1` for `.ims`/proprietary/BigTIFF) and restores Fieldglass B/W + LUTs + ROIs.
    static func buildMacro(for request: FijiOpenRequest, fijiAppURL: URL? = nil) -> String {
        func esc(_ path: String) -> String {
            escapeMacroString(path)
        }
        func bracketPath(_ url: URL) -> String {
            let safe = stageBracketSafeURL(url, mustExist: true).url
            return esc(safe.path).replacingOccurrences(of: "]", with: "\\]")
        }
        func needsBioFormats(_ url: URL) -> Bool {
            bioFormatsExtensions.contains(url.pathExtension.lowercased())
        }

        var lines: [String] = []
        lines.append("// Auto-generated by Fieldglass for \(sanitizeMacroComment(request.title))")

        if request.urls.count == 1 {
            let url = request.urls[0]
            if needsBioFormats(url) {
                lines.append("run(\"Bio-Formats Importer\", \"open=[\(bracketPath(url))] color_mode=Composite rois_import=[ROI manager] view=Hyperstack stack_order=XYCZT series_1\");")
            } else {
                lines.append("open(\"\(esc(url.path))\");")
            }
            appendDisplaySetup(&lines, request: request, fijiAppURL: fijiAppURL)
        } else if request.urls.count <= 7 && !request.channels.isEmpty && request.channels.count == request.urls.count {
            // Multiple separate single-channel TIFFs stacked in Fieldglass -> open & merge into a Composite stack!
            var mergeArgs: [String] = []
            var assigned: [(slot: Int, spec: FijiOpenRequest.ChannelSpec)] = []
            var usedSlots = Set<Int>()
            let fallbackSlots = [3, 2, 6, 5, 1, 7, 4]
            for (idx, url) in request.urls.enumerated() {
                if needsBioFormats(url) {
                    lines.append("run(\"Bio-Formats Importer\", \"open=[\(bracketPath(url))] color_mode=Grayscale view=Hyperstack stack_order=XYCZT series_1\");")
                } else {
                    lines.append("open(\"\(esc(url.path))\");")
                }
                lines.append("fg_t\(idx) = getTitle();")
                var slot = request.channels[idx].mergeSlot
                if usedSlots.contains(slot) {
                    slot = fallbackSlots.first { !usedSlots.contains($0) } ?? (idx + 1)
                }
                usedSlots.insert(slot)
                assigned.append((slot, request.channels[idx]))
                mergeArgs.append("c\(slot)=[\" + fg_t\(idx) + \"]")
            }
            let mergeExpr = "\"" + mergeArgs.joined(separator: " ") + " create\""
            lines.append("run(\"Merge Channels...\", \(mergeExpr));")
            // ImageJ Merge Channels orders output channels strictly by c1..c7 ascending!
            let mergedRequest = FijiOpenRequest(
                urls: request.urls,
                title: request.title,
                channels: assigned.sorted { $0.slot < $1.slot }.map(\.spec),
                physicalSizeXUm: request.physicalSizeXUm,
                currentZOneBased: request.currentZOneBased,
                isLabelMask: request.isLabelMask,
                roiSetURL: request.roiSetURL
            )
            appendDisplaySetup(&lines, request: mergedRequest, preserveMergedLUTs: false, fijiAppURL: fijiAppURL)
        } else {
            for url in request.urls {
                if needsBioFormats(url) {
                    lines.append("run(\"Bio-Formats Importer\", \"open=[\(bracketPath(url))] color_mode=Composite rois_import=[ROI manager] view=Hyperstack stack_order=XYCZT series_1\");")
                } else {
                    lines.append("open(\"\(esc(url.path))\");")
                }
            }
            appendROISetup(&lines, roiSetURL: request.roiSetURL)
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appendScaledMinAndMax(_ lines: inout [String], indent: String, black: UInt16, white: UInt16) {
        let rawB8 = min(255.0, max(0.0, Double(black) / 257.0))
        let rawW8 = min(255.0, max(0.0, Double(white) / 257.0))
        let b8: Double
        let w8: Double
        if rawW8 > rawB8 + 0.005 {
            b8 = rawB8
            w8 = rawW8
        } else if rawB8 >= 254.0 {
            b8 = 254.0
            w8 = 255.0
        } else {
            b8 = rawB8
            w8 = min(255.0, rawB8 + 1.0)
        }
        let b8Str = String(format: "%.2f", b8)
        let w8Str = String(format: "%.2f", w8)

        let rawBF = Double(black) / 65535.0
        let rawWF = Double(white) / 65535.0
        let bF: Double
        let wF: Double
        if rawWF > rawBF + 1e-6 {
            bF = rawBF
            wF = rawWF
        } else if rawBF >= 1.0 - 1e-4 {
            bF = 1.0 - 1e-4
            wF = 1.0
        } else {
            bF = rawBF
            wF = min(1.0, rawBF + 1e-4)
        }
        let bFStr = String(format: "%.6f", bF)
        let wFStr = String(format: "%.6f", wF)

        lines.append("\(indent)if (fg_bd == 8 || fg_bd == 24) {")
        lines.append("\(indent)    setMinAndMax(\(b8Str), \(w8Str));")
        lines.append("\(indent)} else if (fg_bd == 32) {")
        lines.append("\(indent)    getRawStatistics(fg_n, fg_m, fg_rmin, fg_rmax);")
        lines.append("\(indent)    if (fg_rmax > fg_rmin) {")
        lines.append("\(indent)        setMinAndMax(fg_rmin + \(bFStr) * (fg_rmax - fg_rmin), fg_rmin + \(wFStr) * (fg_rmax - fg_rmin));")
        lines.append("\(indent)    } else {")
        lines.append("\(indent)        resetMinAndMax();")
        lines.append("\(indent)    }")
        lines.append("\(indent)} else {")
        lines.append("\(indent)    setMinAndMax(\(black), \(white));")
        lines.append("\(indent)}")
    }

    private static func appendDisplaySetup(
        _ lines: inout [String],
        request: FijiOpenRequest,
        preserveMergedLUTs: Bool = false,
        fijiAppURL: URL? = nil
    ) {
        lines.append("fg_bd = bitDepth();")
        if request.isLabelMask {
            lines.append("if (fg_bd != 24) { run(\"glasbey_on_dark\"); }")
            lines.append("resetMinAndMax();")
            appendROISetup(&lines, roiSetURL: request.roiSetURL)
            return
        }
        if let um = request.physicalSizeXUm, um.isFinite, um > 0 {
            let formatted = String(format: "%.6f", um)
            lines.append("getVoxelSize(fg_vw, fg_vh, fg_vd, fg_unit);")
            lines.append("if (fg_vw == 1.0 && (fg_unit == \"pixel\" || fg_unit == \"pixels\" || fg_unit == \"\")) {")
            lines.append("    run(\"Properties...\", \"unit=um pixel_width=\(formatted) pixel_height=\(formatted)\");")
            lines.append("}")
        }
        if !request.channels.isEmpty {
            lines.append("getDimensions(fg_w, fg_h, fg_ch, fg_sl, fg_fr);")
            if request.channels.count > 1 {
                lines.append("if (fg_bd != 24 && fg_ch == 1 && fg_sl == \(request.channels.count) && fg_fr == 1) {")
                lines.append("    run(\"Stack to Hyperstack...\", \"order=xyczt(default) channels=\(request.channels.count) slices=1 frames=1 display=Composite\");")
                lines.append("    getDimensions(fg_w, fg_h, fg_ch, fg_sl, fg_fr);")
                lines.append("}")
            }
            lines.append("if (fg_ch > 1) {")
            let visibleIndices = request.channels.indices.filter { request.channels[$0].isVisible }
            let singleVisibleIndex: Int? = (visibleIndices.count == 1) ? visibleIndices[0] : nil
            for (i, ch) in request.channels.enumerated() {
                let c1 = i + 1
                let safeLUT = safeFijiLUTCommand(ch.lutName, fijiAppURL: fijiAppURL)
                lines.append("    if (\(c1) <= fg_ch) {")
                lines.append("        Stack.setChannel(\(c1));")
                if !preserveMergedLUTs || ch.invertLUT {
                    lines.append("        if (fg_bd != 24) {")
                    if !preserveMergedLUTs {
                        lines.append("            run(\"\(safeLUT)\");")
                    }
                    if ch.invertLUT {
                        lines.append("            run(\"Invert LUT\");")
                    }
                    lines.append("        }")
                }
                appendScaledMinAndMax(&lines, indent: "        ", black: ch.black, white: ch.white)
                lines.append("    }")
            }
            if let soloIdx = singleVisibleIndex {
                let solo = request.channels[soloIdx]
                let safeLUT = safeFijiLUTCommand(solo.lutName, fijiAppURL: fijiAppURL)
                let mode = (safeLUT == "Grays" && !solo.invertLUT) ? "grayscale" : "color"
                lines.append("    Stack.setDisplayMode(\"\(mode)\");")
                lines.append("    Stack.setChannel(\(soloIdx + 1));")
            } else {
                lines.append("    Stack.setDisplayMode(\"composite\");")
                if !visibleIndices.isEmpty && visibleIndices.count < request.channels.count {
                    let bits = request.channels.map { $0.isVisible ? "1" : "0" }.joined()
                    lines.append("    Stack.setActiveChannels(\"\(bits)\");")
                }
                let focusCh = (visibleIndices.first ?? 0) + 1
                lines.append("    Stack.setChannel(\(focusCh));")
            }
            lines.append("} else {")
            let first = request.channels[0]
            if !preserveMergedLUTs || first.invertLUT {
                lines.append("    if (fg_bd != 24) {")
                if !preserveMergedLUTs {
                    lines.append("        run(\"\(safeFijiLUTCommand(first.lutName, fijiAppURL: fijiAppURL))\");")
                }
                if first.invertLUT {
                    lines.append("        run(\"Invert LUT\");")
                }
                lines.append("    }")
            }
            appendScaledMinAndMax(&lines, indent: "    ", black: first.black, white: first.white)
            lines.append("}")
            if let z1 = request.currentZOneBased, z1 >= 1 {
                lines.append("if (fg_sl >= \(z1)) { Stack.setSlice(\(z1)); }")
            }
        }
        appendROISetup(&lines, roiSetURL: request.roiSetURL)
    }

    private static func appendROISetup(_ lines: inout [String], roiSetURL: URL?) {
        guard let roiURL = roiSetURL else { return }
        let escaped = escapeMacroString(roiURL.path)
        lines.append("roiManager(\"Reset\");")
        lines.append("roiManager(\"Open\", \"\(escaped)\");")
        lines.append("roiManager(\"Show All with labels\");")
    }

    /// Returns the currently running Fiji application, if any.
    static func runningFijiApp() -> NSRunningApplication? {
        for bid in bundleIdentifiers {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first {
                return app
            }
        }
        return NSWorkspace.shared.runningApplications.first { app in
            let name = app.localizedName?.lowercased() ?? ""
            let bundle = app.bundleURL?.lastPathComponent.lowercased() ?? ""
            return name == "fiji" || name == "imagej" || bundle == "fiji.app"
        }
    }

    struct LiveStubInfo: Sendable {
        let url: URL
        /// Exact `DISPLAY` value to pass so ImageJ2 `SingleInstance.getStubPath()` resolves to this exact stub file (`nil` = unset `DISPLAY`).
        let matchingDisplayEnv: String?
    }

    private static var lastColdLaunchAt: Date?

    static func recordColdLaunch() {
        lastColdLaunchAt = Date()
    }

    static func isWithinColdStartGrace(for existingFiji: NSRunningApplication?) -> Bool {
        if let coldAt = lastColdLaunchAt, Date().timeIntervalSince(coldAt) < 7.0 {
            return true
        }
        if let launchDate = existingFiji?.launchDate, Date().timeIntervalSince(launchDate) < 10.0 {
            return true
        }
        return false
    }

    /// Deletes stale `ImageJ-<user>*.stub` files left behind by previously quit/crashed Fiji processes.
    /// Critical because ImageJ2's `SingleInstance.sendArguments()` skips `startServer()` if a stale stub exists on disk!
    static func purgeStaleSingleInstanceStubs(port: Int = 7) {
        guard runningFijiApp() == nil else { return }
        let user = NSUserName()
        let prefix = "ImageJ-\(user)-"
        let suffix = "-\(port).stub"
        let exact = "ImageJ-\(user)-\(port).stub"
        let fm = FileManager.default
        for dir in Set([NSTemporaryDirectory(), "/tmp"]) {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items where name == exact || (name.hasPrefix(prefix) && name.hasSuffix(suffix)) {
                let p = (dir as NSString).appendingPathComponent(name)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p)
                try? fm.removeItem(atPath: p)
            }
        }
    }

    /// Locates the **live** ImageJ2 `SingleInstance` RMI stub belonging to `existingFiji` (ignoring stale stubs older
    /// than Fiji's launch time) and extracts the exact `DISPLAY` env string that matches `SingleInstance.getStubPath()`.
    static func findLiveSingleInstanceStub(for existingFiji: NSRunningApplication?, port: Int = 7) -> LiveStubInfo? {
        let user = NSUserName()
        let prefix = "ImageJ-\(user)-"
        let suffix = "-\(port).stub"
        let exact = "ImageJ-\(user)-\(port).stub"
        let fm = FileManager.default
        let launchCutoff = existingFiji?.launchDate?.addingTimeInterval(-10.0)

        var candidates: [(info: LiveStubInfo, mod: Date)] = []
        for dir in Set([NSTemporaryDirectory(), "/tmp"]) {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in items {
                let displaySeg: String?
                if name == exact {
                    displaySeg = nil
                } else if name.hasPrefix(prefix) && name.hasSuffix(suffix) {
                    let start = name.index(name.startIndex, offsetBy: prefix.count)
                    let end = name.index(name.endIndex, offsetBy: -suffix.count)
                    guard start <= end else { continue }
                    let seg = String(name[start..<end])
                    displaySeg = seg.isEmpty ? nil : seg
                } else {
                    continue
                }
                let url = URL(fileURLWithPath: dir).appendingPathComponent(name)
                let attrs = try? fm.attributesOfItem(atPath: url.path)
                let mod = (attrs?[.modificationDate] as? Date) ?? .distantPast
                if let cutoff = launchCutoff, mod < cutoff {
                    continue // Stale stub from an older dead Fiji process!
                }
                candidates.append((LiveStubInfo(url: url, matchingDisplayEnv: displaySeg), mod))
            }
        }
        return candidates.max(by: { $0.mod < $1.mod })?.info
    }

    static func hasSingleInstanceStub(port: Int = 7) -> Bool {
        findLiveSingleInstanceStub(for: runningFijiApp(), port: port) != nil
    }

    /// Opens files inside a **single Fiji instance** (NEVER spawning duplicate Fiji apps):
    /// 1. When NO Fiji is running: purges any stale `ImageJ-<user>*.stub` files first so the launched Fiji cleanly
    ///    binds its RMI `SingleInstance` server on startup.
    /// 2. When Fiji IS already running WITH a verified live `.stub`: forwards `-macro <ijm>` with `DISPLAY` matched
    ///    to that exact stub file so ImageJ2's RMI client routes straight into the running instance and exits immediately!
    /// 3. If Fiji just cold-launched (<6s ago) and its `.stub` is still initializing: waits briefly for the stub before
    ///    forwarding, preventing rapid clicks from spawning two Fiji processes.
    /// 4. If Fiji IS running WITHOUT a live stub (e.g. launched with `--allow-multiple` or pre-existing stale stub):
    ///    NEVER spawns a second `ImageJ-macosx` binary; opens via `NSWorkspace` (`createsNewApplicationInstance = false`)
    ///    which preserves all channel names, LUTs, and B/W display ranges natively via Fieldglass's `IJMetadata` TIFF!
    static func open(request: FijiOpenRequest, report: @escaping @MainActor (String, Bool) -> Void) {
        guard !request.urls.isEmpty else {
            report("Nothing to open in Fiji", true)
            return
        }
        guard let app = fijiURL() else {
            report("Fiji is not installed (looked for sc.fiji and /Applications/Fiji.app). Get it at fiji.sc", true)
            return
        }

        let existingFiji = runningFijiApp()

        // Fiji is already running! Check for its live RMI stub first.
        if let existingFiji, let liveStub = findLiveSingleInstanceStub(for: existingFiji, port: 7) {
            spawnFijiMacro(app: app, request: request, existingFiji: existingFiji, liveStub: liveStub, report: report)
            return
        }

        // Check cold-start grace BEFORE treating `existingFiji == nil` as a fresh cold launch so rapid
        // double-clicks during Fiji's initial JVM boot (before NSRunningApplication registers) never
        // purge stubs or spawn a duplicate Fiji process (matches FijiLiveBridge.swift).
        if isWithinColdStartGrace(for: existingFiji) {
            report("Waiting for Fiji startup to complete…", false)
            Task { @MainActor in
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(250))
                    let running = runningFijiApp()
                    if running == nil {
                        if isWithinColdStartGrace(for: nil) {
                            continue
                        }
                        purgeStaleSingleInstanceStubs(port: 7)
                        lastColdLaunchAt = Date()
                        spawnFijiMacro(app: app, request: request, existingFiji: nil, liveStub: nil, report: report)
                        return
                    }
                    if let stub = findLiveSingleInstanceStub(for: running, port: 7) {
                        spawnFijiMacro(app: app, request: request, existingFiji: running, liveStub: stub, report: report)
                        return
                    }
                }
                if let running = runningFijiApp() {
                    openViaWorkspaceSingleInstance(app: app, existingFiji: running, request: request, report: report)
                } else if !isWithinColdStartGrace(for: nil) {
                    purgeStaleSingleInstanceStubs(port: 7)
                    lastColdLaunchAt = Date()
                    spawnFijiMacro(app: app, request: request, existingFiji: nil, liveStub: nil, report: report)
                } else {
                    openViaWorkspaceSingleInstance(app: app, existingFiji: nil, request: request, report: report)
                }
            }
            return
        }

        if existingFiji == nil {
            // Clean up any leftover read-only stale stub before cold-starting Fiji so SingleInstance.startServer() succeeds!
            purgeStaleSingleInstanceStubs(port: 7)
            lastColdLaunchAt = Date()
            spawnFijiMacro(app: app, request: request, existingFiji: nil, liveStub: nil, report: report)
            return
        }

        // Running Fiji has no active SingleInstance RMI server -> NEVER spawn a second ImageJ-macosx process!
        openViaWorkspaceSingleInstance(app: app, existingFiji: existingFiji, request: request, report: report)
    }

    private static func spawnFijiMacro(
        app: URL,
        request: FijiOpenRequest,
        existingFiji: NSRunningApplication?,
        liveStub: LiveStubInfo?,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        guard let exe = fijiExecutable(in: app) else {
            openViaWorkspaceSingleInstance(app: app, existingFiji: existingFiji, request: request, report: report)
            return
        }
        var stagedURLs: [URL] = []
        var bracketWarnings: [String] = []
        for url in request.urls {
            if bioFormatsExtensions.contains(url.pathExtension.lowercased()), url.path.contains("]") {
                let staged = stageBracketSafeURL(url, mustExist: true)
                stagedURLs.append(staged.url)
                if let w = staged.warning { bracketWarnings.append(w) }
            } else {
                stagedURLs.append(url)
            }
        }
        if let firstWarning = bracketWarnings.first {
            report(firstWarning, true)
            return
        }
        let effectiveRequest = FijiOpenRequest(
            urls: stagedURLs,
            title: request.title,
            channels: request.channels,
            physicalSizeXUm: request.physicalSizeXUm,
            currentZOneBased: request.currentZOneBased,
            isLabelMask: request.isLabelMask,
            roiSetURL: request.roiSetURL
        )
        let macroText = buildMacro(for: effectiveRequest, fijiAppURL: app)
        let macroURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-fiji-\(UUID().uuidString.prefix(8)).ijm")
        do {
            try macroText.write(to: macroURL, atomically: true, encoding: .utf8)
        } catch {
            report("Could not write Fiji handoff macro: \(error.localizedDescription)", true)
            return
        }

        let proc = Process()
        proc.executableURL = exe
        var env = ProcessInfo.processInfo.environment
        if let liveStub {
            // Exact DISPLAY match guarantees SingleInstance.getStubPath() resolves to the running Fiji's stub file!
            if let disp = liveStub.matchingDisplayEnv {
                env["DISPLAY"] = disp
            } else {
                env.removeValue(forKey: "DISPLAY")
            }
        }
        proc.environment = env
        // --force-single-instance bypasses ImageJ1's default-off RMI preference so Fiji ALWAYS starts its
        // SingleInstance server on cold launch and routes subsequent macros into the ONE running instance!
        proc.arguments = ["--force-single-instance", "--no-splash", "-macro", macroURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let pid = proc.processIdentifier
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(existingFiji != nil ? 650 : 1200))
                if let target = existingFiji ?? runningFijiApp() ?? NSRunningApplication(processIdentifier: pid) {
                    target.activate()
                }
            }
            let kind = request.urls.count == 1
                ? request.urls[0].lastPathComponent
                : "\(request.urls.count) channels (Composite)"
            report(existingFiji != nil ? "Sent \(kind) to running Fiji" : "Launching Fiji with \(kind)…", false)
        } catch {
            openViaWorkspaceSingleInstance(app: app, existingFiji: existingFiji, request: request, report: report)
        }
    }

    private static func openViaWorkspaceSingleInstance(
        app: URL,
        existingFiji: NSRunningApplication?,
        request: FijiOpenRequest,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.createsNewApplicationInstance = false
        var urlsToOpen = request.urls
        if let roiURL = request.roiSetURL { urlsToOpen.append(roiURL) }
        Task { @MainActor in
            do {
                _ = try await NSWorkspace.shared.open(urlsToOpen, withApplicationAt: app, configuration: config)
                existingFiji?.activate()
                let kind = request.urls.count == 1
                    ? request.urls[0].lastPathComponent
                    : "\(request.urls.count) files"
                report("Opened \(kind) in existing Fiji", false)
            } catch {
                report("Fiji handoff failed: \(error.localizedDescription)", true)
            }
        }
    }

    /// Convenience overload for Finder selection / Services / URL scheme.
    static func open(_ urls: [URL], report: @escaping @MainActor (String, Bool) -> Void) {
        open(request: FijiOpenRequest(urls: urls), report: report)
    }
}
