import Foundation
import Observation
import FieldglassCore

/// Live in-app `dips` run: option state, exact shell preview, streamed console and cancellation.
@MainActor
@Observable
final class DIPSRunnerSession {
    static let executableKey = "FGDipsExecutablePath"

    var kind: DIPSCommandKind = .process
    var options = DIPSCommandOptions()
    var inputPath = ""
    private(set) var executableOverride = UserDefaults.standard.string(forKey: DIPSRunnerSession.executableKey) ?? ""

    private(set) var console = ""
    private(set) var isRunning = false
    private(set) var startedAt: Date?
    private(set) var finishedAt: Date?
    private(set) var exitCode: Int32?
    private(set) var wasCancelled = false
    private(set) var launchError: String?
    @ObservationIgnored private var process: DIPSRunningProcess?
    @ObservationIgnored private var runToken = 0

    var succeeded: Bool { exitCode == 0 && !wasCancelled }

    // MARK: Setup

    func setExecutableOverride(_ path: String) {
        executableOverride = path
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.executableKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: Self.executableKey)
        }
    }

    var executable: URL? {
        let trimmed = executableOverride.trimmingCharacters(in: .whitespaces)
        return DIPSRunner.findExecutable(overridePath: trimmed.isEmpty ? nil : (trimmed as NSString).expandingTildeInPath)
    }

    var inputURL: URL {
        URL(fileURLWithPath: (inputPath as NSString).expandingTildeInPath)
    }

    var arguments: [String] {
        DIPSRunner.buildArguments(kind: kind, inputURL: inputURL, options: options)
    }

    var commandPreview: String {
        DIPSRunner.shellPreview(executable: executable, arguments: arguments)
    }

    /// Pre-selects a step and fills a sensible input path (only while idle and never over a user edit).
    func prepare(kind newKind: DIPSCommandKind, bundle: ChannelBundle?) {
        guard !isRunning else { return }
        kind = newKind
        let suggested = Self.defaultInput(for: newKind, bundle: bundle)
        if inputPath.isEmpty || inputPath == lastSuggested { inputPath = suggested ?? inputPath }
        lastSuggested = suggested ?? lastSuggested
    }

    @ObservationIgnored private var lastSuggested = ""

    static func defaultInput(for kind: DIPSCommandKind, bundle: ChannelBundle?) -> String? {
        guard let b = bundle else { return nil }
        if let o = b.dipsOverview {
            switch kind {
            case .process: return o.experimentRoot.path
            default: return (o.projectionRoot ?? o.experimentRoot).path
            }
        }
        return b.sourceDirectory.path
    }

    // MARK: Run

    func start() {
        guard !isRunning else { return }
        launchError = nil
        guard let exe = executable else {
            launchError = "dips executable not found. Set its path below (e.g. …/.venv/bin/dips)."
            return
        }
        guard !inputPath.trimmingCharacters(in: .whitespaces).isEmpty else {
            launchError = "Choose an input folder or file first."
            return
        }
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: inputURL.path, isDirectory: &isDir)
        guard exists else {
            launchError = "Input path does not exist: \(inputURL.path)"
            return
        }
        let workDir = isDir.boolValue ? inputURL : inputURL.deletingLastPathComponent()
        let args = arguments
        console = "$ \(DIPSRunner.shellPreview(executable: exe, arguments: args))\n"
        exitCode = nil
        wasCancelled = false
        finishedAt = nil
        startedAt = Date()
        isRunning = true
        runToken += 1
        let token = runToken
        do {
            let proc = try DIPSRunner.start(executable: exe, arguments: args, workingDirectory: workDir) { [weak self] chunk in
                Task { @MainActor in self?.append(chunk, token: token) }
            }
            process = proc
            Task { [weak self] in
                let code = await proc.waitForExit()
                // Let the pipe's last readability callbacks land before reporting completion.
                try? await Task.sleep(for: .milliseconds(150))
                self?.finish(code: code, token: token)
            }
        } catch {
            isRunning = false
            finishedAt = Date()
            launchError = error.localizedDescription
        }
    }

    func cancel() {
        guard isRunning else { return }
        wasCancelled = true
        console += "\n⏹ Cancel requested (SIGTERM)…\n"
        process?.cancel()
    }

    private func append(_ raw: String, token: Int) {
        guard token == runToken else { return }
        let chunk = raw.replacingOccurrences(of: "\r\n", with: "\n")
        for ch in chunk {
            if ch == "\r" {
                // Progress bars rewrite their line.
                if let nl = console.lastIndex(of: "\n") {
                    console.removeSubrange(console.index(after: nl)...)
                } else {
                    console = ""
                }
            } else {
                console.append(ch)
            }
        }
        if console.count > 80_000 {
            console = "… (older output trimmed)\n" + String(console.suffix(60_000))
        }
    }

    private func finish(code: Int32, token: Int) {
        guard token == runToken else { return }
        exitCode = code
        isRunning = false
        finishedAt = Date()
        process = nil
        if code == 0, !wasCancelled {
            // New files on disk: the folder / stage / overview caches are stale.
            ChannelLoader.invalidateCaches()
            console += "\n✓ Finished (exit 0)\n"
        } else {
            console += "\n✗ \(wasCancelled ? "Cancelled" : "Failed") (exit \(code))\n"
        }
    }
}
