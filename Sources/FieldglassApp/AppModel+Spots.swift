import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Multi-Layer Spot & RS-FISH Manager Engine (Pure Swift 6 · Non-Destructive Layer Stack)

extension AppModel {

    // MARK: Unified Spots Workspace Window

    var showSpotManager: Bool {
        get { openWorkbenchWindows.contains(.spotManager) }
        set { if newValue { presentSheet(.spotManager) } else { closeSubwindow(.spotManager) } }
    }

    func openSpotManager(tab: SpotsWorkspaceTab? = .layers) {
        if let tab {
            activeSpotsTab = tab
        } else if !showSpotManager {
            activeSpotsTab = .layers
        }
        presentSheet(.spotManager)
    }

    func toggleSpotManager() {
        if showSpotManager { closeSubwindow(.spotManager) } else { openSpotManager(tab: .layers) }
    }

    // MARK: Instant Detection Channel Selection

    func defaultSpotDetectionChannels(for bundle: ChannelBundle) -> Set<Int> {
        let nonDAPI = bundle.channels.indices.filter { idx in
            let ch = bundle.channels[idx]
            let isDAPI = ch.wavelengthNm == 405 || ch.wavelengthNm == 385 || ch.wavelengthNm == 358
                || ch.label.localizedCaseInsensitiveContains("dapi")
                || ch.label.localizedCaseInsensitiveContains("hoechst")
                || ch.label.localizedCaseInsensitiveContains("nuc")
            return !isDAPI
        }
        if bundle.channels.count == 1 || nonDAPI.isEmpty {
            return Set(bundle.channels.indices)
        }
        return Set(nonDAPI)
    }

    func ensureSpotDetectionChannelsInitialized() {
        guard let b = bundle else { return }
        let valid = Set(b.channels.indices)
        if !spotDetectionChannelsInitialized {
            spotDetectionChannelIndices = defaultSpotDetectionChannels(for: b)
            spotDetectionChannelsInitialized = true
        } else {
            spotDetectionChannelIndices.formIntersection(valid)
        }
    }

    func resolvedSpotDetectionChannelIndices() -> [Int] {
        guard let b = bundle else { return [] }
        if !spotDetectionChannelsInitialized {
            return defaultSpotDetectionChannels(for: b).sorted()
        }
        return spotDetectionChannelIndices.filter { b.channels.indices.contains($0) }.sorted()
    }

    func toggleSpotDetectionChannel(_ index: Int) {
        ensureSpotDetectionChannelsInitialized()
        if spotDetectionChannelIndices.contains(index) {
            spotDetectionChannelIndices.remove(index)
        } else {
            spotDetectionChannelIndices.insert(index)
        }
    }

    func selectSpotDetectionChannelsVisibleOnly() {
        guard let b = bundle else { return }
        spotDetectionChannelsInitialized = true
        let vis = Set(b.channels.indices.filter { b.channels[$0].display.isVisible })
        spotDetectionChannelIndices = vis.isEmpty ? defaultSpotDetectionChannels(for: b) : vis
    }

    func selectSpotDetectionChannelsNonDAPI() {
        guard let b = bundle else { return }
        spotDetectionChannelsInitialized = true
        spotDetectionChannelIndices = defaultSpotDetectionChannels(for: b)
    }

    func selectSpotDetectionChannelsAll() {
        guard let b = bundle else { return }
        spotDetectionChannelsInitialized = true
        spotDetectionChannelIndices = Set(b.channels.indices)
    }

    // MARK: Spot Layer Stack Accessors & Mutations

    var visibleSpotLayers: [SpotiflowRun] {
        allSpotiflowRuns.filter { !hiddenSpotLayerIDs.contains($0.id) }
    }

    var hasRemovedDiscoveredSpotLayers: Bool {
        guard let discovered = bundle?.spotiflowRuns, !discovered.isEmpty, !removedSpotLayerIDs.isEmpty else {
            return false
        }
        return discovered.contains { removedSpotLayerIDs.contains($0.id) }
    }

    func spotLayerDisplayName(_ run: SpotiflowRun) -> String {
        if let custom = spotLayerCustomNames[run.id]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !custom.isEmpty {
            return custom
        }
        return run.name
    }

    func spotLayerColorARGB(_ run: SpotiflowRun) -> UInt32 {
        if let custom = spotLayerColors[run.id] {
            return custom
        }
        let palette = SegmentationMaskLayer.defaultPaletteARGB
        let idx = allSpotiflowRuns.firstIndex(where: { $0.id == run.id }) ?? 0
        return palette[idx % palette.count]
    }

