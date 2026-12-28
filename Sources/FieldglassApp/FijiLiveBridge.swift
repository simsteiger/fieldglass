import AppKit
import Foundation
import FieldglassCore

// MARK: - Fiji Live Companion Bridge (Round-Trip Watcher, AutoRun Installer & BigWarp Launcher)

enum ROIDrawTool: String, CaseIterable, Identifiable, Sendable {
    case none = "Off"
    case rectangle = "Rect"
    case oval = "Oval"
    case polygon = "Polygon"
    case line = "Line"
    case multiPoint = "Points"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .none: return "cursorarrow"
        case .rectangle: return "rectangle.dashed"
        case .oval: return "oval"
        case .polygon: return "pentagon"
        case .line: return "line.diagonal"
        case .multiPoint: return "smallcircle.filled.circle"
        }
    }
}

struct FijiRoundTripNotice: Identifiable, Equatable, Sendable {
    enum Kind: Sendable, Equatable {
        case imageEdited
        case bigWarpLandmarksUpdated
        case bUnwarpJTransformUpdated
        case roiSetUpdated
    }
    let id = UUID()
    let kind: Kind
    let fileURL: URL
    let label: String
    let detectedAt: Date
}

/// Watches one or more target files (via directory-level `DispatchSourceFileSystemObject`, so atomic renames
/// by Fiji/ImageJ are caught reliably!) and notifies `@MainActor` whenever a watched file's modification time
/// or byte size changes after handoff.
@MainActor
final class FijiRoundTripWatcher {
    private struct Target {
        let url: URL
        let kind: FijiRoundTripNotice.Kind
        var label: String
        var lastMod: Date?
        var lastSize: Int64?
    }

    private struct DirectorySuffixTarget {
        let dirURL: URL
        let suffixes: [String]
        let kind: FijiRoundTripNotice.Kind
        var label: String
        /// Snapshot of known matching files (`standardizedPath -> (modDate, size)`) so only fresh or updated saves fire.
        var knownFiles: [String: (mod: Date?, size: Int64)]
    }

    private var targets: [Target] = []
    private var directoryTargets: [DirectorySuffixTarget] = []
    private var sources: [DispatchSourceFileSystemObject] = []
    private var fds: [Int32] = []
    private var watchedDirPaths: Set<String> = []
    private var stabilityCheckTask: Task<Void, Never>?
    private let onUpdate: @MainActor (FijiRoundTripNotice) -> Void

    init(onUpdate: @escaping @MainActor (FijiRoundTripNotice) -> Void) {
        self.onUpdate = onUpdate
    }

    deinit {
        stabilityCheckTask?.cancel()
        for src in sources { src.cancel() }
    }

    func stop() {
        stabilityCheckTask?.cancel()
        stabilityCheckTask = nil
        for src in sources { src.cancel() }
        sources.removeAll()
        fds.removeAll()
        watchedDirPaths.removeAll()
        targets.removeAll()
        directoryTargets.removeAll()
    }

    func watch(url: URL, kind: FijiRoundTripNotice.Kind, label: String) {
        let std = url.standardizedFileURL
        let attrs = try? FileManager.default.attributesOfItem(atPath: std.path)
        let mod = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.int64Value
        if let idx = targets.firstIndex(where: { $0.url == std && $0.kind == kind }) {
            // Refresh baseline mtime/size on every re-send to Fiji so editing & re-saving after
            // a second send reliably triggers a round-trip reload notice.
            targets[idx].label = label
            targets[idx].lastMod = mod
            targets[idx].lastSize = size
            ensureWatchingDirectory(std.deletingLastPathComponent())
            return
        }
        targets.append(Target(url: std, kind: kind, label: label, lastMod: mod, lastSize: size))
        ensureWatchingDirectory(std.deletingLastPathComponent())
    }

    /// Watches `dirURL` for any newly written or updated file whose lowercased name ends with one of `suffixes`
    /// (e.g. `["_direct_transf.txt", "_inverse_transf.txt", "_transf.txt"]` emitted by Fiji `bUnwarpJ`).
    func watchDirectory(
        _ dirURL: URL,
        matchingSuffixes suffixes: [String],
        kind: FijiRoundTripNotice.Kind,
        label: String
    ) {
        let stdDir = dirURL.standardizedFileURL
        try? FileManager.default.createDirectory(at: stdDir, withIntermediateDirectories: true)
        let lowerSuffixes = suffixes.map { $0.lowercased() }
        let snapshot = Self.scanMatchingFiles(in: stdDir, lowerSuffixes: lowerSuffixes)
        if let idx = directoryTargets.firstIndex(where: { $0.dirURL == stdDir && $0.kind == kind }) {
            directoryTargets[idx].label = label
            directoryTargets[idx].knownFiles = snapshot
            ensureWatchingDirectory(stdDir)
            return
        }
        directoryTargets.append(DirectorySuffixTarget(
            dirURL: stdDir,
            suffixes: lowerSuffixes,
            kind: kind,
            label: label,
            knownFiles: snapshot
        ))
        ensureWatchingDirectory(stdDir)
    }

