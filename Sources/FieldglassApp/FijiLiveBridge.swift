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
        let label: String
        var lastMod: Date?
        var lastSize: Int64?
    }

    private var targets: [Target] = []
    private var sources: [DispatchSourceFileSystemObject] = []
    private var fds: [Int32] = []
    private let onUpdate: @MainActor (FijiRoundTripNotice) -> Void

    init(onUpdate: @escaping @MainActor (FijiRoundTripNotice) -> Void) {
        self.onUpdate = onUpdate
    }

    deinit {
        for src in sources { src.cancel() }
    }

    func stop() {
        for src in sources { src.cancel() }
        sources.removeAll()
        fds.removeAll()
        targets.removeAll()
    }

    func watch(url: URL, kind: FijiRoundTripNotice.Kind, label: String) {
        let std = url.standardizedFileURL
        if targets.contains(where: { $0.url == std && $0.kind == kind }) { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: std.path)
        let mod = attrs?[.modificationDate] as? Date
        let size = (attrs?[.size] as? NSNumber)?.int64Value
        targets.append(Target(url: std, kind: kind, label: label, lastMod: mod, lastSize: size))
        ensureWatchingDirectory(std.deletingLastPathComponent())
    }

    private func ensureWatchingDirectory(_ dir: URL) {
        let fd = open(dir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .attrib, .extend],
            queue: DispatchQueue.global(qos: .utility)
        )
        src.setEventHandler { [weak self] in
            Task { @MainActor in
                // Brief debounce so Fiji finishes flushing TIFF / CSV bytes before we inspect.
                try? await Task.sleep(for: .milliseconds(250))
                self?.checkTargets()
            }
        }
        src.setCancelHandler {
            close(fd)
        }
        fds.append(fd)
        sources.append(src)
        src.resume()
    }

    private func checkTargets() {
        let fm = FileManager.default
        for i in targets.indices {
            let t = targets[i]
            guard fm.fileExists(atPath: t.url.path),
                  let attrs = try? fm.attributesOfItem(atPath: t.url.path) else { continue }
            let mod = attrs[.modificationDate] as? Date
            let size = (attrs[.size] as? NSNumber)?.int64Value
            let changed = (mod != t.lastMod) || (size != t.lastSize && (size ?? 0) > 0)
            if changed {
                targets[i].lastMod = mod
                targets[i].lastSize = size
                onUpdate(FijiRoundTripNotice(
                    kind: t.kind,
                    fileURL: t.url,
                    label: t.label,
                    detectedAt: Date()
                ))
            }
        }
    }
}

/// Opt-in installer for Fiji companion macros:
/// 1. `/Applications/Fiji.app/macros/AutoRun/Fieldglass_Bridge.ijm` (configures clean handoff menu & status)
/// 2. `/Applications/Fiji.app/plugins/Fieldglass/Send_to_Fieldglass.ijm` (1-click Plugins → Fieldglass → Send to Fieldglass)
enum FijiAutoRunInstaller {
    static let autoRunFileName = "Fieldglass_Bridge.ijm"
    static let sendPluginFileName = "Send_to_Fieldglass.ijm"

    @MainActor
    static func autoRunURL() -> URL? {
        FijiBridge.fijiURL()?.appendingPathComponent("macros/AutoRun/\(autoRunFileName)")
    }

    @MainActor
    static func pluginURL() -> URL? {
        FijiBridge.fijiURL()?.appendingPathComponent("plugins/Fieldglass/\(sendPluginFileName)")
    }

