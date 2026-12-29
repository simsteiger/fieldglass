import Foundation
import Observation
import FieldglassCore

/// Live in-app `dips` & multi-run Spotiflow runner: option state, batch queue, exact preview, streamed console and cancellation.
@MainActor
@Observable
final class DIPSRunnerSession {
    static let executableKey = "FGDipsExecutablePath"
    static let spotiflowPythonKey = "FGSpotiflowPythonPath"
    static let cellposePythonKey = "FGCellposePythonPath"
    static let zprojectMethods: [String] = ["maximum", "mean", "median", "sum", "minimum", "std", "variance"]
    private static let nonPythonReadableExtensions: Set<String> = [
        "zarr", "nrrd", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi", "heic", "heif", "webp", "jp2"
    ]

    var kind: DIPSCommandKind = .process
    var options = DIPSCommandOptions()
    /// Single-method projection choice strictly for `.zproject` (decoupled from `.process`'s comma-separated `options.projection`).
    var zprojectMethod: String = "maximum"
    var inputPath = ""
    private(set) var executableOverride = UserDefaults.standard.string(forKey: DIPSRunnerSession.executableKey) ?? ""
    private(set) var supportsStitchBorderCrop = false
    @ObservationIgnored private var probedBorderCropExecutablePath: String?

    // MARK: Multi-Run Spotiflow Batch State
    var spotiflowRuns: [SpotiflowRunConfig] = []
    var spotiflowOutputPath = ""
    var spotiflowROIScope: ROIRunScope = .fullImage
    var autoAttachSpotiflowResults = true
    var lastSpotiflowDidAutoAttach = false
    private(set) var lastSpotiflowOutputURL: URL?
    private(set) var lastSpotiflowLoadToken: Int?
    private(set) var spotiflowPythonOverride = UserDefaults.standard.string(forKey: DIPSRunnerSession.spotiflowPythonKey) ?? ""

    // MARK: Standalone Cellpose (Any Image / Single ROI / Batch Multi-ROI) State
    var cellposeConfig = CellposeRunConfig()
    var cellposeOutputMaskPath = ""
    var autoAttachCellposeMask = true
    var lastCellposeDidAutoAttach = false
    private(set) var lastCellposeOutputMaskURL: URL?
    private(set) var lastCellposeOutputMode: CellposeOutputMode = .addNewLayer
    private(set) var lastCellposeLayerName: String = "CellposeSAM"
    private(set) var lastCellposeScopeLabel: String = "Full Image"
    private(set) var lastCellposeLoadToken: Int?
    private(set) var lastRunSourceLoadToken: Int?
    private(set) var lastCellposeModelName: String?
    private(set) var lastCellposeObjectCount: Int?
    private(set) var cellposePythonOverride = UserDefaults.standard.string(forKey: DIPSRunnerSession.cellposePythonKey) ?? ""
    @ObservationIgnored private var cellposePrimaryChannelInitialized = false
    @ObservationIgnored private var userPickedCustomCellposePath = false
    @ObservationIgnored private var preparedDenoiseSourceFolder: String?
    @ObservationIgnored private var preparedExperimentRootPath: String?
    private final class StagedTempFileHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var url: URL?

        func replace(with newURL: URL?) {
            let previous: URL? = lock.withLock {
                let old = url
                url = newURL
                return old
            }
            if let previous, previous != newURL {
                try? FileManager.default.removeItem(at: previous)
            }
        }

