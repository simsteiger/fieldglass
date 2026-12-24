import Foundation

// MARK: - Unified Managed Python Environment (~/.fieldglass/env)

/// Specification for a package tracked inside the unified `~/.fieldglass/env` Python suite.
public struct ManagedPackageSpec: Identifiable, Sendable, Equatable {
    public let id: String
    public let importName: String
    public let role: String
    public let required: Bool
    /// Optional PEP 440 version constraint applied during install/upgrade (e.g. `">=4,<5"`).
    public let versionConstraint: String?

    /// Package specifier passed to `uv pip install` / `pip install`.
    public var pipRequirement: String {
        guard let versionConstraint, !versionConstraint.isEmpty else { return id }
        return "\(id)\(versionConstraint)"
    }

    public init(
        id: String,
        importName: String,
        role: String,
        required: Bool = true,
        versionConstraint: String? = nil
    ) {
        self.id = id
        self.importName = importName
        self.role = role
        self.required = required
        self.versionConstraint = versionConstraint
    }
}

/// Live installed and latest PyPI version status for a single package.
public struct ManagedPackageStatus: Identifiable, Sendable, Equatable {
    public var id: String { spec.id }
    public let spec: ManagedPackageSpec
    public let installedVersion: String?
    public let latestVersion: String?

    public var isInstalled: Bool { installedVersion != nil }

    public var hasUpdate: Bool {
        guard let installed = installedVersion, let latest = latestVersion else { return false }
        return ManagedPythonEnvironment.isNewerVersion(latest, than: installed)
    }

    public init(spec: ManagedPackageSpec, installedVersion: String?, latestVersion: String? = nil) {
        self.spec = spec
        self.installedVersion = installedVersion
        self.latestVersion = latestVersion
    }
}

/// Snapshot of the unified `~/.fieldglass/env` virtual environment.
public struct ManagedEnvironmentStatus: Sendable, Equatable {
    public let rootURL: URL
    public let pythonURL: URL
    public let dipsURL: URL
    public let exists: Bool
    public let pythonVersion: String?
    public let installerTool: String
    public let mpsAvailable: Bool
    public let packages: [ManagedPackageStatus]
    public let checkedPyPI: Bool
    public let checkedAt: Date
    public let note: String?

    public var installedCount: Int {
        packages.filter(\.isInstalled).count
    }

    public var updatesAvailableCount: Int {
        packages.filter(\.hasUpdate).count
    }

    public var allCoreInstalled: Bool {
        packages.filter { $0.spec.required }.allSatisfy(\.isInstalled)
    }

    public init(
        rootURL: URL,
        pythonURL: URL,
        dipsURL: URL,
        exists: Bool,
        pythonVersion: String?,
        installerTool: String,
        mpsAvailable: Bool,
        packages: [ManagedPackageStatus],
        checkedPyPI: Bool,
        checkedAt: Date,
        note: String?
    ) {
        self.rootURL = rootURL
        self.pythonURL = pythonURL
        self.dipsURL = dipsURL
        self.exists = exists
        self.pythonVersion = pythonVersion
        self.installerTool = installerTool
        self.mpsAvailable = mpsAvailable
        self.packages = packages
        self.checkedPyPI = checkedPyPI
        self.checkedAt = checkedAt
        self.note = note
    }
}

/// Errors thrown when preparing or launching a unified environment setup script.
public enum ManagedPythonEnvironmentError: LocalizedError, Sendable {
    case noBootstrapToolFound
    case failedToPrepareScript(String)

    public var errorDescription: String? {
        switch self {
        case .noBootstrapToolFound:
            return "Neither 'uv' nor a suitable Python 3 executable was found. Install Homebrew Python 3.11+ or uv (brew install uv) and retry."
        case .failedToPrepareScript(let reason):
            return "Could not prepare environment setup script: \(reason)"
        }
    }
}

