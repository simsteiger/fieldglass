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
    public let isEditable: Bool
    public let editableSourcePath: String?

    public var isInstalled: Bool { installedVersion != nil }

    public var hasUpdate: Bool {
        guard let installed = installedVersion, let latest = latestVersion else { return false }
        return ManagedPythonEnvironment.isNewerVersion(latest, than: installed)
    }

    public init(
        spec: ManagedPackageSpec,
        installedVersion: String?,
        latestVersion: String? = nil,
        isEditable: Bool = false,
        editableSourcePath: String? = nil
    ) {
        self.spec = spec
        self.installedVersion = installedVersion
        self.latestVersion = latestVersion
        self.isEditable = isEditable
        self.editableSourcePath = editableSourcePath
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

/// Validation result for an optional DIPS package source (GitHub URL, local repo folder, or wheel).
public enum DipsSourceValidation: Equatable, Sendable {
    case empty
    case validWheel(String)
    case validRepo(String)
    case validGitURL(String)
    case invalid(String)

    public var isValidForInstall: Bool {
        switch self {
        case .validWheel, .validRepo, .validGitURL: return true
        case .empty, .invalid: return false
        }
    }

    public var isInvalid: Bool {
        if case .invalid = self { return true }
        return false
    }
}

/// Errors thrown when preparing or launching a unified environment setup script.
public enum ManagedPythonEnvironmentError: LocalizedError, Sendable {
    case noBootstrapToolFound
    case failedToPrepareScript(String)
    case invalidDipsSource(String)

    public var errorDescription: String? {
        switch self {
        case .noBootstrapToolFound:
            return "Neither 'uv' nor a suitable Python 3 executable was found. Install Homebrew Python 3.11+ or uv (brew install uv) and retry."
        case .failedToPrepareScript(let reason):
            return "Could not prepare environment setup script: \(reason)"
        case .invalidDipsSource(let reason):
            return reason
        }
    }
}

/// Self-contained manager for the shared `~/.fieldglass/env` virtual environment used by Fieldglass and DIPSStudio.
public enum ManagedPythonEnvironment {
    public static let defaultGitHubDipsURL = "git+https://github.com/RippeLab/dips.git"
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
        ManagedPackageSpec(id: "dips", importName: "dips", role: "DIPS Pipeline CLI", required: false),
        ManagedPackageSpec(id: "dips-spatial", importName: "dips_spatial", role: "Spatial Registration & .fgspatial Plugin", required: false)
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
        var editableSources: [String: String?] = [:]
        var probeNote: String?

        if exists {
            if let probe = await runLocalProbe(pythonURL: pythonURL, packageIDs: corePackages.map(\.id)) {
                pythonVersion = probe.pythonVersion
                mpsAvailable = probe.mpsAvailable
                installedVersions = probe.installedVersions
                editableSources = probe.editableSources
            } else {
                probeNote = "Environment found at \(rootURL.path), but probing its Python interpreter failed."
            }
        } else {
            probeNote = "Unified environment is not installed yet."
        }

        var latestVersions: [String: String] = [:]
        var checkedPyPI = false
        if exists && checkPyPIUpdates {
            let coreSpecs = corePackages.filter(\.required)
            let requirements = coreSpecs.map(\.pipRequirement)
            if let proposed = await checkSolverUpgrades(
                pythonURL: pythonURL,
                uvURL: findUV(),
                requirements: requirements
            ) {
                latestVersions = resolveSolverLatestVersions(
                    coreSpecs: coreSpecs,
                    installedVersions: installedVersions,
                    proposedUpgrades: proposed
                )
                checkedPyPI = true
            } else {
                let offlineMsg = "Update check failed (offline or solver error) — showing local versions only."
                probeNote = probeNote.map { "\($0) \(offlineMsg)" } ?? offlineMsg
            }
        }

        let statuses = corePackages.map { spec in
            let isEditable = editableSources.keys.contains(spec.id)
            let editablePath = isEditable ? (editableSources[spec.id] ?? nil) : nil
            return ManagedPackageStatus(
                spec: spec,
                installedVersion: installedVersions[spec.id],
                latestVersion: latestVersions[spec.id],
                isEditable: isEditable,
                editableSourcePath: editablePath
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

    /// Validate a DIPS package source: `git+https://...`, `git+ssh://...`, `https://...`,
    /// an existing local repository directory (`pyproject.toml` / `setup.py`), or a `.whl` file.
    public static func validateDipsSourcePath(_ rawPath: String) -> DipsSourceValidation {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .empty
        }

        let lower = trimmed.lowercased()
        if lower.hasPrefix("git+https://") || lower.hasPrefix("git+ssh://") || lower.hasPrefix("https://") {
            let forbidden = CharacterSet.whitespacesAndNewlines
                .union(.controlCharacters)
                .union(CharacterSet(charactersIn: "'\"`;|&$<>()"))
            guard trimmed.rangeOfCharacter(from: forbidden) == nil else {
                return .invalid("URL contains unsupported spaces or shell characters.")
            }
            let isGitSSH = lower.hasPrefix("git+ssh://")
            let parseCandidate = lower.hasPrefix("git+") ? String(trimmed.dropFirst(4)) : trimmed
            guard let url = URL(string: parseCandidate),
                  let scheme = url.scheme?.lowercased(),
                  (isGitSSH ? scheme == "ssh" : scheme == "https"),
                  let host = url.host, !host.isEmpty,
                  url.path.count > 1 else {
                return .invalid("Enter a valid https://, git+https://, or git+ssh:// package URL.")
            }
            return .validGitURL(trimmed)
        }

        let expanded = NSString(string: trimmed).expandingTildeInPath
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: expanded, isDirectory: &isDir) else {
            return .invalid("Path does not exist: \(trimmed)")
        }
        if isDir.boolValue {
            let dirURL = URL(fileURLWithPath: expanded, isDirectory: true)
            let hasPyproject = fm.fileExists(atPath: dirURL.appendingPathComponent("pyproject.toml").path)
            let hasSetup = fm.fileExists(atPath: dirURL.appendingPathComponent("setup.py").path)
            if hasPyproject || hasSetup {
                return .validRepo(expanded)
            }
            return .invalid("Folder must contain pyproject.toml or setup.py.")
        } else if expanded.lowercased().hasSuffix(".whl") {
            return .validWheel(expanded)
        } else {
            return .invalid("Enter a git+https:// URL, a .whl file, or a DIPS repository folder.")
        }
    }

    /// Create or update `~/.fieldglass/env` strictly inside the isolated virtual environment, streaming live output.
    public static func startInstallOrUpdate(
        rootURL: URL = defaultRootURL,
        upgrade: Bool,
        installCore: Bool = true,
        dipsSourcePath: String? = nil,
        dipsSpatialSourcePath: String? = nil,
        onOutput: @escaping @Sendable (String) -> Void
    ) throws -> DIPSRunningProcess {
        let uvURL = findUV()
        let bootstrapPython = findBootstrapPython()
        let existingPython = rootURL.appendingPathComponent("bin/python")
        let envExists = FileManager.default.isExecutableFile(atPath: existingPython.path)

        if !envExists && uvURL == nil && bootstrapPython == nil {
            throw ManagedPythonEnvironmentError.noBootstrapToolFound
        }

        let trimmedDips = dipsSourcePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let validation = validateDipsSourcePath(trimmedDips)
        if case .invalid(let reason) = validation {
            throw ManagedPythonEnvironmentError.invalidDipsSource(reason)
        }

        let trimmedSpatial = dipsSpatialSourcePath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let spatialValidation = validateDipsSourcePath(trimmedSpatial)
        if case .invalid(let reason) = spatialValidation {
            throw ManagedPythonEnvironmentError.invalidDipsSource("dips-spatial source: \(reason)")
        }

        if !installCore && !validation.isValidForInstall && !spatialValidation.isValidForInstall {
            throw ManagedPythonEnvironmentError.invalidDipsSource(
                "Provide a git+https:// URL, local repository folder, or .whl file first."
            )
        }

        let parentDir = rootURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        } catch {
            throw ManagedPythonEnvironmentError.failedToPrepareScript(error.localizedDescription)
        }

        let corePyPI = corePackages.filter(\.required).map(\.pipRequirement)
        let resolvedDips: String
        switch validation {
        case .validGitURL(let urlStr):
            resolvedDips = urlStr
        case .validRepo(let path), .validWheel(let path):
            resolvedDips = path
        case .empty, .invalid:
            resolvedDips = ""
        }

        let resolvedSpatial: String?
        switch spatialValidation {
        case .validGitURL(let urlStr):
            resolvedSpatial = urlStr
        case .validRepo(let path), .validWheel(let path):
            resolvedSpatial = path
        case .empty, .invalid:
            resolvedSpatial = nil
        }

        let script = buildSetupScript(
            rootURL: rootURL,
            uvURL: uvURL,
            bootstrapPython: bootstrapPython,
            corePyPIPackages: corePyPI,
            upgrade: upgrade,
            installCore: installCore,
            dipsSourcePath: resolvedDips,
            dipsSpatialSourcePath: resolvedSpatial
        )

        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fieldglass-env-setup-\(UUID().uuidString).sh")
        do {
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        } catch {
            throw ManagedPythonEnvironmentError.failedToPrepareScript(error.localizedDescription)
        }

        do {
            return try DIPSRunner.start(
                executable: URL(fileURLWithPath: "/bin/bash"),
                arguments: [scriptURL.path],
                workingDirectory: parentDir,
                onOutput: onOutput
            )
        } catch {
            try? FileManager.default.removeItem(at: scriptURL)
            throw error
        }
    }

    /// Compare two PEP 440 / dotted version strings numerically. Returns `true` iff `latest > installed`.
    public static func isNewerVersion(_ latest: String, than installed: String) -> Bool {
        let lhs = ParsedVersion(latest)
        let rhs = ParsedVersion(installed)
        return lhs > rhs
    }

    /// Normalize a Python distribution name per PEP 503 (lowercase, `_` / `.` runs collapsed to `-`).
    public static func normalizePackageName(_ name: String) -> String {
        name
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: #"[-_.]+"#, with: "-", options: .regularExpression)
    }

    /// Parse `uv pip install --upgrade --dry-run` combined stdout+stderr for proposed package installs/upgrades.
    /// Matches lines of the form ` + package==version` and returns `[normalizedPackageName: version]`.
    public static func parseUVDryRunUpgrades(_ output: String) -> [String: String] {
        guard let regex = try? NSRegularExpression(pattern: #"^\s*\+\s+([A-Za-z0-9._-]+)==([^\s]+)"#) else {
            return [:]
        }
        var proposed: [String: String] = [:]
        let normalized = output
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for line in normalized.components(separatedBy: "\n") {
            let nsLine = line as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            guard let match = regex.firstMatch(in: line, range: range), match.numberOfRanges >= 3 else {
                continue
            }
            let rawName = nsLine.substring(with: match.range(at: 1))
            let rawVersion = nsLine.substring(with: match.range(at: 2))
            if !rawName.isEmpty && !rawVersion.isEmpty {
                proposed[normalizePackageName(rawName)] = rawVersion
            }
        }
        return proposed
    }

    /// Parse JSON from `python -m pip install --upgrade --dry-run --quiet --report -` into `[normalizedPackageName: version]`.
    /// Returns `nil` when `data` is not a valid pip dry-run JSON report.
    public static func parsePipReportUpgrades(_ data: Data) -> [String: String]? {
        let decodeReport: (Data) -> PipDryRunReport? = { payload in
            try? JSONDecoder().decode(PipDryRunReport.self, from: payload)
        }

        let report: PipDryRunReport
        if let direct = decodeReport(data) {
            report = direct
        } else if let text = String(data: data, encoding: .utf8),
                  let start = text.firstIndex(of: "{"),
                  let end = text.lastIndex(of: "}"),
                  start <= end,
                  let sliced = decodeReport(Data(text[start...end].utf8)) {
            report = sliced
        } else {
            return nil
        }

        guard let entries = report.install else { return nil }
        var proposed: [String: String] = [:]
        for entry in entries {
            guard let rawName = entry.metadata?.name,
                  let rawVersion = entry.metadata?.version,
                  !rawName.isEmpty,
                  !rawVersion.isEmpty else {
                continue
            }
            proposed[normalizePackageName(rawName)] = rawVersion
        }
        return proposed
    }

    /// Combine installed venv package versions with solver-proposed upgrades so `latestVersion`
    /// agrees 100% with `Update All Packages` (zero phantom updates for Python-version-constrained packages).
    public static func resolveSolverLatestVersions(
        coreSpecs: [ManagedPackageSpec] = corePackages.filter(\.required),
        installedVersions: [String: String],
        proposedUpgrades: [String: String]
    ) -> [String: String] {
        var latest: [String: String] = [:]
        for spec in coreSpecs {
            guard let installed = installedVersions[spec.id] else { continue }
            let normKey = normalizePackageName(spec.id)
            if let proposed = proposedUpgrades[normKey], isNewerVersion(proposed, than: installed) {
                latest[spec.id] = proposed
            } else {
                latest[spec.id] = installed
            }
        }
        return latest
    }

    /// Parses a PEP 610 `direct_url.json` payload to detect editable (`pip install -e`) installations
    /// and resolve their local source path (`file://...`).
    public static func parseDirectURLJSON(_ data: Data) -> (isEditable: Bool, sourcePath: String?) {
        struct DirectURLPayload: Decodable {
            struct DirInfo: Decodable {
                let editable: Bool?
            }
            let url: String?
            let dir_info: DirInfo?
        }
        guard let payload = try? JSONDecoder().decode(DirectURLPayload.self, from: data),
              payload.dir_info?.editable == true else {
            return (false, nil)
        }
        guard let rawURL = payload.url?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty else {
            return (true, nil)
        }
        if let parsed = URL(string: rawURL), parsed.isFileURL {
            return (true, parsed.path)
        }
        if rawURL.hasPrefix("file://") {
            let stripped = String(rawURL.dropFirst("file://".count))
            return (true, stripped.removingPercentEncoding ?? stripped)
        }
        return (true, rawURL)
    }

    /// Scans a Python `site-packages` directory for a distribution's PEP 610 `*.dist-info/direct_url.json`.
    public static func detectEditableInstall(
        packageID: String,
        sitePackagesURL: URL
    ) -> (isEditable: Bool, sourcePath: String?) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: sitePackagesURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return (false, nil)
        }
        let targetNorm = normalizePackageName(packageID)
        for entry in entries where entry.lastPathComponent.hasSuffix(".dist-info") {
            let stem = String(entry.lastPathComponent.dropLast(".dist-info".count))
            let distName = stem.split(separator: "-", maxSplits: 1).first.map(String.init) ?? stem
            guard normalizePackageName(distName) == targetNorm else { continue }
            let directURLFile = entry.appendingPathComponent("direct_url.json")
            guard let data = try? Data(contentsOf: directURLFile) else { continue }
            return parseDirectURLJSON(data)
        }
        return (false, nil)
    }

    // MARK: - Private Helpers

    private struct LocalProbeResult: Sendable {
        let pythonVersion: String?
        let mpsAvailable: Bool
        let installedVersions: [String: String]
        let editableSources: [String: String?]
    }

    private struct LocalProbePayload: Decodable {
        struct EditableInfo: Decodable {
            let editable: Bool?
            let source_path: String?
        }
        let python: String?
        let mps: Bool?
        let packages: [String: String?]?
        let editable: [String: EditableInfo]?
    }

    private struct PipDryRunReport: Decodable {
        struct InstallEntry: Decodable {
            struct Metadata: Decodable {
                let name: String?
                let version: String?
            }
            let metadata: Metadata?
        }
        let install: [InstallEntry]?
    }

    private struct SubprocessOutput: Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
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
        import importlib.metadata, json, sys, urllib.parse, urllib.request
        pkgs = json.loads(\(pythonStringLiteral(pkgJSON)))
        versions = {}
        editable = {}
        for name in pkgs:
            try:
                dist = importlib.metadata.distribution(name)
                versions[name] = dist.version
                raw_du = dist.read_text("direct_url.json")
                if raw_du:
                    du = json.loads(raw_du)
                    dir_info = du.get("dir_info") if isinstance(du, dict) else None
                    if isinstance(dir_info, dict) and dir_info.get("editable") is True:
                        raw_url = du.get("url")
                        src_path = None
                        if isinstance(raw_url, str) and raw_url.startswith("file://"):
                            parsed = urllib.parse.urlparse(raw_url)
                            src_path = urllib.request.url2pathname(parsed.path)
                        elif isinstance(raw_url, str) and raw_url:
                            src_path = raw_url
                        editable[name] = {"editable": True, "source_path": src_path}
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
            "packages": versions,
            "editable": editable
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
                var editableSources: [String: String?] = [:]
                if let rawEditable = payload.editable {
                    for (k, info) in rawEditable where info.editable == true {
                        editableSources[k] = info.source_path
                    }
                }
                continuation.resume(returning: LocalProbeResult(
                    pythonVersion: payload.python,
                    mpsAvailable: payload.mps ?? false,
                    installedVersions: versions,
                    editableSources: editableSources
                ))
            }
        }
    }

    private static func runSubprocessWithTimeout(
        executable: URL,
        arguments: [String],
        extraEnvironment: [String: String],
        timeoutSeconds: Double
    ) async -> SubprocessOutput? {
        final class TimeoutState: @unchecked Sendable {
            private let lock = NSLock()
            private var didTimeout = false

            func markTimedOut() {
                lock.withLock { didTimeout = true }
            }

            var isTimedOut: Bool {
                lock.withLock { didTimeout }
            }
        }

        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = executable
                proc.arguments = arguments
                var env = ProcessInfo.processInfo.environment
                for (k, v) in extraEnvironment {
                    env[k] = v
                }
                proc.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardInput = FileHandle.nullDevice
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(returning: nil)
                    return
                }

                let timeoutState = TimeoutState()
                let pid = proc.processIdentifier
                let timer = DispatchWorkItem {
                    timeoutState.markTimedOut()
                    DIPSRunningProcess.terminateProcessTree(rootPID: pid, immediateKillGraceSeconds: 1.0)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timer)

                final class DataBox: @unchecked Sendable {
                    var data = Data()
                }
                let errBox = DataBox()
                let errGroup = DispatchGroup()
                errGroup.enter()
                DispatchQueue.global(qos: .utility).async {
                    errBox.data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    errGroup.leave()
                }

                let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()
                timer.cancel()
                errGroup.wait()

                continuation.resume(returning: SubprocessOutput(
                    exitCode: proc.terminationStatus,
                    stdout: outData,
                    stderr: errBox.data,
                    timedOut: timeoutState.isTimedOut
                ))
            }
        }
    }

    private static func checkSolverUpgrades(
        pythonURL: URL,
        uvURL: URL?,
        requirements: [String]
    ) async -> [String: String]? {
        if let uvURL {
            guard let result = await runSubprocessWithTimeout(
                executable: uvURL,
                arguments: ["pip", "install", "--python", pythonURL.path, "--upgrade", "--dry-run"] + requirements,
                extraEnvironment: [
                    "NO_COLOR": "1",
                    "FORCE_COLOR": "0",
                    "CLICOLOR": "0"
                ],
                timeoutSeconds: 30.0
            ), !result.timedOut, result.exitCode == 0 else {
                return nil
            }
            let outText = String(data: result.stdout, encoding: .utf8) ?? ""
            let errText = String(data: result.stderr, encoding: .utf8) ?? ""
            return parseUVDryRunUpgrades(outText + "\n" + errText)
        } else {
            guard let result = await runSubprocessWithTimeout(
                executable: pythonURL,
                arguments: ["-m", "pip", "install", "--upgrade", "--dry-run", "--quiet", "--report", "-"] + requirements,
                extraEnvironment: [
                    "NO_COLOR": "1",
                    "FORCE_COLOR": "0",
                    "PIP_DISABLE_PIP_VERSION_CHECK": "1"
                ],
                timeoutSeconds: 45.0
            ), !result.timedOut, result.exitCode == 0 else {
                return nil
            }
            return parsePipReportUpgrades(result.stdout)
        }
    }

    public static func buildSetupScript(
        rootURL: URL,
        uvURL: URL?,
        bootstrapPython: URL?,
        corePyPIPackages: [String],
        upgrade: Bool,
        installCore: Bool = true,
        dipsSourcePath: String,
        dipsSpatialSourcePath: String? = nil
    ) -> String {
        let qRoot = shellQuote(rootURL.path)
        let qUV = uvURL.map { shellQuote($0.path) } ?? "''"
        let qBootstrap = bootstrapPython.map { shellQuote($0.path) } ?? "''"
        let qDipsSrc = shellQuote(dipsSourcePath)
        let qSpatialSrc = shellQuote(dipsSpatialSourcePath ?? "")
        let upgradeFlag = upgrade ? "--upgrade" : ""
        let pkgArgs = corePyPIPackages.map(shellQuote).joined(separator: " ")

        let coreInstallBlock: String
        if installCore {
            coreInstallBlock = """
            echo "==> Installing\(upgrade ? " / upgrading" : "") core microscopy suite (PyTorch MPS, CellposeSAM, Spotiflow, Scientific I/O)..."
            if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                "$UV_BIN" pip install --python "$PYTHON" \(upgradeFlag) \(pkgArgs)
            else
                "$PYTHON" -m pip install --upgrade pip
                "$PYTHON" -m pip install \(upgradeFlag) \(pkgArgs)
            fi
            """
        } else {
            coreInstallBlock = """
            echo "==> Skipping core package reinstall (installing package source into existing suite)..."
            """
        }

        return """
        #!/usr/bin/env bash
        set -euo pipefail
        export PYTORCH_ENABLE_MPS_FALLBACK=1
        export PYTHONUNBUFFERED=1

        ENV_ROOT=\(qRoot)
        ENV_PARENT="$(dirname "$ENV_ROOT")"
        LOCK_DIR="$ENV_PARENT/.env.lock"
        LOCK_ACQUIRED=0
        CLEANED_UP=0

        cleanup() {
            if [ "$CLEANED_UP" -eq 1 ]; then
                return
            fi
            CLEANED_UP=1
            if [ "$LOCK_ACQUIRED" -eq 1 ]; then
                rm -f "$LOCK_DIR/pid" 2>/dev/null || true
                rmdir "$LOCK_DIR" 2>/dev/null || rm -rf "$LOCK_DIR" 2>/dev/null || true
            fi
            rm -f "$0" 2>/dev/null || true
        }
        trap cleanup EXIT INT TERM

        PYTHON="$ENV_ROOT/bin/python"
        DIPS_BIN="$ENV_ROOT/bin/dips"
        UV_BIN=\(qUV)
        BOOTSTRAP_PY=\(qBootstrap)
        DIPS_SRC=\(qDipsSrc)
        DIPS_SPATIAL_SRC=\(qSpatialSrc)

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
                if [ "$stale" -eq 0 ] && [ -z "$lock_pid" ] && [ "$waited" -ge 5 ]; then
                    stale=1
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
                    rmdir "$LOCK_DIR" 2>/dev/null || rm -rf "$LOCK_DIR" 2>/dev/null || true
                    continue
                fi
                if [ "$waited" -ge "$max_wait" ]; then
                    echo "ERROR: Timed out waiting for environment lock $LOCK_DIR (held by PID ${lock_pid:-unknown})." >&2
                    exit 1
                fi
                if [ "$waited" -eq 0 ]; then
                    echo "==> Waiting for another Fieldglass / DIPSStudio installer (PID ${lock_pid:-unknown}) to finish..."
                fi
                sleep 1
                waited=$((waited + 1))
            done
            LOCK_ACQUIRED=1
            printf '%s\\n' "$$" > "$LOCK_DIR/pid"
        }
        acquire_env_lock

        if [ ! -x "$PYTHON" ]; then
            echo "==> Creating isolated virtual environment..."
            if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                echo "    Using uv: $UV_BIN"
                "$UV_BIN" venv --seed --python 3.11 "$ENV_ROOT" \\
                    || "$UV_BIN" venv --seed "$ENV_ROOT" \\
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

        \(coreInstallBlock)

        if [ -n "$DIPS_SRC" ]; then
            if [[ "$DIPS_SRC" == git+https://* ]] || [[ "$DIPS_SRC" == git+ssh://* ]] || [[ "$DIPS_SRC" == https://* ]]; then
                echo "==> Installing DIPS from URL: $DIPS_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" \(upgradeFlag) "$DIPS_SRC"
                else
                    "$PYTHON" -m pip install \(upgradeFlag) "$DIPS_SRC"
                fi
            elif [ -f "$DIPS_SRC" ] && [[ "$DIPS_SRC" == *.whl ]]; then
                echo "==> Installing DIPS wheel from: $DIPS_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" \(upgradeFlag) "$DIPS_SRC"
                else
                    "$PYTHON" -m pip install \(upgradeFlag) "$DIPS_SRC"
                fi
            elif [ -d "$DIPS_SRC" ] && { [ -f "$DIPS_SRC/pyproject.toml" ] || [ -f "$DIPS_SRC/setup.py" ]; }; then
                echo "==> Installing editable DIPS package from: $DIPS_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" --no-build-isolation -e "$DIPS_SRC" \\
                        || "$UV_BIN" pip install --python "$PYTHON" -e "$DIPS_SRC"
                else
                    "$PYTHON" -m pip install --no-build-isolation -e "$DIPS_SRC" \\
                        || "$PYTHON" -m pip install -e "$DIPS_SRC"
                fi
            else
                echo "ERROR: DIPS source '$DIPS_SRC' is not a valid git+https:// / git+ssh:// URL, .whl file, or folder with pyproject.toml/setup.py." >&2
                exit 1
            fi
        fi

        if [ -n "$DIPS_SPATIAL_SRC" ]; then
            if [[ "$DIPS_SPATIAL_SRC" == git+https://* ]] || [[ "$DIPS_SPATIAL_SRC" == git+ssh://* ]] || [[ "$DIPS_SPATIAL_SRC" == https://* ]]; then
                echo "==> Installing dips-spatial from URL: $DIPS_SPATIAL_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" \(upgradeFlag) "$DIPS_SPATIAL_SRC"
                else
                    "$PYTHON" -m pip install \(upgradeFlag) "$DIPS_SPATIAL_SRC"
                fi
            elif [ -f "$DIPS_SPATIAL_SRC" ] && [[ "$DIPS_SPATIAL_SRC" == *.whl ]]; then
                echo "==> Installing dips-spatial wheel from: $DIPS_SPATIAL_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" \(upgradeFlag) "$DIPS_SPATIAL_SRC"
                else
                    "$PYTHON" -m pip install \(upgradeFlag) "$DIPS_SPATIAL_SRC"
                fi
            elif [ -d "$DIPS_SPATIAL_SRC" ] && { [ -f "$DIPS_SPATIAL_SRC/pyproject.toml" ] || [ -f "$DIPS_SPATIAL_SRC/setup.py" ]; }; then
                echo "==> Installing editable dips-spatial package from: $DIPS_SPATIAL_SRC"
                if [ -n "$UV_BIN" ] && [ -x "$UV_BIN" ]; then
                    "$UV_BIN" pip install --python "$PYTHON" --no-build-isolation -e "$DIPS_SPATIAL_SRC" \\
                        || "$UV_BIN" pip install --python "$PYTHON" -e "$DIPS_SPATIAL_SRC"
                else
                    "$PYTHON" -m pip install --no-build-isolation -e "$DIPS_SPATIAL_SRC" \\
                        || "$PYTHON" -m pip install -e "$DIPS_SPATIAL_SRC"
                fi
            else
                echo "ERROR: dips-spatial source '$DIPS_SPATIAL_SRC' is not a valid git+https:// / git+ssh:// URL, .whl file, or folder with pyproject.toml/setup.py." >&2
                exit 1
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
        print(f"Python:       {sys.version.split()[0]} ({sys.executable})")
        print(f"PyTorch:      {ver('torch')} (MPS available: {mps})")
        print(f"Cellpose:     {ver('cellpose')}")
        print(f"Spotiflow:    {ver('spotiflow')}")
        print(f"DIPS pkg:     {ver('dips')}")
        print(f"dips-spatial: {ver('dips-spatial')}")
        PY
        if [ -x "$DIPS_BIN" ]; then
            echo "DIPS CLI:  $DIPS_BIN"
        else
            echo "DIPS CLI:  not installed (optional — configure DIPS package source to install)"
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
