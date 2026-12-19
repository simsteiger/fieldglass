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
        return ext == "tif" || ext == "tiff" || ext == "ims"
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
    }

    let urls: [URL]
    let title: String
    let channels: [ChannelSpec]
    let physicalSizeXUm: Double?
    let currentZOneBased: Int?
    let isLabelMask: Bool

    init(
        urls: [URL],
        title: String = "",
        channels: [ChannelSpec] = [],
        physicalSizeXUm: Double? = nil,
        currentZOneBased: Int? = nil,
        isLabelMask: Bool = false
    ) {
        // Always deduplicate file URLs preserving order (multi-channel OME-TIFF & .ims share one URL across channels).
        var seen = Set<String>()
        self.urls = urls.filter { $0.isFileURL && seen.insert($0.standardizedFileURL.path).inserted }
        self.title = title.isEmpty ? (self.urls.first?.lastPathComponent ?? "Image") : title
        self.channels = channels
        self.physicalSizeXUm = physicalSizeXUm
        self.currentZOneBased = currentZOneBased
        self.isLabelMask = isLabelMask
    }

    static func lutInfo(for display: ChannelDisplaySettings) -> (name: String, mergeSlot: Int) {
        switch display.lut {
        case .grayscale:    return ("Grays", 4)
        case .fire:         return ("Fire", 7)
        case .viridis:      return ("Viridis", 2)
        case .cyanHot:      return ("Cyan Hot", 5)
        case .invertedGray: return ("Grays", 4)
        case .tint:
            let n = display.tint.name.lowercased()
            if n.contains("blue")    { return ("Blue", 3) }
            if n.contains("green")   { return ("Green", 2) }
            if n.contains("magenta") { return ("Magenta", 6) }
            if n.contains("cyan")    { return ("Cyan", 5) }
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

    /// Generates an ImageJ macro that opens TIFFs, OME-TIFFs, multi-file stacks, or Imaris `.ims`
    /// cleanly (using Bio-Formats windowless `series_1` for `.ims`) and restores Fieldglass B/W + LUTs.
    static func buildMacro(for request: FijiOpenRequest) -> String {
        func esc(_ path: String) -> String {
            path.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        func escBF(_ path: String) -> String {
            path.replacingOccurrences(of: "]", with: "\\]")
        }

        var lines: [String] = []
        lines.append("// Auto-generated by Fieldglass for \(request.title)")

        if request.urls.count == 1 {
            let url = request.urls[0]
            let ext = url.pathExtension.lowercased()
            if ext == "ims" {
                lines.append("run(\"Bio-Formats Importer\", \"open=[\(escBF(url.path))] color_mode=Composite rois_import=[ROI manager] view=Hyperstack stack_order=XYCZT series_1\");")
            } else {
                lines.append("open(\"\(esc(url.path))\");")
            }
            appendDisplaySetup(&lines, request: request)
        } else if request.urls.count <= 7 && !request.channels.isEmpty && request.channels.count == request.urls.count {
            // Multiple separate single-channel TIFFs stacked in Fieldglass -> open & merge into a Composite stack!
            var mergeArgs: [String] = []
            var usedSlots = Set<Int>()
            let fallbackSlots = [3, 2, 6, 5, 1, 7, 4]
            for (idx, url) in request.urls.enumerated() {
                let ext = url.pathExtension.lowercased()
                if ext == "ims" {
                    lines.append("run(\"Bio-Formats Importer\", \"open=[\(escBF(url.path))] color_mode=Grayscale view=Hyperstack stack_order=XYCZT series_1\");")
                } else {
                    lines.append("open(\"\(esc(url.path))\");")
                }
                lines.append("fg_t\(idx) = getTitle();")
                var slot = request.channels[idx].mergeSlot
                if usedSlots.contains(slot) {
                    slot = fallbackSlots.first { !usedSlots.contains($0) } ?? (idx + 1)
                }
                usedSlots.insert(slot)
                mergeArgs.append("c\(slot)=[\" + fg_t\(idx) + \"]")
            }
            let mergeExpr = "\"" + mergeArgs.joined(separator: " ") + " create\""
            lines.append("run(\"Merge Channels...\", \(mergeExpr));")
            appendDisplaySetup(&lines, request: request, preserveMergedLUTs: true)
        } else {
            for url in request.urls {
                if url.pathExtension.lowercased() == "ims" {
                    lines.append("run(\"Bio-Formats Importer\", \"open=[\(escBF(url.path))] color_mode=Composite rois_import=[ROI manager] view=Hyperstack stack_order=XYCZT series_1\");")
                } else {
                    lines.append("open(\"\(esc(url.path))\");")
                }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private static func appendDisplaySetup(_ lines: inout [String], request: FijiOpenRequest, preserveMergedLUTs: Bool = false) {
        if request.isLabelMask {
            lines.append("run(\"glasbey_on_dark\");")
            lines.append("resetMinAndMax();")
            return
        }
        if let um = request.physicalSizeXUm, um.isFinite, um > 0 {
            let formatted = String(format: "%.6f", um)
            lines.append("getVoxelSize(fg_vw, fg_vh, fg_vd, fg_unit);")
            lines.append("if (fg_vw == 1.0 && (fg_unit == \"pixel\" || fg_unit == \"pixels\" || fg_unit == \"\")) {")
            lines.append("    run(\"Properties...\", \"unit=um pixel_width=\(formatted) pixel_height=\(formatted)\");")
            lines.append("}")
        }
        guard !request.channels.isEmpty else { return }
        lines.append("getDimensions(fg_w, fg_h, fg_ch, fg_sl, fg_fr);")
        lines.append("if (fg_ch > 1) {")
        lines.append("    Stack.setDisplayMode(\"composite\");")
        for (i, ch) in request.channels.enumerated() {
            let c1 = i + 1
            lines.append("    if (\(c1) <= fg_ch) {")
            lines.append("        Stack.setChannel(\(c1));")
            if !preserveMergedLUTs {
                lines.append("        run(\"\(ch.lutName)\");")
            }
            lines.append("        setMinAndMax(\(ch.black), \(ch.white));")
            lines.append("    }")
        }
        lines.append("} else {")
        let first = request.channels[0]
        if !preserveMergedLUTs {
            lines.append("    run(\"\(first.lutName)\");")
        }
        lines.append("    setMinAndMax(\(first.black), \(first.white));")
        lines.append("}")
        if let z1 = request.currentZOneBased, z1 >= 1 {
            lines.append("if (fg_sl >= \(z1)) { Stack.setSlice(\(z1)); }")
        }
    }

    /// Opens files in Fiji via an explicit ImageJ macro invocation so macOS never drops `odoc` AppleEvents
    /// during Fiji's JVM startup, `.ims` opens windowlessly via Bio-Formats `series_1`, and separate
    /// channels merge cleanly into a calibrated Composite stack with Fieldglass's exact B/W windows.
    static func open(request: FijiOpenRequest, report: @escaping @MainActor (String, Bool) -> Void) {
        guard !request.urls.isEmpty else {
            report("Nothing to open in Fiji", true)
            return
        }
        guard let app = fijiURL() else {
            report("Fiji is not installed (looked for sc.fiji and /Applications/Fiji.app). Get it at fiji.sc", true)
            return
        }

        if let exe = fijiExecutable(in: app) {
            let macroText = buildMacro(for: request)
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
            proc.arguments = ["--no-splash", "-macro", macroURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let pid = proc.processIdentifier
                // Activate the launched Fiji window cleanly once it attaches to WindowServer.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(900))
                    if let running = NSRunningApplication(processIdentifier: pid) {
                        running.activate()
                    }
                }
                let kind = request.urls.count == 1
                    ? request.urls[0].lastPathComponent
                    : "\(request.urls.count) channels (Composite)"
                report("Opening \(kind) in Fiji…", false)
                return
            } catch {
                // Fall through to NSWorkspace fallback below
            }
        }

        // Fallback if executable could not be launched directly
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        Task { @MainActor in
            do {
                _ = try await NSWorkspace.shared.open(request.urls, withApplicationAt: app, configuration: config)
                report("Sent \(request.urls.count) file\(request.urls.count == 1 ? "" : "s") to Fiji", false)
            } catch {
                report("Fiji launch failed: \(error.localizedDescription)", true)
            }
        }
    }

    /// Convenience overload for Finder selection / Services / URL scheme.
    static func open(_ urls: [URL], report: @escaping @MainActor (String, Bool) -> Void) {
        open(request: FijiOpenRequest(urls: urls), report: report)
    }
}