    private static func scanMatchingFiles(
        in dirURL: URL,
        lowerSuffixes: [String]
    ) -> [String: (mod: Date?, size: Int64)] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }
        var map: [String: (mod: Date?, size: Int64)] = [:]
        for item in items {
            let name = item.lastPathComponent.lowercased()
            guard lowerSuffixes.contains(where: { name.hasSuffix($0) }) else { continue }
            guard let attrs = try? fm.attributesOfItem(atPath: item.path) else { continue }
            let mod = attrs[.modificationDate] as? Date
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            map[item.standardizedFileURL.path] = (mod: mod, size: size)
        }
        return map
    }

    private func ensureWatchingDirectory(_ dir: URL) {
        let stdPath = dir.standardizedFileURL.path
        guard !watchedDirPaths.contains(stdPath) else { return }
        let fd = open(stdPath, O_EVTONLY)
        guard fd >= 0 else { return }
        watchedDirPaths.insert(stdPath)
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .attrib, .extend],
            queue: DispatchQueue.global(qos: .utility)
        )
        src.setEventHandler { [weak self] in
            Task { @MainActor in
                self?.scheduleStabilityCheck()
            }
        }
        src.setCancelHandler {
            close(fd)
        }
        fds.append(fd)
        sources.append(src)
        src.resume()
    }

    /// Requires 2 consecutive matching `(fileSize, modDate)` checks 250 ms apart before firing callbacks
    /// so Fiji finishes flushing large TIFFs, `bigwarp_landmarks.csv`, and `*_direct_transf.txt` writes completely.
    private func scheduleStabilityCheck() {
        stabilityCheckTask?.cancel()
        stabilityCheckTask = Task { @MainActor [weak self] in
            var previous: [Int: (size: Int64, mod: Date?)] = [:]
            var previousDirFiles: [String: (size: Int64, mod: Date?)] = [:]
            for _ in 0..<24 {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                let fm = FileManager.default
                var pendingUnstable = false
                for i in self.targets.indices {
                    let t = self.targets[i]
                    guard fm.fileExists(atPath: t.url.path),
                          let attrs = try? fm.attributesOfItem(atPath: t.url.path) else {
                        previous.removeValue(forKey: i)
                        continue
                    }
                    let mod = attrs[.modificationDate] as? Date
                    let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                    let changed = size > 0 && ((mod != t.lastMod) || (size != t.lastSize))
                    guard changed else {
                        previous.removeValue(forKey: i)
                        continue
                    }
                    if let prev = previous[i], prev.size == size, prev.mod == mod {
                        self.targets[i].lastMod = mod
                        self.targets[i].lastSize = size
                        previous.removeValue(forKey: i)
                        self.onUpdate(FijiRoundTripNotice(
                            kind: t.kind,
                            fileURL: t.url,
                            label: t.label,
                            detectedAt: Date()
                        ))
                    } else {
                        previous[i] = (size: size, mod: mod)
                        pendingUnstable = true
                    }
                }

                for dIdx in self.directoryTargets.indices {
                    let dt = self.directoryTargets[dIdx]
                    let scanned = Self.scanMatchingFiles(in: dt.dirURL, lowerSuffixes: dt.suffixes)
                    for (path, info) in scanned {
                        let known = dt.knownFiles[path]
                        let changed = info.size > 0 && (known == nil || known?.mod != info.mod || known?.size != info.size)
                        guard changed else {
                            previousDirFiles.removeValue(forKey: path)
                            continue
                        }
                        if let prev = previousDirFiles[path], prev.size == info.size, prev.mod == info.mod {
                            self.directoryTargets[dIdx].knownFiles[path] = info
                            previousDirFiles.removeValue(forKey: path)
                            let fileURL = URL(fileURLWithPath: path)
                            self.onUpdate(FijiRoundTripNotice(
                                kind: dt.kind,
                                fileURL: fileURL,
                                label: fileURL.lastPathComponent,
                                detectedAt: Date()
                            ))
                        } else {
                            previousDirFiles[path] = (size: info.size, mod: info.mod)
                            pendingUnstable = true
                        }
                    }
                }

                if !pendingUnstable {
                    self.stabilityCheckTask = nil
                    return
                }
            }
            self?.stabilityCheckTask = nil
        }
    }
}

/// Opt-in installer for Fiji companion macros (resolves `/Applications/Fiji.app`, `/Applications/Fiji/Fiji.app`, or `~/Applications/Fiji.app`):
/// 1. `<Fiji.app>/macros/AutoRun/Fieldglass_Bridge.ijm` (configures clean handoff menu & status)
/// 2. `<Fiji.app>/plugins/Fieldglass/Send_to_Fieldglass.ijm` (1-click Plugins → Fieldglass → Send to Fieldglass)
enum FijiAutoRunInstaller {
    static let autoRunFileName = "Fieldglass_Bridge.ijm"
    static let sendPluginFileName = "Send_to_Fieldglass.ijm"
    static let standardInstallLocationsDescription = "/Applications/Fiji.app, /Applications/Fiji/Fiji.app, or ~/Applications/Fiji.app"

    @MainActor
    static func resolvedFijiAppURL() -> URL? {
        if let url = FijiBridge.fijiURL() { return url }
        let fm = FileManager.default
        return BioFormatsImportCache.fijiAppCandidateURLs().first { fm.fileExists(atPath: $0.path) }
    }

    @MainActor
    static func autoRunURL() -> URL? {
        resolvedFijiAppURL()?.appendingPathComponent("macros/AutoRun/\(autoRunFileName)")
    }

    @MainActor
    static func pluginURL() -> URL? {
        resolvedFijiAppURL()?.appendingPathComponent("plugins/Fieldglass/\(sendPluginFileName)")
    }

    @MainActor
    static func isInstalled() -> Bool {
        guard let p = pluginURL() else { return false }
        return FileManager.default.fileExists(atPath: p.path)
    }

