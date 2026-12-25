import Darwin
import Foundation

/// Handle to a running DIPS CLI subprocess; supports cooperative full-tree cancellation (`SIGTERM` -> `SIGKILL`).
public final class DIPSRunningProcess: @unchecked Sendable {
    private let process: Process
    private let pipe: Pipe
    private let onOutput: @Sendable (String) -> Void
    private let outputDrained = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var cachedExit: Int32?
    private var startedDrain = false

    init(process: Process, pipe: Pipe, onOutput: @escaping @Sendable (String) -> Void) {
        self.process = process
        self.pipe = pipe
        self.onOutput = onOutput
    }

    public func cancel() {
        lock.lock()
        let running = process.isRunning
        let pid = process.processIdentifier
        lock.unlock()
        if running {
            if pid > 0 {
                Self.terminateProcessTree(rootPID: pid, immediateKillGraceSeconds: 1.5)
            }
            process.terminate()
        }
    }

    /// Terminates a subprocess and all of its descendants (e.g. `bash` -> `uv`/`pip`/`python`) so
    /// canceling a long-running job or suite install never leaves orphaned child processes behind.
    static func terminateProcessTree(rootPID: pid_t, immediateKillGraceSeconds: Double = 1.5) {
        guard rootPID > 0 else { return }
        let descendants = collectDescendantPIDs(of: rootPID)
        let allPIDs = descendants + [rootPID]
        let isGroupLeader = (Darwin.getpgid(rootPID) == rootPID)

        for pid in allPIDs {
            _ = Darwin.kill(pid, SIGTERM)
        }
        if isGroupLeader {
            _ = Darwin.kill(-rootPID, SIGTERM)
        }

        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + immediateKillGraceSeconds) {
            for pid in allPIDs where Darwin.kill(pid, 0) == 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
            if isGroupLeader {
                _ = Darwin.kill(-rootPID, SIGKILL)
            }
        }
    }

    private static func collectDescendantPIDs(of parentPID: pid_t) -> [pid_t] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        proc.arguments = ["-P", String(parentPID)]
        let pipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return [] }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        let directChildren = text
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
        var all: [pid_t] = []
        for child in directChildren where child > 0 && child != parentPID {
            all.append(contentsOf: collectDescendantPIDs(of: child))
            all.append(child)
        }
        return all
    }

    /// Waits until the process exits and the merged stdout/stderr pipe has reached EOF.
    public func waitForExit() async -> Int32 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                self.lock.lock()
                if let cached = self.cachedExit {
                    self.lock.unlock()
                    continuation.resume(returning: cached)
                    return
                }
                self.lock.unlock()
                self.process.waitUntilExit()
                self.outputDrained.wait()
                let code = self.process.terminationStatus
                self.lock.lock()
                self.cachedExit = code
                self.lock.unlock()
                continuation.resume(returning: code)
            }
        }
    }

    fileprivate func drainOutput() {
        lock.lock()
        if startedDrain {
            lock.unlock()
            return
        }
        startedDrain = true
        lock.unlock()
        let handle = pipe.fileHandleForReading
        while true {
            let data = handle.availableData
            if data.isEmpty { break }
            if let chunk = String(data: data, encoding: .utf8), !chunk.isEmpty {
                onOutput(chunk)
            }
        }
        outputDrained.signal()
    }
}

