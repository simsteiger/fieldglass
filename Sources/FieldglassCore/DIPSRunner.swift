import Foundation

/// Handle to a running DIPS CLI subprocess; supports cooperative cancellation (`SIGTERM`).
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
        lock.unlock()
        if running {
            process.terminate()
        }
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

    public static func buildArguments(kind: DIPSCommandKind, inputURL: URL, options: DIPSCommandOptions) -> [String] {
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
            return ["denoise", inputURL.path, "--epochs", "\(max(1, options.denoiseEpochs))", "--mode", options.denoiseMode]
        case .stitch:
            var args = ["stitch", inputURL.path, "--registration", options.stitchRegistration]
            if options.stitchUseGPU { args.append("--gpu") }
            if options.stitchDiagnostics {
                // Options has no separate QC flag. Requesting diagnostics also asks dips for the seam QC report.
                args.append("--diagnostics")
                args.append("--qc")
            }
            if options.stitchCropBlackBorders {
                args.append("--crop-black-borders")
            }
            return args
        case .segment:
            var args = [
                "segment", inputURL.path, "--mode", options.segmentMode,
                "--channel", options.segmentChannel, "--model", options.segmentModel
            ]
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
            return ["zproject", inputURL.path, "--method", method]
        }
    }

    public static func recommendedInputURL(
        for kind: DIPSCommandKind,
        overview: DIPSDatasetOverview?,
        fallbackDirectory: URL
    ) -> URL {
        switch kind {
        case .process:
            return overview?.experimentRoot ?? fallbackDirectory
        case .denoise, .stitch, .segment, .cellpose, .stats, .spots, .zproject:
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