    /// Thread-safe off-main-thread check scanning standard Fiji install paths without touching AppKit.
    nonisolated static func isInstalledOffMain() -> Bool {
        let fm = FileManager.default
        guard let app = BioFormatsImportCache.fijiAppCandidateURLs().first(where: { fm.fileExists(atPath: $0.path) }) else {
            return false
        }
        return fm.fileExists(atPath: app.appendingPathComponent("plugins/Fieldglass/\(sendPluginFileName)").path)
    }

    /// Silent no-op marker kept empty so Fiji never pops open the Log window on startup.
    static let autoRunScript = """
    // Fieldglass Companion Bridge (silent; menu action lives in Plugins > Fieldglass > Send to Fieldglass)
    """

    static let sendToFieldglassScript = """
    // Fieldglass Companion Plugin: exports a duplicate of the active Fiji image (+ ROI Manager) to Fieldglass
    // without renaming or modifying the original Fiji window's save path.
    if (nImages == 0) {
        exit("No image open in Fiji to send to Fieldglass.");
    }
    home = getDirectory("home");
    File.makeDirectory(home + "Library/Caches/Fieldglass/");
    outDir = home + "Library/Caches/Fieldglass/FijiReturn/";
    File.makeDirectory(outDir);
    origID = getImageID();
    title = getTitle();
    clean = replace(title, "[^A-Za-z0-9._-]", "_");
    if (!endsWith(toLowerCase(clean), ".tif") && !endsWith(toLowerCase(clean), ".tiff")) {
        clean = clean + ".tif";
    }
    outTif = outDir + clean;
    setBatchMode(true);
    run("Duplicate...", "title=FG_Export_Tmp duplicate");
    saveAs("Tiff", outTif);
    close();
    selectImage(origID);
    setBatchMode(false);
    if (roiManager("count") > 0) {
        outRoi = outDir + replace(clean, "(?i)\\\\.tiff?$", "_RoiSet.zip");
        if (outRoi == outTif) outRoi = outTif + "_RoiSet.zip";
        roiManager("Save", outRoi);
        exec("open", "-a", "Fieldglass", outTif, outRoi);
    } else {
        exec("open", "-a", "Fieldglass", outTif);
    }
    showStatus("Sent " + clean + " to Fieldglass");
    """

    @MainActor
    static func install() throws -> String {
        guard let plugURL = pluginURL() else {
            throw FieldglassError.exportFailed("Fiji.app was not found in \(standardInstallLocationsDescription).")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: plugURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try sendToFieldglassScript.write(to: plugURL, atomically: true, encoding: .utf8)
        // Remove any legacy noisy AutoRun script so Fiji never pops open a Log window on startup.
        if let a = autoRunURL(), fm.fileExists(atPath: a.path) {
            try? fm.removeItem(at: a)
        }
        return "Installed Fieldglass Bridge in Fiji (restart Fiji once to see Plugins › Fieldglass › Send to Fieldglass)"
    }

    @MainActor
    static func uninstall() throws -> String {
        let fm = FileManager.default
        if let a = autoRunURL(), fm.fileExists(atPath: a.path) { try fm.removeItem(at: a) }
        if let p = pluginURL(), fm.fileExists(atPath: p.path) { try fm.removeItem(at: p) }
        return "Removed Fieldglass Bridge macros from Fiji"
    }
}

/// Shared SingleInstance macro handoff helper with cold-start RMI stub waiting so rapid launches
/// across BigWarp, bUnwarpJ, and RS-FISH never fail during Fiji JVM warm-up or spawn duplicate Fiji apps.
@MainActor
private enum FijiMacroHandoff {
    static func launchMacro(
        exe: URL,
        macroURL: URL,
        noStubError: String,
        successMessage: String,
        failurePrefix: String,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        func spawn(existing: NSRunningApplication?, liveStub: FijiBridge.LiveStubInfo?) {
            let proc = Process()
            proc.executableURL = exe
            var env = ProcessInfo.processInfo.environment
            if let liveStub {
                if let disp = liveStub.matchingDisplayEnv {
                    env["DISPLAY"] = disp
                } else {
                    env.removeValue(forKey: "DISPLAY")
                }
            }
            proc.environment = env
            proc.arguments = ["--force-single-instance", "--no-splash", "-macro", macroURL.path]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                if existing == nil {
                    FijiBridge.recordColdLaunch()
                }
                let pid = proc.processIdentifier
                let existingAfter = existing ?? FijiBridge.runningFijiApp()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(existing != nil ? 700 : 1200))
                    (existingAfter ?? FijiBridge.runningFijiApp() ?? NSRunningApplication(processIdentifier: pid))?.activate()
                }
                report(successMessage, false)
            } catch {
                report("\(failurePrefix): \(error.localizedDescription)", true)
            }
        }

        let existing = FijiBridge.runningFijiApp()
        if let existing, let liveStub = FijiBridge.findLiveSingleInstanceStub(for: existing, port: 7) {
            spawn(existing: existing, liveStub: liveStub)
            return
        }
        // Check cold-start grace BEFORE treating `existing == nil` as a fresh cold launch so a second
        // click during Fiji's initial JVM boot (before NSRunningApplication registers) never purges
        // stubs or spawns a duplicate Fiji process.
        if FijiBridge.isWithinColdStartGrace(for: existing) {
            report("Waiting for Fiji startup to complete…", false)
            Task { @MainActor in
                for _ in 0..<30 {
                    try? await Task.sleep(for: .milliseconds(250))
                    let running = FijiBridge.runningFijiApp()
                    if running == nil {
                        if FijiBridge.isWithinColdStartGrace(for: nil) {
                            continue
                        }
                        FijiBridge.purgeStaleSingleInstanceStubs(port: 7)
                        spawn(existing: nil, liveStub: nil)
                        return
                    }
                    if let stub = FijiBridge.findLiveSingleInstanceStub(for: running, port: 7) {
                        spawn(existing: running, liveStub: stub)
                        return
                    }
                }
                if FijiBridge.runningFijiApp() == nil && !FijiBridge.isWithinColdStartGrace(for: nil) {
                    FijiBridge.purgeStaleSingleInstanceStubs(port: 7)
                    spawn(existing: nil, liveStub: nil)
                    return
                }
                report(noStubError, true)
            }
            return
        }
        if existing == nil {
            FijiBridge.purgeStaleSingleInstanceStubs(port: 7)
            spawn(existing: nil, liveStub: nil)
            return
        }
        report(noStubError, true)
    }
}