    func isSpotLayerVisible(_ runID: String) -> Bool {
        !hiddenSpotLayerIDs.contains(runID)
    }

    func toggleSpotLayerVisibility(_ runID: String) {
        if hiddenSpotLayerIDs.contains(runID) {
            hiddenSpotLayerIDs.remove(runID)
            if !showSpotiflowOverlay { showSpotiflowOverlay = true }
        } else {
            hiddenSpotLayerIDs.insert(runID)
        }
        invalidateSpotCaches()
        requestRedraw()
    }

    func setSpotLayerColor(_ runID: String, argb: UInt32) {
        spotLayerColors[runID] = argb
        requestRedraw()
    }

    func renameSpotLayer(_ runID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        spotLayerCustomNames[runID] = trimmed
    }

    /// Removes a spot layer from the active Fieldglass session ONLY (NEVER deletes any files on disk!).
    /// Discovered DIPS runs are tracked in `removedSpotLayerIDs` and can be restored anytime.
    func removeSpotLayer(_ runID: String) {
        let removedCustom = customSpotiflowRuns.contains { $0.id == runID }
        if removedCustom {
            customSpotiflowRuns.removeAll { $0.id == runID }
        } else {
            removedSpotLayerIDs.insert(runID)
        }
        hiddenSpotLayerIDs.remove(runID)
        spotLayerColors.removeValue(forKey: runID)
        spotLayerCustomNames.removeValue(forKey: runID)

        if compareSpotiflowRunID == runID {
            compareSpotiflowRunID = nil
            spotCompareFilter = .all
        }

        let remaining = allSpotiflowRuns
        if remaining.isEmpty {
            activeSpotiflowRunID = nil
            compareSpotiflowRunID = nil
            spotCompareFilter = .all
            showSpotiflowOverlay = false
            selectedSpotID = nil
            selectedSpotRunID = nil
            hoveredSpotID = nil
            clearSpotColocHighlight()
        } else if activeSpotiflowRunID == runID || activeSpotiflowRunID == nil {
            activeSpotiflowRunID = remaining.first?.id
            if compareSpotiflowRunID == activeSpotiflowRunID {
                compareSpotiflowRunID = nil
                spotCompareFilter = .all
            }
            selectedSpotID = nil
            selectedSpotRunID = nil
            hoveredSpotID = nil
            clearSpotColocHighlight()
        } else if selectedSpotRunID == runID {
            selectedSpotID = nil
            selectedSpotRunID = nil
        }

        spotSpatialIndexCache = nil
        invalidateSpotCaches()
        requestRedraw()
        flashStatus("Removed spot layer from view (disk files untouched)")
    }

    func restoreDiscoveredSpotLayers() {
        guard !removedSpotLayerIDs.isEmpty else { return }
        let restoredCount = (bundle?.spotiflowRuns ?? []).filter { removedSpotLayerIDs.contains($0.id) }.count
        removedSpotLayerIDs.removeAll()
        if activeSpotiflowRunID == nil {
            activeSpotiflowRunID = allSpotiflowRuns.first?.id
        }
        spotSpatialIndexCache = nil
        invalidateSpotCaches()
        requestRedraw()
        flashStatus("Restored \(restoredCount) discovered spot layer\(restoredCount == 1 ? "" : "s")")
    }

    // MARK: Instant Native 2D DoG + Radial Symmetry Spot Calling