/// Safe, transparent DIPS CLI discovery, argument builder, and streaming runner.
public enum DIPSRunner {
    public static func findExecutable(overridePath: String? = nil) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates: [String] = []
        if let overridePath, !overridePath.isEmpty {
            candidates.append(NSString(string: overridePath).expandingTildeInPath)
        }
        if let envDips = ProcessInfo.processInfo.environment["DIPS_EXECUTABLE"], !envDips.isEmpty {
            candidates.append(NSString(string: envDips).expandingTildeInPath)
        }
        candidates.append(ManagedPythonEnvironment.defaultDIPSURL.path)
        for envKey in ["VIRTUAL_ENV", "CONDA_PREFIX"] {
            if let v = ProcessInfo.processInfo.environment[envKey], !v.isEmpty {
                candidates.append(URL(fileURLWithPath: v).appendingPathComponent("bin/dips").path)
            }
        }
        candidates.append(home.appendingPathComponent(".local/bin/dips").path)
        for condaRoot in ["miniconda3", "miniforge3", "anaconda3", "mambaforge", "micromamba"] {
            candidates.append(home.appendingPathComponent("\(condaRoot)/bin/dips").path)
            let envsDir = home.appendingPathComponent("\(condaRoot)/envs")
            if let envs = try? fm.contentsOfDirectory(at: envsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for env in envs {
                    candidates.append(env.appendingPathComponent("bin/dips").path)
                }
            }
        }
        candidates.append("/opt/homebrew/bin/dips")
        candidates.append("/usr/local/bin/dips")
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for directory in path.split(separator: ":") where !directory.isEmpty {
                candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("dips").path)
            }
        }
        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted && fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Locates the `dips-spatial` CLI executable across `overridePath`, `DIPS_SPATIAL_BIN`,
    /// the unified `~/.fieldglass/env/bin/dips-spatial`, active `VIRTUAL_ENV` / `CONDA_PREFIX`,
    /// conda/mamba `envs/*`, `~/.local/bin`, Homebrew, and `PATH`.
    /// When `nil` is returned, callers may fall back to invoking `dips spatial ...` via
    /// `DIPSRunner.findExecutable()` (or use `findDipsSpatialCommand`).
    public static func findDipsSpatialExecutable(overridePath: String? = nil) -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates: [String] = []
        if let overridePath, !overridePath.isEmpty {
            candidates.append(NSString(string: overridePath).expandingTildeInPath)
        }
        if let envBin = ProcessInfo.processInfo.environment["DIPS_SPATIAL_BIN"], !envBin.isEmpty {
            candidates.append(NSString(string: envBin).expandingTildeInPath)
        }
        candidates.append(ManagedPythonEnvironment.defaultRootURL.appendingPathComponent("bin/dips-spatial").path)
        for envKey in ["VIRTUAL_ENV", "CONDA_PREFIX"] {
            if let v = ProcessInfo.processInfo.environment[envKey], !v.isEmpty {
                candidates.append(URL(fileURLWithPath: v).appendingPathComponent("bin/dips-spatial").path)
            }
        }
        candidates.append(home.appendingPathComponent(".local/bin/dips-spatial").path)
        for condaRoot in ["miniconda3", "miniforge3", "anaconda3", "mambaforge", "micromamba", ".local/share/mamba"] {
            candidates.append(home.appendingPathComponent("\(condaRoot)/bin/dips-spatial").path)
            let envsDir = home.appendingPathComponent("\(condaRoot)/envs")
            if let envs = try? fm.contentsOfDirectory(at: envsDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for env in envs {
                    candidates.append(env.appendingPathComponent("bin/dips-spatial").path)
                }
            }
        }
        candidates.append("/opt/homebrew/bin/dips-spatial")
        candidates.append("/usr/local/bin/dips-spatial")
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            for directory in path.split(separator: ":") where !directory.isEmpty {
                candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("dips-spatial").path)
            }
        }
        var seen = Set<String>()
        for path in candidates where seen.insert(path).inserted && fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Resolves either the standalone `dips-spatial` binary or falls back to `dips spatial`
    /// when `dips-spatial` is installed as a DIPS CLI plugin subcommand.
    public static func findDipsSpatialCommand(
        overridePath: String? = nil,
        dipsOverridePath: String? = nil
    ) -> (executable: URL, prefixArguments: [String])? {
        if let direct = findDipsSpatialExecutable(overridePath: overridePath) {
            return (direct, [])
        }
        if let dipsBin = findExecutable(overridePath: dipsOverridePath),
           supportsOption("--help", subcommand: "spatial", executable: dipsBin) {
            return (dipsBin, ["spatial"])
        }
        return nil
    }

    private final class LockedOptionProbeCache: @unchecked Sendable {
        private let lock = NSLock()
        private var store: [String: Bool] = [:]

        func get(_ key: String) -> Bool? {
            lock.withLock { store[key] }
        }

        func set(_ key: String, value: Bool) {
            lock.withLock { store[key] = value }
        }
    }

    private static let optionProbeCache = LockedOptionProbeCache()

    /// Probes `dips <subcommand> --help` once per executable path + mtime to check whether an optional flag
    /// (such as `--crop-black-borders`) is supported by the installed DIPS CLI.
    public static func supportsOption(_ flag: String, subcommand: String, executable: URL?) -> Bool {
        guard let executable else { return false }
        let fm = FileManager.default
        let mtime = (try? fm.attributesOfItem(atPath: executable.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let cacheKey = "\(executable.path)|\(Int(mtime))|\(subcommand)|\(flag)"
        if let cached = optionProbeCache.get(cacheKey) {
            return cached
        }

        let proc = Process()
        proc.executableURL = executable
        proc.arguments = [subcommand, "--help"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice
        var supported = false
        do {
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            if proc.terminationStatus == 0, let text = String(data: data, encoding: .utf8) {
                supported = text.contains(flag)
            }
        } catch {
            supported = false
        }
        optionProbeCache.set(cacheKey, value: supported)
        return supported
    }

    public static func buildArguments(
        kind: DIPSCommandKind,
        inputURL: URL,
        options: DIPSCommandOptions,
        supportsBorderCrop: Bool = true,
        denoiseSourceFolder: String? = nil
    ) -> [String] {
        switch kind {
        case .process:
            var args = ["process", inputURL.path, "--projection", options.projection, "--tiff-format", options.tiffFormat]
            if options.skipFFC { args.append("--skip-ffc") }
            if options.skipCA { args.append("--skip-ca") }
            if options.storeRaw { args.append("--store-raw") }
            if options.storeMultichannel { args.append("--store-multichannel") }
            if options.force { args.append("--force") }
            return args
        case .denoise:
            var args = ["denoise", inputURL.path, "--epochs", "\(max(1, options.denoiseEpochs))", "--mode", options.denoiseMode]
            if let folder = denoiseSourceFolder?.trimmingCharacters(in: .whitespacesAndNewlines),
               !folder.isEmpty,
               folder != "_TIF_MaxProj" {
                args.append(contentsOf: ["--source-folder", folder])
            }
            return args
        case .stitch:
            var args = ["stitch", inputURL.path, "--registration", options.stitchRegistration]
            if options.stitchUseGPU { args.append("--gpu") }
            if options.stitchDiagnostics {
                // Options has no separate QC flag. Requesting diagnostics also asks dips for the seam QC report.
                args.append("--diagnostics")
                args.append("--qc")
            }
            if options.stitchCropBlackBorders && supportsBorderCrop {
                args.append("--crop-black-borders")
            }
            return args
        case .segment:
            var args = [
                "segment", inputURL.path, "--mode", options.segmentMode,
                "--channel", options.segmentChannel
            ]
            let modelTrimmed = options.segmentModel.trimmingCharacters(in: .whitespacesAndNewlines)
            let legacyModelChoices: Set<String> = ["nuclei", "cyto", "cyto2"]
            if legacyModelChoices.contains(modelTrimmed.lowercased()) {
                args.append(contentsOf: ["--model", modelTrimmed.lowercased()])
            } else if !modelTrimmed.isEmpty {
                args.append(contentsOf: ["--pretrained-model", modelTrimmed])
            }
            args.append(options.segmentUseGPU ? "--gpu" : "--no-gpu")
            return args
        case .stats:
            var args = [
                "stats", inputURL.path,
                "--background-mode", options.statsBackgroundMode,
                "--snr-threshold", String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), options.statsSNRThreshold)
            ]
            if options.statsVisualize { args.append("--visualize") }
            return args
        case .cellpose:
            return ["cellpose", inputURL.path]
        case .spots:
            return ["spots", inputURL.path]
        case .zproject:
            let method = options.projection == "stack" ? "maximum" : options.projection
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: inputURL.path, isDirectory: &isDir)
            let outURL: URL = isDir.boolValue
                ? inputURL.deletingLastPathComponent().appendingPathComponent("\(inputURL.lastPathComponent)_\(method)", isDirectory: true)
                : inputURL.deletingLastPathComponent().appendingPathComponent("\(inputURL.deletingPathExtension().lastPathComponent)_\(method).tif")
            var args = ["zproject", inputURL.path, outURL.path, "--method", method]
            if isDir.boolValue {
                args.append("--recursive")
            }
            return args
        }
    }

    /// Returns a non-default `_TIF_*` folder name (anything other than `_TIF_MaxProj`) to pass as
    /// `--source-folder <name>` to `dips denoise` when the active overview points at an alternate projection root.
    public static func denoiseSourceFolder(for overview: DIPSDatasetOverview?) -> String? {
        guard let name = overview?.projectionRoot?.lastPathComponent,
              name.hasPrefix("_TIF_"),
              name != "_TIF_MaxProj" else {
            return nil
        }
        return name
    }

    /// Resolves a non-default `_TIF_*` source folder for `dips denoise` directly from an input path
    /// (checking path components first, then inspecting the experiment directory on disk).
    public static func denoiseSourceFolder(for inputURL: URL) -> String? {
        let std = inputURL.standardizedFileURL
        for component in std.pathComponents.reversed() where component.hasPrefix("_TIF_") {
            return component == "_TIF_MaxProj" ? nil : component
        }
        let overview = DIPSPipeline.inspectOverview(for: [std], currentMaskURL: nil, currentMaskCellCount: 0)
        return denoiseSourceFolder(for: overview)
    }

    // MARK: - DIPS Studio Companion App Bridge (`dipsstudio://`)

    /// Locates an installed `DIPSStudio.app` bundle (without hardcoding user paths).
    public static func findDIPSStudioApp() -> URL? {
        let fm = FileManager.default
        let candidates = [
            "/Applications/DIPSStudio.app",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications/DIPSStudio.app").path
        ]
        for path in candidates where fm.fileExists(atPath: path) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return nil
    }

    /// Builds a `dipsstudio://open?path=...&stage=...` deep link for seamless Fieldglass → DIPS Studio handoff.
    /// Supports arbitrary `param.<key>=<value>` query items and explicit stage names such as `"init-experiment"`.
    public static func dipsStudioDeepLink(
        path: URL,
        stage: DIPSCommandKind? = nil,
        singleStageOnly: Bool = false,
        options: DIPSCommandOptions? = nil,
        parameters: [String: String] = [:],
        stageNameOverride: String? = nil
    ) -> URL? {
        var comps = URLComponents()
        comps.scheme = "dipsstudio"
        comps.host = "open"
        var items = [
            URLQueryItem(name: "path", value: path.standardizedFileURL.path),
            URLQueryItem(name: "source", value: "fieldglass")
        ]
        let resolvedStageKey: String? = {
            if let override = stageNameOverride?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
                let lower = override.lowercased()
                if lower == "init" || lower == "init_experiment" || lower == "init-experiment" {
                    return "init-experiment"
                }
                return lower
            }
            guard let stage else { return nil }
            switch stage {
            case .process: return "process"
            case .denoise: return "denoise"
            case .stitch: return "stitch"
            case .segment: return "segment"
            case .stats: return "stats"
            case .zproject: return "zproject"
            case .cellpose, .spots: return nil
            }
        }()
        if let stageKey = resolvedStageKey {
            items.append(URLQueryItem(name: "stage", value: stageKey))
            if singleStageOnly {
                items.append(URLQueryItem(name: "mode", value: "single"))
            }
        }
        var mergedParams: [String: String] = [:]
        if let options {
            switch stage {
            case .process?:
                if !options.projection.isEmpty { mergedParams["projection"] = options.projection }
                if !options.tiffFormat.isEmpty { mergedParams["tiff_format"] = options.tiffFormat }
                if options.skipFFC { mergedParams["skip_ffc"] = "true" }
                if options.skipCA { mergedParams["skip_ca"] = "true" }
                if options.storeRaw { mergedParams["store_raw"] = "true" }
                mergedParams["store_multichannel"] = options.storeMultichannel ? "true" : "false"
                if options.force { mergedParams["force"] = "true" }
            case .denoise?:
                mergedParams["epochs"] = "\(max(1, options.denoiseEpochs))"
                if !options.denoiseMode.isEmpty { mergedParams["mode"] = options.denoiseMode }
            case .stitch?:
                if options.stitchCropBlackBorders {
                    items.append(URLQueryItem(name: "crop_black_borders", value: "1"))
                }
                if !options.stitchRegistration.isEmpty {
                    items.append(URLQueryItem(name: "registration", value: options.stitchRegistration))
                }
                if options.stitchUseGPU { mergedParams["gpu"] = "true" }
                if options.stitchDiagnostics {
                    mergedParams["diagnostics"] = "true"
                    mergedParams["qc"] = "true"
                }
            case .segment?:
                if !options.segmentModel.isEmpty {
                    items.append(URLQueryItem(name: "model", value: options.segmentModel))
                }
                if !options.segmentMode.isEmpty { mergedParams["mode"] = options.segmentMode }
                if !options.segmentChannel.isEmpty { mergedParams["channel"] = options.segmentChannel }
                mergedParams["gpu"] = options.segmentUseGPU ? "true" : "false"
            case .stats?:
                if !options.statsBackgroundMode.isEmpty {
                    mergedParams["background_mode"] = options.statsBackgroundMode
                }
                mergedParams["snr_threshold"] = String(
                    format: "%.1f",
                    locale: Locale(identifier: "en_US_POSIX"),
                    options.statsSNRThreshold
                )
                if options.statsVisualize { mergedParams["visualize"] = "true" }
            case .zproject?:
                let method = options.projection == "stack" ? "maximum" : options.projection
                if !method.isEmpty { mergedParams["method"] = method }
            case .cellpose?, .spots?, nil:
                break
            }
        }
        for (key, value) in parameters {
            mergedParams[key] = value
        }
        for key in mergedParams.keys.sorted() {
            let cleanKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanKey.isEmpty, let value = mergedParams[key] else { continue }
            items.append(URLQueryItem(name: "param.\(cleanKey)", value: value))
        }
        comps.queryItems = items
        return comps.url
    }

    public static func recommendedInputURL(
        for kind: DIPSCommandKind,
        overview: DIPSDatasetOverview?,
        fallbackDirectory: URL
    ) -> URL {
        switch kind {
        case .process, .denoise:
            return overview?.experimentRoot ?? fallbackDirectory
        case .stitch, .segment, .cellpose, .stats, .spots, .zproject:
            return overview?.projectionRoot ?? overview?.experimentRoot ?? fallbackDirectory
        }
    }

    public static func shellPreview(executable: URL?, arguments: [String]) -> String {
        let bin = executable?.path ?? "dips"
        func quote(_ s: String) -> String {
            s.contains(where: { $0.isWhitespace || $0 == "'" || $0 == "\"" }) ? "'\(s.replacingOccurrences(of: "'", with: "'\\''"))'" : s
        }
        return ([bin] + arguments).map(quote).joined(separator: " ")
    }

    public static func start(
        executable: URL,
        arguments: [String],
        workingDirectory: URL,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> DIPSRunningProcess {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        proc.currentDirectoryURL = workingDirectory
        var environment = ProcessInfo.processInfo.environment
        environment["PYTHONUNBUFFERED"] = "1"
        // Enable Apple Silicon MPS GPU fallback for unsupported PyTorch ops across Cellpose v3/v4, Spotiflow, and DIPS!
        if environment["PYTORCH_ENABLE_MPS_FALLBACK"] == nil {
            environment["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        }
        proc.environment = environment
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        let running = DIPSRunningProcess(process: proc, pipe: pipe, onOutput: onOutput)
        try proc.run()
        DispatchQueue.global(qos: .userInitiated).async {
            running.drainOutput()
        }
        return running
    }
}