/// Launches Fiji's BigWarp plugin with the active Primary (fixed) and Partner (moving) images plus
/// Fieldglass's current `bigwarp_landmarks.csv` so TPS/affine refinement round-trips cleanly.
@MainActor
enum FijiBigWarpLauncher {
    private static let bioFormatsExtensions: Set<String> = [
        "ims", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "btf", "tf8", "qptiff", "svs", "zarr",
    ]

    static func buildBigWarpMacro(fixedURL: URL, movingURL: URL, landmarksCSV: URL) -> String {
        func esc(_ p: String) -> String {
            FijiBridge.escapeMacroString(p)
        }
        func bracketPath(_ url: URL, mustExist: Bool) -> String {
            let safe = FijiBridge.stageBracketSafeURL(url, mustExist: mustExist).url
            return esc(safe.path).replacingOccurrences(of: "]", with: "\\]")
        }
        func openCmd(for url: URL) -> String {
            if bioFormatsExtensions.contains(url.pathExtension.lowercased()) {
                return "run(\"Bio-Formats Importer\", \"open=[\(bracketPath(url, mustExist: true))] color_mode=Composite view=Hyperstack stack_order=XYCZT series_1\");"
            }
            return "open(\"\(esc(url.path))\");"
        }
        return """
        // Auto-generated by Fieldglass for live BigWarp landmark refinement
        \(openCmd(for: fixedURL))
        fg_fixed = getTitle();
        \(openCmd(for: movingURL))
        fg_moving = getTitle();
        run("Big Warp", "moving_image=[" + fg_moving + "] target_image=[" + fg_fixed + "] landmarks=[\(bracketPath(landmarksCSV, mustExist: false))] apply");
        showStatus("Fieldglass BigWarp ready — save landmarks to \(esc(landmarksCSV.lastPathComponent)) to sync back");
        """
    }

    static func isBigWarpInstalled(in fijiAppURL: URL? = nil) -> Bool {
        guard let app = fijiAppURL ?? FijiBridge.fijiURL() else { return false }
        let fm = FileManager.default
        for subdir in ["jars", "plugins"] {
            let dir = app.appendingPathComponent(subdir)
            if let items = try? fm.contentsOfDirectory(atPath: dir.path),
               items.contains(where: { $0.localizedCaseInsensitiveContains("bigwarp") }) {
                return true
            }
        }
        return false
    }

    static func launch(
        fixedURL: URL,
        movingURL: URL,
        landmarksCSV: URL,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        guard let app = FijiAutoRunInstaller.resolvedFijiAppURL(), let exe = FijiBridge.fijiExecutable(in: app) else {
            report("Fiji.app was not found in \(FijiAutoRunInstaller.standardInstallLocationsDescription)", true)
            return
        }
        guard isBigWarpInstalled(in: app) else {
            report("BigWarp plugin is not installed in \(app.lastPathComponent). In Fiji open Help › Update… › Manage Update Sites and enable “BigDataViewer” (or refine landmarks directly inside Fieldglass's Spatial Workbench).", true)
            return
        }
        var effectiveFixed = fixedURL
        if bioFormatsExtensions.contains(fixedURL.pathExtension.lowercased()), fixedURL.path.contains("]") {
            let staged = FijiBridge.stageBracketSafeURL(fixedURL, mustExist: true)
            if let warning = staged.warning {
                report(warning, true)
                return
            }
            effectiveFixed = staged.url
        }
        var effectiveMoving = movingURL
        if bioFormatsExtensions.contains(movingURL.pathExtension.lowercased()), movingURL.path.contains("]") {
            let staged = FijiBridge.stageBracketSafeURL(movingURL, mustExist: true)
            if let warning = staged.warning {
                report(warning, true)
                return
            }
            effectiveMoving = staged.url
        }
        var effectiveLandmarks = landmarksCSV
        if landmarksCSV.path.contains("]") {
            let staged = FijiBridge.stageBracketSafeURL(landmarksCSV, mustExist: false)
            if let warning = staged.warning {
                report(warning, true)
                return
            }
            effectiveLandmarks = staged.url
        }
        let macro = buildBigWarpMacro(fixedURL: effectiveFixed, movingURL: effectiveMoving, landmarksCSV: effectiveLandmarks)
        let macroURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-bigwarp-\(UUID().uuidString.prefix(8)).ijm")
        do {
            try macro.write(to: macroURL, atomically: true, encoding: .utf8)
        } catch {
            report("Could not write BigWarp macro: \(error.localizedDescription)", true)
            return
        }
        FijiMacroHandoff.launchMacro(
            exe: exe,
            macroURL: macroURL,
            noStubError: "Fiji is running without a live SingleInstance RMI stub — restart Fiji once or open BigWarp directly from Plugins › BigDataViewer › Big Warp",
            successMessage: "Launched Fiji BigWarp — save landmarks to sync live into Fieldglass",
            failurePrefix: "BigWarp launch failed",
            report: report
        )
    }
}