    func runInstantRadialSymmetryLayer(
        scope: ROIRunScope = .fullImage,
        sigma: Double = 1.5,
        snr: Double = 5.0,
        channelIndices: [Int]? = nil,
        completion: (@MainActor (String) -> Void)? = nil
    ) {
        guard let b = bundle, !isRunningInstantSpots else { return }
        let clampedSigma = min(max(sigma, 0.8), 5.0)
        let clampedSNR = min(max(snr, 1.5), 20.0)
        let params = RadialSymmetryParams(
            sigmaSpot: clampedSigma,
            sigmaBackground: clampedSigma * 1.6,
            dogThreshold: 0.0,
            snrMultiplier: clampedSNR
        )

        let resolvedChannels: [Int] = {
            if let channelIndices {
                return channelIndices.filter { b.channels.indices.contains($0) }.sorted()
            }
            return resolvedSpotDetectionChannelIndices()
        }()

        guard !resolvedChannels.isEmpty else {
            let msg = "Select at least one channel to find spots"
            flashStatus(msg)
            completion?(msg)
            return
        }

        let rois = resolveROIGeometries(for: scope)
        let scopeLabel = resolveROIsForScope(scope).label
        if scope != .fullImage && rois.isEmpty {
            let msg = scope == .activeRegion
                ? "Draw a crop box (X) or select an ROI first — or switch scope to Full Image"
                : "No ROIs in ROI Manager — add an ROI or switch scope to Full Image"
            flashStatus(msg)
            completion?(msg)
            return
        }

        let channelTag: String = {
            let labels = resolvedChannels.map { b.channels[$0].label }
            if labels.count == 1 { return labels[0] }
            if labels.count <= 2 { return labels.joined(separator: "+") }
            return "\(labels.count) ch"
        }()

        let useRaw = showRaw
        let maskPlane = activeMaskLayer?.effectivePlane() ?? b.maskPlane
        let token = loadToken
        isRunningInstantSpots = true

        Task { [weak self] in
            let (ds, elapsedMs) = await Task.detached(priority: .userInitiated) { () -> (SpotiflowDataset, Double) in
                let t0 = CFAbsoluteTimeGetCurrent()
                let detected = RadialSymmetrySpotCaller.detect(
                    bundle: b,
                    channelIndices: resolvedChannels,
                    params: params,
                    showRaw: useRaw,
                    rois: rois,
                    maskPlane: maskPlane
                )
                return (detected, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }.value

            await MainActor.run {
                guard let self else { return }
                self.isRunningInstantSpots = false
                guard self.loadToken == token else { return }

                guard ds.totalCount > 0 else {
                    let msg = String(
                        format: "0 spots on %@ (σ=%.1f, SNR=%.1f) — try lowering SNR to 3.0–3.5",
                        channelTag, clampedSigma, clampedSNR
                    )
                    self.flashStatus(msg)
                    completion?(msg)
                    return
                }

                let baseName = scope == .fullImage
                    ? String(format: "RS-FISH · %@ (σ=%.1f)", channelTag, clampedSigma)
                    : String(format: "RS-FISH · %@ · %@ (σ=%.1f)", channelTag, scopeLabel, clampedSigma)
                let existingNames = Set(self.allSpotiflowRuns.map { self.spotLayerDisplayName($0) })
                var uniqueName = baseName
                if existingNames.contains(uniqueName) {
                    var n = 2
                    while existingNames.contains("\(baseName) #\(n)") { n += 1 }
                    uniqueName = "\(baseName) #\(n)"
                }

                let run = SpotiflowRun(
                    id: "radial-symmetry-\(UUID().uuidString.prefix(8))",
                    name: uniqueName,
                    modelName: "RadialSymmetry",
                    directory: b.sourceDirectory,
                    dataset: ds
                )
                self.customSpotiflowRuns.append(run)
                self.activeSpotiflowRunID = run.id
                self.compareSpotiflowRunID = nil
                self.spotCompareFilter = .all
                self.spotProbThreshold = ds.defaultThreshold
                self.spotChannelThresholds = [:]
                self.hiddenSpotChannels = []
                self.selectedSpotID = nil
                self.selectedSpotRunID = nil
                self.hoveredSpotID = nil
                self.clearSpotColocHighlight()
                self.spotSpatialIndexCache = nil
                self.invalidateSpotCaches()
                self.showSpotiflowOverlay = true
                self.requestRedraw()

                let summary = String(format: "%@ spots on %@ in %.0f ms", Fmt.grouped(ds.totalCount), channelTag, elapsedMs)
                self.flashStatus("Find Spots: \(summary)")
                completion?(summary)
            }
        }
    }

    // MARK: Export, Clipboard TSV & Spot Navigation

    func exportSpotLayerRSFishCSV(_ runID: String, spotsOverride: [SpotiflowSpot]? = nil) {
        guard let run = allSpotiflowRuns.first(where: { $0.id == runID }) else {
            flashStatus("Spot layer not found")
            return
        }
        let spotsToExport = spotsOverride ?? filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false)
        guard !spotsToExport.isEmpty else {
            flashStatus("No spots passing current filter in “\(spotLayerDisplayName(run))” to export")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Spot Layer as Fiji RS-FISH CSV"
        let base = bundle?.title ?? "Fieldglass"
        let safeLayer = spotLayerDisplayName(run)
            .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        let stem = safeLayer.isEmpty ? base : "\(base)_\(safeLayer)"
        panel.nameFieldStringValue = "\(stem)_rsfish.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.directoryURL = bundle?.sourceDirectory
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        var chMap: [String: Int] = [:]
        if let chs = bundle?.channels {
            for ch in chs {
                chMap[ch.label] = ch.index + 1
                if let nm = ch.wavelengthNm {
                    chMap["\(nm) nm"] = ch.index + 1
                    chMap["\(nm)nm"] = ch.index + 1
                    chMap["\(nm)"] = ch.index + 1
                }
            }
            for s in spotsToExport where chMap[s.channelLabel] == nil {
                if let nm = s.wavelengthNm, let match = chs.first(where: { $0.wavelengthNm == nm }) {
                    chMap[s.channelLabel] = match.index + 1
                }
            }
        }
        do {
            try RadialSymmetrySpotCaller.exportRSFishCSV(
                spots: spotsToExport,
                to: dest,
                zIndex: displayZ,
                channelIndexByLabel: chMap
            )
            flashStatus("Exported \(Fmt.grouped(spotsToExport.count)) spots -> \(dest.lastPathComponent)")
        } catch {
            errorMessage = "RS-FISH CSV export failed: \(error.localizedDescription)"
        }
    }

    func copySpotLayerTSV(_ runID: String, spotsOverride: [SpotiflowSpot]? = nil) {
        guard let run = allSpotiflowRuns.first(where: { $0.id == runID }) else {
            flashStatus("Spot layer not found")
            return
        }
        let spots = spotsOverride ?? filteredSpots(in: run.dataset, ignoringImageSync: false, applyColocFilter: false)
        guard !spots.isEmpty else {
            flashStatus("No visible spots in “\(spotLayerDisplayName(run))” to copy")
            return
        }
        var lines: [String] = []
        lines.reserveCapacity(spots.count + 1)
        lines.append("id\tx_px\ty_px\tz_px\tchannel\twavelength_nm\tprobability\tpeak_intensity\tcell_id")
        for s in spots {
            let zStr = s.zPx.map { String(format: "%.3f", $0) } ?? ""
            let nmStr = s.wavelengthNm.map(String.init) ?? ""
            let peakStr = s.peakIntensity.map(String.init) ?? ""
            let cellStr = s.cellID.map(String.init) ?? ""
            lines.append(String(
                format: "%d\t%.4f\t%.4f\t%@\t%@\t%@\t%.5f\t%@\t%@",
                s.id, s.xPx, s.yPx, zStr, s.channelLabel, nmStr, s.probability, peakStr, cellStr
            ))
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(lines.joined(separator: "\n") + "\n", forType: .string)
        flashStatus("Copied \(Fmt.grouped(spots.count)) spots (TSV) from “\(spotLayerDisplayName(run))”")
    }

    func zoomToSpot(_ spot: SpotiflowSpot, runID: String? = nil) {
        if splitGrid { toggleSplitGrid() }
        selectedSpotID = spot.id
        selectedSpotRunID = runID ?? activeSpotiflowRun?.id
        if !showSpotiflowOverlay { showSpotiflowOverlay = true }
        focus(onImage: CGPoint(x: spot.xPx, y: spot.yPx), atScale: max(scale, 4.0))
        requestRedraw()
    }

    // MARK: CSV Loading & Fiji RS-FISH Live Auto-Ingest Watcher

    func loadSpotiflowCSV(from url: URL) {
        loadSpotiflowCSV(from: [url])
    }

    func loadSpotiflowCSV(from urls: [URL], preferredName: String? = nil) {
        guard let b = bundle, !urls.isEmpty else { return }
        let channels = b.channels
        let maskPlane = activeMaskLayer?.effectivePlane() ?? b.maskPlane
        let width = b.width
        let height = b.height
        let token = loadToken
        flashStatus("Loading spots CSV…")

        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                SpotiflowReader.load(
                    csvURLs: urls,
                    channels: channels,
                    maskPlane: maskPlane,
                    width: width,
                    height: height
                )
            }.value

            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                if let loaded {
                    let runID = "custom-\(UUID().uuidString)"
                    let defaultName = urls.count == 1
                        ? urls[0].deletingPathExtension().lastPathComponent
                        : "CSV (\(urls.count) files)"
                    let runName = preferredName ?? defaultName
                    let run = SpotiflowRun(
                        id: runID,
                        name: runName,
                        modelName: loaded.modelName ?? runName,
                        directory: loaded.sourceDirectory,
                        dataset: loaded
                    )
                    self.customSpotiflowRuns.append(run)
                    self.activeSpotiflowRunID = runID
                    self.compareSpotiflowRunID = nil
                    self.spotCompareFilter = .all
                    self.spotProbThreshold = loaded.defaultThreshold
                    self.spotChannelThresholds = [:]
                    self.hiddenSpotChannels = []
                    self.selectedSpotID = nil
                    self.selectedSpotRunID = nil
                    self.hoveredSpotID = nil
                    self.clearSpotColocHighlight()
                    self.spotSpatialIndexCache = nil
                    self.invalidateSpotCaches()
                    self.showSpotiflowOverlay = true
                    self.requestRedraw()
                    self.flashStatus("Loaded \(Fmt.grouped(loaded.totalCount)) spots across \(loaded.channels.count) channel(s) from \(runName)")
                } else {
                    self.errorMessage = "Could not parse spot coordinates (expected x_px/y_px, x/y, POSITION_X/Y, or axis-0/1 CSV columns)."
                }
            }
        }
    }

    /// Ingests Spotiflow runs/CSVs directly from `directory` (including custom Spotiflow output paths)
    /// without calling destructive `reload(...)` so masks, ROIs, and display adjustments remain intact.
    func loadSpotiflowFromDirectory(_ directory: URL) {
        guard let b = bundle else { return }
        let channels = b.channels
        let maskPlane = activeMaskLayer?.effectivePlane() ?? b.maskPlane
        let width = b.width
        let height = b.height
        let sourceURLs = b.sourceURLs.isEmpty ? b.channels.map(\.plane.url) : b.sourceURLs
        let targetDir = directory.standardizedFileURL
        let token = loadToken
        flashStatus("Loading Spotiflow output from \(targetDir.lastPathComponent)…")

        Task { [weak self] in
            let discovered: [SpotiflowRun] = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default

                func spotCSVs(in dir: URL) -> [URL] {
                    guard let entries = try? fm.contentsOfDirectory(
                        at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                    ) else { return [] }
                    return entries.filter { url in
                        let name = url.lastPathComponent.lowercased()
                        guard name.hasSuffix(".csv"), !name.hasPrefix("._") else { return false }
                        guard !name.hasPrefix("summary_"),
                              !name.contains("mask_stats"),
                              !name.contains("combined_stats"),
                              !name.contains("landmarks"),
                              !name.contains("bigwarp") else { return false }
                        return true
                    }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                }

                func readSummaryLabel(in dir: URL) -> String? {
                    let summaryURL = dir.appendingPathComponent("summary_spots.json")
                    guard let data = try? Data(contentsOf: summaryURL),
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                    return (obj["run_label"] as? String) ?? (obj["label"] as? String) ?? (obj["model"] as? String)
                }

                func scanSpotsDir(_ dir: URL) -> [SpotiflowRun] {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return [] }
                    var runs: [SpotiflowRun] = []

                    let directCSVs = spotCSVs(in: dir)
                    if !directCSVs.isEmpty,
                       let ds = SpotiflowReader.load(
                           csvURLs: directCSVs,
                           sourceDirectory: dir,
                           channels: channels,
                           maskPlane: maskPlane,
                           width: width,
                           height: height
                       ) {
                        let label = readSummaryLabel(in: dir) ?? ds.modelName ?? dir.lastPathComponent
                        runs.append(SpotiflowRun(
                            id: "root:\(dir.path)",
                            name: label,
                            modelName: ds.modelName,
                            directory: dir,
                            dataset: ds
                        ))
                    }

                    if let children = try? fm.contentsOfDirectory(
                        at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
                    ) {
                        let subdirs = children.filter {
                            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                        }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

                        for sub in subdirs {
                            let subCSVs = spotCSVs(in: sub)
                            guard !subCSVs.isEmpty,
                                  let ds = SpotiflowReader.load(
                                      csvURLs: subCSVs,
                                      sourceDirectory: sub,
                                      channels: channels,
                                      maskPlane: maskPlane,
                                      width: width,
                                      height: height
                                  ) else { continue }
                            let label = readSummaryLabel(in: sub) ?? sub.lastPathComponent
                            runs.append(SpotiflowRun(
                                id: sub.path,
                                name: label,
                                modelName: ds.modelName ?? sub.lastPathComponent,
                                directory: sub,
                                dataset: ds
                            ))
                        }
                    }
                    return runs
                }

                var runs = scanSpotsDir(targetDir)
                if runs.isEmpty {
                    let nested = targetDir.appendingPathComponent("_spots", isDirectory: true)
                    runs = scanSpotsDir(nested)
                }
                if runs.isEmpty {
                    runs = SpotiflowReader.discoverRuns(
                        for: sourceURLs,
                        channels: channels,
                        maskPlane: maskPlane,
                        width: width,
                        height: height
                    )
                }
                return runs
            }.value

            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                guard !discovered.isEmpty else {
                    self.flashStatus("No Spotiflow CSVs found in \(targetDir.lastPathComponent)")
                    return
                }
                let bundleRunsByID = Dictionary(
                    (self.bundle?.spotiflowRuns ?? []).map { ($0.id, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                var latestRunID: String?
                for run in discovered {
                    if let idx = self.customSpotiflowRuns.firstIndex(where: { $0.id == run.id }) {
                        self.customSpotiflowRuns[idx] = run
                        latestRunID = run.id
                    } else if let existingBundleRun = bundleRunsByID[run.id] {
                        if existingBundleRun.dataset.totalCount == run.dataset.totalCount {
                            self.removedSpotLayerIDs.remove(run.id)
                            self.hiddenSpotLayerIDs.remove(run.id)
                            latestRunID = run.id
                        } else {
                            self.removedSpotLayerIDs.insert(run.id)
                            let refreshedID = "\(run.id)#\(UUID().uuidString.prefix(6))"
                            let refreshed = SpotiflowRun(
                                id: refreshedID,
                                name: run.name,
                                modelName: run.modelName,
                                directory: run.directory,
                                dataset: run.dataset
                            )
                            self.customSpotiflowRuns.append(refreshed)
                            latestRunID = refreshedID
                        }
                    } else {
                        self.customSpotiflowRuns.append(run)
                        latestRunID = run.id
                    }
                }
                if let targetID = latestRunID ?? discovered.last?.id,
                   let activeRun = self.allSpotiflowRuns.first(where: { $0.id == targetID }) {
                    self.activeSpotiflowRunID = activeRun.id
                    if self.compareSpotiflowRunID == activeRun.id {
                        self.compareSpotiflowRunID = nil
                        self.spotCompareFilter = .all
                    }
                    self.spotProbThreshold = activeRun.dataset.defaultThreshold
                    self.spotChannelThresholds = [:]
                    self.hiddenSpotChannels = []
                    self.hiddenSpotLayerIDs.remove(activeRun.id)
                }
                self.selectedSpotID = nil
                self.selectedSpotRunID = nil
                self.hoveredSpotID = nil
                self.clearSpotColocHighlight()
                self.spotSpatialIndexCache = nil
                self.invalidateSpotCaches()
                self.showSpotiflowOverlay = true
                self.requestRedraw()
                let totalSpots = discovered.reduce(0) { $0 + $1.dataset.totalCount }
                self.flashStatus("Loaded \(discovered.count) Spotiflow run\(discovered.count == 1 ? "" : "s") (\(Fmt.grouped(totalSpots)) spots)")
            }
        }
    }

    /// Watches `csvURL` for up to 180 s after launching Fiji RS-FISH and automatically ingests it as a new Spot Layer.
    func watchFijiRSFishOutputCSV(_ csvURL: URL) {
        fijiRSFishWatchTask?.cancel()
        let stdURL = csvURL.standardizedFileURL
        let fm = FileManager.default
        let existedBefore = fm.fileExists(atPath: stdURL.path)
        let baselineAttrs = existedBefore ? (try? fm.attributesOfItem(atPath: stdURL.path)) : nil
        let baselineMod = baselineAttrs?[.modificationDate] as? Date
        let token = loadToken

        fijiRSFishWatchTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(180.0)
            while !Task.isCancelled && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                let stillSameDataset: Bool = await MainActor.run {
                    guard let self else { return false }
                    return self.loadToken == token
                }
                guard stillSameDataset else { return }

                let localFM = FileManager.default
                guard localFM.fileExists(atPath: stdURL.path),
                      let attrs = try? localFM.attributesOfItem(atPath: stdURL.path) else {
                    continue
                }
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let mod = attrs[.modificationDate] as? Date
                let isFresh = (!existedBefore && size > 0) || (mod != baselineMod && size > 0)
                guard isFresh else { continue }

                // Brief settle window so Fiji finishes flushing CSV rows before parsing.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.loadToken == token else { return }
                    self.loadSpotiflowCSV(from: stdURL)
                    self.fijiRSFishWatchTask = nil
                }
                return
            }
            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                self.fijiRSFishWatchTask = nil
            }
        }
    }
}