/// Self-contained manager for the shared `~/.fieldglass/env` virtual environment used by Fieldglass and DIPSStudio.
public enum ManagedPythonEnvironment {
    public static let corePackages: [ManagedPackageSpec] = [
        ManagedPackageSpec(id: "torch", importName: "torch", role: "PyTorch + Apple Silicon MPS", required: true),
        ManagedPackageSpec(id: "torchvision", importName: "torchvision", role: "Vision ops for Cellpose / Spotiflow", required: true),
        ManagedPackageSpec(id: "cellpose", importName: "cellpose", role: "CellposeSAM v4 & v3 Segmentation", required: true, versionConstraint: ">=4,<5"),
        ManagedPackageSpec(id: "spotiflow", importName: "spotiflow", role: "Subpixel Spot Detection", required: true, versionConstraint: ">=0.5,<2"),
        ManagedPackageSpec(id: "tifffile", importName: "tifffile", role: "16-bit OME-TIFF / BigTIFF I/O", required: true),
        ManagedPackageSpec(id: "imagecodecs", importName: "imagecodecs", role: "LZW / Deflate / Zstd TIFF Codecs", required: true),
        ManagedPackageSpec(id: "numpy", importName: "numpy", role: "Array Computing", required: true),
        ManagedPackageSpec(id: "scipy", importName: "scipy", role: "Signal & Spatial Math", required: true),
        ManagedPackageSpec(id: "scikit-image", importName: "skimage", role: "Morphology & Filtering", required: true),
        ManagedPackageSpec(id: "h5py", importName: "h5py", role: "Imaris .ims / HDF5 Reader", required: true, versionConstraint: ">=3,<4"),
        ManagedPackageSpec(id: "pandas", importName: "pandas", role: "Tabular Stats & CSV I/O", required: true, versionConstraint: ">=2,<4"),
        ManagedPackageSpec(id: "dips", importName: "dips", role: "DIPS Pipeline CLI", required: false)
    ]