/// Launches Fiji's `bUnwarpJ` elastic B-spline registration plugin with the active Primary (fixed) and Partner (moving)
/// images, sets the default save directory to `outputDir`, and arms live round-trip watching for `*_direct_transf.txt`.
@MainActor
enum FijiBUnwarpJLauncher {
    private static let bioFormatsExtensions: Set<String> = [
        "ims", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "btf", "tf8", "qptiff", "svs", "zarr",
    ]

    static func buildBUnwarpJMacro(fixedURL: URL, movingURL: URL, outputDir: URL) -> String {
        func esc(_ p: String) -> String {
            FijiBridge.escapeMacroString(p)
        }
        func bracketPath(_ url: URL) -> String {
            let safe = FijiBridge.stageBracketSafeURL(url, mustExist: true).url
            return esc(safe.path).replacingOccurrences(of: "]", with: "\\]")
        }
        func openCmd(for url: URL) -> String {
            if bioFormatsExtensions.contains(url.pathExtension.lowercased()) {
                return "run(\"Bio-Formats Importer\", \"open=[\(bracketPath(url))] color_mode=Composite view=Hyperstack stack_order=XYCZT series_1\");"
            }
            return "open(\"\(esc(url.path))\");"
        }
        let dirPath = outputDir.path.hasSuffix("/") ? outputDir.path : (outputDir.path + "/")
        return """
        // Auto-generated by Fieldglass for Fiji bUnwarpJ elastic B-spline registration
        call("ij.io.OpenDialog.setDefaultDirectory", "\(esc(dirPath))");
        \(openCmd(for: fixedURL))
        \(openCmd(for: movingURL))
        run("bUnwarpJ");
        showStatus("Fieldglass bUnwarpJ ready — enable Save Transformations and save *_direct_transf.txt into \(esc(outputDir.lastPathComponent))");
        """
    }

    static func isBUnwarpJInstalled(in fijiAppURL: URL? = nil) -> Bool {
        guard let app = fijiAppURL ?? FijiBridge.fijiURL() else { return false }
        let fm = FileManager.default
        for subdir in ["jars", "plugins"] {
            let dir = app.appendingPathComponent(subdir)
            if let items = try? fm.contentsOfDirectory(atPath: dir.path),
               items.contains(where: { $0.localizedCaseInsensitiveContains("bunwarpj") }) {
                return true
            }
        }
        return false
    }

    static func launch(
        fixedURL: URL,
        movingURL: URL,
        outputDir: URL,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        guard let app = FijiAutoRunInstaller.resolvedFijiAppURL(), let exe = FijiBridge.fijiExecutable(in: app) else {
            report("Fiji.app was not found in \(FijiAutoRunInstaller.standardInstallLocationsDescription)", true)
            return
        }
        guard isBUnwarpJInstalled(in: app) else {
            report("bUnwarpJ plugin is not installed in \(app.lastPathComponent). In Fiji open Help › Update… › Manage Update Sites and ensure Fiji's core plugins include bUnwarpJ.", true)
            return
        }
        do {
            try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        } catch {
            report("Could not create bUnwarpJ output folder: \(error.localizedDescription)", true)
            return
        }
        var effectiveFixed = fixedURL
        if bioFormatsExtensions.contains(fixedURL.pathExtension.lowercased()), fixedURL.path.contains("]") {
            let staged = FijiBridge.stageBracketSafeURL(fixedURL, mustExist: true)
            if let warning = staged.warning {
                report(warning, true)
                return
            }
            effectiveFixed = staged.url
        }
        var effectiveMoving = movingURL
        if bioFormatsExtensions.contains(movingURL.pathExtension.lowercased()), movingURL.path.contains("]") {
            let staged = FijiBridge.stageBracketSafeURL(movingURL, mustExist: true)
            if let warning = staged.warning {
                report(warning, true)
                return
            }
            effectiveMoving = staged.url
        }
        let macro = buildBUnwarpJMacro(fixedURL: effectiveFixed, movingURL: effectiveMoving, outputDir: outputDir)
        let macroURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-bunwarpj-\(UUID().uuidString.prefix(8)).ijm")
        do {
            try macro.write(to: macroURL, atomically: true, encoding: .utf8)
        } catch {
            report("Could not write bUnwarpJ macro: \(error.localizedDescription)", true)
            return
        }
        FijiMacroHandoff.launchMacro(
            exe: exe,
            macroURL: macroURL,
            noStubError: "Fiji is running without a live SingleInstance RMI stub — restart Fiji once or open Plugins › Registration › bUnwarpJ directly",
            successMessage: "Launched Fiji bUnwarpJ — save *_direct_transf.txt to sync live into Fieldglass",
            failurePrefix: "bUnwarpJ launch failed",
            report: report
        )
    }
}