        func clearAndDelete() {
            let previous: URL? = lock.withLock {
                let old = url
                url = nil
                return old
            }
            if let previous {
                try? FileManager.default.removeItem(at: previous)
            }
        }
    }

    @ObservationIgnored private let stagedTempTIFFHolder = StagedTempFileHolder()
    @ObservationIgnored var onCellposeSucceeded: (@MainActor (URL, CellposeOutputMode, String, String, String, Int?) -> Void)?
    @ObservationIgnored var onSpotiflowSucceeded: (@MainActor (URL, Int) -> Void)?

    deinit {
        stagedTempTIFFHolder.clearAndDelete()
    }

    private(set) var console = ""
    private(set) var isRunning = false
    private(set) var startedAt: Date?
    private(set) var finishedAt: Date?
    private(set) var exitCode: Int32?
    var lastCompletedKind: DIPSCommandKind?
    private(set) var wasCancelled = false
    private(set) var launchError: String?
    @ObservationIgnored private var process: DIPSRunningProcess?
    @ObservationIgnored private var runToken = 0
    @ObservationIgnored private var pendingDatasetReset = false

    var succeeded: Bool { exitCode == 0 && !wasCancelled }

    /// Clears stale per-dataset Spotiflow channel lists & previous run results when opening a new image.
    func resetForNewDataset() {
        guard !isRunning else {
            pendingDatasetReset = true
            return
        }
        pendingDatasetReset = false
        inputPath = ""
        lastSuggested = ""
        lastSuggestedSpotsOut = ""
        spotiflowRuns = []
        spotiflowOutputPath = ""
        spotiflowROIScope = .fullImage
        lastSpotiflowOutputURL = nil
        lastSpotiflowDidAutoAttach = false
        lastSpotiflowLoadToken = nil
        cellposeConfig.roiScope = .fullImage
        cellposeConfig.secondaryChannelIndex = nil
        cellposeOutputMaskPath = ""
        lastCellposeOutputMaskURL = nil
        lastCellposeDidAutoAttach = false
        lastCellposeLoadToken = nil
        lastRunSourceLoadToken = nil
        lastCellposeModelName = nil
        lastCellposeObjectCount = nil
        cleanupStagedTempTIFF()
        cellposePrimaryChannelInitialized = false
        userPickedCustomCellposePath = false
        preparedDenoiseSourceFolder = nil
        preparedExperimentRootPath = nil
        lastSuggestedCellposeOut = ""
        lastCompletedKind = nil
        exitCode = nil
        wasCancelled = false
        launchError = nil
        console = ""
        startedAt = nil
        finishedAt = nil
    }

    // MARK: Setup

    @ObservationIgnored private var cachedExecutableKey: String?
    @ObservationIgnored private var cachedExecutableValue: URL?
    @ObservationIgnored private var cachedSpotiflowPythonKey: String?
    @ObservationIgnored private var cachedSpotiflowPythonValue: URL?
    @ObservationIgnored private var cachedCellposePythonKey: String?
    @ObservationIgnored private var cachedCellposePythonValue: URL?

    func setExecutableOverride(_ path: String) {
        executableOverride = path
        cachedExecutableKey = nil
        probedBorderCropExecutablePath = nil
        supportsStitchBorderCrop = false
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.executableKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: Self.executableKey)
        }
        refreshStitchOptionSupportIfNeeded()
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func setSpotiflowPythonOverride(_ path: String) {
        spotiflowPythonOverride = path
        cachedSpotiflowPythonKey = nil
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.spotiflowPythonKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: Self.spotiflowPythonKey)
        }
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func setCellposePythonOverride(_ path: String) {
        cellposePythonOverride = path
        cachedCellposePythonKey = nil
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.cellposePythonKey)
        } else {
            UserDefaults.standard.set(trimmed, forKey: Self.cellposePythonKey)
        }
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    /// Reloads CLI/Python override paths from `UserDefaults` when Preferences change in another window.
    func reloadOverridesFromDefaults() {
        let nextExec = UserDefaults.standard.string(forKey: Self.executableKey) ?? ""
        if executableOverride != nextExec {
            executableOverride = nextExec
            cachedExecutableKey = nil
            probedBorderCropExecutablePath = nil
            supportsStitchBorderCrop = false
            refreshStitchOptionSupportIfNeeded()
        }
        let nextSpot = UserDefaults.standard.string(forKey: Self.spotiflowPythonKey) ?? ""
        if spotiflowPythonOverride != nextSpot {
            spotiflowPythonOverride = nextSpot
            cachedSpotiflowPythonKey = nil
        }
        let nextCellpose = UserDefaults.standard.string(forKey: Self.cellposePythonKey) ?? ""
        if cellposePythonOverride != nextCellpose {
            cellposePythonOverride = nextCellpose
            cachedCellposePythonKey = nil
        }
    }

    var executable: URL? {
        let trimmed = executableOverride.trimmingCharacters(in: .whitespaces)
        if cachedExecutableKey == trimmed { return cachedExecutableValue }
        let resolved = DIPSRunner.findExecutable(overridePath: trimmed.isEmpty ? nil : (trimmed as NSString).expandingTildeInPath)
        cachedExecutableKey = trimmed
        cachedExecutableValue = resolved
        return resolved
    }

    var spotiflowPython: URL? {
        let trimmed = spotiflowPythonOverride.trimmingCharacters(in: .whitespaces)
        if cachedSpotiflowPythonKey == trimmed { return cachedSpotiflowPythonValue }
        let resolved = SpotiflowRunner.findPythonExecutable(overridePath: trimmed.isEmpty ? nil : (trimmed as NSString).expandingTildeInPath)
        cachedSpotiflowPythonKey = trimmed
        cachedSpotiflowPythonValue = resolved
        return resolved
    }

    var cellposePython: URL? {
        let trimmed = cellposePythonOverride.trimmingCharacters(in: .whitespaces)
        if cachedCellposePythonKey == trimmed { return cachedCellposePythonValue }
        let resolved = CellposeRunner.findPythonExecutable(overridePath: trimmed.isEmpty ? nil : (trimmed as NSString).expandingTildeInPath)
        cachedCellposePythonKey = trimmed
        cachedCellposePythonValue = resolved
        return resolved
    }

    var cellposeOutputMaskURL: URL {
        URL(fileURLWithPath: (cellposeOutputMaskPath as NSString).expandingTildeInPath)
    }

    var inputURL: URL {
        URL(fileURLWithPath: (inputPath as NSString).expandingTildeInPath)
    }

    var spotiflowOutputURL: URL {
        URL(fileURLWithPath: (spotiflowOutputPath as NSString).expandingTildeInPath)
    }

    func refreshStitchOptionSupportIfNeeded() {
        let exe = executable
        let key = exe?.path ?? ""
        if probedBorderCropExecutablePath == key { return }
        probedBorderCropExecutablePath = key
        guard let exe else {
            supportsStitchBorderCrop = false
            return
        }
        Task(priority: .utility) { [weak self] in
            let supported = await Task.detached(priority: .utility) {
                DIPSRunner.supportsOption("--crop-black-borders", subcommand: "stitch", executable: exe)
            }.value
            guard let self, self.probedBorderCropExecutablePath == key else { return }
            self.supportsStitchBorderCrop = supported
        }
    }

    private var resolvedDenoiseSourceFolder: String? {
        guard kind == .denoise else { return nil }
        let trimmed = inputPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return preparedDenoiseSourceFolder }
        let url = inputURL
        if url.pathComponents.contains(where: { $0.hasPrefix("_TIF_") }) {
            return DIPSRunner.denoiseSourceFolder(for: url)
        }
        if let prepRoot = preparedExperimentRootPath,
           url.standardizedFileURL.path == prepRoot,
           let prepFolder = preparedDenoiseSourceFolder {
            return prepFolder
        }
        return DIPSRunner.denoiseSourceFolder(for: url)
    }

    var arguments: [String] {
        var effectiveOptions = options
        if kind == .zproject {
            let trimmed = zprojectMethod.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            effectiveOptions.projection = Self.zprojectMethods.contains(trimmed) ? trimmed : "maximum"
        }
        return DIPSRunner.buildArguments(
            kind: kind,
            inputURL: inputURL,
            options: effectiveOptions,
            supportsBorderCrop: supportsStitchBorderCrop,
            denoiseSourceFolder: resolvedDenoiseSourceFolder
        )
    }

    var enabledSpotiflowCount: Int {
        spotiflowRuns.filter(\.enabled).count
    }

    func commandPreview(
        bundle: ChannelBundle? = nil,
        currentZ: Int? = nil,
        isMIP: Bool = false,
        activeROIRect: CGRect? = nil,
        cellposeROIs: [ROIScopeGeometry] = [],
        spotiflowROIs: [ROIScopeGeometry] = [],
        currentT: Int? = nil
    ) -> String {
        let resolvedT = currentT ?? bundle?.stackDimensions?.currentT
        if kind == .spots {
            if let b = bundle {
                let spec = SpotiflowRunner.buildSpec(
                    bundle: b, runs: spotiflowRuns,
                    outputSpotsDir: spotiflowOutputPath.isEmpty ? nil : spotiflowOutputURL,
                    roiGeometries: spotiflowROIs,
                    currentZ: currentZ, useMIP: isMIP, currentT: resolvedT
                )
                return SpotiflowRunner.shellPreview(python: spotiflowPython, spec: spec)
            }
            return "Open an image in Fieldglass to run Spotiflow batch detection."
        }
        if kind == .cellpose {
            if let b = bundle {
                let spec = CellposeRunner.buildSpec(
                    bundle: b,
                    config: cellposeConfig,
                    outputMaskURL: cellposeOutputMaskPath.isEmpty ? nil : cellposeOutputMaskURL,
                    activeROIRect: activeROIRect,
                    roiGeometries: cellposeROIs,
                    currentZ: currentZ,
                    useMIP: isMIP,
                    currentT: resolvedT
                )
                return CellposeRunner.shellPreview(python: cellposePython, spec: spec)
            }
            return "Open any image in Fieldglass (.ims, OME-TIFF, BigTIFF, PNG, .npy) to run Cellpose segmentation."
        }
        return DIPSRunner.shellPreview(executable: executable, arguments: arguments)
    }

    var commandPreview: String {
        commandPreview(bundle: nil)
    }

    // MARK: Spotiflow Batch Helpers

    func applySingleSpotiflowPreset(for bundle: ChannelBundle?) {
        spotiflowRuns = SpotiflowRunner.singleDefaultPreset(for: bundle)
    }

    func applyCompareModelsPreset(for bundle: ChannelBundle?) {
        spotiflowRuns = SpotiflowRunner.compareModelsPreset(for: bundle)
    }

    func applyPerChannelPreset(for bundle: ChannelBundle?) {
        spotiflowRuns = SpotiflowRunner.perChannelPreset(for: bundle)
    }

    func addSpotiflowRun(model: String = "hybiss", label: String? = nil, bundle: ChannelBundle?) {
        let chs = SpotiflowRunner.nonDAPIWavelengths(in: bundle)
        let baseName = label ?? URL(fileURLWithPath: model).lastPathComponent
        let existing = Set(spotiflowRuns.map(\.label))
        var unique = baseName
        var n = 2
        while existing.contains(unique) {
            unique = "\(baseName)_\(n)"
            n += 1
        }
        spotiflowRuns.append(SpotiflowRunConfig(label: unique, modelNameOrPath: model, channels: chs))
    }

    func removeSpotiflowRun(id: UUID) {
        spotiflowRuns.removeAll { $0.id == id }
    }

    /// Pre-selects a step and fills sensible input/output paths (never overwriting an active run).
    func prepare(kind newKind: DIPSCommandKind, bundle: ChannelBundle?) {
        guard !isRunning else { return }
        if pendingDatasetReset {
            resetForNewDataset()
        }
        pendingDatasetReset = false
        kind = newKind
        if newKind == .stitch {
            refreshStitchOptionSupportIfNeeded()
        }
        if let b = bundle {
            let probeURL = b.sourceURLs.first ?? b.sourceDirectory
            let liveOverview = DIPSPipeline.inspectOverview(
                for: [probeURL],
                currentMaskURL: b.maskURL,
                currentMaskCellCount: b.maskCellCount
            ) ?? b.dipsOverview
            preparedExperimentRootPath = liveOverview?.experimentRoot.standardizedFileURL.path
            preparedDenoiseSourceFolder = DIPSRunner.denoiseSourceFolder(for: liveOverview)
        }
        let suggested = Self.defaultInput(for: newKind, bundle: bundle)
        if inputPath.isEmpty || inputPath == lastSuggested { inputPath = suggested ?? inputPath }
        lastSuggested = suggested ?? lastSuggested

        if newKind == .spots {
            if spotiflowRuns.isEmpty {
                spotiflowRuns = SpotiflowRunner.singleDefaultPreset(for: bundle)
            }
            let suggestedOut = SpotiflowRunner.defaultSpotsDirectory(
                for: bundle,
                fallbackDirectory: bundle?.sourceDirectory ?? inputURL
            ).path
            if spotiflowOutputPath.isEmpty || spotiflowOutputPath == lastSuggestedSpotsOut {
                spotiflowOutputPath = suggestedOut
            }
            lastSuggestedSpotsOut = suggestedOut
        }
        if newKind == .cellpose {
            let nucIdx = CellposeRunner.defaultNuclearChannelIndex(in: bundle)
            if !cellposePrimaryChannelInitialized {
                cellposeConfig.primaryChannelIndex = nucIdx
                if bundle != nil {
                    cellposePrimaryChannelInitialized = true
                }
            } else if let b = bundle, !b.channels.indices.contains(cellposeConfig.primaryChannelIndex) {
                cellposeConfig.primaryChannelIndex = nucIdx
            }
            if let sec = cellposeConfig.secondaryChannelIndex,
               let b = bundle,
               !b.channels.indices.contains(sec) {
                cellposeConfig.secondaryChannelIndex = nil
            }
            refreshSuggestedCellposeOutputMaskPath(bundle: bundle)
        }
    }

    @ObservationIgnored private var lastSuggested = ""
    @ObservationIgnored private var lastSuggestedSpotsOut = ""
    @ObservationIgnored private var lastSuggestedCellposeOut = ""

    /// Marks the output mask path as explicitly chosen by the user (disabling automatic path refreshes until cleared or dataset changes).
    func setCustomCellposeOutputMaskPath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        cellposeOutputMaskPath = path
        userPickedCustomCellposePath = !trimmed.isEmpty && trimmed != lastSuggestedCellposeOut
    }

    /// Recomputes a collision-free output `*_mask.tif` path whenever preset, model, layerName, or ROI scope changes
    /// (unless the user explicitly selected a custom output path).
    func refreshSuggestedCellposeOutputMaskPath(bundle: ChannelBundle?) {
        guard !userPickedCustomCellposePath else { return }
        let scopeSuffix: String = switch cellposeConfig.roiScope {
        case .fullImage: ""
        case .activeRegion: "_roi"
        case .selectedROIs: "_sel_rois"
        case .allManagedROIs: "_all_rois"
        }
        let trimmedLayer = cellposeConfig.layerName.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseLayer = trimmedLayer.isEmpty ? cellposeConfig.modelNameOrPath : trimmedLayer
        let suggested = CellposeRunner.defaultOutputMaskURL(
            for: bundle,
            modelName: cellposeConfig.modelNameOrPath,
            layerName: baseLayer + scopeSuffix
        ).path
        if cellposeOutputMaskPath.isEmpty || cellposeOutputMaskPath == lastSuggestedCellposeOut || !userPickedCustomCellposePath {
            cellposeOutputMaskPath = suggested
        }
        lastSuggestedCellposeOut = suggested
    }

    func applyCellposePreset(_ preset: String, bundle: ChannelBundle?) {
        let nucIdx = CellposeRunner.defaultNuclearChannelIndex(in: bundle)
        let cytoIdx = CellposeRunner.defaultCytoChannelIndex(in: bundle)
        switch preset {
        case "cpsam":
            cellposeConfig.modelNameOrPath = "cpsam"
            cellposeConfig.primaryChannelIndex = nucIdx
            cellposeConfig.secondaryChannelIndex = nil
            cellposeConfig.diameterPx = 0
            cellposeConfig.flowThreshold = 0.4
            cellposeConfig.cellprobThreshold = 0.0
            cellposeConfig.minSizePx = 15
            cellposeConfig.intensityScaling = .linear
            cellposeConfig.layerName = "CellposeSAM"
            if bundle != nil { cellposePrimaryChannelInitialized = true }
        case "nuclei":
            cellposeConfig.modelNameOrPath = "nuclei"
            cellposeConfig.primaryChannelIndex = nucIdx
            cellposeConfig.secondaryChannelIndex = nil
            cellposeConfig.diameterPx = 0
            cellposeConfig.flowThreshold = 0.4
            cellposeConfig.cellprobThreshold = 0.0
            cellposeConfig.minSizePx = 15
            cellposeConfig.intensityScaling = .linear
            cellposeConfig.layerName = "Nuclei"
            if bundle != nil { cellposePrimaryChannelInitialized = true }
        case "cyto3":
            cellposeConfig.modelNameOrPath = "cyto3"
            cellposeConfig.primaryChannelIndex = cytoIdx
            cellposeConfig.secondaryChannelIndex = (cytoIdx != nucIdx) ? nucIdx : nil
            cellposeConfig.diameterPx = 0
            cellposeConfig.flowThreshold = 0.4
            cellposeConfig.cellprobThreshold = 0.0
            cellposeConfig.minSizePx = 15
            cellposeConfig.intensityScaling = .linear
            cellposeConfig.layerName = "Cyto3"
            if bundle != nil { cellposePrimaryChannelInitialized = true }
        case "foci":
            cellposeConfig.modelNameOrPath = "cpsam"
            cellposeConfig.secondaryChannelIndex = nil
            cellposeConfig.diameterPx = 8
            cellposeConfig.flowThreshold = 0.80
            cellposeConfig.cellprobThreshold = -1.5
            cellposeConfig.minSizePx = 5
            cellposeConfig.intensityScaling = .log
            cellposeConfig.layerName = "Foci"
            if let b = bundle, !b.channels.isEmpty {
                let visibleChannels = b.channels.filter { $0.display.isVisible }
                if visibleChannels.count == 1, let soloed = visibleChannels.first {
                    cellposeConfig.primaryChannelIndex = soloed.index
                    cellposePrimaryChannelInitialized = true
                } else if cellposeConfig.primaryChannelIndex == nucIdx {
                    if let nonNuclear = visibleChannels.first(where: { $0.index != nucIdx }) {
                        cellposeConfig.primaryChannelIndex = nonNuclear.index
                        cellposePrimaryChannelInitialized = true
                    } else if cytoIdx != nucIdx {
                        cellposeConfig.primaryChannelIndex = cytoIdx
                        cellposePrimaryChannelInitialized = true
                    }
                }
            }
        default:
            cellposeConfig.modelNameOrPath = preset
        }
        refreshSuggestedCellposeOutputMaskPath(bundle: bundle)
    }

    static func defaultInput(for kind: DIPSCommandKind, bundle: ChannelBundle?) -> String? {
        guard let b = bundle else { return nil }
        // Re-inspect disk live so newly created _TIF_MaxProj / _TIF_Stack folders after `dips process`
        // are picked up immediately when stepping Process -> Denoise / Stitch / Segment / Stats!
        let probeURL = b.sourceURLs.first ?? b.sourceDirectory
        let liveOverview = DIPSPipeline.inspectOverview(
            for: [probeURL],
            currentMaskURL: b.maskURL,
            currentMaskCellCount: b.maskCellCount
        ) ?? b.dipsOverview
        if let o = liveOverview {
            switch kind {
            case .process, .denoise: return o.experimentRoot.path
            default: return (o.projectionRoot ?? o.experimentRoot).path
            }
        }
        return b.sourceDirectory.path
    }

    // MARK: Run

    func start(
        bundle: ChannelBundle? = nil,
        showRaw: Bool = false,
        currentZ: Int? = nil,
        isMIP: Bool = false,
        activeROIRect: CGRect? = nil,
        cellposeROIs: [ROIScopeGeometry] = [],
        spotiflowROIs: [ROIScopeGeometry] = [],
        loadToken: Int? = nil,
        currentT: Int? = nil
    ) {
        guard !isRunning else { return }
        launchError = nil
        lastRunSourceLoadToken = loadToken
        let resolvedT = currentT ?? bundle?.stackDimensions?.currentT

        if kind == .spots {
            startSpotiflowBatch(
                bundle: bundle,
                showRaw: showRaw,
                currentZ: currentZ,
                isMIP: isMIP,
                roiGeometries: spotiflowROIs,
                loadToken: loadToken,
                currentT: resolvedT
            )
            return
        }
        if kind == .cellpose {
            startCellpose(
                bundle: bundle,
                showRaw: showRaw,
                currentZ: currentZ,
                isMIP: isMIP,
                activeROIRect: activeROIRect,
                roiGeometries: cellposeROIs,
                loadToken: loadToken,
                currentT: resolvedT
            )
            return
        }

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
        launchProcess(executable: exe, arguments: args, workingDirectory: workDir,
                      header: "$ \(DIPSRunner.shellPreview(executable: exe, arguments: args))\n")
    }

    private func startSpotiflowBatch(
        bundle: ChannelBundle?,
        showRaw: Bool,
        currentZ: Int?,
        isMIP: Bool,
        roiGeometries: [ROIScopeGeometry],
        loadToken: Int?,
        currentT: Int?
    ) {
        guard let b = bundle else {
            launchError = "Open a fluorescence image in Fieldglass first to run Spotiflow."
            return
        }
        guard let py = spotiflowPython else {
            launchError = "No Python environment with spotiflow found. Point to a .venv/bin/python with spotiflow installed."
            return
        }
        if spotiflowROIScope != .fullImage && roiGeometries.isEmpty {
            launchError = "Draw a crop box (X) or select an ROI first — or switch Scope to Full Image."
            return
        }
        let activeRuns = spotiflowRuns.filter(\.enabled)
        guard !activeRuns.isEmpty else {
            launchError = "Enable at least one Spotiflow run configuration."
            return
        }
        if let emptyRun = activeRuns.first(where: { $0.channels.isEmpty }) {
            launchError = "Select at least one channel for Spotiflow run “\(emptyRun.label)”."
            return
        }
        let outDir = spotiflowOutputPath.trimmingCharacters(in: .whitespaces).isEmpty
            ? SpotiflowRunner.defaultSpotsDirectory(for: b, fallbackDirectory: b.sourceDirectory)
            : spotiflowOutputURL
        lastSpotiflowDidAutoAttach = false
        lastSpotiflowLoadToken = loadToken
        lastSpotiflowOutputURL = outDir
        let staged: (bundle: ChannelBundle, isStaged2D: Bool)
        do {
            staged = try stageBundleToTempTIFFIfNeeded(b, showRaw: showRaw)
        } catch {
            launchError = "Could not stage image as 16-bit TIFF for Spotiflow: \(error.localizedDescription)"
            return
        }
        let spec = SpotiflowRunner.buildSpec(
            bundle: staged.bundle, runs: activeRuns, outputSpotsDir: outDir,
            roiGeometries: roiGeometries,
            currentZ: staged.isStaged2D ? nil : currentZ,
            useMIP: staged.isStaged2D ? false : isMIP,
            currentT: staged.isStaged2D ? nil : currentT
        )
        do {
            let (scriptURL, specURL) = try SpotiflowRunner.prepareExecutionFiles(spec: spec)
            let header = "$ \(SpotiflowRunner.shellPreview(python: py, spec: spec))\n"
            launchProcess(executable: py, arguments: ["-u", scriptURL.path, specURL.path],
                          workingDirectory: b.sourceDirectory, header: header)
        } catch {
            cleanupStagedTempTIFF()
            launchError = "Could not prepare Spotiflow batch: \(error.localizedDescription)"
        }
    }

    private func startCellpose(
        bundle: ChannelBundle?,
        showRaw: Bool,
        currentZ: Int?,
        isMIP: Bool,
        activeROIRect: CGRect?,
        roiGeometries: [ROIScopeGeometry],
        loadToken: Int?,
        currentT: Int?
    ) {
        guard let b = bundle else {
            launchError = "Open an image in Fieldglass first to run Cellpose."
            return
        }
        guard let py = cellposePython else {
            launchError = "No Python environment with cellpose found. Point to a conda/venv python3 with cellpose installed."
            return
        }
        if cellposeConfig.roiScope != .fullImage && roiGeometries.isEmpty {
            launchError = "Draw a crop box (X) or select an ROI first — or switch Scope to Full Image."
            return
        }
        // Auto-refresh non-colliding output path before consecutive runs unless the user explicitly chose a custom path.
        if !userPickedCustomCellposePath && (cellposeOutputMaskPath.trimmingCharacters(in: .whitespaces).isEmpty || (cellposeConfig.outputMode == .addNewLayer && FileManager.default.fileExists(atPath: cellposeOutputMaskURL.path))) {
            refreshSuggestedCellposeOutputMaskPath(bundle: b)
        }
        let requestedOut = cellposeOutputMaskPath.trimmingCharacters(in: .whitespaces).isEmpty
            ? CellposeRunner.defaultOutputMaskURL(for: b, modelName: cellposeConfig.modelNameOrPath, layerName: cellposeConfig.layerName)
            : cellposeOutputMaskURL
        lastCellposeDidAutoAttach = false
        lastCellposeObjectCount = nil
        lastCellposeLoadToken = loadToken
        lastCellposeModelName = cellposeConfig.modelNameOrPath
        lastCellposeOutputMode = cellposeConfig.outputMode
        let trimmedLayer = cellposeConfig.layerName.trimmingCharacters(in: .whitespacesAndNewlines)
        lastCellposeLayerName = trimmedLayer.isEmpty
            ? (cellposeConfig.modelNameOrPath == "cpsam" ? "CellposeSAM" : URL(fileURLWithPath: cellposeConfig.modelNameOrPath).lastPathComponent)
            : trimmedLayer
        lastCellposeScopeLabel = roiGeometries.isEmpty ? "Full Image" : (roiGeometries.count == 1 ? roiGeometries[0].name : "\(roiGeometries.count) ROIs")
        let staged: (bundle: ChannelBundle, isStaged2D: Bool)
        do {
            staged = try stageBundleToTempTIFFIfNeeded(b, showRaw: showRaw)
        } catch {
            launchError = "Could not stage image as 16-bit TIFF for Cellpose: \(error.localizedDescription)"
            return
        }
        let spec = CellposeRunner.buildSpec(
            bundle: staged.bundle,
            config: cellposeConfig,
            outputMaskURL: requestedOut,
            activeROIRect: activeROIRect,
            roiGeometries: roiGeometries,
            currentZ: staged.isStaged2D ? nil : currentZ,
            useMIP: staged.isStaged2D ? false : isMIP,
            currentT: staged.isStaged2D ? nil : currentT
        )
        // Always record the actual resolved spec path (after non-overwrite protection) so auto-attach
        // NEVER looks at a stale/pre-redirect path!
        let actualOutMask = URL(fileURLWithPath: spec.outputMaskPath)
        lastCellposeOutputMaskURL = actualOutMask
        if !userPickedCustomCellposePath {
            cellposeOutputMaskPath = spec.outputMaskPath
            lastSuggestedCellposeOut = spec.outputMaskPath
        }
        do {
            let (scriptURL, specURL) = try CellposeRunner.prepareExecutionFiles(spec: spec)
            let header = "$ \(CellposeRunner.shellPreview(python: py, spec: spec))\n"
            launchProcess(executable: py, arguments: ["-u", scriptURL.path, specURL.path],
                          workingDirectory: b.sourceDirectory, header: header)
        } catch {
            cleanupStagedTempTIFF()
            launchError = "Could not prepare Cellpose run: \(error.localizedDescription)"
        }
    }

    /// Stages non-Python-readable image formats (`.zarr`, `.nrrd`, `.czi`, `.nd2`, `.lif`, `.lsm`, `.oib`, `.oif`, `.vsi`,
    /// `.heic`, `.heif`, `.webp`, `.jp2`, or directory sources) — or displayed Raw sibling planes when `showRaw` is active —
    /// to a clean temporary multi-channel 16-bit TIFF so Cellpose and Spotiflow always read the exact displayed 16-bit pixels.
    private func stageBundleToTempTIFFIfNeeded(_ bundle: ChannelBundle, showRaw: Bool = false) throws -> (bundle: ChannelBundle, isStaged2D: Bool) {
        cleanupStagedTempTIFF()
        let fm = FileManager.default
        let forceRawStaging = showRaw && bundle.channels.contains(where: { $0.rawPlane != nil })
        let needsStaging = forceRawStaging || bundle.channels.contains { ch in
            let url = ch.plane.url
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            if !exists || isDir.boolValue { return true }
            return Self.nonPythonReadableExtensions.contains(url.pathExtension.lowercased())
        }
        guard needsStaging else { return (bundle, false) }

        let stageDir = fm.temporaryDirectory.appendingPathComponent("FieldglassMLStaging", isDirectory: true)
        try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let stagedURL = stageDir.appendingPathComponent("fieldglass-ml-stage-\(UUID().uuidString.prefix(8)).tif")
        try HeadlessExporter.writeRaw16BitTIFF(bundle: bundle, to: stagedURL, showRaw: forceRawStaging, preserveAllChannels: true)
        stagedTempTIFFHolder.replace(with: stagedURL)

        let stagedChannels: [LoadedChannel] = bundle.channels.map { ch in
            let sourcePlane = (forceRawStaging ? ch.rawPlane : nil) ?? ch.plane
            let plane = TIFFPlane(url: stagedURL, metadata: sourcePlane.metadata, pixels: sourcePlane.pixels)
            return LoadedChannel(
                id: ch.id,
                index: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                plane: plane,
                stats: ch.stats,
                rawSiblingURL: nil,
                rawPlane: nil,
                display: ch.display
            )
        }
        let stagedBundle = ChannelBundle(
            title: bundle.title,
            sourceDirectory: bundle.sourceDirectory,
            width: bundle.width,
            height: bundle.height,
            channels: stagedChannels,
            isStandardRGB: bundle.isStandardRGB,
            physicalSizeXUm: bundle.physicalSizeXUm,
            physicalSizeYUm: bundle.physicalSizeYUm,
            fileFormat: "TIFF",
            isLabelMask: bundle.isLabelMask,
            maskURL: bundle.maskURL,
            maskPlane: bundle.maskPlane,
            maskCellCount: bundle.maskCellCount,
            stackDimensions: nil,
            sourceURLs: bundle.sourceURLs
        )
        return (stagedBundle, true)
    }

    func cleanupStagedTempTIFF() {
        stagedTempTIFFHolder.clearAndDelete()
    }

    private func launchProcess(executable: URL, arguments: [String], workingDirectory: URL, header: String) {
        console = header
        exitCode = nil
        lastCompletedKind = nil
        wasCancelled = false
        finishedAt = nil
        startedAt = Date()
        isRunning = true
        runToken += 1
        let token = runToken
        let startedKind = kind
        do {
            let proc = try DIPSRunner.start(executable: executable, arguments: arguments, workingDirectory: workingDirectory) { [weak self] chunk in
                Task { @MainActor in self?.append(chunk, token: token) }
            }
            process = proc
            Task { [weak self] in
                let code = await proc.waitForExit()
                try? await Task.sleep(for: .milliseconds(150))
                self?.finish(code: code, token: token, completedKind: startedKind)
            }
        } catch {
            isRunning = false
            finishedAt = Date()
            cleanupStagedTempTIFF()
            launchError = error.localizedDescription
            if pendingDatasetReset {
                resetForNewDataset()
            }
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

    private func finish(code: Int32, token: Int, completedKind: DIPSCommandKind) {
        guard token == runToken else { return }
        exitCode = code
        lastCompletedKind = completedKind
        isRunning = false
        finishedAt = Date()
        process = nil
        cleanupStagedTempTIFF()
        if code == 0, !wasCancelled {
            ChannelLoader.invalidateCaches()
            if completedKind == .spots {
                if autoAttachSpotiflowResults,
                   let outDir = resolvedSpotiflowOutputURL(),
                   let cb = onSpotiflowSucceeded {
                    let sourceToken = lastSpotiflowLoadToken ?? lastRunSourceLoadToken ?? -1
                    cb(outDir, sourceToken)
                }
            } else if completedKind == .cellpose {
                // If Python's own non-overwrite guard redirected the output path, pick up the exact written path from the Done line.
                if let redirected = Self.parseWrittenCellposeMaskPath(from: console),
                   FileManager.default.fileExists(atPath: redirected.path) {
                    lastCellposeOutputMaskURL = redirected
                }
                let parsedCount = Self.readCellposeObjectCount(maskURL: lastCellposeOutputMaskURL, console: console)
                lastCellposeObjectCount = parsedCount
                if autoAttachCellposeMask,
                   parsedCount != 0,
                   let maskURL = lastCellposeOutputMaskURL,
                   FileManager.default.fileExists(atPath: maskURL.path),
                   let cb = onCellposeSucceeded {
                    cb(
                        maskURL,
                        lastCellposeOutputMode,
                        lastCellposeLayerName,
                        lastCellposeScopeLabel,
                        lastCellposeModelName ?? cellposeConfig.modelNameOrPath,
                        lastCellposeLoadToken
                    )
                }
            }
        }
        if pendingDatasetReset {
            resetForNewDataset()
        }
    }

    private static func readCellposeObjectCount(maskURL: URL?, console: String) -> Int? {
        if let maskURL {
            let metaURL = maskURL.deletingPathExtension().appendingPathExtension("cellpose.json")
            if let data = try? Data(contentsOf: metaURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let count = obj["cell_count"] as? Int {
                return count
            }
        }
        // Fallback: parse "[Fieldglass Cellpose] Done in 1.23s (mps) — 7 objects -> /path/..."
        for line in console.split(separator: "\n").reversed() {
            if line.contains("[Fieldglass Cellpose] Done in "),
               let dash = line.range(of: " — "),
               let objWord = line.range(of: " objects", range: dash.upperBound..<line.endIndex) {
                let rawNum = line[dash.upperBound..<objWord.lowerBound]
                    .replacingOccurrences(of: ",", with: "")
                    .trimmingCharacters(in: .whitespaces)
                if let n = Int(rawNum) { return n }
            }
        }
        return nil
    }

    private func resolvedSpotiflowOutputURL() -> URL? {
        let candidate: URL? = {
            if let captured = lastSpotiflowOutputURL { return captured }
            let trimmed = spotiflowOutputPath.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : spotiflowOutputURL
        }()
        guard let dir = candidate else { return nil }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return nil }
        if let entries = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            if entries.contains(where: { $0.pathExtension.lowercased() == "csv" }) {
                return dir
            }
            for entry in entries {
                if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                   let subEntries = try? fm.contentsOfDirectory(at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]),
                   subEntries.contains(where: { $0.pathExtension.lowercased() == "csv" }) {
                    return dir
                }
            }
        }
        return dir
    }

    private static func parseWrittenCellposeMaskPath(from log: String) -> URL? {
        for line in log.split(separator: "\n").reversed() {
            if line.contains("[Fieldglass Cellpose] Done in "), let arrow = line.range(of: " -> ") {
                let path = line[arrow.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty { return URL(fileURLWithPath: path) }
            }
        }
        return nil
    }
}
