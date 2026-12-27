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
        let willShow = hiddenSpotLayerIDs.contains(runID)
        recordUndo(willShow ? "Show Spot Layer" : "Hide Spot Layer")
        withImplicitUndoSuppressed {
            if willShow {
                hiddenSpotLayerIDs.remove(runID)
                if !showSpotiflowOverlay { showSpotiflowOverlay = true }
            } else {
                hiddenSpotLayerIDs.insert(runID)
            }
        }
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
        requestRedraw()
    }

    func setSpotLayerColor(_ runID: String, argb: UInt32) {
        guard spotLayerColors[runID] != argb else { return }
        recordUndo("Change Spot Layer Color")
        withImplicitUndoSuppressed {
            spotLayerColors[runID] = argb
        }
        requestRedraw()
    }

    func renameSpotLayer(_ runID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, spotLayerCustomNames[runID] != trimmed else { return }
        recordUndo("Rename Spot Layer")
        withImplicitUndoSuppressed {
            spotLayerCustomNames[runID] = trimmed
        }
    }

    /// Removes a spot layer from the active Fieldglass session ONLY (NEVER deletes any files on disk!).
    /// Discovered DIPS runs are tracked in `removedSpotLayerIDs` and can be restored anytime.
    func removeSpotLayer(_ runID: String) {
        guard allSpotiflowRuns.contains(where: { $0.id == runID }) else { return }
        recordUndo("Remove Spot Layer")
        withImplicitUndoSuppressed {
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
                spotCompartmentHighlightIDs = []
                spotCompartmentHighlightRunID = nil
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
                spotCompartmentHighlightIDs = []
                spotCompartmentHighlightRunID = nil
            } else if selectedSpotRunID == runID {
                selectedSpotID = nil
                selectedSpotRunID = nil
            }
        }

        spotSpatialIndexCache = nil
        invalidateSpotCaches()
        scheduleReactiveSpotStatsSync()
        requestRedraw()
        flashStatus("Removed spot layer from view (disk files untouched)")
    }

    func restoreDiscoveredSpotLayers() {
        guard !removedSpotLayerIDs.isEmpty else { return }
        let restoredCount = (bundle?.spotiflowRuns ?? []).filter { removedSpotLayerIDs.contains($0.id) }.count
        recordUndo("Restore Spot Layers")
        withImplicitUndoSuppressed {
            removedSpotLayerIDs.removeAll()
            if activeSpotiflowRunID == nil {
                activeSpotiflowRunID = allSpotiflowRuns.first?.id
            }
        }
        spotSpatialIndexCache = nil
        invalidateSpotCaches()
        scheduleReactiveSpotStatsSync()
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
                self.recordUndo("Find Spots (RS-FISH)")
                self.withImplicitUndoSuppressed {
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
                    self.spotCompartmentHighlightIDs = []
                    self.spotCompartmentHighlightRunID = nil
                }
                let unhidden = self.autoUnhideHiddenSpotChannels(for: ds)
                self.spotSpatialIndexCache = nil
                self.invalidateSpotCaches()
                self.showSpotiflowOverlay = true
                self.scheduleReactiveSpotStatsSync()
                self.requestRedraw()

                let unhidSuffix = unhidden.isEmpty ? "" : " · unhid \(unhidden.joined(separator: ", "))"
                let summary = String(format: "%@ spots on %@ in %.0f ms", Fmt.grouped(ds.totalCount), channelTag, elapsedMs)
                self.flashStatus("Find Spots: \(summary)\(unhidSuffix)")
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
        ClipboardAndSaveHelper.copyText(
            lines.joined(separator: "\n") + "\n",
            status: "Copied \(Fmt.grouped(spots.count)) spots (TSV) from “\(spotLayerDisplayName(run))”",
            model: self
        )
    }

    func zoomToSpot(_ spot: SpotiflowSpot, runID: String? = nil) {
        if splitGrid { toggleSplitGrid() }
        selectedSpotID = spot.id
        selectedSpotRunID = runID ?? activeSpotiflowRun?.id
        if !showSpotiflowOverlay { showSpotiflowOverlay = true }
        focus(onImage: CGPoint(x: spot.xPx, y: spot.yPx), atScale: max(scale, 4.0))
        requestRedraw()
    }

    // MARK: Channel Auto-Unhide & Active-Mask Spot Cell Rebinding

    /// When `spotSyncWithImageChannels` is active and any imported/detected spot channel is currently hidden
    /// in `bundle.channels`, turns those channels visible so fresh spot layers never open to a blank `0/N` table.
    @discardableResult
    func autoUnhideHiddenSpotChannels(for dataset: SpotiflowDataset) -> [String] {
        guard spotSyncWithImageChannels, let b = bundle, !b.isLabelMask else { return [] }
        var indices: [Int] = []
        var labels: [String] = []
        for idx in b.channels.indices {
            let ch = b.channels[idx]
            guard !ch.display.isVisible else { continue }
            if dataset.channels.contains(where: { SpotiflowReader.summaryMatchesChannel($0, channel: ch) }) {
                indices.append(idx)
                labels.append(ch.label)
            }
        }
        guard !indices.isEmpty else { return [] }
        unhideChannelsSilently(indices)
        invalidateSpotCaches()
        return labels
    }

    /// Recomputes `cellID` and per-cell / in-cell counts on all loaded spot runs against the current active mask plane.
    /// Runs synchronously for small datasets (`<= 5,000` spots) and off `@MainActor` for large spot clouds to prevent UI hitches.
    func rebindSpotCellIDsToActiveMask() {
        spotMaskRebindTask?.cancel()
        spotMaskRebindTask = nil
        spotMaskRebindToken &+= 1

        let existingBundleRuns = bundle?.spotiflowRuns ?? []
        let existingCustomRuns = customSpotiflowRuns
        guard !existingBundleRuns.isEmpty || !existingCustomRuns.isEmpty else { return }

        let totalSpots = existingBundleRuns.reduce(0) { $0 + $1.dataset.spots.count }
            + existingCustomRuns.reduce(0) { $0 + $1.dataset.spots.count }

        if totalSpots <= 5_000 {
            let maskPlane: TIFFPlane? = activeMaskLayer?.effectivePlane()
                ?? (bundle?.isLabelMask == true ? bundle?.channels.first?.plane : bundle?.maskPlane)

            if !existingBundleRuns.isEmpty {
                let reboundBundleRuns = existingBundleRuns.map { run in
                    SpotiflowRun(
                        id: run.id,
                        name: run.name,
                        modelName: run.modelName,
                        directory: run.directory,
                        dataset: Self.rebindDataset(run.dataset, to: maskPlane)
                    )
                }
                replaceBundleSpotiflowRuns(reboundBundleRuns)
            }

            if !existingCustomRuns.isEmpty {
                let reboundCustomRuns = existingCustomRuns.map { run in
                    SpotiflowRun(
                        id: run.id,
                        name: run.name,
                        modelName: run.modelName,
                        directory: run.directory,
                        dataset: Self.rebindDataset(run.dataset, to: maskPlane)
                    )
                }
                withImplicitUndoSuppressed {
                    customSpotiflowRuns = reboundCustomRuns
                }
            }

            spotSpatialIndexCache = nil
            spotCellCountsCache = nil
            spotFilterCache = nil
            invalidateSpotCaches()
            scheduleReactiveSpotStatsSync()
            requestRedraw()
            return
        }

        let snapLoadToken = loadToken
        let myToken = spotMaskRebindToken
        let snapActiveLayer = activeMaskLayer
        let snapFallbackMask: TIFFPlane? = (bundle?.isLabelMask == true ? bundle?.channels.first?.plane : bundle?.maskPlane)
        let snapBundleRuns = existingBundleRuns
        let snapCustomRuns = existingCustomRuns

        spotMaskRebindTask = Task { [weak self] in
            let (reboundBundleRuns, reboundCustomRuns) = await Task.detached(priority: .userInitiated) { () -> ([SpotiflowRun], [SpotiflowRun]) in
                let resolvedMask = snapActiveLayer?.effectivePlane() ?? snapFallbackMask
                let bRuns = snapBundleRuns.map { run in
                    SpotiflowRun(
                        id: run.id,
                        name: run.name,
                        modelName: run.modelName,
                        directory: run.directory,
                        dataset: Self.rebindDataset(run.dataset, to: resolvedMask)
                    )
                }
                let cRuns = snapCustomRuns.map { run in
                    SpotiflowRun(
                        id: run.id,
                        name: run.name,
                        modelName: run.modelName,
                        directory: run.directory,
                        dataset: Self.rebindDataset(run.dataset, to: resolvedMask)
                    )
                }
                return (bRuns, cRuns)
            }.value

            await MainActor.run {
                guard let self, !Task.isCancelled,
                      self.loadToken == snapLoadToken,
                      self.spotMaskRebindToken == myToken else { return }
                self.spotMaskRebindTask = nil

                if !reboundBundleRuns.isEmpty, let curBundleRuns = self.bundle?.spotiflowRuns, !curBundleRuns.isEmpty {
                    let byID = Dictionary(reboundBundleRuns.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                    let merged = curBundleRuns.map { cur in
                        if let updated = byID[cur.id], updated.dataset.totalCount == cur.dataset.totalCount {
                            return updated
                        }
                        return cur
                    }
                    self.replaceBundleSpotiflowRuns(merged)
                }

                if !reboundCustomRuns.isEmpty, !self.customSpotiflowRuns.isEmpty {
                    let byID = Dictionary(reboundCustomRuns.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
                    let merged = self.customSpotiflowRuns.map { cur in
                        if let updated = byID[cur.id], updated.dataset.totalCount == cur.dataset.totalCount {
                            return updated
                        }
                        return cur
                    }
                    self.withImplicitUndoSuppressed {
                        self.customSpotiflowRuns = merged
                    }
                }

                self.spotSpatialIndexCache = nil
                self.spotCellCountsCache = nil
                self.spotFilterCache = nil
                self.invalidateSpotCaches()
                self.scheduleReactiveSpotStatsSync()
                self.requestRedraw()
            }
        }
    }

    private nonisolated static func rebindDataset(_ ds: SpotiflowDataset, to maskPlane: TIFFPlane?) -> SpotiflowDataset {
        var newSpots: [SpotiflowSpot] = []
        newSpots.reserveCapacity(ds.spots.count)
        var spotsPerCell: [UInt16: [Int: Int]] = [:]
        var totalSpotsPerCell: [UInt16: Int] = [:]
        var inCellByChannel: [String: Int] = [:]
        var outCellByChannel: [String: Int] = [:]

        let maskW = maskPlane?.width ?? 0
        let maskH = maskPlane?.height ?? 0

        for sp in ds.spots {
            let newCellID: UInt16?
            if let mask = maskPlane, maskW > 0, maskH > 0 {
                let ix = Int(sp.xPx.rounded(.down))
                let iy = Int(sp.yPx.rounded(.down))
                if ix >= 0, ix < maskW, iy >= 0, iy < maskH,
                   let raw = mask.sample(x: ix, y: iy), raw > 0 {
                    newCellID = raw
                } else {
                    newCellID = nil
                }
            } else {
                newCellID = nil
            }
            let updated = SpotiflowSpot(
                id: sp.id,
                xPx: sp.xPx,
                yPx: sp.yPx,
                zPx: sp.zPx,
                probability: sp.probability,
                wavelengthNm: sp.wavelengthNm,
                channelLabel: sp.channelLabel,
                cellID: newCellID,
                peakIntensity: sp.peakIntensity
            )
            newSpots.append(updated)
            if let cid = newCellID, cid > 0 {
                totalSpotsPerCell[cid, default: 0] += 1
                spotsPerCell[cid, default: [:]][sp.wavelengthNm ?? 0, default: 0] += 1
                inCellByChannel[sp.channelLabel, default: 0] += 1
            } else if maskPlane != nil {
                outCellByChannel[sp.channelLabel, default: 0] += 1
            }
        }

        let updatedChannels = ds.channels.map { ch in
            SpotiflowChannelSummary(
                id: ch.id,
                wavelengthNm: ch.wavelengthNm,
                label: ch.label,
                csvURL: ch.csvURL,
                heatmapURL: ch.heatmapURL,
                totalSpots: ch.totalSpots,
                medianProbability: ch.medianProbability,
                meanProbability: ch.meanProbability,
                spotsInCells: inCellByChannel[ch.label] ?? 0,
                spotsOutsideCells: outCellByChannel[ch.label] ?? 0
            )
        }

        return SpotiflowDataset(
            sourceDirectory: ds.sourceDirectory,
            channels: updatedChannels,
            spots: newSpots,
            defaultThreshold: ds.defaultThreshold,
            spotsPerCell: spotsPerCell,
            totalSpotsPerCell: totalSpotsPerCell,
            denseCluster: ds.denseCluster,
            modelName: ds.modelName
        )
    }

    private nonisolated static func sampleLocalPeak3x3(plane: TIFFPlane, cx: Int, cy: Int) -> UInt16 {
        let w = plane.width, h = plane.height
        guard w > 0, h > 0 else { return 0 }
        let x0 = max(0, cx - 1), x1 = min(w - 1, cx + 1)
        let y0 = max(0, cy - 1), y1 = min(h - 1, cy + 1)
        var best: UInt16 = 0
        for y in y0...y1 {
            for x in x0...x1 {
                if let v = plane.sample(x: x, y: y), v > best {
                    best = v
                }
            }
        }
        return best
    }

    private nonisolated static func transformAndRebindDataset(
        _ ds: SpotiflowDataset,
        cropOffset: CGPoint,
        scopeROIs: [ImageJROI],
        channels: [LoadedChannel],
        showRaw: Bool,
        maskPlane: TIFFPlane?,
        width: Int,
        height: Int
    ) -> SpotiflowDataset? {
        let dx = Double(cropOffset.x)
        let dy = Double(cropOffset.y)
        let hasOffset = (dx != 0 || dy != 0)
        let hasScopeROIs = !scopeROIs.isEmpty
        guard hasOffset || hasScopeROIs else { return ds }

        var transformed: [SpotiflowSpot] = []
        transformed.reserveCapacity(ds.spots.count)
        var nextID = 1

        var spotsPerCell: [UInt16: [Int: Int]] = [:]
        var totalSpotsPerCell: [UInt16: Int] = [:]
        var bins: [Int64: (count: Int, sumX: Double, sumY: Double)] = [:]
        let binSize = 64.0

        var byChannelLabel: [String: (summary: SpotiflowChannelSummary?, probs: [Double], inCells: Int, outCells: Int, nm: Int?)] = [:]
        var channelOrder: [String] = []
        let summaryByLabel = Dictionary(ds.channels.map { ($0.label, $0) }, uniquingKeysWith: { first, _ in first })

        for sp in ds.spots {
            let nx = sp.xPx + dx
            let ny = sp.yPx + dy
            guard nx >= -0.5, nx < Double(width) + 0.5, ny >= -0.5, ny < Double(height) + 0.5 else { continue }
            if hasScopeROIs {
                let pt = CGPoint(x: nx, y: ny)
                guard scopeROIs.contains(where: { ROIMeasurementEngine.contains(point: pt, in: $0) }) else {
                    continue
                }
            }

            let ix = Int(nx.rounded(.down))
            let iy = Int(ny.rounded(.down))

            let cellID: UInt16?
            if let mask = maskPlane, mask.width > 0, mask.height > 0 {
                if ix >= 0, ix < mask.width, iy >= 0, iy < mask.height,
                   let raw = mask.sample(x: ix, y: iy), raw > 0 {
                    cellID = raw
                } else {
                    cellID = nil
                }
            } else {
                cellID = sp.cellID
            }

            let matchedChannel = channels.first(where: { SpotiflowReader.spotMatchesChannel(sp, channel: $0) })
            let peak: UInt16? = {
                if let ch = matchedChannel {
                    let plane = showRaw ? (ch.rawPlane ?? ch.plane) : ch.plane
                    let clampedX = min(max(ix, 0), max(0, width - 1))
                    let clampedY = min(max(iy, 0), max(0, height - 1))
                    return sampleLocalPeak3x3(plane: plane, cx: clampedX, cy: clampedY)
                }
                return sp.peakIntensity
            }()

            let updated = SpotiflowSpot(
                id: nextID,
                xPx: nx,
                yPx: ny,
                zPx: sp.zPx,
                probability: sp.probability,
                wavelengthNm: sp.wavelengthNm,
                channelLabel: sp.channelLabel,
                cellID: cellID,
                peakIntensity: peak
            )
            nextID += 1
            transformed.append(updated)

            if let cid = cellID, cid > 0 {
                totalSpotsPerCell[cid, default: 0] += 1
                spotsPerCell[cid, default: [:]][sp.wavelengthNm ?? 0, default: 0] += 1
            }

            let bx = Int64(floor(nx / binSize))
            let by = Int64(floor(ny / binSize))
            let bKey = (bx << 32) ^ (by & 0xFFFF_FFFF)
            var entry = bins[bKey] ?? (0, 0, 0)
            entry.count += 1
            entry.sumX += nx
            entry.sumY += ny
            bins[bKey] = entry

            if byChannelLabel[sp.channelLabel] == nil {
                channelOrder.append(sp.channelLabel)
                byChannelLabel[sp.channelLabel] = (summaryByLabel[sp.channelLabel], [], 0, 0, sp.wavelengthNm)
            }
            byChannelLabel[sp.channelLabel]!.probs.append(sp.probability)
            if cellID != nil {
                byChannelLabel[sp.channelLabel]!.inCells += 1
            } else if maskPlane != nil {
                byChannelLabel[sp.channelLabel]!.outCells += 1
            }
        }

        guard !transformed.isEmpty else { return nil }

        let updatedSummaries: [SpotiflowChannelSummary] = channelOrder.compactMap { label in
            guard var acc = byChannelLabel[label] else { return nil }
            acc.probs.sort()
            let medP = acc.probs.isEmpty ? 0 : acc.probs[acc.probs.count / 2]
            let meanP = acc.probs.isEmpty ? 0 : acc.probs.reduce(0, +) / Double(acc.probs.count)
            let orig = acc.summary
            return SpotiflowChannelSummary(
                id: orig?.id ?? (acc.nm.map { "nm-\($0)" } ?? "lbl-\(label)"),
                wavelengthNm: orig?.wavelengthNm ?? acc.nm,
                label: label,
                csvURL: orig?.csvURL ?? ds.sourceDirectory,
                heatmapURL: orig?.heatmapURL,
                totalSpots: acc.probs.count,
                medianProbability: medP,
                meanProbability: meanP,
                spotsInCells: acc.inCells,
                spotsOutsideCells: acc.outCells
            )
        }.sorted { ($0.wavelengthNm ?? 9999) < ($1.wavelengthNm ?? 9999) }

        let denseCluster: SpotiflowCluster? = bins.values.max { $0.count < $1.count }.map { best in
            SpotiflowCluster(
                xPx: best.sumX / Double(max(1, best.count)),
                yPx: best.sumY / Double(max(1, best.count)),
                count: best.count
            )
        }

        return SpotiflowDataset(
            sourceDirectory: ds.sourceDirectory,
            channels: updatedSummaries,
            spots: transformed,
            defaultThreshold: ds.defaultThreshold,
            spotsPerCell: spotsPerCell,
            totalSpotsPerCell: totalSpotsPerCell,
            denseCluster: denseCluster,
            modelName: ds.modelName
        )
    }

    private nonisolated static func isHeaderOnlySpotCSV(_ url: URL) -> Bool {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        let nonEmpty = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard nonEmpty.count == 1 else { return false }
        let header = nonEmpty[0].lowercased()
        return header.contains("x") && header.contains("y")
    }

    private func deriveDefaultSpotLayerName(
        from urls: [URL],
        dataset: SpotiflowDataset,
        bundle b: ChannelBundle,
        excludeRunID: String?
    ) -> String {
        let baseName: String
        if urls.count > 1 {
            if let m = dataset.modelName, !m.isEmpty {
                baseName = "\(m) (\(urls.count) files)"
            } else {
                baseName = "Spots (\(urls.count) files)"
            }
        } else {
            let rawStem = urls[0].deletingPathExtension().lastPathComponent
            let lowerRaw = rawStem.lowercased()

            let detectedTool: String? = {
                if lowerRaw.contains("rsfish") || lowerRaw.contains("rs-fish") || lowerRaw.contains("rs_fish") { return "RS-FISH" }
                if lowerRaw.contains("trackmate") { return "TrackMate" }
                if lowerRaw.contains("bigfish") || lowerRaw.contains("big-fish") || lowerRaw.contains("big_fish") { return "Big-FISH" }
                if lowerRaw.contains("chromasuite") || lowerRaw.hasSuffix("_puncta") { return "chromasuite" }
                if lowerRaw.contains("spotiflow") { return "Spotiflow" }
                if let m = dataset.modelName, !m.isEmpty { return m }
                return nil
            }()

            // Strip redundant active image stem prefixes (full stem, wavelength-trimmed stem, bundle title)
            var candidateStems: [String] = []
            if let primaryURL = b.sourceURLs.first ?? b.channels.first?.plane.url {
                let s = DIPSInspector.tiffStem(of: primaryURL)
                candidateStems.append(s)
                if let r = s.range(of: #"[_\-.](?:ch|c)?\d{3,4}nm$"#, options: [.regularExpression, .caseInsensitive]) {
                    let trimmed = String(s[..<r.lowerBound])
                    if !trimmed.isEmpty { candidateStems.append(trimmed) }
                }
            }
            let titleStem = (b.title as NSString).deletingPathExtension
            if !titleStem.isEmpty { candidateStems.append(titleStem) }
            candidateStems.sort { $0.count > $1.count }

            var remainder = rawStem
            for s in candidateStems where !s.isEmpty {
                if remainder.lowercased().hasPrefix(s.lowercased()) {
                    remainder = String(remainder.dropFirst(s.count))
                    break
                }
            }

            // Strip boilerplate tool & file-type suffixes from remainder
            let stripPatterns = [
                #"(?i)[_\-.]?rs[_\-]?fish(?:[_\-.]?spots)?"#,
                #"(?i)[_\-.]?trackmate(?:[_\-.]?spots)?"#,
                #"(?i)[_\-.]?big[_\-]?fish(?:[_\-.]?spots)?"#,
                #"(?i)[_\-.]?spotiflow(?:[_\-.]?spots)?"#,
                #"(?i)[_\-.]?spots$"#,
                #"(?i)[_\-.]?puncta$"#,
                #"(?i)[_\-.]?detections$"#,
            ]
            for pat in stripPatterns {
                remainder = remainder.replacingOccurrences(of: pat, with: "", options: .regularExpression)
            }
            remainder = remainder.trimmingCharacters(in: CharacterSet(charactersIn: "_-. "))

            // Extract wavelength token if present
            let channelTag: String? = {
                if let nm = ChannelLoader.parseWavelengthNm(from: remainder) {
                    return "\(nm)nm"
                }
                if dataset.channels.count == 1 {
                    if let nm = dataset.channels[0].wavelengthNm { return "\(nm)nm" }
                    return dataset.channels[0].label
                }
                if let nm = ChannelLoader.parseWavelengthNm(from: rawStem) {
                    return "\(nm)nm"
                }
                return nil
            }()

            // Remove standalone wavelength token from remainder so it isn't duplicated
            var extraTag = remainder
            if let ch = channelTag {
                let escaped = NSRegularExpression.escapedPattern(for: ch)
                extraTag = extraTag.replacingOccurrences(of: "(?i)(?:^|[_.\\-\\s])(?:ch|c)?\(escaped)(?:$|[_.\\-\\s])", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "_-. "))
            }
            extraTag = extraTag.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)

            if let tool = detectedTool {
                var parts = [tool]
                if let ch = channelTag {
                    parts.append(ch)
                } else if dataset.channels.count > 1 {
                    parts.append("\(dataset.channels.count) ch")
                }
                if !extraTag.isEmpty && extraTag.lowercased() != tool.lowercased() {
                    parts.append(extraTag)
                }
                baseName = parts.joined(separator: " · ")
            } else if !remainder.isEmpty {
                baseName = remainder.replacingOccurrences(of: "_", with: " ")
            } else {
                baseName = rawStem
            }
        }

        let existingNames = Set(allSpotiflowRuns.filter { $0.id != excludeRunID }.map { spotLayerDisplayName($0) })
        var unique = baseName
        if existingNames.contains(unique) {
            var n = 2
            while existingNames.contains("\(baseName) #\(n)") { n += 1 }
            unique = "\(baseName) #\(n)"
        }
        return unique
    }

    // MARK: CSV Loading & Fiji RS-FISH Live Auto-Ingest Watcher

    func loadSpotiflowCSV(from url: URL) {
        loadSpotiflowCSV(from: [url])
    }

    func loadSpotiflowCSV(
        from urls: [URL],
        preferredName: String? = nil,
        cropOffset: CGPoint = .zero,
        scopeROIs: [ImageJROI] = [],
        replaceRunID: String? = nil
    ) {
        guard bundle != nil, !urls.isEmpty else { return }
        Task { [weak self] in
            await self?.performLoadSpotiflowCSV(
                from: urls,
                preferredName: preferredName,
                cropOffset: cropOffset,
                scopeROIs: scopeROIs,
                replaceRunID: replaceRunID
            )
        }
    }

    private func performLoadSpotiflowCSV(
        from urls: [URL],
        preferredName: String? = nil,
        cropOffset: CGPoint = .zero,
        scopeROIs: [ImageJROI] = [],
        replaceRunID: String? = nil
    ) async {
        guard let b = bundle, !urls.isEmpty else { return }
        let channels = b.channels
        let maskPlane = activeMaskLayer?.effectivePlane() ?? b.maskPlane
        let width = b.width
        let height = b.height
        let useRaw = showRaw
        let token = loadToken
        if replaceRunID == nil {
            flashStatus("Loading spots CSV…")
        }

        enum CSVLoadOutcome: Sendable {
            case loaded(SpotiflowDataset)
            case zeroSpotsInCSV
            case zeroSpotsInROI
            case parseFailed
        }

        let outcome: CSVLoadOutcome = await Task.detached(priority: .userInitiated) {
            guard let rawLoaded = SpotiflowReader.load(
                csvURLs: urls,
                channels: channels,
                maskPlane: (cropOffset == .zero && scopeROIs.isEmpty) ? maskPlane : nil,
                width: width,
                height: height
            ) else {
                if urls.allSatisfy({ Self.isHeaderOnlySpotCSV($0) }) {
                    return .zeroSpotsInCSV
                }
                return .parseFailed
            }

            if cropOffset != .zero || !scopeROIs.isEmpty {
                if let transformed = Self.transformAndRebindDataset(
                    rawLoaded,
                    cropOffset: cropOffset,
                    scopeROIs: scopeROIs,
                    channels: channels,
                    showRaw: useRaw,
                    maskPlane: maskPlane,
                    width: width,
                    height: height
                ) {
                    return .loaded(transformed)
                }
                return .zeroSpotsInROI
            }
            return .loaded(rawLoaded)
        }.value

        guard self.loadToken == token, let curBundle = self.bundle else { return }
        switch outcome {
        case .loaded(let loaded):
            let runID = replaceRunID ?? "custom-\(UUID().uuidString)"
            let existingIdx = self.customSpotiflowRuns.firstIndex(where: { $0.id == runID })
            let runName: String = {
                if let preferredName, !preferredName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return preferredName
                }
                if let idx = existingIdx {
                    return self.customSpotiflowRuns[idx].name
                }
                return self.deriveDefaultSpotLayerName(from: urls, dataset: loaded, bundle: curBundle, excludeRunID: runID)
            }()
            let run = SpotiflowRun(
                id: runID,
                name: runName,
                modelName: loaded.modelName ?? runName,
                directory: loaded.sourceDirectory,
                dataset: loaded
            )
            self.recordUndo(existingIdx != nil ? "Update Spot Layer" : "Import Spot Layer")
            self.withImplicitUndoSuppressed {
                if let idx = existingIdx {
                    self.customSpotiflowRuns[idx] = run
                } else {
                    self.customSpotiflowRuns.append(run)
                }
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
                self.spotCompartmentHighlightIDs = []
                self.spotCompartmentHighlightRunID = nil
            }
            let unhidden = self.autoUnhideHiddenSpotChannels(for: loaded)
            self.spotSpatialIndexCache = nil
            self.invalidateSpotCaches()
            self.showSpotiflowOverlay = true
            self.scheduleReactiveSpotStatsSync()
            self.requestRedraw()
            let unhidSuffix = unhidden.isEmpty ? "" : " · unhid \(unhidden.joined(separator: ", "))"
            self.flashStatus("Loaded \(Fmt.grouped(loaded.totalCount)) spots across \(loaded.channels.count) channel(s) from \(runName)\(unhidSuffix)")
        case .zeroSpotsInCSV:
            self.flashStatus("0 spots detected in \(urls[0].lastPathComponent)")
        case .zeroSpotsInROI:
            self.flashStatus("0 spots fell inside the selected ROI scope")
        case .parseFailed:
            self.errorMessage = "Could not parse spot coordinates (expected x_px/y_px, x/y, POSITION_X/Y, or axis-0/1 CSV columns)."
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
                self.recordUndo("Load Spotiflow Runs")
                var latestRunID: String?
                self.withImplicitUndoSuppressed {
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
                }
                var unhiddenAll: [String] = []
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
                    self.withImplicitUndoSuppressed {
                        _ = self.hiddenSpotLayerIDs.remove(activeRun.id)
                    }
                    unhiddenAll = self.autoUnhideHiddenSpotChannels(for: activeRun.dataset)
                }
                self.selectedSpotID = nil
                self.selectedSpotRunID = nil
                self.hoveredSpotID = nil
                self.clearSpotColocHighlight()
                self.spotCompartmentHighlightIDs = []
                self.spotCompartmentHighlightRunID = nil
                self.spotSpatialIndexCache = nil
                self.invalidateSpotCaches()
                self.showSpotiflowOverlay = true
                self.scheduleReactiveSpotStatsSync()
                self.requestRedraw()
                let totalSpots = discovered.reduce(0) { $0 + $1.dataset.totalCount }
                let unhidSuffix = unhiddenAll.isEmpty ? "" : " · unhid \(unhiddenAll.joined(separator: ", "))"
                self.flashStatus("Loaded \(discovered.count) Spotiflow run\(discovered.count == 1 ? "" : "s") (\(Fmt.grouped(totalSpots)) spots)\(unhidSuffix)")
            }
        }
    }

    /// Watches `csvURL` for up to 180 s after launching Fiji RS-FISH and automatically ingests it as a Spot Layer.
    /// Requires 2 consecutive 400 ms confirmation polls with identical `(fileSize, modDate)` before importing so
    /// Java's 4 KB buffered writer flushes never cause partial-row imports, then performs a 1.5 s growth re-check
    /// replacing the imported run in-place if more rows flushed. Always clears `onStateChange(nil)` on exit.
    func watchFijiRSFishOutputCSV(
        _ csvURL: URL,
        cropOffset: CGPoint = .zero,
        scopeROIs: [ImageJROI] = [],
        preferredName: String? = nil,
        onStateChange: ((String?) -> Void)? = nil
    ) {
        fijiRSFishWatchCleanup?()
        fijiRSFishWatchCleanup = nil
        fijiRSFishWatchTask?.cancel()
        fijiRSFishWatchToken += 1
        let watchToken = fijiRSFishWatchToken

        var didClearState = false
        let clearWatchState: @MainActor () -> Void = { [weak self] in
            guard !didClearState else { return }
            didClearState = true
            onStateChange?(nil)
            if let self, self.fijiRSFishWatchToken == watchToken {
                self.fijiRSFishWatchTask = nil
                self.fijiRSFishWatchCleanup = nil
            }
        }
        fijiRSFishWatchCleanup = clearWatchState

        let stdURL = csvURL.standardizedFileURL
        let fm = FileManager.default
        let existedBefore = fm.fileExists(atPath: stdURL.path)
        let baselineAttrs = existedBefore ? (try? fm.attributesOfItem(atPath: stdURL.path)) : nil
        let baselineMod = baselineAttrs?[.modificationDate] as? Date
        let baselineSize = (baselineAttrs?[.size] as? NSNumber)?.int64Value ?? 0
        let token = loadToken
        let watchRunID = "rsfish-\(UUID().uuidString.prefix(8))"

        func fileStamp(at path: String) -> (size: Int64, mod: Date?)? {
            let localFM = FileManager.default
            guard localFM.fileExists(atPath: path),
                  let attrs = try? localFM.attributesOfItem(atPath: path) else {
                return nil
            }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mod = attrs[.modificationDate] as? Date
            return (size, mod)
        }

        fijiRSFishWatchTask = Task { [weak self] in
            defer {
                Task { @MainActor in
                    clearWatchState()
                }
            }
            let deadline = Date().addingTimeInterval(180.0)
            var lastStamp: (size: Int64, mod: Date?)? = nil
            var consecutiveMatches = 0

            while !Task.isCancelled && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                let stillSameDataset: Bool = await MainActor.run {
                    guard let self else { return false }
                    return self.loadToken == token && self.fijiRSFishWatchToken == watchToken
                }
                guard stillSameDataset else { return }

                guard let stamp = fileStamp(at: stdURL.path), stamp.size > 0 else {
                    lastStamp = nil
                    consecutiveMatches = 0
                    continue
                }
                let isFresh = !existedBefore || stamp.mod != baselineMod || stamp.size != baselineSize
                guard isFresh else { continue }

                if let prev = lastStamp, prev.size == stamp.size, prev.mod == stamp.mod {
                    consecutiveMatches += 1
                } else {
                    lastStamp = stamp
                    consecutiveMatches = 0
                }
                // Require 2 consecutive 400 ms polls with identical (fileSize, modDate) after initial observation.
                guard consecutiveMatches >= 2 else { continue }

                let importedSize = stamp.size
                let importedMod = stamp.mod
                await MainActor.run {
                    guard let self, self.loadToken == token, self.fijiRSFishWatchToken == watchToken else { return }
                    onStateChange?("Importing \(stdURL.lastPathComponent)…")
                }
                await self?.performLoadSpotiflowCSV(
                    from: [stdURL],
                    preferredName: preferredName,
                    cropOffset: cropOffset,
                    scopeROIs: scopeROIs,
                    replaceRunID: watchRunID
                )

                // Single 1.5 s stability re-check: if Fiji flushed additional rows, stabilize and reload in-place.
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled else { return }
                let stillValidAfterRecheck: Bool = await MainActor.run {
                    guard let self else { return false }
                    return self.loadToken == token && self.fijiRSFishWatchToken == watchToken
                }
                guard stillValidAfterRecheck else { return }

                if let laterStamp = fileStamp(at: stdURL.path),
                   laterStamp.size > importedSize || (laterStamp.size > 0 && laterStamp.mod != importedMod) {
                    var settleStamp = laterStamp
                    var settleMatches = 0
                    let settleDeadline = Date().addingTimeInterval(10.0)
                    while !Task.isCancelled && Date() < settleDeadline && settleMatches < 2 {
                        try? await Task.sleep(for: .milliseconds(400))
                        guard !Task.isCancelled else { return }
                        if let cur = fileStamp(at: stdURL.path), cur.size > 0 {
                            if cur.size == settleStamp.size && cur.mod == settleStamp.mod {
                                settleMatches += 1
                            } else {
                                settleStamp = cur
                                settleMatches = 0
                            }
                        }
                    }
                    guard !Task.isCancelled else { return }
                    await self?.performLoadSpotiflowCSV(
                        from: [stdURL],
                        preferredName: preferredName,
                        cropOffset: cropOffset,
                        scopeROIs: scopeROIs,
                        replaceRunID: watchRunID
                    )
                }
                return
            }

            if !Task.isCancelled {
                await MainActor.run {
                    guard let self, self.loadToken == token, self.fijiRSFishWatchToken == watchToken else { return }
                    self.flashStatus("Timed out waiting for Fiji RS-FISH CSV (\(stdURL.lastPathComponent))")
                }
            }
        }
    }
}