/// Tunable parameters for Fiji's RS-FISH (`Radial_SymmetryLocalization` 2.3.x) plugin.
struct FijiRSFishParams: Sendable, Equatable {
    enum BackgroundMethod: String, CaseIterable, Identifiable, Sendable {
        case none = "No background subtraction"
        case mean = "Mean"
        case median = "Median"
        case ransacMean = "RANSAC on Mean"
        case ransacMedian = "RANSAC on Median"
        var id: String { rawValue }
        var shortLabel: String {
            switch self {
            case .none: return "None"
            case .mean: return "Mean"
            case .median: return "Median"
            case .ransacMean: return "RANSAC Mean"
            case .ransacMedian: return "RANSAC Med"
            }
        }
    }

    enum IntensityMethod: String, CaseIterable, Identifiable, Sendable {
        case linear = "Linear Interpolation"
        case gaussianFit = "Gaussian fit (on inlier pixels)"
        case integrated = "Integrate spot intensities (on candidate pixels)"
        var id: String { rawValue }
        var shortLabel: String {
            switch self {
            case .linear: return "Linear"
            case .gaussianFit: return "Gaussian Fit"
            case .integrated: return "Integrated"
            }
        }
    }

    var interactive: Bool = false
    var sigma: Double = 1.5
    var dogThreshold: Double = 0.007
    var supportRadius: Int = 3
    var minInlierRatio: Double = 0.10
    var maxError: Double = 1.50
    var spotIntensityThreshold: Double = 0.0
    var anisotropy: Double = 1.0
    var backgroundMethod: BackgroundMethod = .none
    var intensityMethod: IntensityMethod = .linear
    var addToROIManager: Bool = false
    var useMultithreading: Bool = true
    var numThreads: Int = 4

    /// Calibrates RS-FISH's normalized `[0, 1]` DoG threshold and raw 16-bit `spot_intensity_threshold`
    /// directly from the target channel plane's robust background median, MAD noise floor, and dynamic range.
    static func calibrated(
        for plane: TIFFPlane,
        sigma: Double = 1.5,
        snr: Double = 5.0,
        interactive: Bool = false,
        backgroundMethod: BackgroundMethod = .none,
        intensityMethod: IntensityMethod = .linear
    ) -> FijiRSFishParams {
        let clampedSigma = min(max(sigma, 0.8), 5.0)
        let clampedSNR = min(max(snr, 1.5), 20.0)
        let n = plane.pixels.count
        guard n > 0 else {
            return FijiRSFishParams(
                interactive: interactive,
                sigma: clampedSigma,
                dogThreshold: 0.007,
                spotIntensityThreshold: 0.0,
                backgroundMethod: backgroundMethod,
                intensityMethod: intensityMethod
            )
        }

        // Exact min/max across the full plane (matches RS-FISH's `compute_min/max`)
        var minV = UInt16.max
        var maxV = UInt16.min
        for v in plane.pixels {
            if v < minV { minV = v }
            if v > maxV { maxV = v }
        }
        let span = max(1.0, Double(maxV) - Double(minV))

        // Strided robust background median & MAD sigma (up to ~16,384 non-zero samples in < 1 ms)
        let step = max(1, n / 16_384)
        var samples: [Double] = []
        samples.reserveCapacity(min(n, 16_384))
        var idx = 0
        while idx < n {
            let v = plane.pixels[idx]
            if v > 0 { samples.append(Double(v)) }
            idx += step
        }
        if samples.isEmpty {
            samples = [Double(minV)]
        }
        samples.sort()
        let bgMedian = samples[samples.count / 2]
        var absDevs = samples.map { abs($0 - bgMedian) }
        absDevs.sort()
        let madSigma = max(1.0, absDevs[absDevs.count / 2] * 1.4826)

        // DoG peak amplitude of a diffraction-limited spot of height (snr * madSigma) above background
        // is ~0.35 * A in RS-FISH's normalized [0, 1] scale; clamp cleanly into RS-FISH's practical range.
        let estDoG = (0.35 * clampedSNR * madSigma) / span
        let calibratedDoG = min(max(estDoG, 0.0015), 0.35)
        let calibratedSpotMin = max(0.0, (bgMedian + 0.65 * clampedSNR * madSigma).rounded())

        return FijiRSFishParams(
            interactive: interactive,
            sigma: clampedSigma,
            dogThreshold: calibratedDoG,
            supportRadius: 3,
            minInlierRatio: 0.10,
            maxError: 1.50,
            spotIntensityThreshold: calibratedSpotMin,
            anisotropy: 1.0,
            backgroundMethod: backgroundMethod,
            intensityMethod: intensityMethod,
            addToROIManager: false,
            useMultithreading: true,
            numThreads: max(1, min(8, ProcessInfo.processInfo.activeProcessorCount / 2))
        )
    }
}

/// Launches Fiji's RS-FISH (Radial Symmetry) plugin on the active image and writes detections to
/// `outputCSVURL` so Fieldglass can watch and ingest the resulting `x,y,z,t,c,intensity` CSV live.
@MainActor
enum FijiRSFishLauncher {
    private static let bioFormatsExtensions: Set<String> = [
        "ims", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "btf", "tf8", "qptiff", "svs", "zarr",
    ]

    private static var cachedRSFishStatusByPath: [String: Bool] = [:]
    private static var lastCachedRSFishStatus: Bool? = nil

    /// Returns the most recent session-cached RS-FISH installation check without touching disk.
    static var isRSFishInstalledCached: Bool? {
        lastCachedRSFishStatus
    }

