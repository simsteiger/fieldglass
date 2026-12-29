import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Multi-Layer Spot & RS-FISH Manager Engine (Pure Swift 6 · Non-Destructive Layer Stack)

@MainActor
private enum InstantSpotRequestLedger {
    private final class WeakBox {
        weak var model: AppModel?
        var requestID: UInt64
        init(model: AppModel, requestID: UInt64) {
            self.model = model
            self.requestID = requestID
        }
    }

    private static var nextID: UInt64 = 0
    private static var entries: [ObjectIdentifier: WeakBox] = [:]

    static func begin(for model: AppModel) -> UInt64 {
        entries = entries.filter { $0.value.model != nil }
        nextID &+= 1
        entries[ObjectIdentifier(model)] = WeakBox(model: model, requestID: nextID)
        return nextID
    }

    static func isCurrent(_ id: UInt64, for model: AppModel) -> Bool {
        guard let box = entries[ObjectIdentifier(model)], box.model === model else { return false }
        return box.requestID == id
    }
}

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
        let willShow = hiddenSpotLayerIDs.contains(runID) || !showSpotiflowOverlay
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
        invalidateSpotCaches(clearSpatialIndices: false)
        bumpDisplayRevision()
        requestRedraw()
    }

    func renameSpotLayer(_ runID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, spotLayerCustomNames[runID] != trimmed else { return }
        recordUndo("Rename Spot Layer")
        withImplicitUndoSuppressed {
            spotLayerCustomNames[runID] = trimmed
        }
        invalidateSpotCaches(clearSpatialIndices: false)
        scheduleReactiveSpotStatsSync()
        bumpDisplayRevision()
        requestRedraw()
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
                excludedSpotIDsByRunID.removeValue(forKey: runID)
                manualAddedSpotsByRunID.removeValue(forKey: runID)
                curatedSpotRunsCache = nil
                spotCurationVersion &+= 1
            } else {
                removedSpotLayerIDs.insert(runID)
            }
            hiddenSpotLayerIDs.remove(runID)
            spotLayerColors.removeValue(forKey: runID)
            spotLayerCustomNames.removeValue(forKey: runID)
            showExcludedSpotsInTable = false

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
        guard let b = bundle, !b.isLabelMask else { return }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            return
        }
        guard !isRunningInstantSpots else { return }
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
        let maskPlane = activeMaskLayer.map { cachedEffectiveMask16Plane(for: $0) } ?? b.maskPlane
        let maskPlane32 = activeMask32Plane(for: b) ?? b.maskPlane32
        let token = loadToken
        let startTextureGen = textureGeneration
        let requestID = InstantSpotRequestLedger.begin(for: self)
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
                    maskPlane: maskPlane,
                    maskPlane32: maskPlane32
                )
                return (detected, (CFAbsoluteTimeGetCurrent() - t0) * 1000.0)
            }.value

            await MainActor.run {
                guard let self,
                      InstantSpotRequestLedger.isCurrent(requestID, for: self) else { return }
                let sameLoad = (self.loadToken == token)
                let sameMount = (self.textureGeneration == startTextureGen)
                guard sameLoad || sameMount else { return }
                self.isRunningInstantSpots = false
                if sameLoad && !sameMount {
                    let msg = "Find Spots discarded — image plane changed"
                    self.flashStatus(msg)
                    completion?(msg)
                    return
                }
                guard sameLoad && sameMount else { return }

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
                    ? String(format: "DoG+RS · %@ (σ=%.1f)", channelTag, clampedSigma)
                    : String(format: "DoG+RS · %@ · %@ (σ=%.1f)", channelTag, scopeLabel, clampedSigma)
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
                self.recordUndo("Find Spots (DoG+RS)")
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
                    self.showExcludedSpotsInTable = false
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
            let sx = bundle.map { Double($0.originalWidth ?? $0.width) / Double(max(1, $0.width)) } ?? 1.0
            let sy = bundle.map { Double($0.originalHeight ?? $0.height) / Double(max(1, $0.height)) } ?? 1.0
            try RadialSymmetrySpotCaller.exportRSFishCSV(
                spots: spotsToExport,
                to: dest,
                zIndex: displayZ,
                channelIndexByLabel: chMap,
                overviewScaleX: sx,
                overviewScaleY: sy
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

    private nonisolated static func lookupCellID32(
        atX x: Double,
        y: Double,
        mask16: TIFFPlane?,
        mask32: MaskPlane?
    ) -> UInt32? {
        guard x.isFinite, y.isFinite else { return nil }
        let ix = Int(x.rounded())
        let iy = Int(y.rounded())
        if let m32 = mask32, m32.width > 0, m32.height > 0 {
            let raw = m32.maskLabel32(atX: ix, y: iy)
            return raw > 0 ? raw : nil
        }
        if let m16 = mask16, m16.width > 0, m16.height > 0 {
            let raw = m16.maskLabel32(atX: ix, y: iy)
            return raw > 0 ? raw : nil
        }
        return nil
    }

    /// Recomputes `cellID` (lossless 32-bit) and per-cell / in-cell counts on all loaded spot runs against the current active mask plane.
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
            let maskPlane32: MaskPlane? = bundle.flatMap { activeMask32Plane(for: $0) } ?? bundle?.maskPlane32
            let maskPlane: TIFFPlane? = activeMaskLayer.map { cachedEffectiveMask16Plane(for: $0) }
                ?? (bundle?.isLabelMask == true ? bundle?.channels.first?.plane : bundle?.maskPlane)

            if !existingBundleRuns.isEmpty {
                let reboundBundleRuns = existingBundleRuns.map { run in
                    SpotiflowRun(
                        id: run.id,
                        name: run.name,
                        modelName: run.modelName,
                        directory: run.directory,
                        dataset: Self.rebindDataset(run.dataset, to: maskPlane, maskPlane32: maskPlane32)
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
                        dataset: Self.rebindDataset(run.dataset, to: maskPlane, maskPlane32: maskPlane32)
                    )
                }
                withImplicitUndoSuppressed {
                    customSpotiflowRuns = reboundCustomRuns
                }
            }

            if !manualAddedSpotsByRunID.isEmpty {
                var reboundManual: [String: [SpotiflowSpot]] = [:]
                for (rid, list) in manualAddedSpotsByRunID {
                    reboundManual[rid] = list.map { sp in
                        let newCellID = Self.lookupCellID32(atX: sp.xPx, y: sp.yPx, mask16: maskPlane, mask32: maskPlane32)
                        return SpotiflowSpot(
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
                    }
                }
                manualAddedSpotsByRunID = reboundManual
            }

            curatedSpotRunsCache = nil
            spotCurationVersion &+= 1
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
        let snapMask32: MaskPlane? = bundle.flatMap { activeMask32Plane(for: $0) } ?? bundle?.maskPlane32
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
                        dataset: Self.rebindDataset(run.dataset, to: resolvedMask, maskPlane32: snapMask32)
                    )
                }
                let cRuns = snapCustomRuns.map { run in
                    SpotiflowRun(
                        id: run.id,
                        name: run.name,
                        modelName: run.modelName,
                        directory: run.directory,
                        dataset: Self.rebindDataset(run.dataset, to: resolvedMask, maskPlane32: snapMask32)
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

                if !self.manualAddedSpotsByRunID.isEmpty {
                    let resolvedMask32 = self.bundle.flatMap { self.activeMask32Plane(for: $0) } ?? self.bundle?.maskPlane32
                    let resolvedMask = self.activeMaskLayer.map { self.cachedEffectiveMask16Plane(for: $0) }
                        ?? (self.bundle?.isLabelMask == true ? self.bundle?.channels.first?.plane : self.bundle?.maskPlane)
                    self.rebindManualSpotsToMask(resolvedMask, maskPlane32: resolvedMask32)
                }

                self.curatedSpotRunsCache = nil
                self.spotCurationVersion &+= 1
                self.spotSpatialIndexCache = nil
                self.spotCellCountsCache = nil
                self.spotFilterCache = nil
                self.invalidateSpotCaches()
                self.scheduleReactiveSpotStatsSync()
                self.requestRedraw()
            }
        }
    }

    private func rebindManualSpotsToMask(_ maskPlane: TIFFPlane?, maskPlane32: MaskPlane? = nil) {
        guard !manualAddedSpotsByRunID.isEmpty else { return }
        var reboundManual: [String: [SpotiflowSpot]] = [:]
        for (rid, list) in manualAddedSpotsByRunID {
            reboundManual[rid] = list.map { sp in
                let newCellID = Self.lookupCellID32(atX: sp.xPx, y: sp.yPx, mask16: maskPlane, mask32: maskPlane32)
                return SpotiflowSpot(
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
            }
        }
        manualAddedSpotsByRunID = reboundManual
        curatedSpotRunsCache = nil
        spotCurationVersion &+= 1
    }

    private nonisolated static func rebindDataset(
        _ ds: SpotiflowDataset,
        to maskPlane: TIFFPlane?,
        maskPlane32: MaskPlane? = nil
    ) -> SpotiflowDataset {
        var newSpots: [SpotiflowSpot] = []
        newSpots.reserveCapacity(ds.spots.count)
        var spotsPerCell: [UInt32: [Int: Int]] = [:]
        var totalSpotsPerCell: [UInt32: Int] = [:]
        var inCellByChannel: [String: Int] = [:]
        var outCellByChannel: [String: Int] = [:]

        let hasMask = (maskPlane32 != nil) || (maskPlane != nil)

        for sp in ds.spots {
            let newCellID = lookupCellID32(atX: sp.xPx, y: sp.yPx, mask16: maskPlane, mask32: maskPlane32)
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
            } else if hasMask {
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
                spotsOutsideCells: outCellByChannel[ch.label] ?? 0,
                skippedRowCount: ch.skippedRowCount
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
            modelName: ds.modelName,
            skippedRowCount: ds.skippedRowCount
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

    private nonisolated static func rebindDatasetToTargetChannel(
        _ ds: SpotiflowDataset,
        channel: LoadedChannel,
        showRaw: Bool,
        maskPlane: TIFFPlane?,
        maskPlane32: MaskPlane? = nil,
        width: Int,
        height: Int,
        samplePeaks: Bool
    ) -> SpotiflowDataset {
        let activePlane = (showRaw ? channel.rawPlane : nil) ?? channel.plane
        var newSpots: [SpotiflowSpot] = []
        newSpots.reserveCapacity(ds.spots.count)
        var spotsPerCell: [UInt32: [Int: Int]] = [:]
        var totalSpotsPerCell: [UInt32: Int] = [:]
        var probs: [Double] = []
        probs.reserveCapacity(ds.spots.count)
        var inCells = 0
        var outCells = 0
        let hasMask = (maskPlane32 != nil) || (maskPlane != nil)

        for sp in ds.spots {
            let peak: UInt16?
            if samplePeaks, activePlane.width > 0, activePlane.height > 0, sp.xPx.isFinite, sp.yPx.isFinite {
                let ix = min(max(Int(sp.xPx.rounded()), 0), max(0, min(width, activePlane.width) - 1))
                let iy = min(max(Int(sp.yPx.rounded()), 0), max(0, min(height, activePlane.height) - 1))
                peak = sampleLocalPeak3x3(plane: activePlane, cx: ix, cy: iy)
            } else {
                peak = sp.peakIntensity
            }
            let updated = SpotiflowSpot(
                id: sp.id,
                xPx: sp.xPx,
                yPx: sp.yPx,
                zPx: sp.zPx,
                probability: sp.probability,
                wavelengthNm: channel.wavelengthNm,
                channelLabel: channel.label,
                cellID: sp.cellID,
                peakIntensity: peak
            )
            newSpots.append(updated)
            probs.append(sp.probability)
            if let cid = sp.cellID, cid > 0 {
                totalSpotsPerCell[cid, default: 0] += 1
                spotsPerCell[cid, default: [:]][channel.wavelengthNm ?? 0, default: 0] += 1
                inCells += 1
            } else if hasMask {
                outCells += 1
            }
        }

        probs.sort()
        let medP = probs.isEmpty ? 0 : probs[probs.count / 2]
        let meanP = probs.isEmpty ? 0 : probs.reduce(0, +) / Double(probs.count)
        let origSummary = ds.channels.first
        let summaryID = channel.wavelengthNm.map { "nm-\($0)" } ?? "lbl-\(channel.label)"
        let summary = SpotiflowChannelSummary(
            id: summaryID,
            wavelengthNm: channel.wavelengthNm,
            label: channel.label,
            csvURL: origSummary?.csvURL ?? ds.sourceDirectory,
            heatmapURL: origSummary?.heatmapURL,
            totalSpots: newSpots.count,
            medianProbability: medP,
            meanProbability: meanP,
            spotsInCells: inCells,
            spotsOutsideCells: outCells,
            skippedRowCount: origSummary?.skippedRowCount ?? ds.skippedRowCount
        )

        return SpotiflowDataset(
            sourceDirectory: ds.sourceDirectory,
            channels: [summary],
            spots: newSpots,
            defaultThreshold: ds.defaultThreshold,
            spotsPerCell: spotsPerCell,
            totalSpotsPerCell: totalSpotsPerCell,
            denseCluster: ds.denseCluster,
            modelName: ds.modelName,
            skippedRowCount: ds.skippedRowCount
        )
    }

    private nonisolated static func transformAndRebindDataset(
        _ ds: SpotiflowDataset,
        cropOffset: CGPoint,
        scopeROIs: [ImageJROI],
        channels: [LoadedChannel],
        forcedChannel: LoadedChannel? = nil,
        showRaw: Bool,
        maskPlane: TIFFPlane?,
        maskPlane32: MaskPlane? = nil,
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

        var spotsPerCell: [UInt32: [Int: Int]] = [:]
        var totalSpotsPerCell: [UInt32: Int] = [:]
        var bins: [Int64: (count: Int, sumX: Double, sumY: Double)] = [:]
        let binSize = 64.0
        let hasMask = (maskPlane32 != nil) || (maskPlane != nil)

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

            let ix = Int(nx.rounded())
            let iy = Int(ny.rounded())

            let cellID: UInt32? = hasMask
                ? lookupCellID32(atX: nx, y: ny, mask16: maskPlane, mask32: maskPlane32)
                : sp.cellID

            let matchedChannel = forcedChannel ?? channels.first(where: { SpotiflowReader.spotMatchesChannel(sp, channel: $0) })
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
            } else if hasMask {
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
                spotsOutsideCells: acc.outCells,
                skippedRowCount: orig?.skippedRowCount ?? 0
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
            modelName: ds.modelName,
            skippedRowCount: ds.skippedRowCount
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
        replaceRunID: String? = nil,
        targetChannel: LoadedChannel? = nil,
        coordinatesInOverviewSpace: Bool = false
    ) async {
        guard let b = bundle, !urls.isEmpty else { return }
        let channels = b.channels
        let maskPlane = activeMaskLayer.map { cachedEffectiveMask16Plane(for: $0) } ?? b.maskPlane
        let maskPlane32 = activeMask32Plane(for: b) ?? b.maskPlane32
        let width = b.width
        let height = b.height
        let needsTransform = cropOffset != .zero || !scopeROIs.isEmpty
        // External full-resolution disk CSVs must scale into the active GPU overview coordinate space;
        // CSVs computed directly on a staged overview or ROI crop (e.g., Fiji RS-FISH) are already in overview space.
        let useOverviewCoords = coordinatesInOverviewSpace || needsTransform
        let overviewScaleX = useOverviewCoords ? 1.0 : Double(b.originalWidth ?? width) / Double(max(1, width))
        let overviewScaleY = useOverviewCoords ? 1.0 : Double(b.originalHeight ?? height) / Double(max(1, height))
        let useRaw = showRaw
        let token = loadToken
        if replaceRunID == nil {
            flashStatus("Loading spots CSV…")
        }

        enum CSVLoadOutcome: Sendable {
            case loaded(SpotiflowDataset)
            case zeroSpotsInCSV
            case zeroSpotsInROI
            case allRowsSkipped(Int)
            case parseFailed
        }

        let outcome: CSVLoadOutcome = await Task.detached(priority: .userInitiated) {
            guard let rawLoaded = SpotiflowReader.load(
                csvURLs: urls,
                channels: channels,
                maskPlane: needsTransform ? nil : maskPlane,
                maskPlane32: needsTransform ? nil : maskPlane32,
                width: width,
                height: height,
                overviewScaleX: overviewScaleX,
                overviewScaleY: overviewScaleY
            ) else {
                let diag = SpotiflowReader.diagnoseEmptyLoad(
                    csvURLs: urls,
                    width: width,
                    height: height,
                    overviewScaleX: overviewScaleX,
                    overviewScaleY: overviewScaleY
                )
                if diag.skippedRowCount > 0 {
                    return .allRowsSkipped(diag.skippedRowCount)
                }
                if diag.recognizedHeaderCount > 0 || urls.allSatisfy({ Self.isHeaderOnlySpotCSV($0) }) {
                    return .zeroSpotsInCSV
                }
                return .parseFailed
            }

            let channelBound: SpotiflowDataset
            if let forcedCh = targetChannel {
                channelBound = Self.rebindDatasetToTargetChannel(
                    rawLoaded,
                    channel: forcedCh,
                    showRaw: useRaw,
                    maskPlane: needsTransform ? nil : maskPlane,
                    maskPlane32: needsTransform ? nil : maskPlane32,
                    width: width,
                    height: height,
                    samplePeaks: !needsTransform
                )
            } else {
                channelBound = rawLoaded
            }

            if needsTransform {
                if let transformed = Self.transformAndRebindDataset(
                    channelBound,
                    cropOffset: cropOffset,
                    scopeROIs: scopeROIs,
                    channels: channels,
                    forcedChannel: targetChannel,
                    showRaw: useRaw,
                    maskPlane: maskPlane,
                    maskPlane32: maskPlane32,
                    width: width,
                    height: height
                ) {
                    return .loaded(transformed)
                }
                return .zeroSpotsInROI
            }
            return .loaded(channelBound)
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
                self.showExcludedSpotsInTable = false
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
            let skippedSuffix = loaded.skippedRowCount > 0
                ? " · \(Fmt.grouped(loaded.skippedRowCount)) \(loaded.skippedRowCount == 1 ? "row" : "rows") skipped"
                : ""
            let unhidSuffix = unhidden.isEmpty ? "" : " · unhid \(unhidden.joined(separator: ", "))"
            self.flashStatus("Loaded \(Fmt.grouped(loaded.totalCount)) spots across \(loaded.channels.count) channel(s) from \(runName)\(skippedSuffix)\(unhidSuffix)")
        case .zeroSpotsInCSV:
            self.flashStatus("0 spots detected in \(urls[0].lastPathComponent)")
        case .zeroSpotsInROI:
            self.flashStatus("0 spots fell inside the selected ROI scope")
        case .allRowsSkipped(let skipped):
            let fileDesc = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) CSV files"
            self.errorMessage = "No valid spots imported from \(fileDesc) — all \(Fmt.grouped(skipped)) \(skipped == 1 ? "row was" : "rows were") malformed or outside image bounds."
            self.flashStatus("0 spots imported · \(Fmt.grouped(skipped)) \(skipped == 1 ? "row" : "rows") skipped")
        case .parseFailed:
            self.errorMessage = "Could not parse spot coordinates (expected x_px/y_px, x/y, POSITION_X/Y, or axis-0/1 CSV columns)."
        }
    }

    /// Ingests Spotiflow runs/CSVs directly from `directory` (including custom Spotiflow output paths)
    /// without calling destructive `reload(...)` so masks, ROIs, and display adjustments remain intact.
    func loadSpotiflowFromDirectory(_ directory: URL, onResult: ((Bool) -> Void)? = nil) {
        guard let b = bundle else {
            onResult?(false)
            return
        }
        let channels = b.channels
        let maskPlane = activeMaskLayer.map { cachedEffectiveMask16Plane(for: $0) } ?? b.maskPlane
        let maskPlane32 = activeMask32Plane(for: b) ?? b.maskPlane32
        let width = b.width
        let height = b.height
        let overviewScaleX = Double(b.originalWidth ?? width) / Double(max(1, width))
        let overviewScaleY = Double(b.originalHeight ?? height) / Double(max(1, height))
        let sourceURLs = b.sourceURLs.isEmpty ? b.channels.map(\.plane.url) : b.sourceURLs
        let targetDir = directory.standardizedFileURL
        let token = loadToken
        flashStatus("Loading Spotiflow output from \(targetDir.lastPathComponent)…")

        Task { [weak self] in
            let scanResult: (runs: [SpotiflowRun], allSkippedCount: Int) = await Task.detached(priority: .userInitiated) {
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

                var inspectedCandidateCSVs: [URL] = []

                func scanSpotsDir(_ dir: URL) -> [SpotiflowRun] {
                    var isDir: ObjCBool = false
                    guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return [] }
                    var runs: [SpotiflowRun] = []

                    let directCSVs = spotCSVs(in: dir)
                    inspectedCandidateCSVs.append(contentsOf: directCSVs)
                    if !directCSVs.isEmpty,
                       let ds = SpotiflowReader.load(
                           csvURLs: directCSVs,
                           sourceDirectory: dir,
                           channels: channels,
                           maskPlane: maskPlane,
                           maskPlane32: maskPlane32,
                           width: width,
                           height: height,
                           overviewScaleX: overviewScaleX,
                           overviewScaleY: overviewScaleY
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
                            inspectedCandidateCSVs.append(contentsOf: subCSVs)
                            guard !subCSVs.isEmpty,
                                  let ds = SpotiflowReader.load(
                                      csvURLs: subCSVs,
                                      sourceDirectory: sub,
                                      channels: channels,
                                      maskPlane: maskPlane,
                                      maskPlane32: maskPlane32,
                                      width: width,
                                      height: height,
                                      overviewScaleX: overviewScaleX,
                                      overviewScaleY: overviewScaleY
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
                        maskPlane32: maskPlane32,
                        width: width,
                        height: height,
                        overviewScaleX: overviewScaleX,
                        overviewScaleY: overviewScaleY
                    )
                }
                let skippedWhenEmpty: Int = {
                    guard runs.isEmpty, !inspectedCandidateCSVs.isEmpty else { return 0 }
                    return SpotiflowReader.diagnoseEmptyLoad(
                        csvURLs: inspectedCandidateCSVs,
                        width: width,
                        height: height,
                        overviewScaleX: overviewScaleX,
                        overviewScaleY: overviewScaleY
                    ).skippedRowCount
                }()
                return (runs, skippedWhenEmpty)
            }.value

            await MainActor.run {
                guard let self, self.loadToken == token else {
                    onResult?(false)
                    return
                }
                let discovered = scanResult.runs
                guard !discovered.isEmpty else {
                    if scanResult.allSkippedCount > 0 {
                        let skipped = scanResult.allSkippedCount
                        self.errorMessage = "No valid spots imported from \(targetDir.lastPathComponent) — all \(Fmt.grouped(skipped)) \(skipped == 1 ? "row was" : "rows were") malformed or outside image bounds."
                        self.flashStatus("0 spots imported · \(Fmt.grouped(skipped)) \(skipped == 1 ? "row" : "rows") skipped")
                    } else {
                        self.flashStatus("No Spotiflow CSVs found in \(targetDir.lastPathComponent)")
                    }
                    onResult?(false)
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
                self.showExcludedSpotsInTable = false
                self.clearSpotColocHighlight()
                self.spotCompartmentHighlightIDs = []
                self.spotCompartmentHighlightRunID = nil
                self.spotSpatialIndexCache = nil
                self.invalidateSpotCaches()
                self.showSpotiflowOverlay = true
                self.scheduleReactiveSpotStatsSync()
                self.requestRedraw()
                let totalSpots = discovered.reduce(0) { $0 + $1.dataset.totalCount }
                let totalSkipped = discovered.reduce(0) { $0 + $1.dataset.skippedRowCount }
                let skippedSuffix = totalSkipped > 0
                    ? " · \(Fmt.grouped(totalSkipped)) \(totalSkipped == 1 ? "row" : "rows") skipped"
                    : ""
                let unhidSuffix = unhiddenAll.isEmpty ? "" : " · unhid \(unhiddenAll.joined(separator: ", "))"
                self.flashStatus("Loaded \(discovered.count) Spotiflow run\(discovered.count == 1 ? "" : "s") (\(Fmt.grouped(totalSpots)) spots)\(skippedSuffix)\(unhidSuffix)")
                onResult?(true)
            }
        }
    }

    // MARK: Non-Destructive Spot Curation (Reject / Restore / Manual Peak-Snapped Add)

    func excludedSpotIDs(inRun runID: String) -> Set<Int> {
        excludedSpotIDsByRunID[runID] ?? []
    }

    func excludedSpotCount(inRun runID: String) -> Int {
        excludedSpotIDsByRunID[runID]?.count ?? 0
    }

    func manualSpotIDs(inRun runID: String) -> Set<Int> {
        Set((manualAddedSpotsByRunID[runID] ?? []).map(\.id))
    }

    /// Returns the original detected spots currently marked rejected for `runID`.
    func excludedSpots(inRun runID: String) -> [SpotiflowSpot] {
        guard let excluded = excludedSpotIDsByRunID[runID], !excluded.isEmpty,
              let rawRun = rawSpotiflowRuns.first(where: { $0.id == runID }) else {
            return []
        }
        return rawRun.dataset.spots.filter { excluded.contains($0.id) }
    }

    /// Rejects one or more spots in `runID` non-destructively (detected spots are excluded and restorable;
    /// manually added spots are removed from `manualAddedSpotsByRunID`). Fully undoable (`⌘Z`).
    func rejectSpots(_ spotIDs: Set<Int>, inRun runID: String) {
        guard !spotIDs.isEmpty, rawSpotiflowRuns.contains(where: { $0.id == runID }) else { return }
        let manualList = manualAddedSpotsByRunID[runID] ?? []
        let manualIDs = Set(manualList.map(\.id))
        let manualToRemove = spotIDs.intersection(manualIDs)
        let detectedToExclude = spotIDs.subtracting(manualIDs)
        let existingExcluded = excludedSpotIDsByRunID[runID] ?? []
        let newlyExcluded = detectedToExclude.subtracting(existingExcluded)
        guard !manualToRemove.isEmpty || !newlyExcluded.isEmpty else { return }

        let totalAffected = manualToRemove.count + newlyExcluded.count
        recordUndo(totalAffected == 1 ? "Reject Spot" : "Reject \(totalAffected) Spots")

        if !manualToRemove.isEmpty {
            let remaining = manualList.filter { !manualToRemove.contains($0.id) }
            if remaining.isEmpty {
                manualAddedSpotsByRunID.removeValue(forKey: runID)
            } else {
                manualAddedSpotsByRunID[runID] = remaining
            }
        }
        if !newlyExcluded.isEmpty {
            var nextSet = existingExcluded
            nextSet.formUnion(newlyExcluded)
            excludedSpotIDsByRunID[runID] = nextSet
        }

        if let selID = selectedSpotID,
           (selectedSpotRunID == nil || selectedSpotRunID == runID),
           spotIDs.contains(selID) {
            selectedSpotID = nil
            selectedSpotRunID = nil
        }

        curatedSpotRunsCache = nil
        spotCurationVersion &+= 1
        invalidateSpotCaches()
        scheduleReactiveSpotStatsSync()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus(totalAffected == 1
                    ? "Rejected 1 spot (⌘Z to undo)"
                    : "Rejected \(Fmt.grouped(totalAffected)) spots (⌘Z to undo)")
    }

    /// Restores specific rejected spots in `runID`. Fully undoable (`⌘Z`).
    func restoreSpots(_ spotIDs: Set<Int>, inRun runID: String) {
        guard !spotIDs.isEmpty, var existing = excludedSpotIDsByRunID[runID], !existing.isEmpty else { return }
        let toRestore = spotIDs.intersection(existing)
        guard !toRestore.isEmpty else { return }

        recordUndo(toRestore.count == 1 ? "Restore Spot" : "Restore \(toRestore.count) Spots")
        existing.subtract(toRestore)
        if existing.isEmpty {
            excludedSpotIDsByRunID.removeValue(forKey: runID)
            if activeSpotiflowRun?.id == runID {
                showExcludedSpotsInTable = false
            }
        } else {
            excludedSpotIDsByRunID[runID] = existing
        }

        curatedSpotRunsCache = nil
        spotCurationVersion &+= 1
        invalidateSpotCaches()
        scheduleReactiveSpotStatsSync()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Restored \(Fmt.grouped(toRestore.count)) spot\(toRestore.count == 1 ? "" : "s")")
    }

    /// Restores every rejected spot in `runID`. Fully undoable (`⌘Z`).
    func restoreAllExcludedSpots(inRun runID: String) {
        guard let existing = excludedSpotIDsByRunID[runID], !existing.isEmpty else { return }
        let count = existing.count
        recordUndo("Restore All Rejected Spots")
        excludedSpotIDsByRunID.removeValue(forKey: runID)
        if activeSpotiflowRun?.id == runID {
            showExcludedSpotsInTable = false
        }
        curatedSpotRunsCache = nil
        spotCurationVersion &+= 1
        invalidateSpotCaches()
        scheduleReactiveSpotStatsSync()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Restored all \(Fmt.grouped(count)) rejected spot\(count == 1 ? "" : "s")")
    }

    /// Snaps a new manual spot to the brightest 3×3 parabolic subpixel peak within `±searchRadiusPx`
    /// around `point` on `channelIndex`, attaching it to the matching active spot run (or creating a
    /// `"Manual Spots · <Channel>"` layer if none exists). Fully undoable (`⌘Z`).
    @discardableResult
    func addManualSpotAtLocalPeak(near point: CGPoint, channelIndex: Int, searchRadiusPx: Int = 4) -> SpotiflowSpot? {
        guard let b = bundle, b.channels.indices.contains(channelIndex) else {
            flashStatus("Open an image to add a manual spot")
            return nil
        }
        let ch = b.channels[channelIndex]
        let plane = (showRaw ? ch.rawPlane : nil) ?? ch.plane
        guard let refined = SubpixelPeakRefiner.refinePeak(
            in: plane,
            nearX: Double(point.x),
            nearY: Double(point.y),
            searchRadiusPx: searchRadiusPx
        ) else {
            flashStatus("Could not locate local intensity peak")
            return nil
        }

        let maskPlane = activeMaskLayer.map { cachedEffectiveMask16Plane(for: $0) } ?? b.maskPlane
        let maskPlane32 = activeMask32Plane(for: b) ?? b.maskPlane32
        let cellID: UInt32? = {
            if let lid = Self.lookupCellID32(atX: refined.x, y: refined.y, mask16: maskPlane, mask32: maskPlane32) {
                return lid
            }
            if activeMaskLayer == nil {
                let raw = b.maskLabel32(atX: Int(refined.x.rounded()), y: Int(refined.y.rounded()))
                return raw > 0 ? raw : nil
            }
            return nil
        }()

        // Resolve target run: prefer active run if it contains this channel (or is a manual run for this channel),
        // else any run matching this channel, else create a clean "Manual Spots · <ChannelName>" run.
        let runs = allSpotiflowRuns
        let targetRun: SpotiflowRun? = {
            if let active = activeSpotiflowRun {
                let matchesActive = active.dataset.channels.contains { SpotiflowReader.summaryMatchesChannel($0, channel: ch) }
                    || (active.modelName == "Manual" && active.name.localizedCaseInsensitiveContains(ch.label))
                if matchesActive { return active }
            }
            if let match = runs.first(where: { run in
                run.dataset.channels.contains { SpotiflowReader.summaryMatchesChannel($0, channel: ch) }
            }) {
                return match
            }
            return nil
        }()

        recordUndo("Add Manual Spot")

        let targetRunID: String
        if let existing = targetRun {
            targetRunID = existing.id
        } else {
            let newID = "manual-spots-\(ch.index)-\(UUID().uuidString.prefix(8))"
            let emptyDS = SpotiflowDataset(
                sourceDirectory: b.sourceDirectory,
                channels: [],
                spots: [],
                defaultThreshold: 0.0,
                modelName: "Manual"
            )
            let newRun = SpotiflowRun(
                id: newID,
                name: "Manual Spots · \(ch.label)",
                modelName: "Manual",
                directory: b.sourceDirectory,
                dataset: emptyDS
            )
            withImplicitUndoSuppressed {
                customSpotiflowRuns.append(newRun)
                activeSpotiflowRunID = newID
            }
            targetRunID = newID
        }

        let rawMaxID = rawSpotiflowRuns.first(where: { $0.id == targetRunID })?.dataset.spots.map(\.id).max() ?? 0
        let manualMaxID = (manualAddedSpotsByRunID[targetRunID] ?? []).map(\.id).max() ?? 0
        let nextID = max(rawMaxID, manualMaxID) + 1
        let matchedSummary = targetRun?.dataset.channels.first { SpotiflowReader.summaryMatchesChannel($0, channel: ch) }

        let zPx: Double? = (b.stackDimensions?.hasZ == true && !isMIP) ? Double(displayZ) : nil
        let newSpot = SpotiflowSpot(
            id: nextID,
            xPx: refined.x,
            yPx: refined.y,
            zPx: zPx,
            probability: 1.0,
            wavelengthNm: ch.wavelengthNm ?? matchedSummary?.wavelengthNm,
            channelLabel: matchedSummary?.label ?? ch.label,
            cellID: cellID,
            peakIntensity: refined.peakIntensity
        )

        var list = manualAddedSpotsByRunID[targetRunID] ?? []
        list.append(newSpot)
        manualAddedSpotsByRunID[targetRunID] = list

        withImplicitUndoSuppressed {
            activeSpotiflowRunID = targetRunID
            hiddenSpotLayerIDs.remove(targetRunID)
            if let summaryID = matchedSummary?.id {
                hiddenSpotChannels.remove(summaryID)
            }
            if let wl = ch.wavelengthNm {
                hiddenSpotChannels.remove("nm-\(wl)")
            }
            hiddenSpotChannels.remove("lbl-\(ch.label)")
            if let matchedLabel = matchedSummary?.label {
                hiddenSpotChannels.remove("lbl-\(matchedLabel)")
            }
            if spotSyncWithImageChannels && !ch.display.isVisible {
                unhideChannelsSilently([channelIndex])
            }
        }
        showExcludedSpotsInTable = false
        showSpotiflowOverlay = true
        selectedSpotID = newSpot.id
        selectedSpotRunID = targetRunID

        curatedSpotRunsCache = nil
        spotCurationVersion &+= 1
        invalidateSpotCaches()
        scheduleReactiveSpotStatsSync()
        bumpDisplayRevision()
        requestRedraw()

        flashStatus(String(
            format: "Added spot at (%.2f, %.2f) · peak %@",
            refined.x, refined.y, Fmt.grouped(Int(refined.peakIntensity))
        ))
        return newSpot
    }

    // MARK: Multi-Channel Sequential Auto Fiji RS-FISH Queue

    func cancelFijiRSFISHBatch() {
        fijiRSFISHBatchToken &+= 1
        fijiRSFISHBatchTask?.cancel()
        fijiRSFISHBatchTask = nil
        fijiRSFishWatchCleanup?()
        fijiRSFishWatchCleanup = nil
        fijiRSFishWatchTask?.cancel()
        fijiRSFishWatchTask = nil
        if fijiRSFISHQueueProgress != nil {
            fijiRSFISHQueueProgress = nil
            flashStatus("Cancelled Fiji RS-FISH queue")
        }
    }

    /// Runs Fiji's RS-FISH plugin sequentially across all selected fluorescence channels,
    /// staging exact cropped or full single-channel 16-bit TIFFs, auto-calibrating DoG/intensity
    /// thresholds per channel, streaming live queue progress, and auto-importing each channel's CSV
    /// into its own spot layer. Supports clean cancellation between channels.
    func runFijiRSFISHBatch(
        channelIndices: [Int],
        scope: ROIRunScope,
        sigma: Double,
        snr: Double,
        interactive: Bool,
        customThreshold: Double?,
        customSpotMin: Double?,
        supportRadius: Int,
        maxError: Double,
        minInlierRatio: Double,
        backgroundMethod: FijiRSFishParams.BackgroundMethod,
        intensityMethod: FijiRSFishParams.IntensityMethod,
        onError: (@MainActor (String) -> Void)? = nil
    ) {
        guard let b = bundle, !b.isLabelMask,
              let firstURL = b.sourceURLs.first ?? b.channels.first?.plane.url else { return }
        let orderedChannels = channelIndices.filter { b.channels.indices.contains($0) }
        guard !orderedChannels.isEmpty else {
            let msg = "Select at least one channel for Fiji RS-FISH"
            onError?(msg)
            flashStatus(msg)
            return
        }
        let resolvedScope = resolveROIsForScope(scope)
        let scopeROIs = resolvedScope.rois
        if scope != .fullImage && scopeROIs.isEmpty {
            let msg = "Draw a crop box (X) or select an ROI first, or switch scope to Full Image."
            onError?(msg)
            flashStatus(msg)
            return
        }

        // Cancel any previous queue or single-channel watcher before starting.
        fijiRSFISHBatchToken &+= 1
        fijiRSFISHBatchTask?.cancel()
        fijiRSFishWatchCleanup?()
        fijiRSFishWatchCleanup = nil
        fijiRSFishWatchTask?.cancel()
        fijiRSFishWatchTask = nil

        let batchToken = fijiRSFISHBatchToken
        let snapLoadToken = loadToken
        let total = orderedChannels.count
        let stem = DIPSInspector.tiffStem(of: firstURL)
        let handoffDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Fieldglass/FijiHandoff", isDirectory: true)
        try? FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)

        fijiRSFISHQueueProgress = "RS-FISH ch 1/\(total)…"

        fijiRSFISHBatchTask = Task { [weak self] in
            var completed = 0
            defer {
                Task { @MainActor in
                    guard let self, self.fijiRSFISHBatchToken == batchToken else { return }
                    self.fijiRSFISHQueueProgress = nil
                    self.fijiRSFISHBatchTask = nil
                }
            }

            for (stepIdx, chIdx) in orderedChannels.enumerated() {
                guard !Task.isCancelled, let self,
                      self.loadToken == snapLoadToken,
                      self.fijiRSFISHBatchToken == batchToken,
                      let curBundle = self.bundle,
                      curBundle.channels.indices.contains(chIdx) else { return }

                let targetCh = curBundle.channels[chIdx]
                let shortCh = targetCh.wavelengthNm.map { "\($0) nm" } ?? targetCh.label
                let channelToken = targetCh.wavelengthNm.map { "\($0)nm" } ?? "c\(targetCh.index + 1)"
                let safeCh = targetCh.label.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
                let activePlane = (self.showRaw ? targetCh.rawPlane : nil) ?? targetCh.plane

                self.fijiRSFISHQueueProgress = "RS-FISH ch \(stepIdx + 1)/\(total) (\(shortCh))…"

                var singleBundle = curBundle
                let singleChannel = LoadedChannel(
                    id: targetCh.id,
                    index: 0,
                    label: targetCh.label,
                    wavelengthNm: targetCh.wavelengthNm,
                    plane: activePlane,
                    stats: targetCh.stats,
                    rawSiblingURL: nil,
                    rawPlane: nil,
                    display: ChannelDisplaySettings(
                        blackPoint: targetCh.display.blackPoint,
                        whitePoint: targetCh.display.whitePoint,
                        gamma: targetCh.display.gamma,
                        tint: targetCh.display.tint,
                        lut: targetCh.display.lut,
                        isVisible: true,
                        customLUTName: targetCh.display.customLUTName,
                        customLUTPath: targetCh.display.customLUTPath
                    )
                )
                singleBundle.channels = [singleChannel]

                let launchURL: URL
                let cropOffset: CGPoint
                let calibrationPlane: TIFFPlane
                let preferredName: String
                let outCSV: URL
                let persistentCSV: URL
                let overviewScaleX = Double(curBundle.originalWidth ?? curBundle.width) / Double(max(1, curBundle.width))
                let overviewScaleY = Double(curBundle.originalHeight ?? curBundle.height) / Double(max(1, curBundle.height))
                let isOverview = curBundle.overviewDownsampleFactor > 1
                    || abs(overviewScaleX - 1.0) > 1e-6
                    || abs(overviewScaleY - 1.0) > 1e-6
                let persistFullResCSVTo: URL?

                if scope != .fullImage, !scopeROIs.isEmpty {
                    var unionRect = scopeROIs[0].bounds
                    for roi in scopeROIs.dropFirst() {
                        unionRect = unionRect.union(roi.bounds)
                    }
                    let x0 = max(0, min(curBundle.width - 1, Int(floor(unionRect.minX))))
                    let y0 = max(0, min(curBundle.height - 1, Int(floor(unionRect.minY))))
                    let x1 = max(x0 + 1, min(curBundle.width, Int(ceil(unionRect.maxX))))
                    let y1 = max(y0 + 1, min(curBundle.height, Int(ceil(unionRect.maxY))))
                    let cropRect = ExportCropRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
                        .clamped(toWidth: curBundle.width, height: curBundle.height)
                    let croppedBundle = HeadlessExporter.cropBundle(singleBundle, to: cropRect, recomputeStats: true)
                    let stagedURL = handoffDir.appendingPathComponent("\(stem)_\(safeCh)_x\(cropRect.x)_y\(cropRect.y)_\(cropRect.width)x\(cropRect.height)_rsfish_input.tif")
                    do {
                        try HeadlessExporter.writeRaw16BitTIFF(
                            bundle: croppedBundle,
                            to: stagedURL,
                            showRaw: false,
                            preserveAllChannels: true
                        )
                    } catch {
                        let msg = "Could not stage cropped TIFF for \(shortCh): \(error.localizedDescription)"
                        onError?(msg)
                        self.errorMessage = msg
                        return
                    }
                    launchURL = stagedURL
                    cropOffset = CGPoint(x: cropRect.x, y: cropRect.y)
                    calibrationPlane = croppedBundle.channels.first?.plane ?? activePlane
                    preferredName = "RS-FISH · \(shortCh) · \(resolvedScope.label)"
                    // Keep crop-local CSV inside handoffDir so reopening the image never auto-loads unshifted crop coordinates;
                    // after import, persist a full-resolution coordinate copy to `persistentCSV` next to the image.
                    persistentCSV = curBundle.sourceDirectory.appendingPathComponent("\(stem)_\(channelToken)_roi_rsfish_spots.csv")
                    outCSV = handoffDir.appendingPathComponent("\(stem)_\(safeCh)_x\(cropRect.x)_y\(cropRect.y)_roi_rsfish_raw.csv")
                    persistFullResCSVTo = persistentCSV
                } else {
                    let targetFilePath = activePlane.url.standardizedFileURL.path
                    let sharesFileWithOtherChannels = curBundle.channels.filter { $0.plane.url.standardizedFileURL.path == targetFilePath }.count > 1
                    let ext = activePlane.url.pathExtension.lowercased()
                    let needsStaging = sharesFileWithOtherChannels
                        || self.showRaw
                        || self.isMIP
                        || (curBundle.stackDimensions?.hasZ == true)
                        || (curBundle.stackDimensions?.hasT == true)
                        || curBundle.overviewDownsampleFactor > 1
                        || (ext != "tif" && ext != "tiff")
                        || !FileManager.default.fileExists(atPath: targetFilePath)
                    if needsStaging {
                        let rawTag = self.showRaw ? "_raw" : ""
                        let stagedURL = handoffDir.appendingPathComponent("\(stem)_\(safeCh)\(rawTag)_rsfish_input.tif")
                        do {
                            try HeadlessExporter.writeRaw16BitTIFF(
                                bundle: singleBundle,
                                to: stagedURL,
                                showRaw: false,
                                preserveAllChannels: true
                            )
                            launchURL = stagedURL
                        } catch {
                            let msg = "Could not stage TIFF for \(shortCh): \(error.localizedDescription)"
                            onError?(msg)
                            self.errorMessage = msg
                            return
                        }
                    } else {
                        launchURL = activePlane.url
                    }
                    cropOffset = .zero
                    calibrationPlane = activePlane
                    preferredName = "RS-FISH · \(shortCh)"
                    persistentCSV = curBundle.sourceDirectory.appendingPathComponent("\(stem)_\(channelToken)_rsfish_spots.csv")
                    if isOverview {
                        // Overview pixels differ from full-res image pixels: keep Fiji's raw overview CSV in handoffDir
                        // and write full-resolution pixels to `persistentCSV` so reopening never double-scales coordinates.
                        outCSV = handoffDir.appendingPathComponent("\(stem)_\(safeCh)_overview_rsfish_raw.csv")
                        persistFullResCSVTo = persistentCSV
                    } else {
                        outCSV = persistentCSV
                        persistFullResCSVTo = nil
                    }
                }

                var params = FijiRSFishParams.calibrated(
                    for: calibrationPlane,
                    sigma: min(max(sigma, 0.8), 5.0),
                    snr: min(max(snr, 1.5), 20.0),
                    interactive: interactive,
                    backgroundMethod: backgroundMethod,
                    intensityMethod: intensityMethod
                )
                if let customThreshold { params.dogThreshold = min(max(customThreshold, 0.0001), 0.95) }
                if let customSpotMin { params.spotIntensityThreshold = max(0.0, customSpotMin) }
                params.supportRadius = max(1, min(10, supportRadius))
                params.maxError = min(max(maxError, 0.1), 10.0)
                params.minInlierRatio = min(max(minInlierRatio, 0.01), 0.99)

                let stdURL = outCSV.standardizedFileURL
                let fm = FileManager.default
                let existedBefore = fm.fileExists(atPath: stdURL.path)
                let baselineAttrs = existedBefore ? (try? fm.attributesOfItem(atPath: stdURL.path)) : nil
                let baselineMod = baselineAttrs?[.modificationDate] as? Date
                let baselineSize = (baselineAttrs?[.size] as? NSNumber)?.int64Value ?? 0

                let launchError: String? = await withCheckedContinuation { cont in
                    FijiRSFishLauncher.launch(imageURL: launchURL, outputCSVURL: outCSV, params: params) { msg, isErr in
                        cont.resume(returning: isErr ? msg : nil)
                    }
                }
                if let launchError {
                    onError?(launchError)
                    self.errorMessage = launchError
                    return
                }

                let imported = await self.awaitFijiRSFishCSVAndImport(
                    stdURL: stdURL,
                    existedBefore: existedBefore,
                    baselineSize: baselineSize,
                    baselineMod: baselineMod,
                    cropOffset: cropOffset,
                    scopeROIs: scope == .fullImage ? [] : scopeROIs,
                    preferredName: preferredName,
                    targetChannel: targetCh,
                    persistFullResCSVTo: persistFullResCSVTo,
                    overviewScaleX: overviewScaleX,
                    overviewScaleY: overviewScaleY,
                    snapLoadToken: snapLoadToken,
                    batchToken: batchToken,
                    progressPrefix: "RS-FISH ch \(stepIdx + 1)/\(total) (\(shortCh))"
                )
                if imported {
                    completed += 1
                } else if Task.isCancelled {
                    return
                } else {
                    self.flashStatus("Timed out waiting for \(shortCh) RS-FISH CSV — continuing queue")
                }
            }

            guard !Task.isCancelled, let self,
                  self.loadToken == snapLoadToken,
                  self.fijiRSFISHBatchToken == batchToken else { return }
            if total > 1 {
                self.flashStatus("Fiji RS-FISH queue complete (\(completed)/\(total) ch)")
            }
        }
    }

    private func awaitFijiRSFishCSVAndImport(
        stdURL: URL,
        existedBefore: Bool,
        baselineSize: Int64,
        baselineMod: Date?,
        cropOffset: CGPoint,
        scopeROIs: [ImageJROI],
        preferredName: String,
        targetChannel: LoadedChannel,
        persistFullResCSVTo: URL?,
        overviewScaleX: Double,
        overviewScaleY: Double,
        snapLoadToken: Int,
        batchToken: Int,
        progressPrefix: String
    ) async -> Bool {
        func persistFullResCopyIfNeeded(runID: String) {
            guard let destURL = persistFullResCSVTo else { return }
            guard let idx = self.customSpotiflowRuns.firstIndex(where: { $0.id == runID }) else { return }
            let run = self.customSpotiflowRuns[idx]
            do {
                try RadialSymmetrySpotCaller.exportRSFishCSV(
                    spots: run.dataset.spots,
                    to: destURL,
                    zIndex: self.displayZ,
                    channelIndexByLabel: [targetChannel.label: targetChannel.index + 1],
                    overviewScaleX: overviewScaleX,
                    overviewScaleY: overviewScaleY
                )
                // Re-anchor run directory to the persistent image folder rather than temp handoffDir.
                let updatedDataset = SpotiflowDataset(
                    sourceDirectory: destURL.deletingLastPathComponent(),
                    channels: run.dataset.channels,
                    spots: run.dataset.spots,
                    defaultThreshold: run.dataset.defaultThreshold,
                    spotsPerCell: run.dataset.spotsPerCell,
                    totalSpotsPerCell: run.dataset.totalSpotsPerCell,
                    denseCluster: run.dataset.denseCluster,
                    modelName: run.dataset.modelName,
                    skippedRowCount: run.dataset.skippedRowCount
                )
                self.customSpotiflowRuns[idx] = SpotiflowRun(
                    id: run.id,
                    name: run.name,
                    modelName: run.modelName,
                    directory: destURL.deletingLastPathComponent(),
                    dataset: updatedDataset
                )
            } catch {
                self.flashStatus("Imported RS-FISH spots, but could not save full-res CSV copy: \(error.localizedDescription)")
            }
        }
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

        let deadline = Date().addingTimeInterval(180.0)
        var lastStamp: (size: Int64, mod: Date?)? = nil
        var consecutiveMatches = 0
        let watchRunID = "rsfish-\(UUID().uuidString.prefix(8))"

        while !Task.isCancelled && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled,
                  self.loadToken == snapLoadToken,
                  self.fijiRSFISHBatchToken == batchToken else { return false }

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
            guard consecutiveMatches >= 2 else { continue }

            let importedSize = stamp.size
            let importedMod = stamp.mod
            self.fijiRSFISHQueueProgress = "\(progressPrefix) · Importing…"
            await self.performLoadSpotiflowCSV(
                from: [stdURL],
                preferredName: preferredName,
                cropOffset: cropOffset,
                scopeROIs: scopeROIs,
                replaceRunID: watchRunID,
                targetChannel: targetChannel,
                coordinatesInOverviewSpace: true
            )
            persistFullResCopyIfNeeded(runID: watchRunID)

            // Single 1.5 s stability re-check: if Fiji flushed additional rows, stabilize and reload in-place.
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled,
                  self.loadToken == snapLoadToken,
                  self.fijiRSFISHBatchToken == batchToken else { return false }

            if let laterStamp = fileStamp(at: stdURL.path),
               laterStamp.size > importedSize || (laterStamp.size > 0 && laterStamp.mod != importedMod) {
                var settleStamp = laterStamp
                var settleMatches = 0
                let settleDeadline = Date().addingTimeInterval(10.0)
                while !Task.isCancelled && Date() < settleDeadline && settleMatches < 2 {
                    try? await Task.sleep(for: .milliseconds(400))
                    guard !Task.isCancelled,
                          self.loadToken == snapLoadToken,
                          self.fijiRSFISHBatchToken == batchToken else { return false }
                    if let cur = fileStamp(at: stdURL.path), cur.size > 0 {
                        if cur.size == settleStamp.size && cur.mod == settleStamp.mod {
                            settleMatches += 1
                        } else {
                            settleStamp = cur
                            settleMatches = 0
                        }
                    }
                }
                guard !Task.isCancelled,
                      self.loadToken == snapLoadToken,
                      self.fijiRSFISHBatchToken == batchToken else { return false }
                await self.performLoadSpotiflowCSV(
                    from: [stdURL],
                    preferredName: preferredName,
                    cropOffset: cropOffset,
                    scopeROIs: scopeROIs,
                    replaceRunID: watchRunID,
                    targetChannel: targetChannel,
                    coordinatesInOverviewSpace: true
                )
                persistFullResCopyIfNeeded(runID: watchRunID)
            }
            return true
        }
        return false
    }
}