    @MainActor
    static func isInstalled() -> Bool {
        guard let a = autoRunURL(), let p = pluginURL() else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: a.path) && fm.fileExists(atPath: p.path)
    }

    static let autoRunScript = """
    // Fieldglass Companion Bridge (installed via Fieldglass -> File -> Fiji Companion)
    // Keeps single-instance interoperability tidy and provides Plugins -> Fieldglass -> Send to Fieldglass.
    print("[Fieldglass Bridge] Ready — use Plugins > Fieldglass > Send to Fieldglass to inspect results on Metal.");
    """

    static let sendToFieldglassScript = """
    // Fieldglass Companion Plugin: exports a duplicate of the active Fiji image (+ ROI Manager) to Fieldglass
    // without renaming or modifying the original Fiji window's save path.
    if (nImages == 0) {
        exit("No image open in Fiji to send to Fieldglass.");
    }
    home = getDirectory("home");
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
        outRoi = outDir + replace(clean, "\\\\.tiff?$", "_RoiSet.zip");
        roiManager("Save", outRoi);
        exec("open", "-a", "Fieldglass", outTif, outRoi);
    } else {
        exec("open", "-a", "Fieldglass", outTif);
    }
    showStatus("Sent " + clean + " to Fieldglass");
    """

    @MainActor
    static func install() throws -> String {
        guard let autoURL = autoRunURL(), let plugURL = pluginURL() else {
            throw FieldglassError.exportFailed("Fiji.app was not found in /Applications/Fiji.app.")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: autoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: plugURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try autoRunScript.write(to: autoURL, atomically: true, encoding: .utf8)
        try sendToFieldglassScript.write(to: plugURL, atomically: true, encoding: .utf8)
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

/// Launches Fiji's BigWarp plugin with the active Primary (fixed) and Partner (moving) images plus
/// Fieldglass's current `bigwarp_landmarks.csv` so TPS/affine refinement round-trips cleanly.
@MainActor
enum FijiBigWarpLauncher {
    static func buildBigWarpMacro(fixedURL: URL, movingURL: URL, landmarksCSV: URL) -> String {
        func esc(_ p: String) -> String {
            p.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        return """
        // Auto-generated by Fieldglass for live BigWarp landmark refinement
        open("\(esc(fixedURL.path))");
        fg_fixed = getTitle();
        open("\(esc(movingURL.path))");
        fg_moving = getTitle();
        run("Big Warp", "moving_image=[" + fg_moving + "] target_image=[" + fg_fixed + "] landmarks=[\(esc(landmarksCSV.path))]");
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
        guard let app = FijiBridge.fijiURL(), let exe = FijiBridge.fijiExecutable(in: app) else {
            report("Fiji.app was not found in /Applications/Fiji.app", true)
            return
        }
        guard isBigWarpInstalled(in: app) else {
            report("BigWarp plugin is not installed in \(app.lastPathComponent). In Fiji open Help › Update… › Manage Update Sites and enable “BigDataViewer” (or refine landmarks directly inside Fieldglass's Spatial Workbench).", true)
            return
        }
        let macro = buildBigWarpMacro(fixedURL: fixedURL, movingURL: movingURL, landmarksCSV: landmarksCSV)
        let macroURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-bigwarp-\(UUID().uuidString.prefix(8)).ijm")
        do {
            try macro.write(to: macroURL, atomically: true, encoding: .utf8)
        } catch {
            report("Could not write BigWarp macro: \(error.localizedDescription)", true)
            return
        }
        let existing = FijiBridge.runningFijiApp()
        if existing == nil {
            FijiBridge.purgeStaleSingleInstanceStubs(port: 7)
        }
        let liveStub = existing != nil ? FijiBridge.findLiveSingleInstanceStub(for: existing, port: 7) : nil
        if existing != nil && liveStub == nil {
            report("Fiji is running without a live SingleInstance RMI stub — restart Fiji once or open BigWarp directly from Plugins › BigDataViewer › Big Warp", true)
            return
        }
        let proc = Process()
        proc.executableURL = exe
        var env = ProcessInfo.processInfo.environment
        if let liveStub {
            if let disp = liveStub.matchingDisplayEnv { env["DISPLAY"] = disp } else { env.removeValue(forKey: "DISPLAY") }
        }
        proc.environment = env
        proc.arguments = ["--force-single-instance", "--no-splash", "-macro", macroURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let existing = FijiBridge.runningFijiApp()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                (existing ?? FijiBridge.runningFijiApp())?.activate()
            }
            report("Launched Fiji BigWarp — save landmarks to sync live into Fieldglass", false)
        } catch {
            report("BigWarp launch failed: \(error.localizedDescription)", true)
        }
    }
}

/// Launches Fiji's RS-FISH (Radial Symmetry) plugin on the active image and writes detections to
/// `outputCSVURL` so Fieldglass can watch and ingest the resulting `x,y,z,t,c,intensity` CSV live.
@MainActor
enum FijiRSFishLauncher {
    private static let bioFormatsExtensions: Set<String> = [
        "ims", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "btf", "tf8", "qptiff", "svs", "zarr",
    ]

    static func isRSFishInstalled(in fijiAppURL: URL? = nil) -> Bool {
        guard let app = fijiAppURL ?? FijiBridge.fijiURL() else { return false }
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

    static func buildMacro(imageURL: URL, outputCSVURL: URL, sigma: Double, threshold: Double) -> String {
        func esc(_ p: String) -> String {
            p.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
        }
        func escBracketParam(_ p: String) -> String {
            esc(p).replacingOccurrences(of: "]", with: "\\]")
        }
        let ext = imageURL.pathExtension.lowercased()
        let openCmd: String = bioFormatsExtensions.contains(ext)
            ? "run(\"Bio-Formats Importer\", \"open=[\(escBracketParam(imageURL.path))] color_mode=Grayscale view=Hyperstack stack_order=XYCZT series_1\");"
            : "open(\"\(esc(imageURL.path))\");"
        let sigmaStr = String(format: "%.4f", sigma)
        let thresholdStr = String(format: "%.5f", threshold)
        let csv = escBracketParam(outputCSVURL.path)
        return """
        // Auto-generated by Fieldglass for Fiji RS-FISH spot calling
        \(openCmd)
        fg_img = getTitle();
        run("RS-FISH", "image=[" + fg_img + "] mode=Advanced anisotropy=1.0000 robust_fitting=RANSAC use_anisotropy sigma=\(sigmaStr) threshold=\(thresholdStr) support=3 min_inlier_ratio=0.10 max_error=1.50 spot_intensity_threshold=0.00 background=[No background subtraction] background_subtraction_max_error=0.05 background_subtraction_min_inlier_ratio=0.10 results_file=[\(csv)]");
        showStatus("Fieldglass RS-FISH finished — results saved to \(esc(outputCSVURL.lastPathComponent))");
        """
    }

    static func openFijiApp(report: @escaping @MainActor (String, Bool) -> Void) {
        guard let app = FijiBridge.fijiURL() else {
            report("Fiji.app was not found in /Applications/Fiji.app. Install Fiji from fiji.sc or use Fieldglass's built-in Instant Radial-Symmetry spot caller.", true)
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
        sigma: Double = 1.5,
        threshold: Double = 0.007,
        report: @escaping @MainActor (String, Bool) -> Void
    ) {
        guard let app = FijiBridge.fijiURL(), let exe = FijiBridge.fijiExecutable(in: app) else {
            report("Fiji.app was not found in /Applications/Fiji.app. Install Fiji from fiji.sc or use Fieldglass's built-in Instant Radial-Symmetry spot caller right now.", true)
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
        let macro = buildMacro(imageURL: imageURL, outputCSVURL: outputCSVURL, sigma: sigma, threshold: threshold)
        let macroURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-rsfish-\(UUID().uuidString.prefix(8)).ijm")
        do {
            try macro.write(to: macroURL, atomically: true, encoding: .utf8)
        } catch {
            report("Could not write RS-FISH macro: \(error.localizedDescription)", true)
            return
        }
        let existing = FijiBridge.runningFijiApp()
        if existing == nil {
            FijiBridge.purgeStaleSingleInstanceStubs(port: 7)
        }
        let liveStub = existing != nil ? FijiBridge.findLiveSingleInstanceStub(for: existing, port: 7) : nil
        if existing != nil && liveStub == nil {
            report("Fiji is running without a live SingleInstance RMI stub — restart Fiji once or run Plugins › RS-FISH › RS-FISH directly", true)
            return
        }
        let proc = Process()
        proc.executableURL = exe
        var env = ProcessInfo.processInfo.environment
        if let liveStub {
            if let disp = liveStub.matchingDisplayEnv { env["DISPLAY"] = disp } else { env.removeValue(forKey: "DISPLAY") }
        }
        proc.environment = env
        proc.arguments = ["--force-single-instance", "--no-splash", "-macro", macroURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
            let existingAfter = FijiBridge.runningFijiApp()
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(700))
                (existingAfter ?? FijiBridge.runningFijiApp())?.activate()
            }
            report("Launched Fiji RS-FISH — writing detections to \(outputCSVURL.lastPathComponent)", false)
        } catch {
            report("RS-FISH launch failed: \(error.localizedDescription)", true)
        }
    }
}