    nonisolated private static func scanRSFishInstalled(in app: URL) -> Bool {
        let fm = FileManager.default
        func matchesRSFish(_ name: String) -> Bool {
            name.localizedCaseInsensitiveContains("rs-fish")
                || name.localizedCaseInsensitiveContains("rs_fish")
                || name.localizedCaseInsensitiveContains("radial_symmetry")
        }
        for subdir in ["jars", "plugins"] {
            let dir = app.appendingPathComponent(subdir)
            guard let items = try? fm.contentsOfDirectory(atPath: dir.path) else { continue }
            if items.contains(where: matchesRSFish) {
                return true
            }
            if subdir == "plugins" {
                for item in items {
                    let subPath = dir.appendingPathComponent(item)
                    var isDir: ObjCBool = false
                    if fm.fileExists(atPath: subPath.path, isDirectory: &isDir), isDir.boolValue,
                       let nested = try? fm.contentsOfDirectory(atPath: subPath.path),
                       nested.contains(where: matchesRSFish) {
                        return true
                    }
                }
            }
        }
        return false
    }

    /// Checks whether Fiji's RS-FISH plugin is installed off the main actor, caching the result
    /// per Fiji.app path for the session unless `forceRefresh` is `true`.
    static func checkRSFishInstalledAsync(in fijiAppURL: URL? = nil, forceRefresh: Bool = false) async -> Bool {
        guard let app = fijiAppURL ?? FijiBridge.fijiURL() else {
            lastCachedRSFishStatus = false
            return false
        }
        let key = app.standardizedFileURL.path
        if !forceRefresh, let cached = cachedRSFishStatusByPath[key] {
            lastCachedRSFishStatus = cached
            return cached
        }
        let installed = await Task.detached(priority: .utility) {
            scanRSFishInstalled(in: app)
        }.value
        cachedRSFishStatusByPath[key] = installed
        lastCachedRSFishStatus = installed
        return installed
    }

    static func isRSFishInstalled(in fijiAppURL: URL? = nil, forceRefresh: Bool = false) -> Bool {
        guard let app = fijiAppURL ?? FijiBridge.fijiURL() else {
            lastCachedRSFishStatus = false
            return false
        }
        let key = app.standardizedFileURL.path
        if !forceRefresh, let cached = cachedRSFishStatusByPath[key] {
            lastCachedRSFishStatus = cached
            return cached
        }
        let installed = scanRSFishInstalled(in: app)
        cachedRSFishStatusByPath[key] = installed
        lastCachedRSFishStatus = installed
        return installed
    }

    static func buildMacro(imageURL: URL, outputCSVURL: URL, params: FijiRSFishParams) -> String {
        func esc(_ p: String) -> String {
            FijiBridge.escapeMacroString(p)
        }
        func bracketPath(_ url: URL, mustExist: Bool) -> String {
            let safe = FijiBridge.stageBracketSafeURL(url, mustExist: mustExist).url
            return esc(safe.path).replacingOccurrences(of: "]", with: "\\]")
        }
        let ext = imageURL.pathExtension.lowercased()
        let openCmd: String = bioFormatsExtensions.contains(ext)
            ? "run(\"Bio-Formats Importer\", \"open=[\(bracketPath(imageURL, mustExist: true))] color_mode=Grayscale view=Hyperstack stack_order=XYCZT series_1\");"
            : "open(\"\(esc(imageURL.path))\");"
        let anisoStr = String(format: "%.4f", max(0.05, params.anisotropy))
        let roiFlag = params.addToROIManager ? " add" : ""
        let csvBracket = bracketPath(outputCSVURL, mustExist: false)
        let csvQuoted = esc(outputCSVURL.path)

        if params.interactive {
            // Interactive mode opens RS-FISH's live DoG + RANSAC slider preview with exact image min/max.
            // Close any stale "smFISH localizations" table before running so cancelling never re-saves
            // detections from an earlier run, and close it again after saving so subsequent runs stay clean.
            return """
            // Auto-generated by Fieldglass for Fiji RS-FISH (Interactive Mode)
            \(openCmd)
            fg_img = getTitle();
            if (isOpen("smFISH localizations")) {
                close("smFISH localizations");
            }
            run("RS-FISH", "image=[" + fg_img + "] mode=Interactive anisotropy=\(anisoStr) robust_fitting=RANSAC compute_min/max use_anisotropy spot_intensity=[\(params.intensityMethod.rawValue)]\(roiFlag)");
            if (isOpen("smFISH localizations")) {
                selectWindow("smFISH localizations");
                saveAs("Results", "\(csvQuoted)");
                close("smFISH localizations");
                showStatus("Fieldglass RS-FISH saved detections to \(esc(outputCSVURL.lastPathComponent))");
            }
            """
        }

        let sigmaStr = String(format: "%.4f", min(max(params.sigma, 0.5), 10.0))
        let thresholdStr = String(format: "%.5f", min(max(params.dogThreshold, 0.0001), 0.95))
        let support = max(1, min(10, params.supportRadius))
        let inlierStr = String(format: "%.2f", min(max(params.minInlierRatio, 0.01), 0.99))
        let maxErrStr = String(format: "%.2f", min(max(params.maxError, 0.1), 10.0))
        let spotIntStr = String(format: "%.2f", max(0.0, params.spotIntensityThreshold))
        let mtFlags = params.useMultithreading
            ? " use_multithreading num_threads=\(max(1, min(16, params.numThreads))) block_size_x=128 block_size_y=128 block_size_z=16"
            : ""

        return """
        // Auto-generated by Fieldglass for Fiji RS-FISH (Calibrated Advanced Mode)
        \(openCmd)
        fg_img = getTitle();
        run("RS-FISH", "image=[" + fg_img + "] mode=Advanced anisotropy=\(anisoStr) robust_fitting=RANSAC compute_min/max use_anisotropy spot_intensity=[\(params.intensityMethod.rawValue)]\(roiFlag) sigma=\(sigmaStr) threshold=\(thresholdStr) support=\(support) min_inlier_ratio=\(inlierStr) max_error=\(maxErrStr) spot_intensity_threshold=\(spotIntStr) background=[\(params.backgroundMethod.rawValue)] background_subtraction_max_error=0.05 background_subtraction_min_inlier_ratio=0.75 results_file=[\(csvBracket)]\(mtFlags)");
        showStatus("Fieldglass RS-FISH finished — results saved to \(esc(outputCSVURL.lastPathComponent))");
        """
    }