    public static var defaultRootURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".fieldglass/env", isDirectory: true)
    }

    public static var defaultPythonURL: URL {
        defaultRootURL.appendingPathComponent("bin/python")
    }

    public static var defaultDIPSURL: URL {
        defaultRootURL.appendingPathComponent("bin/dips")
    }

    /// Locate `uv` if installed via Homebrew, Cargo, `~/.local/bin`, or `PATH`.
    public static func findUV() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var candidates: [String] = [
            "/opt/homebrew/bin/uv",
            "/usr/local/bin/uv",
            home.appendingPathComponent(".local/bin/uv").path,
            home.appendingPathComponent(".cargo/bin/uv").path
        ]
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for dir in envPath.split(separator: ":") where !dir.isEmpty {
                candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent("uv").path)
            }
        }
        return firstExecutable(from: candidates)
    }

    /// Locate a Python 3 interpreter suitable for bootstrapping `~/.fieldglass/env` (prefers 3.11 / 3.12).
    public static func findBootstrapPython() -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var candidates: [String] = [
            "/opt/homebrew/bin/python3.11",
            "/opt/homebrew/bin/python3.12",
            "/opt/homebrew/bin/python3",
            "/usr/local/bin/python3.11",
            "/usr/local/bin/python3.12",
            "/usr/local/bin/python3",
            home.appendingPathComponent("miniconda3/bin/python3").path,
            home.appendingPathComponent("miniforge3/bin/python3").path,
            home.appendingPathComponent("mambaforge/bin/python3").path,
            home.appendingPathComponent("micromamba/bin/python3").path,
            home.appendingPathComponent(".local/share/mamba/bin/python3").path,
            home.appendingPathComponent("anaconda3/bin/python3").path
        ]
        if let envPath = ProcessInfo.processInfo.environment["PATH"] {
            for name in ["python3.11", "python3.12", "python3"] {
                for dir in envPath.split(separator: ":") where !dir.isEmpty {
                    candidates.append(URL(fileURLWithPath: String(dir)).appendingPathComponent(name).path)
                }
            }
        }
        candidates.append("/usr/bin/python3")
        return firstExecutable(from: candidates)
    }

    /// Inspect `~/.fieldglass/env` (single fast local Python probe + optional concurrent PyPI version check).
    public static func inspect(
        rootURL: URL = defaultRootURL,
        checkPyPIUpdates: Bool = false
    ) async -> ManagedEnvironmentStatus {
        let pythonURL = rootURL.appendingPathComponent("bin/python")
        let dipsURL = rootURL.appendingPathComponent("bin/dips")
        let installerTool = findUV() != nil ? "uv" : "pip"
        let fm = FileManager.default
        let exists = fm.isExecutableFile(atPath: pythonURL.path)

        var pythonVersion: String?
        var mpsAvailable = false
        var installedVersions: [String: String] = [:]
        var probeNote: String?

        if exists {
            if let probe = await runLocalProbe(pythonURL: pythonURL, packageIDs: corePackages.map(\.id)) {
                pythonVersion = probe.pythonVersion
                mpsAvailable = probe.mpsAvailable
                installedVersions = probe.installedVersions
            } else {
                probeNote = "Environment found at \(rootURL.path), but probing its Python interpreter failed."
            }
        } else {
            probeNote = "Unified environment is not installed yet."
        }

        var latestVersions: [String: String] = [:]
        var checkedPyPI = false
        if checkPyPIUpdates {
            let pypiPackages = corePackages.filter { $0.id != "dips" }.map(\.id)
            latestVersions = await fetchLatestPyPIVersions(for: pypiPackages)
            checkedPyPI = !latestVersions.isEmpty
            if latestVersions.isEmpty {
                let offlineMsg = "PyPI unreachable (offline or timed out) — showing local versions only."
                probeNote = probeNote.map { "\($0) \(offlineMsg)" } ?? offlineMsg
            }
        }

        let statuses = corePackages.map { spec in
            ManagedPackageStatus(
                spec: spec,
                installedVersion: installedVersions[spec.id],
                latestVersion: latestVersions[spec.id]
            )
        }

        return ManagedEnvironmentStatus(
            rootURL: rootURL,
            pythonURL: pythonURL,
            dipsURL: dipsURL,
            exists: exists,
            pythonVersion: pythonVersion,
            installerTool: installerTool,
            mpsAvailable: mpsAvailable,
            packages: statuses,
            checkedPyPI: checkedPyPI,
            checkedAt: Date(),
            note: probeNote
        )
    }

    /// Create or update `~/.fieldglass/env` strictly inside the isolated virtual environment, streaming live output.
    public static func startInstallOrUpdate(
        rootURL: URL = defaultRootURL,
        upgrade: Bool,
        dipsSourcePath: String? = nil,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> DIPSRunningProcess {
        let uvURL = findUV()
        let bootstrapPython = findBootstrapPython()
        let existingPython = rootURL.appendingPathComponent("bin/python")
        let envExists = FileManager.default.isExecutableFile(atPath: existingPython.path)

        if !envExists && uvURL == nil && bootstrapPython == nil {
            throw ManagedPythonEnvironmentError.noBootstrapToolFound
        }

        let parentDir = rootURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw ManagedPythonEnvironmentError.failedToPrepareScript(error.localizedDescription)
        }

        let corePyPI = corePackages.filter(\.required).map(\.pipRequirement)
        let trimmedDips = dipsSourcePath?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let expandedDips = trimmedDips.isEmpty
            ? ""
            : NSString(string: trimmedDips).expandingTildeInPath

        let script = buildSetupScript(
            rootURL: rootURL,
            uvURL: uvURL,
            bootstrapPython: bootstrapPython,
            corePyPIPackages: corePyPI,
            upgrade: upgrade,
            dipsSourcePath: expandedDips
        )

        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-env-setup-\(UUID().uuidString).sh")
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        } catch {
            throw ManagedPythonEnvironmentError.failedToPrepareScript(error.localizedDescription)
        }

        return try DIPSRunner.start(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: [scriptURL.path],
            workingDirectory: parentDir,
            onOutput: onOutput
        )
    }

    /// Compare two PEP 440 / dotted version strings numerically. Returns `true` iff `latest > installed`.
    public static func isNewerVersion(_ latest: String, than installed: String) -> Bool {
        let lhs = ParsedVersion(latest)
        let rhs = ParsedVersion(installed)
        return lhs > rhs
    }

    // MARK: - Private Helpers

    private struct LocalProbeResult: Sendable {
        let pythonVersion: String?
        let mpsAvailable: Bool
        let installedVersions: [String: String]
    }

    private struct LocalProbePayload: Decodable {
        let python: String?
        let mps: Bool?
        let packages: [String: String?]?
    }

    private struct PyPIResponse: Decodable {
        struct Info: Decodable {
            let version: String?
        }
        let info: Info?
    }

    private static func firstExecutable(from paths: [String]) -> URL? {
        let fm = FileManager.default
        var seen = Set<String>()
        for path in paths where seen.insert(path).inserted && fm.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    private static func runLocalProbe(pythonURL: URL, packageIDs: [String]) async -> LocalProbeResult? {
        guard let pkgJSONData = try? JSONSerialization.data(withJSONObject: packageIDs),
              let pkgJSON = String(data: pkgJSONData, encoding: .utf8) else {
            return nil
        }

        let probeCode = """
        import importlib.metadata, json, sys
        pkgs = json.loads(\(pythonStringLiteral(pkgJSON)))
        versions = {}
        for name in pkgs:
            try:
                versions[name] = importlib.metadata.version(name)
            except Exception:
                versions[name] = None
        mps = False
        try:
            import torch
            mps = bool(getattr(torch.backends, "mps", None) and torch.backends.mps.is_available())
        except Exception:
            mps = False
        print(json.dumps({
            "python": f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}",
            "mps": mps,
            "packages": versions
        }))
        """

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = pythonURL
                proc.arguments = ["-c", probeCode]
                var env = ProcessInfo.processInfo.environment
                env["PYTHONUNBUFFERED"] = "1"
                env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
                proc.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }

                // Drain stderr concurrently so the subprocess can never block on a full pipe buffer.
                let errGroup = DispatchGroup()
                errGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    _ = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    errGroup.leave()
                }

                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                errGroup.wait()

                guard proc.terminationStatus == 0,
                      let payload = try? JSONDecoder().decode(LocalProbePayload.self, from: outData) else {
                    continuation.resume(returning: nil)
                    return
                }

                var versions: [String: String] = [:]
                if let raw = payload.packages {
                    for (k, v) in raw {
                        if let v, !v.isEmpty {
                            versions[k] = v
                        }
                    }
                }
                continuation.resume(returning: LocalProbeResult(
                    pythonVersion: payload.python,
                    mpsAvailable: payload.mps ?? false,
                    installedVersions: versions
                ))
            }
        }
    }

    private static func fetchLatestPyPIVersions(for packages: [String]) async -> [String: String] {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        return await withTaskGroup(of: (String, String?).self, returning: [String: String].self) { group in
            for pkg in packages {
                group.addTask {
                    guard let escaped = pkg.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                          let url = URL(string: "https://pypi.org/pypi/\(escaped)/json") else {
                        return (pkg, nil)
                    }
                    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4.0)
                    req.setValue("application/json", forHTTPHeaderField: "Accept")
                    do {
                        let (data, response) = try await session.data(for: req)
                        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                            return (pkg, nil)
                        }
                        let decoded = try JSONDecoder().decode(PyPIResponse.self, from: data)
                        return (pkg, decoded.info?.version)
                    } catch {
                        return (pkg, nil)
                    }
                }
            }

            var out: [String: String] = [:]
            for await (pkg, version) in group {
                if let version, !version.isEmpty {
                    out[pkg] = version
                }
            }
            return out
        }
    }

    private static func buildSetupScript(
        rootURL: URL,
        uvURL: URL?,
        bootstrapPython: URL?,
        corePyPIPackages: [String],
        upgrade: Bool,
        dipsSourcePath: String
    ) -> String {
        let qRoot = shellQuote(rootURL.path)
        let qUV = uvURL.map { shellQuote($0.path) } ?? "''"
        let qBootstrap = bootstrapPython.map { shellQuote($0.path) } ?? "''"
        let qDipsSrc = shellQuote(dipsSourcePath)
        let upgradeFlag = upgrade ? "--upgrade" : ""
        let pkgArgs = corePyPIPackages.map(shellQuote).joined(separator: " ")

        return """
        #!/usr/bin/env bash
        set -euo pipefail
        export PYTORCH_ENABLE_MPS_FALLBACK=1
        export PYTHONUNBUFFERED=1

        ENV_ROOT=\(qRoot)
        ENV_PARENT="$(dirname "$ENV_ROOT")"
        LOCK_DIR="$ENV_PARENT/.env.lock"
        PYTHON="$ENV_ROOT/bin/python"
        DIPS_BIN="$ENV_ROOT/bin/dips"
        UV_BIN=\(qUV)
        BOOTSTRAP_PY=\(qBootstrap)
        DIPS_SRC=\(qDipsSrc)

        echo "==> Unified Python Suite target: $ENV_ROOT"
        mkdir -p "$ENV_PARENT"

        # Atomic mkdir-based lock preventing concurrent Fieldglass / DIPSStudio installs from corrupting the venv.
        acquire_env_lock() {
            local waited=0
            local max_wait=300
            while ! mkdir "$LOCK_DIR" 2>/dev/null; do
                local stale=0
                local lock_pid=""
                if [ -f "$LOCK_DIR/pid" ]; then
                    lock_pid="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
                    if [ -n "$lock_pid" ] && ! kill -0 "$lock_pid" 2>/dev/null; then
                        stale=1
                    fi
                fi
                if [ "$stale" -eq 0 ] && [ -d "$LOCK_DIR" ]; then
                    local lock_mtime now_epoch age
                    lock_mtime="$(stat -f %m "$LOCK_DIR" 2>/dev/null || echo 0)"
                    now_epoch="$(date +%s)"
                    age=$((now_epoch - lock_mtime))
                    if [ "$lock_mtime" -gt 0 ] && [ "$age" -gt 7200 ]; then
                        stale=1
                    fi
                fi
                if [ "$stale" -eq 1 ]; then
                    echo "==> Recovering stale environment lock ($LOCK_DIR)..."
                    rm -f "$LOCK_DIR/pid" 2>/dev/null || true
                    rmdir "$LOCK_DIR" 2>/dev/null || true
                    continue
                fi
                if [ "$waited" -ge "$max_wait" ]; then
                    echo "ERROR: Timed out waiting for environment lock $LOCK_DIR (held by PID ${lock_pid:-unknown})." >&2
                    exit 1
                fi
                if [ "$waited" -eq 0 ]; then
                    echo "==> Waiting for another Fieldglass / DIPSStudio installer (PID ${lock_pid:-unknown}) to finish..."
                fi
                sleep 2
                waited=$((waited + 2))
            done
            printf '%s\n' "$$" > "$LOCK_DIR/pid"
            trap 'rm -f "$LOCK_DIR/pid" 2>/dev/null || true; rmdir "$LOCK_DIR" 2>/dev/null || true' EXIT INT TERM
        }
        acquire_env_lock

        if [ ! -x "$PYTHON" ]; then
            echo "==> Creating isolated virtual environment..."
            if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                echo "    Using uv: $UV_BIN"
                "$UV_BIN" venv --seed --python 3.11 "$ENV_ROOT" \
                    || "$UV_BIN" venv --seed "$ENV_ROOT" \
                    || "$UV_BIN" venv "$ENV_ROOT"
            elif [ -n "$BOOTSTRAP_PY" ] && [ -x "$BOOTSTRAP_PY" ]; then
                echo "    Using Python: $BOOTSTRAP_PY"
                "$BOOTSTRAP_PY" -m venv "$ENV_ROOT"
            else
                echo "ERROR: Neither uv nor a bootstrap Python 3 executable was found." >&2
                exit 1
            fi
        else
            echo "==> Reusing existing environment: $PYTHON"
        fi

        echo "==> Installing\(upgrade ? " / upgrading" : "") core microscopy suite (PyTorch MPS, CellposeSAM, Spotiflow, Scientific I/O)..."
        if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
            "$UV_BIN" pip install --python "$PYTHON" \(upgradeFlag) \(pkgArgs)
        else
            "$PYTHON" -m pip install --upgrade pip
            "$PYTHON" -m pip install \(upgradeFlag) \(pkgArgs)
        fi

        if [ -n "$DIPS_SRC" ]; then
            if [ -f "$DIPS_SRC" ] && [[ "$DIPS_SRC" == *.whl ]]; then
                echo "==> Installing DIPS wheel from: $DIPS_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" \(upgradeFlag) "$DIPS_SRC"
                else
                    "$PYTHON" -m pip install \(upgradeFlag) "$DIPS_SRC"
                fi
            elif [ -d "$DIPS_SRC" ] && { [ -f "$DIPS_SRC/pyproject.toml" ] || [ -f "$DIPS_SRC/setup.py" ]; }; then
                echo "==> Installing editable DIPS package from: $DIPS_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" --no-build-isolation -e "$DIPS_SRC" \
                        || "$UV_BIN" pip install --python "$PYTHON" -e "$DIPS_SRC"
                else
                    "$PYTHON" -m pip install --no-build-isolation -e "$DIPS_SRC" \
                        || "$PYTHON" -m pip install -e "$DIPS_SRC"
                fi
            else
                echo "WARNING: Optional DIPS path '$DIPS_SRC' is neither a .whl file nor a folder with pyproject.toml/setup.py — skipping dips."
            fi
        fi

        echo ""
        echo "==> Verification"
        "$PYTHON" - <<'PY'
        import importlib.metadata, os, sys
        def ver(pkg):
            try:
                return importlib.metadata.version(pkg)
            except Exception:
                return "not installed"
        mps = False
        try:
            import torch
            mps = bool(getattr(torch.backends, "mps", None) and torch.backends.mps.is_available())
        except Exception as exc:
            print(f"torch import warning: {exc}")
        print(f"Python:    {sys.version.split()[0]} ({sys.executable})")
        print(f"PyTorch:   {ver('torch')} (MPS available: {mps})")
        print(f"Cellpose:  {ver('cellpose')}")
        print(f"Spotiflow: {ver('spotiflow')}")
        print(f"DIPS pkg:  {ver('dips')}")
        PY
        if [ -x "$DIPS_BIN" ]; then
            echo "DIPS CLI:  $DIPS_BIN"
        else
            echo "DIPS CLI:  not installed (optional — configure Local dips Repo to install)"
        fi
        echo "==> Done."
        """
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func pythonStringLiteral(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "'\(escaped)'"
    }

    // MARK: - Numeric / PEP 440 Version Comparator

    private struct ParsedVersion: Comparable {
        let epoch: Int
        let release: [Int]
        let stageRank: Int // -2 = dev, -1 = a/b/rc, 0 = final, 1 = post
        let stageNumber: Int

        init(_ raw: String) {
            var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if s.hasPrefix("v") {
                s.removeFirst()
            }
            // Drop local version identifier (+cpu, +cu121, etc.)
            if let plus = s.firstIndex(of: "+") {
                s = String(s[..<plus])
            }

            // Optional epoch (e.g. 1!2.0.0)
            var parsedEpoch = 0
            if let bang = s.firstIndex(of: "!"), let ep = Int(s[..<bang]) {
                parsedEpoch = ep
                s = String(s[s.index(after: bang)...])
            }
            self.epoch = parsedEpoch

            // Split leading numeric dot-separated segments from any pre/post/dev suffix
            var segments: [Int] = []
            var suffix = ""
            let parts = s.split(separator: ".", omittingEmptySubsequences: false)
            var foundNonPureNumeric = false
            for (idx, part) in parts.enumerated() {
                if !foundNonPureNumeric, let num = Int(part) {
                    segments.append(num)
                } else {
                    if !foundNonPureNumeric {
                        // Extract any leading digits before a tag like "0rc1" or "6a2"
                        let digits = part.prefix(while: \.isNumber)
                        if !digits.isEmpty, let num = Int(digits) {
                            segments.append(num)
                            let rest = part.dropFirst(digits.count)
                            suffix = ([String(rest)] + parts[(idx + 1)...].map(String.init)).joined(separator: ".")
                        } else {
                            suffix = parts[idx...].map(String.init).joined(separator: ".")
                        }
                        foundNonPureNumeric = true
                    }
                }
            }
            self.release = segments.isEmpty ? [0] : segments

            let cleanSuffix = suffix.trimmingCharacters(in: CharacterSet(charactersIn: ".-_"))
            if cleanSuffix.isEmpty {
                self.stageRank = 0
                self.stageNumber = 0
            } else if cleanSuffix.hasPrefix("post") {
                self.stageRank = 1
                self.stageNumber = Self.trailingInt(in: cleanSuffix)
            } else if cleanSuffix.hasPrefix("dev") {
                self.stageRank = -2
                self.stageNumber = Self.trailingInt(in: cleanSuffix)
            } else if cleanSuffix.hasPrefix("rc") {
                self.stageRank = -1
                self.stageNumber = 300_000 + Self.trailingInt(in: cleanSuffix)
            } else if cleanSuffix.hasPrefix("b") || cleanSuffix.hasPrefix("beta") {
                self.stageRank = -1
                self.stageNumber = 200_000 + Self.trailingInt(in: cleanSuffix)
            } else if cleanSuffix.hasPrefix("a") || cleanSuffix.hasPrefix("alpha") {
                self.stageRank = -1
                self.stageNumber = 100_000 + Self.trailingInt(in: cleanSuffix)
            } else {
                self.stageRank = 0
                self.stageNumber = 0
            }
        }

        private static func trailingInt(in text: String) -> Int {
            let digits = text.reversed().prefix(while: \.isNumber).reversed()
            return Int(String(digits)) ?? 0
        }

        static func < (lhs: ParsedVersion, rhs: ParsedVersion) -> Bool {
            if lhs.epoch != rhs.epoch { return lhs.epoch < rhs.epoch }
            let count = max(lhs.release.count, rhs.release.count)
            for i in 0..<count {
                let a = i < lhs.release.count ? lhs.release[i] : 0
                let b = i < rhs.release.count ? rhs.release[i] : 0
                if a != b { return a < b }
            }
            if lhs.stageRank != rhs.stageRank { return lhs.stageRank < rhs.stageRank }
            return lhs.stageNumber < rhs.stageNumber
        }
    }
}