    static func buildMacro(imageURL: URL, outputCSVURL: URL, sigma: Double, threshold: Double) -> String {
        buildMacro(
            imageURL: imageURL,
            outputCSVURL: outputCSVURL,
            params: FijiRSFishParams(sigma: sigma, dogThreshold: threshold)
        )
    }

    static func openFijiApp(report: @escaping @MainActor (String, Bool) -> Void) {
        guard let app = FijiAutoRunInstaller.resolvedFijiAppURL() else {
            report("Fiji.app was not found in \(FijiAutoRunInstaller.standardInstallLocationsDescription). Install Fiji from fiji.sc or use Fieldglass's built-in Instant Radial-Symmetry spot caller.", true)
            return
        }
        let appName = app.lastPathComponent
        if let running = FijiBridge.runningFijiApp() {
            running.activate()
            report("Brought \(appName) to front — open Help › Update… › Manage Update Sites, enable “Radial Symmetry”, apply changes, and restart Fiji.", false)
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: app, configuration: cfg) { _, error in
            Task { @MainActor in
                if let error {
                    report("Could not open \(appName): \(error.localizedDescription)", true)
                } else {
                    report("Opened \(appName) — open Help › Update… › Manage Update Sites, enable “Radial Symmetry”, apply changes, and restart Fiji.", false)
                }
            }
        }
    }

    static func launch(
        imageURL: URL,
        outputCSVURL: URL,
        params: FijiRSFishParams,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        guard let app = FijiAutoRunInstaller.resolvedFijiAppURL(), let exe = FijiBridge.fijiExecutable(in: app) else {
            report("Fiji.app was not found in \(FijiAutoRunInstaller.standardInstallLocationsDescription). Install Fiji from fiji.sc or use Fieldglass's built-in Instant Radial-Symmetry spot caller right now.", true)
            return
        }
        guard isRSFishInstalled(in: app) else {
            report("RS-FISH plugin is not installed in \(app.lastPathComponent). Click “Open Fiji Updater” (or in Fiji go to Help › Update… › Manage Update Sites, enable “Radial Symmetry”, apply changes, and restart Fiji) — or use Fieldglass's built-in Instant Radial-Symmetry spot caller right now.", true)
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: outputCSVURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            report("Could not create RS-FISH output folder: \(error.localizedDescription)", true)
            return
        }
        var effectiveImage = imageURL
        if bioFormatsExtensions.contains(imageURL.pathExtension.lowercased()), imageURL.path.contains("]") {
            let staged = FijiBridge.stageBracketSafeURL(imageURL, mustExist: true)
            if let warning = staged.warning {
                report(warning, true)
                return
            }
            effectiveImage = staged.url
        }
        var effectiveOutputCSV = outputCSVURL
        if !params.interactive, outputCSVURL.path.contains("]") {
            let staged = FijiBridge.stageBracketSafeURL(outputCSVURL, mustExist: false)
            if let warning = staged.warning {
                report(warning, true)
                return
            }
            effectiveOutputCSV = staged.url
        }
        let macro = buildMacro(imageURL: effectiveImage, outputCSVURL: effectiveOutputCSV, params: params)
        let macroURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-rsfish-\(UUID().uuidString.prefix(8)).ijm")
        do {
            try macro.write(to: macroURL, atomically: true, encoding: .utf8)
        } catch {
            report("Could not write RS-FISH macro: \(error.localizedDescription)", true)
            return
        }
        let modeDesc = params.interactive
            ? "Launched Fiji RS-FISH (Interactive) — click OK in Fiji to auto-import"
            : String(format: "Launched Fiji RS-FISH (σ=%.1f, thr=%.4f, min=%.0f)", params.sigma, params.dogThreshold, params.spotIntensityThreshold)
        FijiMacroHandoff.launchMacro(
            exe: exe,
            macroURL: macroURL,
            noStubError: "Fiji is running without a live SingleInstance RMI stub — restart Fiji once or run Plugins › RS-FISH › RS-FISH directly",
            successMessage: modeDesc,
            failurePrefix: "RS-FISH launch failed",
            report: report
        )
    }

    static func launch(
        imageURL: URL,
        outputCSVURL: URL,
        sigma: Double = 1.5,
        threshold: Double = 0.007,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        launch(
            imageURL: imageURL,
            outputCSVURL: outputCSVURL,
            params: FijiRSFishParams(sigma: sigma, dogThreshold: threshold),
            report: report
        )
    }
}
