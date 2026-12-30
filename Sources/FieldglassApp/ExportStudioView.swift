import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Shared AppModel -> DataStatsExporter Bridge

enum ExportDataBridge {
    struct MaskPositivePixelsKey: Hashable, Sendable {
        let imagePixelGeneration: Int
        let maskLayerVersionToken: Int
        let activeMaskLayerID: UUID?
        let maskURL: URL?
        let width: Int
        let height: Int
    }

    struct ActiveMaskPixelScanSource: Sendable {
        let key: MaskPositivePixelsKey
        let width: Int
        let height: Int
        let mask32Raw: MaskPlane?
        let mask16Raw: TIFFPlane?
        let excludedCellIDs: Set<UInt32>
    }

    @MainActor
    private static var activeMaskPositivePixelsCache: [MaskPositivePixelsKey: Int] = [:]

    @MainActor
    static func maskPositivePixelsKey(for model: AppModel, bundle: ChannelBundle) -> MaskPositivePixelsKey {
        MaskPositivePixelsKey(
            imagePixelGeneration: model.imagePixelGeneration,
            maskLayerVersionToken: model.maskLayerVersionToken,
            activeMaskLayerID: model.activeMaskLayer?.id,
            maskURL: model.activeMaskLayer?.url ?? bundle.maskURL,
            width: bundle.width,
            height: bundle.height
        )
    }

    @MainActor
    static func cachedActiveMaskPositivePixels(for model: AppModel, bundle: ChannelBundle) -> Int? {
        guard model.spotCellFilter != .all else { return nil }
        if model.maskStatsScope == .fullImage,
           let stats = model.lastMaskStats,
           stats.scopeLabel == "Full Image",
           stats.totalAreaPx > 0,
           (model.activeMaskLayer == nil || (stats.layerName == model.activeMaskLayer?.name && stats.objectCount == model.activeMaskLayer?.activeObjectCount)) {
            return stats.totalAreaPx
        }
        let key = maskPositivePixelsKey(for: model, bundle: bundle)
        return activeMaskPositivePixelsCache[key]
    }

    @MainActor
    static func storeCachedActiveMaskPositivePixels(_ count: Int, for key: MaskPositivePixelsKey) {
        if activeMaskPositivePixelsCache.count >= 32 {
            activeMaskPositivePixelsCache.removeAll(keepingCapacity: true)
        }
        activeMaskPositivePixelsCache[key] = max(0, count)
    }

    @MainActor
    static func activeMaskPixelScanSource(for model: AppModel, bundle: ChannelBundle) -> ActiveMaskPixelScanSource? {
        guard model.spotCellFilter != .all else { return nil }
        let key = maskPositivePixelsKey(for: model, bundle: bundle)
        let mask32Raw: MaskPlane?
        let mask16Raw: TIFFPlane?
        let excluded: Set<UInt32>
        if model.maskLayers.isEmpty {
            mask32Raw = (model.spatialMaskA?.width == bundle.width && model.spatialMaskA?.height == bundle.height)
                ? model.spatialMaskA
                : nil
            mask16Raw = (bundle.maskPlane?.width == bundle.width && bundle.maskPlane?.height == bundle.height)
                ? bundle.maskPlane
                : nil
            excluded = []
        } else if let active = model.activeMaskLayer {
            let raw32 = model.rawMask32Plane(for: active)
            mask32Raw = (raw32?.width == bundle.width && raw32?.height == bundle.height) ? raw32 : nil
            mask16Raw = (active.plane.width == bundle.width && active.plane.height == bundle.height)
                ? active.plane
                : ((bundle.maskPlane?.width == bundle.width && bundle.maskPlane?.height == bundle.height) ? bundle.maskPlane : nil)
            excluded = active.excludedCellIDs
        } else {
            mask32Raw = nil
            mask16Raw = (bundle.maskPlane?.width == bundle.width && bundle.maskPlane?.height == bundle.height)
                ? bundle.maskPlane
                : nil
            excluded = []
        }
        guard mask32Raw != nil || mask16Raw != nil else { return nil }
        return ActiveMaskPixelScanSource(
            key: key,
            width: bundle.width,
            height: bundle.height,
            mask32Raw: mask32Raw,
            mask16Raw: mask16Raw,
            excludedCellIDs: excluded
        )
    }

    nonisolated static func computeActiveMaskPositivePixels(from source: ActiveMaskPixelScanSource) -> Int {
        let excluded = source.excludedCellIDs
        if let m32 = source.mask32Raw,
           m32.width == source.width, m32.height == source.height {
            var pos = 0
            if excluded.isEmpty {
                for lbl in m32.labels where lbl > 0 { pos += 1 }
            } else {
                for lbl in m32.labels where lbl > 0 && !excluded.contains(lbl) { pos += 1 }
            }
            return pos
        }
        if let m16 = source.mask16Raw,
           m16.width == source.width, m16.height == source.height {
            var pos = 0
            if excluded.isEmpty {
                for v in m16.pixels where v > 0 { pos += 1 }
            } else {
                let excluded16 = Set(excluded.compactMap { $0 <= UInt32(UInt16.max) ? UInt16($0) : nil })
                if excluded16.isEmpty {
                    for v in m16.pixels where v > 0 { pos += 1 }
                } else {
                    for v in m16.pixels where v > 0 && !excluded16.contains(v) { pos += 1 }
                }
            }
            return pos
        }
        return 0
    }

    @MainActor
    static func resolveActiveMaskPositivePixelsAsync(for model: AppModel) async -> Int? {
        guard let bundle = model.bundle, model.spotCellFilter != .all else { return nil }
        if let cached = cachedActiveMaskPositivePixels(for: model, bundle: bundle) {
            return cached > 0 ? cached : nil
        }
        guard let source = activeMaskPixelScanSource(for: model, bundle: bundle) else { return nil }
        let count = await Task.detached(priority: .userInitiated) {
            computeActiveMaskPositivePixels(from: source)
        }.value
        storeCachedActiveMaskPositivePixels(count, for: source.key)
        return count > 0 ? count : nil
    }

    nonisolated static func buildSpotCompartmentByKey(
        from comp: CompartmentAnalysisResult?
    ) -> [String: String] {
        guard let comp, !comp.allAnnotatedSpots.isEmpty else { return [:] }
        var map: [String: String] = [:]
        map.reserveCapacity(comp.allAnnotatedSpots.count * 2)
        for rec in comp.allAnnotatedSpots {
            map[rec.id] = rec.compartment
            if map["\(rec.spot.id)"] == nil {
                map["\(rec.spot.id)"] = rec.compartment
            }
        }
        return map
    }

    nonisolated static func buildSpotOverlapByKey(
        from overlap: SpotOverlapAnalysisResult?,
        spotRuns: [SpotiflowRun]
    ) -> [String: String] {
        guard let overlap, !overlap.clusterBySpotID.isEmpty else { return [:] }
        var map: [String: String] = [:]
        map.reserveCapacity(overlap.clusterBySpotID.count * 2)
        for (spotID, cluster) in overlap.clusterBySpotID {
            let sig = cluster.shortSignature.isEmpty ? cluster.signature : cluster.shortSignature
            map["\(spotID)"] = sig
        }
        for run in spotRuns {
            for sp in run.dataset.spots {
                if let cluster = overlap.clusterBySpotID[sp.id] {
                    let sig = cluster.shortSignature.isEmpty ? cluster.signature : cluster.shortSignature
                    map["\(run.id):\(sp.id)"] = sig
                }
            }
        }
        return map
    }

    @MainActor
    static func buildProvenanceNote(from model: AppModel, bundle: ChannelBundle, thresholdLabel: String?, spotCount: Int) -> String {
        var parts: [String] = []
        if let dims = bundle.stackDimensions, dims.isMultiPlane {
            if dims.hasZ {
                if dims.isMIP {
                    parts.append("Z=\(model.zProjectionMode.rawValue) (\(dims.sizeZ) slices)")
                } else {
                    parts.append("Z=\(dims.currentZ + 1)/\(dims.sizeZ)")
                }
            }
            if dims.hasT {
                parts.append("T=\(dims.currentT + 1)/\(dims.sizeT)")
            }
        }
        if model.showRaw {
            parts.append("Source=Raw")
        } else if bundle.hasAnyRawSibling {
            parts.append("Source=Corrected")
        }
        if model.thresholdEnabled {
            let lbl = thresholdLabel ?? "Ch\(model.thresholdChannelIndex + 1)"
            parts.append("Threshold=\(lbl)[\(model.thresholdLower)...\(model.thresholdUpper)]")
        }
        if spotCount > 0 {
            if model.hasCustomPerChannelSpotThresholds {
                let perCh = model.spotChannelThresholds.keys.sorted().map { k in
                    String(format: "%@>=%.2f", k, model.spotChannelThresholds[k] ?? model.spotProbThreshold)
                }.joined(separator: ",")
                parts.append("Spots=\(perCh)")
            } else {
                parts.append(String(format: "Spot_p>=%.2f", model.spotProbThreshold))
            }
            if model.spotCellFilter != .all {
                parts.append("SpotFilter=\(model.spotCellFilter.rawValue)")
            }
            parts.append(String(format: "Overlap_r=%.1fpx", model.spotOverlapRadiusPx))
        }
        if !model.maskLayers.isEmpty {
            let cfg = model.compartmentConfig
            var compNote = "Compartment=\(cfg.rule.shortLabel)"
            if cfg.rule == .primaryRim || cfg.rule == .primaryInterior {
                compNote += "(\(cfg.clampedRimWidthPx)px)"
            }
            if cfg.restrictToROIs {
                compNote += "+ROIs"
            }
            parts.append(compNote)
        }
        return parts.joined(separator: " · ")
    }

    @MainActor
    static func buildInput(
        from model: AppModel,
        colocalizationsOverride: [ColocalizationResult]? = nil,
        precomputedMaskPositivePixels: Int? = nil
    ) -> DataExportInput? {
        guard let bundle = model.bundle else { return nil }
        let lineProfile: DataExportLineProfile? = model.lineProfile.map { lp in
            DataExportLineProfile(
                widthPx: lp.widthPx,
                channelLabels: bundle.channels.map(\.label),
                pointsX: lp.points.map(\.x),
                pointsY: lp.points.map(\.y),
                values: lp.values,
                physicalSizeXUm: bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil,
                physicalSizeYUm: bundle.hasValidCalibration ? bundle.effectivePhysicalSizeYUm : nil
            )
        }
        // [P1 4.5]: Exclude hidden ROIs from export inputs and measurements
        let visibleROIs = model.effectiveExportROIs().filter(\.isVisible)
        let visibleROIIDs = Set(visibleROIs.map(\.id))
        let visibleROIMeasurements = model.roiMeasurements.filter { visibleROIIDs.contains($0.roiID) }

        // [P1 4.5]: Only reuse cached mask stats when scope is Full Image (avoid leaking stale ROI-scoped cache)
        let validCachedMaskStats: MaskStatsSummary? = {
            guard model.maskStatsScope == .fullImage,
                  let stats = model.lastMaskStats,
                  stats.scopeLabel == "Full Image" else { return nil }
            return stats
        }()

        // Honor visible spot layers directly so hiding all spot layers omits spots.csv cleanly.
        let sourceRuns = model.visibleSpotLayers
        let activeRunID = model.activeSpotiflowRun?.id
        let activeFilteredSpots: [SpotiflowSpot] = model.effectiveSpotiflow != nil
            ? model.filteredSpotiflowSpots(ignoringImageSync: false)
            : []
        let spotRuns: [SpotiflowRun] = sourceRuns.map { run in
            let passed: [SpotiflowSpot] = (run.id == activeRunID)
                ? activeFilteredSpots
                : model.cachedFilteredSpots(for: run, ignoringImageSync: false)
            let ds = SpotiflowDataset(
                sourceDirectory: run.dataset.sourceDirectory,
                channels: run.dataset.channels,
                spots: passed,
                defaultThreshold: run.dataset.defaultThreshold,
                spotsPerCell: run.dataset.spotsPerCell,
                totalSpotsPerCell: run.dataset.totalSpotsPerCell,
                denseCluster: run.dataset.denseCluster,
                modelName: run.dataset.modelName
            )
            return SpotiflowRun(
                id: run.id,
                name: model.spotLayerDisplayName(run),
                modelName: run.modelName,
                directory: run.directory,
                dataset: ds
            )
        }
        let spots: [SpotiflowSpot] = !model.allSpotiflowRuns.isEmpty
            ? spotRuns.flatMap(\.dataset.spots)
            : activeFilteredSpots

        let cachedMaskStatsFingerprint: String? = validCachedMaskStats != nil
            ? model.lastMaskStatsFingerprint
            : nil
        let partnerTransform = model.activePartnerSamplingTransform
        let partnerTransformSummary: String? = model.compareBundle != nil
            ? partnerTransform.summaryDescription
            : nil
        let inCellsOnly = (model.spotCellFilter == .inCell)
        let activeMaskPositivePixels: Int? = {
            guard model.spotCellFilter != .all else { return nil }
            if let precomputed = precomputedMaskPositivePixels {
                return precomputed > 0 ? precomputed : nil
            }
            if let cached = cachedActiveMaskPositivePixels(for: model, bundle: bundle) {
                return cached > 0 ? cached : nil
            }
            return nil
        }()
        let inlineCSRAreaPx: Double? = {
            let full = bundle.width * bundle.height
            guard full > 0 else { return nil }
            switch model.spotCellFilter {
            case .all:
                return Double(full)
            case .inCell:
                return activeMaskPositivePixels.map(Double.init)
            case .outsideCell:
                guard let pos = activeMaskPositivePixels else { return nil }
                let outside = max(0, full - pos)
                return outside > 0 ? Double(outside) : nil
            }
        }()
        let exportCSRDomainAreaPx: Double? = {
            switch model.spotCellFilter {
            case .all:
                return nil
            case .inCell:
                if model.compartmentConfig.selectedROIIDs == nil && !model.compartmentConfig.restrictToROIs {
                    return inlineCSRAreaPx
                }
                return nil
            case .outsideCell:
                return inlineCSRAreaPx
            }
        }()
        let spotCompartmentByKey = buildSpotCompartmentByKey(from: model.cachedCompartmentAnalysis)
        let spotOverlapByKey: [String: String] = {
            if spots.count >= 2 && spots.count <= 10_000 {
                var distinctChannels = Set<String>()
                for s in spots {
                    let trimmed = s.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    let key = !trimmed.isEmpty
                        ? trimmed
                        : (s.wavelengthNm.flatMap { $0 > 0 ? "\($0) nm" : nil } ?? "Unassigned")
                    distinctChannels.insert(key)
                    if distinctChannels.count >= 2 { break }
                }
                if distinctChannels.count >= 2 {
                    let overlap = SpotOverlapClusterEngine.analyze(
                        spots: spots,
                        maxDistancePx: model.spotOverlapRadiusPx,
                        physicalSizeXUm: bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil,
                        physicalSizeYUm: bundle.hasValidCalibration ? bundle.effectivePhysicalSizeYUm : nil,
                        scopeAreaPx2: inlineCSRAreaPx,
                        channelOrder: bundle.channels.map(\.label)
                    )
                    return buildSpotOverlapByKey(from: overlap, spotRuns: spotRuns)
                }
            }
            if !model.spotColocHighlightIDs.isEmpty {
                let tag: String = {
                    if let pair = model.spotColocPairLabels {
                        return "\(SpotOverlapClusterEngine.shortChannelName(pair.0))+\(SpotOverlapClusterEngine.shortChannelName(pair.1))"
                    }
                    return "Overlap"
                }()
                var map: [String: String] = [:]
                map.reserveCapacity(model.spotColocHighlightIDs.count * 2)
                for sid in model.spotColocHighlightIDs {
                    map["\(sid)"] = tag
                    if let activeID = activeRunID {
                        map["\(activeID):\(sid)"] = tag
                    }
                }
                return map
            }
            return [:]
        }()

        let thresholdLabel: String? = bundle.channels.indices.contains(model.thresholdChannelIndex)
            ? bundle.channels[model.thresholdChannelIndex].label
            : nil
        let provenanceNote = buildProvenanceNote(
            from: model,
            bundle: bundle,
            thresholdLabel: thresholdLabel,
            spotCount: spots.count
        )
        let exportROIMeasurements = visibleROIMeasurements.count == visibleROIs.count ? visibleROIMeasurements : []

        let resolvedSingleColoc: ColocalizationResult? = colocalizationsOverride != nil
            ? colocalizationsOverride!.first
            : model.lastColocalization
        let resolvedMultiColocs: [ColocalizationResult] = colocalizationsOverride ?? []

        return DataExportInput(
            bundle: bundle,
            partner: model.compareBundle,
            showRaw: model.showRaw,
            managedROIs: visibleROIs,
            roiMeasurements: exportROIMeasurements,
            maskLayers: model.maskLayers,
            cachedMaskStats: validCachedMaskStats,
            spots: spots,
            spotModelName: model.effectiveSpotiflow?.modelName,
            colocalization: resolvedSingleColoc,
            lineProfile: lineProfile,
            timeSeries: model.timeSeriesProfile,
            thresholdParticles: model.lastParticleSummary,
            thresholdChannelLabel: thresholdLabel,
            showScaleBar: model.showScaleBar,
            showMasks: model.showMasks,
            showClipOverlay: model.showClipOverlay,
            spotRuns: spotRuns,
            spotOverlapRadiusPx: model.spotOverlapRadiusPx,
            precomputedCompartmentAnalysis: model.cachedCompartmentAnalysis,
            psfResults: model.cachedInlineSpotPSFResults.isEmpty ? nil : model.cachedInlineSpotPSFResults,
            cachedMaskStatsFingerprint: cachedMaskStatsFingerprint,
            maskPlanes32ByID: model.resolvedMaskPlanes32ByID(),
            imagePixelGeneration: model.imagePixelGeneration,
            roiMeasurementsFingerprint: model.lastROIMeasurementsFingerprint,
            spotCompartmentByKey: spotCompartmentByKey,
            spotOverlapByKey: spotOverlapByKey,
            exportProvenanceNote: provenanceNote.isEmpty ? nil : provenanceNote,
            colocalizations: resolvedMultiColocs,
            csrDomainAreaPx: exportCSRDomainAreaPx,
            inCellsOnly: inCellsOnly,
            spotCurationVersion: model.spotCurationVersion,
            spotChannelThresholds: model.spotChannelThresholds,
            partnerTransform: partnerTransform,
            partnerTransformSummary: partnerTransformSummary,
            counterClassNames: model.counterClassNames
        )
    }

    @MainActor
    static func presentDataBundleFolderExport(
        model: AppModel,
        selection explicitSelection: DataExportSelection? = nil,
        colocalizationsOverride: [ColocalizationResult]? = nil,
        onComplete: ((String) -> Void)? = nil,
        onError: ((String) -> Void)? = nil
    ) {
        guard let previewInput = buildInput(from: model, colocalizationsOverride: colocalizationsOverride) else { return }
        let panel = NSOpenPanel()
        panel.title = "Export Measurements"
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = previewInput.bundle.sourceDirectory
        guard panel.runModal() == .OK, let parentDir = panel.url else { return }

        let safeTitle = ExportStudioView.bundleStemSlug(from: previewInput.bundle.title, maxLength: 64)
        let bundleFolder = parentDir.appendingPathComponent("\(safeTitle)_data_bundle", isDirectory: true)
        let defaultCompCfg: CompartmentSelectionConfig? = model.maskLayers.isEmpty ? nil : model.compartmentConfig
        let selection = explicitSelection ?? DataExportSelection(
            includedKinds: Set(DataStatsExporter.availability(for: previewInput).filter(\.isAvailable).map(\.kind)),
            includeTidyLongFormROI: false,
            includeManifest: true,
            selectedMaskLayerIDs: model.compartmentConfig.selectedMaskLayerIDs,
            summaryConfig: model.sharedSummaryConfig,
            selectedSpotLayerIDs: model.compartmentConfig.selectedSpotLayerIDs,
            selectedROIIDs: model.compartmentConfig.selectedROIIDs,
            compartmentConfig: defaultCompCfg
        )

        Task { @MainActor in
            do {
                let precomputedMaskPx = await resolveActiveMaskPositivePixelsAsync(for: model)
                let input = buildInput(
                    from: model,
                    colocalizationsOverride: colocalizationsOverride,
                    precomputedMaskPositivePixels: precomputedMaskPx
                ) ?? previewInput
                let written = try await Task.detached(priority: .userInitiated) { () throws -> [URL] in
                    // Ensure spot compartment / overlap annotations are populated even for large spot clouds
                    let exportInput: DataExportInput = {
                        let resolvedComp = input.precomputedCompartmentAnalysis
                            ?? DataStatsExporter.resolvedCompartmentAnalysis(for: input, selection: selection)
                        let compMap = input.spotCompartmentByKey.isEmpty
                            ? buildSpotCompartmentByKey(from: resolvedComp)
                            : input.spotCompartmentByKey
                        let overlapMap: [String: String] = {
                            if !input.spotOverlapByKey.isEmpty { return input.spotOverlapByKey }
                            let ov = DataStatsExporter.resolvedSpotOverlapAnalysis(for: input, selection: selection)
                            return buildSpotOverlapByKey(from: ov, spotRuns: input.spotRuns)
                        }()
                        guard compMap != input.spotCompartmentByKey
                            || overlapMap != input.spotOverlapByKey
                            || (input.precomputedCompartmentAnalysis == nil && resolvedComp != nil) else {
                            return input
                        }
                        return DataExportInput(
                            bundle: input.bundle,
                            partner: input.partner,
                            showRaw: input.showRaw,
                            managedROIs: input.managedROIs,
                            roiMeasurements: input.roiMeasurements,
                            maskLayers: input.maskLayers,
                            cachedMaskStats: input.cachedMaskStats,
                            spots: input.spots,
                            spotModelName: input.spotModelName,
                            colocalization: input.colocalization,
                            lineProfile: input.lineProfile,
                            timeSeries: input.timeSeries,
                            thresholdParticles: input.thresholdParticles,
                            thresholdChannelLabel: input.thresholdChannelLabel,
                            showScaleBar: input.showScaleBar,
                            showMasks: input.showMasks,
                            showClipOverlay: input.showClipOverlay,
                            spotRuns: input.spotRuns,
                            spotOverlapRadiusPx: input.spotOverlapRadiusPx,
                            precomputedCompartmentAnalysis: resolvedComp,
                            psfResults: input.psfResults,
                            cachedMaskStatsFingerprint: input.cachedMaskStatsFingerprint,
                            maskPlanes32ByID: input.maskPlanes32ByID,
                            imagePixelGeneration: input.imagePixelGeneration,
                            roiMeasurementsFingerprint: input.roiMeasurementsFingerprint,
                            spotCompartmentByKey: compMap,
                            spotOverlapByKey: overlapMap,
                            exportProvenanceNote: input.exportProvenanceNote,
                            colocalizations: input.colocalizations,
                            csrDomainAreaPx: input.csrDomainAreaPx,
                            inCellsOnly: input.inCellsOnly,
                            spotCurationVersion: input.spotCurationVersion,
                            spotChannelThresholds: input.spotChannelThresholds,
                            partnerTransform: input.partnerTransform,
                            partnerTransformSummary: input.partnerTransformSummary,
                            counterClassNames: input.counterClassNames
                        )
                    }()

                    return try writeDataBundleSafely(input: exportInput, selection: selection, to: bundleFolder)
                }.value
                await MainActor.run {
                    let msg = "Exported \(written.count) file\(written.count == 1 ? "" : "s") → \(bundleFolder.lastPathComponent)/"
                    model.flashStatus(msg)
                    onComplete?(msg)
                }
            } catch {
                await MainActor.run {
                    model.errorMessage = "Data bundle export failed: \(error.localizedDescription)"
                    onError?(error.localizedDescription)
                }
            }
        }
    }

    private struct PreviousBundleManifest: Decodable {
        struct FileEntry: Decodable {
            let relativePath: String
        }
        let software: String?
        let files: [FileEntry]
    }

    /// Stages all new data-bundle files into a sibling temporary directory first and only commits them into
    /// `bundleFolder` once every write has succeeded. When updating an existing directory, only files recorded
    /// by a prior Fieldglass manifest (or explicitly replaced by the new export) are touched — unrelated
    /// user-authored files (such as `notes.md`) are preserved intact.
    nonisolated static func writeDataBundleSafely(
        input: DataExportInput,
        selection: DataExportSelection,
        to bundleFolder: URL
    ) throws -> [URL] {
        let fm = FileManager.default
        let parentDir = bundleFolder.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let stagingDir = parentDir.appendingPathComponent(
            ".\(bundleFolder.lastPathComponent).staging-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: stagingDir)
        }

        let stagedURLs = try DataStatsExporter.exportBundle(
            input: input,
            selection: selection,
            to: stagingDir
        )

        let stagingBaseComps = stagingDir.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var stagedRelPaths: [String] = []
        stagedRelPaths.reserveCapacity(stagedURLs.count)
        for url in stagedURLs {
            let comps = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            if comps.count > stagingBaseComps.count,
               Array(comps.prefix(stagingBaseComps.count)) == stagingBaseComps {
                stagedRelPaths.append(comps.dropFirst(stagingBaseComps.count).joined(separator: "/"))
            }
        }
        let stagedRelSet = Set(stagedRelPaths)

        if !fm.fileExists(atPath: bundleFolder.path) {
            try fm.moveItem(at: stagingDir, to: bundleFolder)
            return stagedRelPaths.map { bundleFolder.appendingPathComponent($0) }
        }

        let previousOwnedRelPaths = previouslyOwnedBundlePaths(in: bundleFolder)

        var finalWrittenURLs: [URL] = []
        finalWrittenURLs.reserveCapacity(stagedRelPaths.count)
        for relPath in stagedRelPaths {
            let srcURL = stagingDir.appendingPathComponent(relPath)
            let dstURL = bundleFolder.appendingPathComponent(relPath)
            try fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dstURL.path) {
                _ = try fm.replaceItemAt(dstURL, withItemAt: srcURL)
            } else {
                try fm.moveItem(at: srcURL, to: dstURL)
            }
            finalWrittenURLs.append(dstURL)
        }

        let staleRelPaths = previousOwnedRelPaths.subtracting(stagedRelSet)
        let bundleBaseComps = bundleFolder.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        for staleRel in staleRelPaths {
            let staleURL = bundleFolder.appendingPathComponent(staleRel)
            let resolvedComps = staleURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            guard resolvedComps.count > bundleBaseComps.count,
                  Array(resolvedComps.prefix(bundleBaseComps.count)) == bundleBaseComps else {
                continue
            }
            let vals = try? staleURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if vals?.isRegularFile == true && vals?.isSymbolicLink != true {
                try? fm.removeItem(at: staleURL)
            }
        }

        let masksDir = bundleFolder.appendingPathComponent("masks", isDirectory: true)
        if staleRelPaths.contains(where: { $0.hasPrefix("masks/") }),
           let remaining = try? fm.contentsOfDirectory(atPath: masksDir.path),
           remaining.isEmpty {
            try? fm.removeItem(at: masksDir)
        }

        return finalWrittenURLs
    }

    nonisolated private static func previouslyOwnedBundlePaths(in bundleFolder: URL) -> Set<String> {
        let fm = FileManager.default
        let candidateNames = ["dataset_manifest.json", "manifest.json"]
        for name in candidateNames {
            let manifestURL = bundleFolder.appendingPathComponent(name)
            guard fm.fileExists(atPath: manifestURL.path),
                  let data = try? Data(contentsOf: manifestURL),
                  let manifest = try? JSONDecoder().decode(PreviousBundleManifest.self, from: data),
                  manifest.software?.hasPrefix("Fieldglass") == true else {
                continue
            }
            var owned = Set<String>()
            owned.insert(name)
            for entry in manifest.files {
                let rel = entry.relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rel.isEmpty,
                      !rel.hasPrefix("/"),
                      !rel.split(separator: "/").contains("..") else {
                    continue
                }
                owned.insert(rel)
            }
            return owned
        }
        return []
    }
}

// MARK: - Export

enum ExportStudioMode: String, CaseIterable, Identifiable {
    case imageFigure = "Image"
    case dataStats = "Measurements"
    var id: String { rawValue }
}

enum ExportCropScope: String, CaseIterable, Identifiable {
    case full = "Full"
    case viewport = "Current View"
    case cell = "Selected Cell"
    case custom = "Custom"
    var id: String { rawValue }
}

enum ExportAspectPreset: String, CaseIterable, Identifiable {
    case free = "Free"
    case square = "1:1"
    case fourThree = "4:3"
    case sixteenNine = "16:9"
    var id: String { rawValue }

    var ratio: Double? {
        switch self {
        case .free: return nil
        case .square: return 1.0
        case .fourThree: return 4.0 / 3.0
        case .sixteenNine: return 16.0 / 9.0
        }
    }
}

enum ExportStageTab: String, CaseIterable, Identifiable {
    case crop = "Crop Box"
    case preview = "Output Preview"
    var id: String { rawValue }
}

struct ExportStudioView: View {
    let model: AppModel
    var initialScope: ExportCropScope = .full
    var initialMode: ExportStudioMode = .imageFigure
    var initialPreviewKind: DataStatsDatasetKind? = nil
    var initialDataDatasetID: String? = nil
    var initialStageTab: ExportStageTab = .crop
    var onPreviewReady: (() -> Void)? = nil

    @ViewState private var studioMode: ExportStudioMode = .imageFigure
    @ViewState private var stageTab: ExportStageTab = .crop
    @ViewState private var scope: ExportCropScope = .full
    @ViewState private var aspectPreset: ExportAspectPreset = .free
    @ViewState private var cropX: Int = 0
    @ViewState private var cropY: Int = 0
    @ViewState private var cropW: Int = 100
    @ViewState private var cropH: Int = 100

    @ViewState private var layout: ExportLayout = .composite
    @ViewState private var format: ExportFormat = .png
    @ViewState private var figureBackground: ExportFigureBackground = .black
    @ViewState private var labelSize: ExportLabelSize = .standard
    @ViewState private var showScaleBar = true
    @ViewState private var scaleBarCorner: ExportScaleBarCorner = .bottomRight
    @ViewState private var showScaleBarLabel = true
    @ViewState private var scaleBarInExternalStrip: Bool = false
    @ViewState private var showChannelLegend = true
    @ViewState private var channelLegendCorner: ExportScaleBarCorner = .topLeft
    @ViewState private var channelLegendPlacement: ExportLegendPlacement = .bottomStrip
    @ViewState private var customChannelNames: [Int: String] = [:]
    @ViewState private var showRenameChannelsPopover = false
    @ViewState private var showChannelLabels = true
    @ViewState private var externalTileHeaders = true
    @ViewState private var showColorbarLegend = false
    @ViewState private var insetZoomConnectors = true
    @ViewState private var isCropCoordinatesExpanded = false
    @ViewState private var splitGridVisibleOnly = true
    @ViewState private var splitGridIncludePartner = true
    @ViewState private var raw16PreserveAllChannels = false
    @ViewState private var showMasks = false
    @ViewState private var selectedMaskLayerID: UUID? = nil // nil = All Visible Layers
    @ViewState private var maskRenderStyle: Int = UserDefaults.standard.integer(forKey: "FGExportMaskStyle")
    @ViewState private var showManagedROIs = false
    @ViewState private var showROILabels = true
    @ViewState private var showThreshold = false
    @ViewState private var showRuler = false
    @ViewState private var showSpotiflow = false
    @ViewState private var showStitchSeams = false
    @ViewState private var showClipOverlay = false
    @ViewState private var outputScale: Int = 1
    @ViewState private var maxOutputEdge: Int? = nil
    @ViewState private var dpi: Int = 300
    @ViewState private var saveRecipeSidecar = false

    // Data & Stats Bundle Mode state
    @ViewState private var selectedDataKinds: Set<DataStatsDatasetKind> = Set(DataStatsDatasetKind.allCases).subtracting([.colocalization])
    @ViewState private var previouslyAvailableKinds: Set<DataStatsDatasetKind> = []
    @ViewState private var previewDataKind: DataStatsDatasetKind = .roiMeasurements
    @ViewState private var lastDetailPreviewKind: DataStatsDatasetKind? = nil
    @ViewState private var includeTidyLongFormROI = false
    @ViewState private var includeManifestJSON = true
    @ViewState private var dataPreviewText: String = ""
    @ViewState private var dataPreviewSortSpec: ScientificSortSpec? = nil
    @ViewState private var customSummarySortSpec: ScientificSortSpec? = nil
    @ViewState private var lastPreviewDataKind: DataStatsDatasetKind = .roiMeasurements
    @ViewState private var isBuildingDataPreview = false
    @ViewState private var showROISnapPopover = false
    @ViewState private var showPlannedFilesPopover = false
    @ViewState private var showMeasurementsExportPopover = false
    @ViewState private var cachedPlannedFiles: [String] = []

    // Inline 2D Colocalization Export Config state (transparent user-controlled All Visible Pairs vs Single Pair)
    @ViewState private var colocExportMode: Int = 0
    @ViewState private var colocPairA: Int = 0
    @ViewState private var colocPairB: Int = 1
    @ViewState private var colocUsePartnerB: Bool = false
    @ViewState private var colocNeedsRecompute: Bool = false
    @ViewState private var exportAllPairsColoc: [ColocalizationResult] = []
    @ViewState private var exportSinglePairColoc: ColocalizationResult? = nil
    @ViewState private var isComputingExportColoc: Bool = false
    @ViewState private var exportColocToken: Int = 0
    @ViewState private var exportColocTask: Task<Void, Never>? = nil
    @ViewState private var colocExcludedFromExport: Bool = false
    @ViewState private var lastSeenModelColoc: ColocalizationResult? = nil

    // Shared Summary & Spatial Compartment UI state (backed directly by AppModel!)
    @ViewState private var showExportSummaryTable = false
    @ViewState private var showSummaryNotesPopover = false
    @ViewState private var isCompartmentSetupExpanded = false
    @ViewState private var hasExplicitSecondaryMaskChoice = false
    @ViewState private var cachedAvailability: [DataDatasetAvailability] = []
    @ViewState private var cachedCustomSummary: SummaryTableResult? = nil
    @ViewState private var lastComputedCompSignature: String = ""
    @ViewState private var availabilitySyncToken = 0
    @ViewState private var availabilitySyncTask: Task<Void, Never>? = nil

    @ViewState private var basePreviewImage: CGImage?
    @ViewState private var outputPreviewImage: CGImage?
    @ViewState private var isRenderingPreview = false
    @ViewState private var isExporting = false
    @ViewState private var isExportingLabReport = false
    @ViewState private var lastExportedLabReportURL: URL? = nil
    @ViewState private var isTrimmingBorders = false
    @ViewState private var statusBanner: String?
    @ViewState private var errorBanner: String?
    // Batch Folder Export state
    @ViewState private var showBatchExportPopover = false
    @ViewState private var batchUseLockedContrast = false
    @ViewState private var batchContrastUserOverridden = false
    @ViewState private var batch3DStackUseMIP = true
    @ViewState private var isBatchExporting = false
    @ViewState private var batchCurrentIndex = 0
    @ViewState private var batchCompleted = 0
    @ViewState private var batchTotal = 0
    @ViewState private var batchCurrentFilename = ""
    @ViewState private var batchExportTask: Task<Void, Never>? = nil
    @ViewState private var previewToken = 0
    @ViewState private var basePreviewToken = 0
    @ViewState private var dataPreviewToken = 0
    @ViewState private var plannedFilesToken = 0
    @ViewState private var hasResolvedPlannedFiles = false
    @ViewState private var isResolvingPlannedFiles = false
    @ViewState private var displayRefreshToken = 0
    @ViewState private var lastDataVisMask: String = ""
    @ViewState private var basePreviewNeedsRefresh = false
    @ViewState private var didCompleteBootstrap = false
    @ViewState private var lastResetLoadToken: Int = -1
    @ViewState private var lastResetBundleWidth: Int = 0
    @ViewState private var lastResetBundleHeight: Int = 0
    @ViewState private var pendingLoadReset: Bool = false

    private var currentChannelVisMask: String {
        model.bundle?.channels.map { $0.display.isVisible ? "1" : "0" }.joined() ?? ""
    }

    // Interactive drag state for the crop box on the stage
    private enum DragMode {
        case move
        case topLeft, topRight, bottomLeft, bottomRight
        case drawNew(anchorX: Double, anchorY: Double)
    }
    @ViewState private var activeDrag: DragMode?
    @ViewState private var dragStartCrop: ExportCropRect?

    private var previewOptionsTrigger: String {
        "\(stageTab.rawValue)|\(layout.rawValue)|\(format.rawValue)|\(figureBackground.rawValue)|\(labelSize.rawValue)|\(showScaleBar)|\(scaleBarCorner.rawValue)|\(showScaleBarLabel)|\(scaleBarInExternalStrip)|\(showChannelLegend)|\(channelLegendCorner.rawValue)|\(channelLegendPlacement.rawValue)|\(customChannelNames)|\(showChannelLabels)|\(externalTileHeaders)|\(showColorbarLegend)|\(insetZoomConnectors)|\(splitGridVisibleOnly)|\(splitGridIncludePartner)|\(raw16PreserveAllChannels)|\(showMasks)|\(selectedMaskLayerID?.uuidString ?? "all")|\(maskRenderStyle)|\(showManagedROIs)|\(showROILabels)|\(showThreshold)|\(showRuler)|\(showSpotiflow)|\(showStitchSeams)|\(showClipOverlay)|\(outputScale)|\(maxOutputEdge ?? -1)"
    }

    private var liveOverlayModelTrigger: String {
        let rStr = model.ruler.map {
            String(format: "%.1f,%.1f-%.1f,%.1f,%d", Double($0.start.x), Double($0.start.y), Double($0.end.x), Double($0.end.y), model.rulerLineWidthPx)
        } ?? "none"
        let colocStr = model.lastColocalization.map {
            "\($0.channelALabel)|\($0.channelBLabel)|\($0.pixelCount)|\(String(format: "%.4f", $0.pearsonR))"
        } ?? "none"
        let tsStr = model.timeSeriesProfile.map { "\($0.frameCount)" } ?? "none"
        let hiddenSpotRuns = model.hiddenSpotLayerIDs.sorted().joined(separator: ",")
        let spotColorsSig = model.spotLayerColors.keys.sorted().map { key in
            "\(key)=\(String(format: "%08X", model.spotLayerColors[key] ?? 0))"
        }.joined(separator: ",")
        let spotNamesSig = model.spotLayerCustomNames.keys.sorted().map { key in
            "\(key)=\(model.spotLayerCustomNames[key] ?? "")"
        }.joined(separator: ",")
        let spotPerChSig = model.spotChannelThresholds.keys.sorted().map { key in
            "\(key)=\(String(format: "%.3f", model.spotChannelThresholds[key] ?? model.spotProbThreshold))"
        }.joined(separator: ";")
        let hiddenSpotChannelsSig = model.hiddenSpotChannels.sorted().joined(separator: ",")
        return [
            "\(model.thresholdEnabled)",
            "\(model.thresholdChannelIndex)",
            "\(model.thresholdLower)",
            "\(model.thresholdUpper)",
            "\(model.thresholdOverlayMode)",
            String(format: "%.3f", Double(model.thresholdOpacity)),
            String(format: "%.3f", Double(model.maskOpacity)),
            model.analysisScopeDisplayLabel,
            rStr,
            String(format: "%.3f", model.spotProbThreshold),
            "\(model.spotCurationVersion)",
            "\(model.spotRevisionToken)",
            spotPerChSig,
            hiddenSpotChannelsSig,
            "\(model.spotSyncWithImageChannels)",
            model.spotCellFilter.rawValue,
            "\(model.spotColocOnlyOverlay)",
            "\(model.spotColocHighlightIDs.count)",
            "\(model.spotCompartmentHighlightIDs.count)",
            model.spotCompartmentHighlightRunID ?? "none",
            "\(model.allSpotiflowRuns.count)",
            hiddenSpotRuns,
            spotColorsSig,
            spotNamesSig,
            "\(model.spotMarkerStyle)",
            model.spotColorMode.rawValue,
            model.spotCompareFilter.rawValue,
            model.compareSpotiflowRunID ?? "none",
            "\(model.customColoredMaskLayerIDs.count)",
            model.compareMode.rawValue,
            "\(model.compareGeneration)",
            colocStr,
            tsStr
        ].joined(separator: "|")
    }

    private var plannedFilesTrigger: String {
        "\(selectedDataKinds.map(\.rawValue).sorted().joined(separator: ","))|\(includeTidyLongFormROI)|\(includeManifestJSON)"
    }

    private var compartmentInputSignature: String {
        let cfg = model.compartmentConfig
        let spotSel = cfg.selectedSpotLayerIDs.map { $0.sorted().joined(separator: ",") } ?? "all"
        let maskSel = cfg.selectedMaskLayerIDs.map { $0.map(\.uuidString).sorted().joined(separator: ",") } ?? "all"
        let roiSel = cfg.selectedROIIDs.map { $0.map(\.uuidString).sorted().joined(separator: ",") } ?? "all"
        let compKey = "\(cfg.primaryMaskLayerID?.uuidString ?? "auto")|\(cfg.secondaryMaskLayerID?.uuidString ?? "none")|\(cfg.rule.rawValue)|\(cfg.clampedRimWidthPx)|\(cfg.restrictToROIs)"
        let maskSig = model.maskLayers.map {
            "\($0.id.uuidString):\($0.name):\($0.activeObjectCount):\($0.excludedCellIDs.count):\($0.flaggedCellIDs.count):\($0.cellClasses.count)"
        }.joined(separator: ",")
        let spotPerCh = model.spotChannelThresholds.keys.sorted().map {
            "\($0)=\(String(format: "%.2f", model.spotChannelThresholds[$0] ?? model.spotProbThreshold))"
        }.joined(separator: ";")
        let hiddenSpots = model.hiddenSpotChannels.sorted().joined(separator: ",")
        let hiddenSpotRuns = model.hiddenSpotLayerIDs.sorted().joined(separator: ",")
        let visROIs = model.managedROIs.map { "\($0.id.uuidString):\($0.isVisible ? 1 : 0)" }.joined(separator: ",")
        let imgVis = model.spotSyncWithImageChannels
            ? (model.bundle?.channels.map { $0.display.isVisible ? "1" : "0" }.joined() ?? "")
            : "indep"
        return "\(model.textureGeneration)|\(model.maskLayerVersionToken)|\(model.roiGeometryRevision)|\(model.showRaw ? 1 : 0)|\(compKey)|\(spotSel)|\(maskSel)|\(roiSel)|\(maskSig)|\(model.allSpotiflowRuns.count)|\(hiddenSpotRuns)|\(model.effectiveSpotiflow?.totalCount ?? -1)|\(String(format: "%.3f", model.spotProbThreshold))|\(spotPerCh)|\(hiddenSpots)|\(model.spotCellFilter.rawValue)|\(model.spotSyncWithImageChannels)|\(imgVis)|\(visROIs)"
    }

    private var dataPreviewTrigger: String {
        let sumCfg = model.sharedSummaryConfig
        let sumMetrics = sumCfg.effectiveMetrics.map(\.rawValue).joined(separator: ",")
        let sumCh = sumCfg.selectedChannelLabels.map { $0.sorted().joined(separator: ",") } ?? "all"
        let sumKey = "\(sumCfg.grouping.rawValue)|\(sumMetrics)|\(sumCfg.includeGeometry)|\(sumCfg.includeIntensity)|\(sumCfg.includeSpots)|\(sumCh)"
        let activeFlaggedCount = model.activeMaskLayer?.flaggedCellIDs.count ?? 0
        let activeExcludedCount = model.activeMaskLayer?.excludedCellIDs.count ?? 0
        let activeClassifiedCount = model.activeMaskLayer?.cellClasses.count ?? 0
        let counterNamesSig = (1...8).map { "\($0)=\(model.counterClassName(for: $0))" }.joined(separator: ",")
        return "\(previewDataKind.rawValue)|\(includeTidyLongFormROI)|\(model.roiMeasurements.count)|\(model.lastMaskStats?.objectCount ?? -1)|\(model.maskStatsScope.rawValue)|\(activeFlaggedCount)|\(activeExcludedCount)|\(activeClassifiedCount)|\(counterNamesSig)|\(String(format: "%.2f", model.spotOverlapRadiusPx))|\(model.cachedInlineSpotPSFResults.count)|\(model.lastColocalization?.pearsonR ?? -999)|\(model.lastParticleSummary?.particleCount ?? -1)|\(model.timeSeriesProfile?.frameCount ?? -1)|\(sumKey)|\(compartmentInputSignature)"
    }

    var body: some View {
        attachTertiaryObservers(attachSecondaryObservers(attachPrimaryObservers(rootContent)))
    }

    private var rootContent: some View {
        VStack(spacing: 0) {
            headerBar
            Rectangle().fill(Darkroom.hairline).frame(height: 1)
            if let bundle = model.bundle {
                if studioMode == .imageFigure {
                    HStack(spacing: 0) {
                        leftStage(bundle: bundle)
                            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                            .clipped()
                        Rectangle().fill(Darkroom.hairline).frame(width: 1)
                        rightControls(bundle: bundle)
                            .frame(width: 364)
                            .clipped()
                    }
                } else {
                    dataBundleWorkspace(bundle: bundle)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            } else {
                Text("Open an image to export.")
                    .font(.system(size: 13))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
        .sheet(isPresented: Binding(
            get: { model.showFigureComposer },
            set: { model.showFigureComposer = $0 }
        )) {
            FigureComposerSheetView(
                model: model,
                initialPrimaryCropRect: activeFigureComposerSeedCropRect
            )
        }
        .onAppear { bootstrap() }
        .onDisappear {
            availabilitySyncTask?.cancel()
            availabilitySyncTask = nil
            exportColocTask?.cancel()
            exportColocTask = nil
            batchExportTask?.cancel()
            batchExportTask = nil
        }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.exportRequestToken) { _, _ in
                applyPendingExportRequest()
            }
            .onChange(of: model.displayRevision) { _, _ in
                handleDisplayRevisionChange()
            }
            .onChange(of: studioMode) {
                guard didCompleteBootstrap else { return }
                if studioMode == .dataStats {
                    if colocNeedsRecompute && !colocExcludedFromExport && canConfigureExportColocalization
                        && (previewDataKind == .colocalization || selectedDataKinds.contains(.colocalization)) {
                        computeExportColocalization()
                    } else {
                        colocNeedsRecompute = false
                        syncNewlyAvailableDataKinds()
                        refreshDataPreview()
                    }
                } else if basePreviewNeedsRefresh, let b = model.bundle {
                    basePreviewNeedsRefresh = false
                    refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
                } else if stageTab == .preview {
                    scheduleOutputPreview()
                }
            }
            .onChange(of: model.textureGeneration) {
                lastDataVisMask = currentChannelVisMask
                let needsLoadReset = pendingLoadReset || (model.loadToken != lastResetLoadToken)
                if needsLoadReset {
                    if let b = model.bundle, !model.isLoading {
                        resetStateForNewMountedBundle(b)
                    } else {
                        pendingLoadReset = true
                    }
                } else {
                    exportColocTask?.cancel()
                    exportColocTask = nil
                    isComputingExportColoc = false
                    exportAllPairsColoc = []
                    exportSinglePairColoc = nil
                    reconcileExportColocPairIndices()
                    if let b = model.bundle {
                        if b.width != lastResetBundleWidth || b.height != lastResetBundleHeight {
                            let wasFull = (scope == .full)
                                || (lastResetBundleWidth > 0 && lastResetBundleHeight > 0
                                    && cropX == 0 && cropY == 0
                                    && cropW == lastResetBundleWidth && cropH == lastResetBundleHeight)
                            if wasFull {
                                cropX = 0
                                cropY = 0
                                cropW = b.width
                                cropH = b.height
                                scope = .full
                            } else {
                                clampCrop(bundle: b)
                            }
                            lastResetBundleWidth = b.width
                            lastResetBundleHeight = b.height
                        }
                        reconcileUnsupportedLayout(for: b)
                    }
                }
                guard let b = model.bundle else { return }
                if studioMode == .dataStats {
                    basePreviewNeedsRefresh = true
                    if !colocExcludedFromExport && canConfigureExportColocalization
                        && (previewDataKind == .colocalization || selectedDataKinds.contains(.colocalization)) {
                        computeExportColocalization()
                    } else {
                        syncNewlyAvailableDataKinds()
                        refreshDataPreview()
                    }
                } else {
                    basePreviewNeedsRefresh = false
                    refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
                    syncNewlyAvailableDataKinds()
                }
            }
            .onChange(of: model.managedROIs.count) {
                if model.managedROIs.filter(\.isVisible).isEmpty { showManagedROIs = false }
                syncNewlyAvailableDataKinds()
                if studioMode == .imageFigure { scheduleOutputPreview() } else { refreshDataPreview() }
            }
            .onChange(of: model.roiGeometryRevision) { _, _ in
                if model.analysisScope != .fullImage {
                    invalidateExportColocForSourceOrScopeChange()
                    if studioMode == .imageFigure && showManagedROIs {
                        scheduleOutputPreview()
                    }
                    return
                }
                syncNewlyAvailableDataKinds()
                if studioMode == .imageFigure {
                    if showManagedROIs { scheduleOutputPreview() }
                } else {
                    refreshDataPreview()
                }
            }
    }

    private func attachSecondaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.maskLayers.count) {
                handleMaskLayerChange()
            }
            .onChange(of: model.maskLayerVersionToken) { _, _ in
                handleMaskLayerChange()
            }
            .onChange(of: liveOverlayModelTrigger) { _, _ in
                if !model.thresholdEnabled { showThreshold = false }
                if model.ruler == nil { showRuler = false }
                if colocUsePartnerB && !hasExternalPartnerChannels {
                    colocUsePartnerB = false
                    reconcileExportColocPairIndices()
                    if colocExportMode == 1 {
                        invalidateExportColocForSourceOrScopeChange()
                    }
                }
                if let b = model.bundle {
                    reconcileUnsupportedLayout(for: b)
                }
                if model.lastColocalization != lastSeenModelColoc {
                    let previousSeenColoc = lastSeenModelColoc
                    lastSeenModelColoc = model.lastColocalization
                    if let latest = model.lastColocalization {
                        colocExcludedFromExport = false
                        let wasMirroringModelColoc = (exportSinglePairColoc != nil && exportSinglePairColoc == previousSeenColoc)
                        if (exportAllPairsColoc.isEmpty && exportSinglePairColoc == nil) || wasMirroringModelColoc {
                            colocExportMode = 1
                            colocNeedsRecompute = false
                            exportSinglePairColoc = latest
                            syncExportColocPairIndices(to: latest)
                        }
                    }
                }
                syncNewlyAvailableDataKinds()
                if studioMode == .imageFigure {
                    if let b = model.bundle {
                        refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
                    }
                } else {
                    refreshDataPreview()
                }
            }
            .onChange(of: selectedMaskLayerID) { _, _ in
                guard let b = model.bundle, showMasks else { return }
                refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
            }
            .onChange(of: previewOptionsTrigger) {
                UserDefaults.standard.set(maskRenderStyle, forKey: "FGExportMaskStyle")
                guard didCompleteBootstrap else { return }
                if stageTab == .preview {
                    scheduleOutputPreview()
                } else if stageTab == .crop, basePreviewImage == nil, let b = model.bundle {
                    refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: false)
                }
            }
            .onChange(of: dataPreviewTrigger) {
                guard didCompleteBootstrap else { return }
                reconcileDataSelections()
                if previewDataKind != lastPreviewDataKind {
                    dataPreviewSortSpec = nil
                    lastPreviewDataKind = previewDataKind
                }
                if studioMode == .dataStats {
                    refreshDataPreview()
                } else {
                    syncNewlyAvailableDataKinds()
                }
            }
    }

    private func attachTertiaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.exportPreviewRequestRevision) { _, _ in
                applyPendingPreviewKindIfPresent(triggerRefresh: true)
            }
            .onChange(of: plannedFilesTrigger) { _, _ in
                updatePlannedBundleFiles()
            }
            .onChange(of: model.showRaw) { _, _ in
                invalidateExportColocForSourceOrScopeChange()
            }
            .onChange(of: model.analysisScopeDisplayLabel) { _, _ in
                invalidateExportColocForSourceOrScopeChange()
            }
            .onChange(of: model.activePartnerSamplingTransform) { _, _ in
                invalidateExportColocForSourceOrScopeChange()
            }
            .onChange(of: model.loadToken) { _, _ in
                handleLoadTokenChange()
            }
            .onChange(of: model.isLoading) { _, loading in
                if !loading, pendingLoadReset || model.loadToken != lastResetLoadToken, let b = model.bundle {
                    resetStateForNewMountedBundle(b)
                    if studioMode == .imageFigure {
                        basePreviewNeedsRefresh = false
                        refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
                        syncNewlyAvailableDataKinds()
                    } else {
                        basePreviewNeedsRefresh = true
                        refreshDataPreview()
                    }
                }
            }
    }

    private func reconcileUnsupportedLayout(for b: ChannelBundle) {
        switch layout {
        case .composite:
            break
        case .splitGrid:
            let canSplit = !b.isLabelMask && (b.channels.count >= 2 || model.compareBundle != nil)
            if !canSplit || format == .rawTIFF16 {
                layout = .composite
            }
        case .figureInset:
            if !isCropped(bundle: b) || format == .rawTIFF16 {
                layout = .composite
            }
        case .individualChannels:
            let canPerChannel = b.channels.count >= 2 && !b.isLabelMask
            if !canPerChannel {
                layout = .composite
            }
        case .stageDifference:
            let hasDiff = (model.compareBundle != nil || b.hasAnyRawSibling)
                && (model.activeCompare == .difference || model.compareBundle != nil)
            if !hasDiff || format == .rawTIFF16 {
                layout = .composite
            }
        }
    }

    private func clearPerFOVTransientStateForLoadSwitch() {
        customChannelNames = [:]
        showRenameChannelsPopover = false
        showROISnapPopover = false
        selectedMaskLayerID = nil
        colocExcludedFromExport = false
        hasExplicitSecondaryMaskChoice = false
        colocUsePartnerB = false
        colocNeedsRecompute = false
        activeDrag = nil
        dragStartCrop = nil
        exportColocTask?.cancel()
        exportColocTask = nil
        isComputingExportColoc = false
        exportAllPairsColoc = []
        exportSinglePairColoc = nil
        lastSeenModelColoc = model.lastColocalization
        cachedPlannedFiles = []
        hasResolvedPlannedFiles = false
        isResolvingPlannedFiles = false
    }

    private func resetStateForNewMountedBundle(_ b: ChannelBundle) {
        clearPerFOVTransientStateForLoadSwitch()
        let sameDimensions = (
            lastResetBundleWidth == b.width
                && lastResetBundleHeight == b.height
                && lastResetBundleWidth > 0
                && lastResetBundleHeight > 0
        )
        let preserveCustomCrop = sameDimensions && isCropped(bundle: b)
        if preserveCustomCrop {
            clampCrop(bundle: b)
        } else {
            cropX = 0
            cropY = 0
            cropW = b.width
            cropH = b.height
            scope = .full
            isCropCoordinatesExpanded = false
        }
        showScaleBar = model.showScaleBar && b.hasValidCalibration
        splitGridIncludePartner = (model.compareBundle != nil)
        reconcileUnsupportedLayout(for: b)
        initializeSmartExportColocPair(bundle: b)
        if let existingColoc = model.lastColocalization {
            colocExportMode = 1
            exportSinglePairColoc = existingColoc
            syncExportColocPairIndices(to: existingColoc)
        }
        lastResetLoadToken = model.loadToken
        lastResetBundleWidth = b.width
        lastResetBundleHeight = b.height
        pendingLoadReset = false
    }

    private func handleLoadTokenChange() {
        if model.loadToken == lastResetLoadToken && !pendingLoadReset {
            return
        }
        clearPerFOVTransientStateForLoadSwitch()
        if let b = model.bundle, !model.isLoading {
            resetStateForNewMountedBundle(b)
            if studioMode == .imageFigure {
                basePreviewNeedsRefresh = false
                refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
                syncNewlyAvailableDataKinds()
            } else {
                basePreviewNeedsRefresh = true
                refreshDataPreview()
            }
        } else {
            pendingLoadReset = true
            if model.bundle == nil {
                basePreviewImage = nil
                outputPreviewImage = nil
                lastResetBundleWidth = 0
                lastResetBundleHeight = 0
            }
        }
    }

    private func invalidateExportColocForSourceOrScopeChange() {
        if !colocUsePartnerB,
           colocExportMode == 1,
           hasExternalPartnerChannels,
           let prev = exportSinglePairColoc ?? model.lastColocalization,
           prev.channelBLabel.hasPrefix("Partner:") {
            syncExportColocPairIndices(to: prev)
        }
        exportColocTask?.cancel()
        exportColocTask = nil
        isComputingExportColoc = false
        exportAllPairsColoc = []
        exportSinglePairColoc = nil
        guard model.bundle != nil else { return }
        if studioMode == .dataStats {
            colocNeedsRecompute = false
            if !colocExcludedFromExport && canConfigureExportColocalization
                && (previewDataKind == .colocalization || selectedDataKinds.contains(.colocalization)) {
                computeExportColocalization()
            } else {
                syncNewlyAvailableDataKinds()
                refreshDataPreview()
            }
        } else {
            colocNeedsRecompute = true
            syncNewlyAvailableDataKinds()
        }
    }

    private func handleDisplayRevisionChange() {
        guard model.bundle != nil else { return }
        let visMask = currentChannelVisMask
        let visChanged = (visMask != lastDataVisMask)
        if visChanged {
            lastDataVisMask = visMask
        }
        if studioMode == .dataStats {
            basePreviewNeedsRefresh = true
            if visChanged {
                if colocExportMode == 0 && !colocExcludedFromExport && canConfigureExportColocalization
                    && (!exportAllPairsColoc.isEmpty || previewDataKind == .colocalization || selectedDataKinds.contains(.colocalization)) {
                    computeExportColocalization()
                } else {
                    if colocExportMode == 0 { exportAllPairsColoc = [] }
                    refreshDataPreview()
                }
            }
            return
        }
        displayRefreshToken += 1
        let tok = displayRefreshToken
        Task {
            try? await Task.sleep(for: .milliseconds(220))
            await MainActor.run {
                guard displayRefreshToken == tok, let cur = model.bundle else { return }
                guard studioMode == .imageFigure else {
                    basePreviewNeedsRefresh = true
                    return
                }
                basePreviewNeedsRefresh = false
                refreshBasePreviewImage(bundle: cur, triggerOutputPreviewWhenDone: true)
            }
        }
    }

    private func handleMaskLayerChange() {
        reconcileSelectedMaskLayerID()
        guard let b = model.bundle else { return }
        refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
        syncNewlyAvailableDataKinds()
        if studioMode == .dataStats { refreshDataPreview() }
    }

    // MARK: - Header with Mode Switcher

    nonisolated static func bundleStemSlug(from rawTitle: String, maxLength: Int = 48) -> String {
        var stem = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let compoundExtensions = [".ome.tiff", ".ome.tif"]
        let simpleExtensions = [".tiff", ".tif", ".czi", ".nd2", ".lif", ".lsm", ".png", ".jpg", ".jpeg", ".npy", ".zarr"]
        var strippedAny = true
        while strippedAny {
            strippedAny = false
            let lower = stem.lowercased()
            for ext in compoundExtensions where lower.hasSuffix(ext) {
                stem = String(stem.dropLast(ext.count))
                strippedAny = true
                break
            }
            if strippedAny { continue }
            for ext in simpleExtensions where lower.hasSuffix(ext) {
                stem = String(stem.dropLast(ext.count))
                strippedAny = true
                break
            }
        }
        return FilenameSlugifier.slug(from: stem, fallback: "fieldglass", maxLength: maxLength)
    }

    private var availableTabularDatasetCount: Int {
        if !cachedAvailability.isEmpty {
            return cachedAvailability.filter { $0.isAvailable && $0.kind.isTabular }.count
        }
        guard let b = model.bundle else { return 0 }
        var count = 0
        let visibleROIs = model.effectiveExportROIs().filter(\.isVisible)
        let hasROIs = !visibleROIs.isEmpty || !model.roiMeasurements.isEmpty
        let hasExportableROIs = !visibleROIs.isEmpty
        let masks = effectiveMaskLayersForUI(bundle: b)
        let hasMasks = masks.contains { $0.activeObjectCount > 0 }
        let spotRuns = model.allSpotiflowRuns
        let activeSpots = model.effectiveSpotiflow?.spots ?? []
        let hasSpots = !activeSpots.isEmpty || spotRuns.contains { !$0.dataset.spots.isEmpty }
        let hasCompartments = !masks.isEmpty && (hasSpots || masks.count >= 2)
        let uniqueSpotChannels: Int = {
            var chSet = Set<String>()
            for run in spotRuns {
                for ch in run.dataset.channels where ch.totalSpots > 0 { chSet.insert(ch.label) }
            }
            if chSet.isEmpty {
                for sp in activeSpots { chSet.insert(sp.channelLabel) }
            }
            return chSet.count
        }()
        let hasOverlapClusters = uniqueSpotChannels >= 2
        let hasColoc = !effectiveExportColocalizations.isEmpty
        let hasLine = (model.lineProfile?.points.count ?? 0) > 0
        let hasTimeSeries = (model.timeSeriesProfile?.frameCount ?? 0) >= 2
        let hasParticles = (model.lastParticleSummary?.particleCount ?? 0) > 0
        let hasSummary = hasROIs || hasMasks || hasSpots || hasParticles || hasCompartments || hasOverlapClusters || hasColoc

        if hasSummary { count += 1 }
        if hasROIs { count += 1 }
        if hasMasks { count += 1 }
        if hasSpots { count += 1 }
        if hasCompartments { count += 1 }
        if hasOverlapClusters { count += 1 }
        if hasColoc { count += 1 }
        if hasLine { count += 1 }
        if hasTimeSeries { count += 1 }
        if hasParticles { count += 1 }
        if hasExportableROIs { count += 1 }
        return count
    }

    private var headerBar: some View {
        let nAvail = availableTabularDatasetCount
        return HStack(spacing: 10) {
            Image(systemName: studioMode == .imageFigure ? "crop.rotate" : "tablecells.badge.ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("Export")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let b = model.bundle {
                    let calSuffix: String = {
                        guard b.hasValidCalibration, let pxX = b.physicalSizeXUm else { return "" }
                        if let pxY = b.physicalSizeYUm, pxY.isFinite, pxY > 0, abs(pxY - pxX) > pxX * 0.001 {
                            return String(format: " · %.3f×%.3f µm/px", pxX, pxY)
                        }
                        return String(format: " · %.3f µm/px", pxX)
                    }()
                    Text(verbatim: "\(b.title) · \(b.width) × \(b.height) px\(calSuffix)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            .frame(minWidth: 0, alignment: .leading)

            Divider().frame(height: 18).overlay(Darkroom.hairline)

            // Mode Switcher: Image | Measurements (N)
            DarkroomSegmentedSwitch(
                richOptions: [
                    (value: ExportStudioMode.imageFigure, title: "Image", systemImage: "photo", dotColor: nil),
                    (value: ExportStudioMode.dataStats, title: nAvail > 0 ? "Measurements (\(nAvail))" : "Measurements", systemImage: "tablecells", dotColor: nil),
                ],
                selection: studioMode,
                compact: true
            ) { next in
                studioMode = next
            }
            .fixedSize()

            Spacer()
            if let msg = statusBanner {
                Text(verbatim: msg)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.white.opacity(0.10)))
                    .lineLimit(1)
            }
            if let reportURL = lastExportedLabReportURL {
                Button {
                    NSWorkspace.shared.open(reportURL)
                } label: {
                    Label("Open Report", systemImage: "safari")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Open \(reportURL.lastPathComponent) in your default web browser")
            }
            if let err = errorBanner {
                Text(verbatim: err)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.clipRed)
                    .lineLimit(1)
            }
            WorkbenchWindowTrailingControls(model: model, kind: .exportStudio, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    // MARK: - Left Interactive Stage (Image Figure Mode)

    private func compactScopeLabel(_ s: ExportCropScope) -> String {
        switch s {
        case .full: return "Full"
        case .viewport: return "View"
        case .cell: return "Cell"
        case .custom: return "Custom"
        }
    }

    private func compactStageTabLabel(_ tab: ExportStageTab) -> String {
        switch tab {
        case .crop: return "Crop"
        case .preview: return "Preview"
        }
    }

    private func leftStage(bundle: ChannelBundle) -> some View {
        VStack(spacing: 0) {
            // Top stage toolbar: Unified recessed Crop + ROI + Trim cluster + 3D Z shortcut + Stage Mode
            HStack(spacing: 8) {
                DarkroomControlCluster {
                    ForEach(ExportCropScope.allCases) { s in
                        let enabled = isScopeEnabled(s, bundle: bundle)
                        Button(compactScopeLabel(s)) {
                            applyScope(s, bundle: bundle)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: scope == s, ghost: true))
                        .disabled(!enabled)
                        .help("Crop scope: \(s.rawValue)")
                    }

                    if !model.managedROIs.isEmpty || !bundle.isLabelMask {
                        Rectangle()
                            .fill(Darkroom.hairlineStrong)
                            .frame(width: 1, height: 14)
                            .padding(.horizontal, 2)
                    }

                    if !model.managedROIs.isEmpty {
                        Button {
                            showROISnapPopover.toggle()
                        } label: {
                            HStack(spacing: 3) {
                                Text("ROI")
                                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showROISnapPopover, ghost: true))
                        .help("Snap crop box directly to any Managed ROI's exact bounding box")
                        .popover(isPresented: $showROISnapPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Snap to Managed ROI")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .padding(.bottom, 2)
                                ScrollView {
                                    VStack(alignment: .leading, spacing: 3) {
                                        ForEach(model.managedROIs) { roi in
                                            Button {
                                                snapCrop(to: roi.bounds, bundle: bundle)
                                                showROISnapPopover = false
                                            } label: {
                                                HStack(spacing: 6) {
                                                    Text(verbatim: roi.name)
                                                        .font(.system(size: 11, weight: .medium))
                                                        .foregroundStyle(Darkroom.text)
                                                        .lineLimit(1)
                                                    Spacer(minLength: 8)
                                                    Text(verbatim: "\(Int(roi.bounds.width.rounded()))×\(Int(roi.bounds.height.rounded())) px")
                                                        .font(.system(size: 10, design: .monospaced))
                                                        .monospacedDigit()
                                                        .foregroundStyle(Darkroom.tertiary)
                                                }
                                                .padding(.horizontal, 7).padding(.vertical, 4)
                                                .contentShape(Rectangle())
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                                .frame(maxHeight: 220)
                            }
                            .padding(10)
                            .frame(width: 240)
                            .background(Darkroom.card)
                            .preferredColorScheme(.dark)
                        }
                    }

                    if !bundle.isLabelMask {
                        Button {
                            guard !isTrimmingBorders else { return }
                            isTrimmingBorders = true
                            let expectedWidth = bundle.width
                            let expectedHeight = bundle.height
                            model.computeBlackBorderCrop { analysis in
                                isTrimmingBorders = false
                                guard let analysis,
                                      let latest = model.bundle,
                                      latest.width == expectedWidth, latest.height == expectedHeight else { return }
                                if analysis.hasBlackBorders {
                                    let r = analysis.cropRect
                                    snapCrop(to: CGRect(x: r.x, y: r.y, width: r.width, height: r.height), bundle: latest)
                                    let msg = "Trimmed black borders: \(analysis.summaryText)"
                                    statusBanner = msg
                                    model.flashStatus(msg)
                                } else {
                                    let msg = "No black stitch borders detected"
                                    statusBanner = msg
                                    model.flashStatus(msg)
                                }
                            }
                        } label: {
                            if isTrimmingBorders {
                                ProgressView().controlSize(.mini)
                            } else {
                                Label("Trim", systemImage: "crop.rotate")
                            }
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .fixedSize()
                        .disabled(isTrimmingBorders)
                        .help("Detect and snap export crop to the largest interior rectangle with no black stitched border pixels")
                    }
                }

                if model.canOpenZOrtho {
                    Button {
                        if isCropped(bundle: bundle) {
                            let crop = currentCropRect(for: bundle)
                            model.openZOrthoForCropRect(crop, title: "Cropped ROI (\(crop.width)×\(crop.height))")
                        } else {
                            let side = min(320, min(bundle.width, bundle.height))
                            let cx = max(0, (bundle.width - side) / 2)
                            let cy = max(0, (bundle.height - side) / 2)
                            let centerCrop = ExportCropRect(x: cx, y: cy, width: side, height: side)
                            model.openZOrthoForCropRect(centerCrop, title: "Center \(side)×\(side) px")
                        }
                    } label: {
                        Label("3D Z", systemImage: "cube")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Inspect this exact cropped region (or image center) in 3D orthogonal XY/XZ/YZ")
                }

                Spacer(minLength: 4)

                DarkroomSegmentedSwitch(
                    options: ExportStageTab.allCases.map { (value: $0, title: compactStageTabLabel($0)) },
                    selection: $stageTab,
                    compact: true
                )
                .fixedSize()
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar)

            // Main Canvas
            ZStack {
                Darkroom.canvas
                if stageTab == .crop {
                    cropStageCanvas(bundle: bundle)
                } else {
                    outputPreviewCanvas(bundle: bundle)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            // Bottom quick crop bar (aspect ratio + physical dimensions readout)
            HStack(spacing: 10) {
                if stageTab == .crop {
                    Text("Aspect")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    DarkroomSegmentedSwitch(
                        options: ExportAspectPreset.allCases.map { (value: $0, title: $0.rawValue) },
                        selection: aspectPreset,
                        compact: true
                    ) { preset in
                        aspectPreset = preset
                        enforceAspect(preset, bundle: bundle)
                    }
                    .fixedSize()
                    Button("Center") {
                        cropX = max(0, (bundle.width - cropW) / 2)
                        cropY = max(0, (bundle.height - cropH) / 2)
                        scope = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height) ? .full : .custom
                        scheduleOutputPreview()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Center the current crop box on the image")
                } else {
                    Text(verbatim: previewStageStatusNote(bundle: bundle))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer()
                Text(verbatim: cropDimensionReadout(bundle: bundle))
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isCropped(bundle: bundle) ? Darkroom.text : Darkroom.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Darkroom.sidebar)
        }
    }

    private func cropStageCanvas(bundle: ChannelBundle) -> some View {
        GeometryReader { geo in
            if let img = basePreviewImage {
                let aspect = CGFloat(bundle.width) / max(1, CGFloat(bundle.height))
                let availW = max(1, geo.size.width - 28)
                let availH = max(1, geo.size.height - 28)
                let drawW = (availW / availH > aspect) ? availH * aspect : availW
                let drawH = drawW / aspect
                let ox = (geo.size.width - drawW) / 2
                let oy = (geo.size.height - drawH) / 2
                let imgRect = CGRect(x: ox, y: oy, width: drawW, height: drawH)

                let crop = currentCropRect(for: bundle)
                let scaleX = drawW / CGFloat(max(1, bundle.width))
                let scaleY = drawH / CGFloat(max(1, bundle.height))
                let boxRect = CGRect(
                    x: ox + CGFloat(crop.x) * scaleX,
                    y: oy + CGFloat(crop.y) * scaleY,
                    width: CGFloat(crop.width) * scaleX,
                    height: CGFloat(crop.height) * scaleY
                )

                ZStack(alignment: .topLeading) {
                    Image(decorative: img, scale: 1.0)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: drawW, height: drawH)
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)

                    Canvas { ctx, _ in
                        var maskPath = Path()
                        maskPath.addRect(imgRect)
                        maskPath.addRect(boxRect)
                        ctx.fill(maskPath, with: .color(Color.black.opacity(0.56)), style: FillStyle(eoFill: true))

                        if !crop.coversFullImage(width: bundle.width, height: bundle.height) {
                            var grid = Path()
                            for frac in [1.0 / 3.0, 2.0 / 3.0] {
                                let gx = boxRect.minX + boxRect.width * frac
                                let gy = boxRect.minY + boxRect.height * frac
                                grid.move(to: CGPoint(x: gx, y: boxRect.minY))
                                grid.addLine(to: CGPoint(x: gx, y: boxRect.maxY))
                                grid.move(to: CGPoint(x: boxRect.minX, y: gy))
                                grid.addLine(to: CGPoint(x: boxRect.maxX, y: gy))
                            }
                            ctx.stroke(grid, with: .color(Color.white.opacity(0.20)), lineWidth: 0.75)
                        }

                        ctx.stroke(Path(boxRect), with: .color(Color.black.opacity(0.8)), lineWidth: 3)
                        ctx.stroke(Path(boxRect), with: .color(WorkbenchPalette.emerald), lineWidth: 1.6)

                        let r: CGFloat = 5
                        let corners = [
                            CGPoint(x: boxRect.minX, y: boxRect.minY),
                            CGPoint(x: boxRect.maxX, y: boxRect.minY),
                            CGPoint(x: boxRect.minX, y: boxRect.maxY),
                            CGPoint(x: boxRect.maxX, y: boxRect.maxY)
                        ]
                        for c in corners {
                            let hr = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
                            ctx.fill(Path(roundedRect: hr, cornerRadius: 2), with: .color(WorkbenchPalette.emerald))
                            ctx.stroke(Path(roundedRect: hr, cornerRadius: 2), with: .color(Color.black.opacity(0.85)), lineWidth: 1)
                        }
                    }
                    .allowsHitTesting(false)

                    Text("Drag handles to resize · Drag inside to move · Drag outside to redraw")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.text.opacity(0.85))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Capsule().fill(Color.black.opacity(0.68)))
                        .padding(.leading, 14).padding(.top, 10)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { g in
                            handleCropDrag(g, imgRect: imgRect, boxRect: boxRect, bundle: bundle)
                        }
                        .onEnded { _ in
                            activeDrag = nil
                            dragStartCrop = nil
                            if stageTab == .preview { scheduleOutputPreview() }
                        }
                )
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.regular)
                    Text("Preparing preview…")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func outputPreviewCanvas(bundle: ChannelBundle) -> some View {
        ZStack {
            if let out = outputPreviewImage {
                GeometryReader { geo in
                    let aspect = CGFloat(out.width) / max(1, CGFloat(out.height))
                    let availW = max(1, geo.size.width - 28)
                    let availH = max(1, geo.size.height - 28)
                    let drawW = (availW / availH > aspect) ? availH * aspect : availW
                    let drawH = drawW / aspect
                    Image(decorative: out, scale: 1.0)
                        .resizable()
                        .interpolation(outputScale > 1 ? .none : .high)
                        .frame(width: drawW, height: drawH)
                        .overlay(Rectangle().strokeBorder(Color.white.opacity(0.16), lineWidth: 1))
                        .position(x: geo.size.width / 2, y: geo.size.height / 2)
                }
            }
            if isRenderingPreview {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Rendering preview…")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.secondary)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.76)))
            }
        }
    }

    private func previewStageStatusNote(bundle: ChannelBundle) -> String {
        let predicted = predictedExportLayout(for: bundle)
        let previewCapped = outputPreviewImage != nil && max(predicted.width, predicted.height) > 1200

        if format == .rawTIFF16 {
            if layout == .individualChannels {
                return previewCapped
                    ? "Preview 1200 px · Export writes \(predicted.width) × \(predicted.height) px 16-bit TIFF per channel"
                    : "Per-Channel preview · exports lossless 16-bit TIFF per channel (overlays omitted)"
            }
            return previewCapped
                ? "Preview 1200 px · Export writes \(predicted.width) × \(predicted.height) px 16-bit TIFF (overlays omitted)"
                : "Raw 16-bit preview · visual overlays omitted from 16-bit TIFF"
        }
        if layout == .individualChannels {
            return previewCapped
                ? "Preview 1200 px · Export writes \(predicted.width) × \(predicted.height) px per file"
                : "Preview grid · Export writes \(predicted.width) × \(predicted.height) px per file"
        }
        if previewCapped {
            return "Preview 1200 px · Export writes \(predicted.width) × \(predicted.height) px"
        }
        if layout == .figureInset {
            return "Overview + Zoom Inset live preview"
        }
        return "Live WYSIWYG export preview"
    }

    // MARK: - Right Controls Sidebar (Image Figure Mode)

    private func rightControls(bundle: ChannelBundle) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    presetsSection(bundle: bundle)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)

                    layoutAndFormatSection(bundle: bundle)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)

                    if format != .rawTIFF16 {
                        annotationsAndOverlaysSection(bundle: bundle)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    } else {
                        raw16NoticeSection(bundle: bundle)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }

                    Rectangle().fill(Darkroom.hairline).frame(height: 1)

                    cropCoordinatesSection(bundle: bundle)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }
                .padding(.bottom, 16)
            }
            .scrollIndicators(.visible)
            .mask {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: 18)
                }
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            // Consistent Sticky Action Footer (output spec line ALWAYS lives here across Crop & Preview!)
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: outputSummaryLine(bundle: bundle))
                    .font(.system(size: 10.5, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(2)

                HStack(spacing: 8) {
                    let copied = statusBanner?.hasPrefix("Copied") == true
                    let copyTitle = copied
                        ? (format == .rawTIFF16 ? "Copied 8-bit PNG" : "Copied PNG")
                        : (format == .rawTIFF16 ? "Copy 8-bit PNG" : "Copy PNG")
                    Button {
                        copyConfiguredToClipboard(bundle: bundle)
                    } label: {
                        Label(copyTitle, systemImage: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, active: copied, fill: true))
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(isExporting || isBatchExporting)
                    .help(format == .rawTIFF16
                          ? "Copy 8-bit rendered PNG (\(dpi) DPI) to clipboard (⇧⌘C); use Export for raw 16-bit TIFF"
                          : "Copy rendered PNG (\(dpi) DPI) to clipboard (⇧⌘C)")

                    Button {
                        runExportSavePanel(bundle: bundle)
                    } label: {
                        if isExporting {
                            HStack(spacing: 5) {
                                ProgressView().controlSize(.mini)
                                Text("Exporting…")
                            }
                        } else {
                            Label(exportButtonTitle(bundle: bundle), systemImage: "square.and.arrow.up")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true, fill: true))
                    .disabled(isExporting || isBatchExporting)
                }

                if isBatchExporting {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(verbatim: batchCurrentFilename.isEmpty
                                 ? "Exporting \(batchCurrentIndex) / \(batchTotal)…"
                                 : "Exporting \(batchCurrentIndex) / \(batchTotal) · \(batchCurrentFilename)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Darkroom.text)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button("Cancel") {
                                batchExportTask?.cancel()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                        ProgressView(
                            value: Double(min(batchCompleted, max(1, batchTotal))),
                            total: Double(max(1, batchTotal))
                        )
                        .progressViewStyle(.linear)
                        .tint(WorkbenchPalette.emerald)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Color.black.opacity(0.28)))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(WorkbenchPalette.emerald.opacity(0.35)))
                } else if model.folderTIFFs.count > 1 {
                    HStack(spacing: 8) {
                        Button {
                            if !batchContrastUserOverridden {
                                batchUseLockedContrast = model.isContrastLocked
                            }
                            showBatchExportPopover.toggle()
                        } label: {
                            Label("Batch Export (\(model.folderTIFFs.count))…", systemImage: "square.stack.3d.down.right")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showBatchExportPopover, fill: true))
                        .disabled(isExporting || isExportingLabReport)
                        .help("Batch export all \(model.folderTIFFs.count) images in this folder using the active Layout, Format, Legend, Scale Bar & DPI")
                        .popover(isPresented: $showBatchExportPopover, arrowEdge: .leading) {
                            batchExportPopoverContent(bundle: bundle)
                        }

                        Button {
                            openFigureComposerFromStudio(bundle: bundle)
                        } label: {
                            Label("Figure Panel…", systemImage: "rectangle.3.group")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showFigureComposer))
                        .fixedSize()
                        .disabled(isExporting || isExportingLabReport)
                        .help("Open Multi-FOV Publication Figure Composer (1×N, 2×N Grid, or FOV × Channels + Merge with locked B/W/γ & Vector PDF)")
                    }
                } else {
                    Button {
                        openFigureComposerFromStudio(bundle: bundle)
                    } label: {
                        Label("Figure Panel…", systemImage: "rectangle.3.group")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.showFigureComposer, fill: true))
                    .disabled(isExporting || isExportingLabReport)
                    .help("Open Multi-FOV Publication Figure Composer (1×N, 2×N Grid, or FOV × Channels + Merge with locked B/W/γ & Vector PDF)")
                }
            }
            .padding(12)
            .background(Darkroom.card.opacity(0.6))
        }
    }

    private func presetsSection(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Presets")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            HStack(spacing: 5) {
                Button {
                    applyPublicationFigurePreset(bundle: bundle)
                } label: {
                    Text("Pub Figure")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                .help("PNG 300 DPI · Footer Strip (Legend + Scale Bar) · External Panel Headers · Colorbar (scientific LUTs) · Preview")

                Button {
                    applyFullBundlePreset()
                } label: {
                    Text("Full Bundle")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                .help("Switch to Measurements mode with all available tables, Custom Summary, Compartments, Overlaps, ROI Coordinates (CSV/GeoJSON), Display Recipe & Manifest")

                Button {
                    exportFijiPackFolder(bundle: bundle)
                } label: {
                    Text("Fiji Pack (Full)")
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.90)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                .disabled(isExporting || isBatchExporting)
                .help("Export full-image uncropped OME-TIFF (raw 16-bit) + RoiSet.zip + ROI Coordinates (CSV/GeoJSON) + lossless Mask TIFFs + Spots CSV into <name>_fiji_pack/")
            }
        }
    }

    private func layoutAndFormatSection(bundle: ChannelBundle) -> some View {
        let canSplit = !bundle.isLabelMask && (bundle.channels.count >= 2 || model.compareBundle != nil)
        let canPerChannel = bundle.channels.count >= 2 && !bundle.isLabelMask
        let hasDiff = (model.compareBundle != nil || bundle.hasAnyRawSibling)
            && (model.activeCompare == .difference || model.compareBundle != nil)
        let layouts: [ExportLayout] = {
            var list: [ExportLayout] = [.composite]
            if canSplit { list.append(.splitGrid) }
            list.append(.figureInset)
            if canPerChannel { list.append(.individualChannels) }
            if hasDiff { list.append(.stageDifference) }
            return list
        }()

        return VStack(alignment: .leading, spacing: 7) {
            Text("Layout & Format")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            // Layout 2×2 recessed track
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)], spacing: 2) {
                ForEach(layouts) { l in
                    let disabled = format == .rawTIFF16 && (l == .splitGrid || l == .figureInset || l == .stageDifference)
                    ExportRecessedGridTile(
                        title: l.rawValue,
                        isSelected: layout == l,
                        isDisabled: disabled,
                        helpText: l == .figureInset ? "Overview + Zoom Inset figure (auto-centers a 35% inset if full image)" : nil
                    ) {
                        if l == .figureInset {
                            activateFigureInsetLayout(bundle: bundle)
                        } else {
                            if l == .splitGrid && bundle.channels.count < 2 && model.compareBundle != nil {
                                splitGridIncludePartner = true
                            }
                            if l == .splitGrid && layout != .splitGrid && showChannelLabels {
                                showChannelLegend = false
                            }
                            layout = l
                            if stageTab == .crop && l != .composite { stageTab = .preview }
                        }
                    }
                }
            }
            .padding(2.5)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(Darkroom.well)
            )

            if (layout == .splitGrid || layout == .individualChannels) && format != .rawTIFF16 {
                VStack(alignment: .leading, spacing: 2) {
                    DarkroomSwitchToggle("Visible Channels Only", isOn: $splitGridVisibleOnly, compact: true, fill: true)
                    if layout == .splitGrid && model.compareBundle != nil {
                        let partnerRequiredForSplit = (bundle.channels.count < 2)
                        DarkroomSwitchToggle(
                            "Partner Channels",
                            isOn: Binding(
                                get: { splitGridIncludePartner },
                                set: { next in
                                    splitGridIncludePartner = next
                                    if !next && partnerRequiredForSplit && layout == .splitGrid {
                                        layout = .composite
                                    }
                                }
                            ),
                            compact: true,
                            helpText: partnerRequiredForSplit
                                ? "Required for Split Grid on single-channel primary images"
                                : "Include partner channels in Split Grid",
                            fill: true
                        )
                        .disabled(partnerRequiredForSplit && splitGridIncludePartner)
                    }
                }
            }

            if layout == .individualChannels {
                let visChs = splitGridVisibleOnly ? bundle.channels.filter(\.display.isVisible) : bundle.channels
                let chosen = visChs.isEmpty ? bundle.channels : visChs
                let rawNote = format == .rawTIFF16
                    ? "Writes one lossless 16-bit TIFF per selected channel."
                    : "Writes one file per channel (\(chosen.map(\.label).joined(separator: ", "))) plus a merged composite."
                Text(verbatim: rawNote)
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Format 2×2 recessed track
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)], spacing: 2) {
                ForEach(ExportFormat.allCases) { f in
                    ExportRecessedGridTile(
                        title: f.rawValue,
                        isSelected: format == f,
                        isDisabled: false
                    ) {
                        format = f
                        if f == .rawTIFF16 && (layout == .splitGrid || layout == .figureInset || layout == .stageDifference) {
                            layout = .composite
                        }
                    }
                }
            }
            .padding(2.5)
            .background(
                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                    .fill(Darkroom.well)
            )

            Text(verbatim: format.subtitle)
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize(horizontal: false, vertical: true)

            if format != .rawTIFF16 {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("Background")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 64, alignment: .leading)
                        DarkroomSegmentedSwitch(
                            options: [
                                (value: ExportFigureBackground.black, title: "Black"),
                                (value: ExportFigureBackground.white, title: "White"),
                            ],
                            selection: figureBackground,
                            compact: true,
                            fill: true,
                            helpText: "Figure gutter and margin background: Black for slides/darkroom or White for print journals"
                        ) { bg in
                            figureBackground = bg
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Scale")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 64, alignment: .leading)
                        DarkroomSegmentedSwitch(
                            options: [1, 2, 3].map { (value: $0, title: "\($0)×") },
                            selection: outputScale,
                            compact: true,
                            fill: true
                        ) { s in
                            outputScale = s
                            if s > 1 { maxOutputEdge = nil }
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Max Edge")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 64, alignment: .leading)
                        DarkroomSegmentedSwitch(
                            options: [(value: Int?.none, title: "Native"), (value: Optional(2048), title: "2048"), (value: Optional(1024), title: "1024")],
                            selection: maxOutputEdge,
                            compact: true,
                            fill: true
                        ) { opt in
                            maxOutputEdge = opt
                            if opt != nil { outputScale = 1 }
                        }
                    }

                    HStack(spacing: 8) {
                        Text("Print DPI")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 64, alignment: .leading)
                        DarkroomSegmentedSwitch(
                            options: [72, 300, 600].map { (value: $0, title: "\($0)") },
                            selection: dpi,
                            compact: true,
                            fill: true
                        ) { d in
                            dpi = d
                        }
                    }

                    Text(verbatim: outputResolutionDetailLine(bundle: bundle))
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }

            DarkroomSwitchToggle(
                "Save Display Recipe (.fieldglass.json)",
                isOn: $saveRecipeSidecar,
                compact: true,
                helpText: "Saves B/W, γ, and LUT settings beside the exported image.",
                fill: true
            )
            .padding(.top, 1)
        }
    }

    private func raw16NoticeSection(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Raw 16-bit TIFF", systemImage: "lock.shield")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.amber)
            Text("Exports raw uint16 intensities with ImageJ display metadata. Visual overlays are omitted.")
                .font(.system(size: 10))
                .foregroundStyle(Darkroom.tertiary)
                .fixedSize(horizontal: false, vertical: true)
            if bundle.stackDimensions?.isMultiPlane == true {
                HStack(alignment: .top, spacing: 5) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.amber)
                    Text("Exports active 2D slice / MIP with X, Y & Z calibration")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            DarkroomSwitchToggle(
                "Include Hidden Channels",
                isOn: $raw16PreserveAllChannels,
                compact: true,
                fill: true
            )
            .padding(.top, 2)
        }
    }

    private func hasScientificLUT(in bundle: ChannelBundle) -> Bool {
        bundle.channels.contains { ch in
            guard ch.display.isVisible else { return false }
            if let name = ch.display.customLUTName, !name.isEmpty { return true }
            if let path = ch.display.customLUTPath, !path.isEmpty { return true }
            switch ch.display.lut {
            case .fire, .viridis, .cyanHot:
                return true
            case .tint, .grayscale, .invertedGray:
                return false
            }
        }
    }

    private var hasExportableSpots: Bool {
        if model.visibleSpotLayers.contains(where: { !$0.dataset.spots.isEmpty }) {
            return true
        }
        return model.effectiveSpotiflow?.spots.isEmpty == false
    }

    private func annotationsAndOverlaysSection(bundle: ChannelBundle) -> some View {
        let hasMaskData = (!model.maskLayers.isEmpty || bundle.hasMaskOverlay) && !bundle.isLabelMask
        let visibleROIs = model.managedROIs.filter(\.isVisible)
        let showScientificColorbar = hasScientificLUT(in: bundle) && !bundle.isLabelMask && !bundle.isStandardRGB
        let hasAnyOverlay = hasMaskData
            || !visibleROIs.isEmpty
            || model.thresholdEnabled
            || model.ruler != nil
            || hasExportableSpots
            || (bundle.stitchOverlay != nil && (!isCropped(bundle: bundle) || layout == .figureInset))
            || !bundle.isLabelMask

        return VStack(alignment: .leading, spacing: 5) {
            Text("Annotations & Overlays")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)

            // Label & Scale Size selector (Compact | Standard | Large)
            HStack(spacing: 8) {
                Text("Label Size")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 58, alignment: .leading)
                DarkroomSegmentedSwitch(
                    options: ExportLabelSize.allCases.map { sz in
                        (value: sz, title: sz == .large ? "Large" : sz.rawValue)
                    },
                    selection: labelSize,
                    compact: true,
                    fill: true,
                    helpText: "Proportional scale for scale bar, channel legend, badges & ROI labels"
                ) { sz in
                    labelSize = sz
                    overlayControlToggled(bundle: bundle)
                }
            }

            if bundle.hasValidCalibration {
                DarkroomSwitchToggle(
                    "Calibrated Scale Bar",
                    isOn: Binding(
                        get: { showScaleBar },
                        set: { showScaleBar = $0; overlayControlToggled(bundle: bundle) }
                    ),
                    compact: true,
                    fill: true
                )
                if showScaleBar {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text("Position")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Darkroom.secondary)
                                .frame(width: 46, alignment: .leading)
                            HStack(spacing: 2) {
                                ForEach([
                                    (corner: ExportScaleBarCorner.bottomRight, code: "BR", tip: "Bottom Right corner"),
                                    (corner: ExportScaleBarCorner.bottomLeft, code: "BL", tip: "Bottom Left corner"),
                                    (corner: ExportScaleBarCorner.topRight, code: "TR", tip: "Top Right corner"),
                                    (corner: ExportScaleBarCorner.topLeft, code: "TL", tip: "Top Left corner"),
                                ], id: \.code) { opt in
                                    let isSelected = (scaleBarCorner == opt.corner)
                                    Button {
                                        if !isSelected {
                                            scaleBarCorner = opt.corner
                                            overlayControlToggled(bundle: bundle)
                                        }
                                    } label: {
                                        Text(verbatim: opt.code)
                                            .font(.system(size: 10.5, weight: isSelected ? .semibold : .medium))
                                            .foregroundStyle(isSelected ? Color.white.opacity(0.95) : Darkroom.secondary)
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                            .background(
                                                RoundedRectangle(cornerRadius: max(3, DarkroomMetrics.radiusControl - 1.5))
                                                    .fill(isSelected ? Color.white.opacity(0.16) : Color.clear)
                                            )
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .help(opt.tip)
                                }
                            }
                            .padding(2)
                            .frame(maxWidth: .infinity)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                    .fill(Darkroom.well)
                            )
                            .opacity(scaleBarInExternalStrip ? 0.36 : 1.0)
                            .disabled(scaleBarInExternalStrip)
                        }

                        DarkroomSwitchToggle(
                            "Show Scale Label",
                            isOn: Binding(
                                get: { showScaleBarLabel },
                                set: { showScaleBarLabel = $0; overlayControlToggled(bundle: bundle) }
                            ),
                            compact: true,
                            fill: true
                        )

                        DarkroomSwitchToggle(
                            "Scale Bar in Footer Strip",
                            isOn: Binding(
                                get: { scaleBarInExternalStrip },
                                set: {
                                    scaleBarInExternalStrip = $0
                                    overlayControlToggled(bundle: bundle)
                                }
                            ),
                            compact: true,
                            helpText: "Place calibrated scale bar in an external darkroom footer strip with zero pixel occlusion",
                            fill: true
                        )
                    }
                    .padding(.leading, 12)
                }
            }

            if !bundle.isLabelMask && !bundle.isStandardRGB {
                let showRenameControl = showChannelLegend || layout == .splitGrid || layout == .individualChannels
                DarkroomSwitchToggle(
                    "Channel Legend",
                    isOn: Binding(
                        get: { showChannelLegend },
                        set: { showChannelLegend = $0; overlayControlToggled(bundle: bundle) }
                    ),
                    compact: true,
                    fill: true
                )

                if showChannelLegend {
                    HStack(spacing: 6) {
                        DarkroomPopUp(
                            options: ExportLegendPlacement.allCases.map { (value: $0, title: $0.rawValue) },
                            selection: channelLegendPlacement,
                            prefix: "Position",
                            compact: true,
                            fill: true,
                            helpText: "Place Channel Legend in an external strip (zero occlusion) or an in-image corner"
                        ) { placement in
                            channelLegendPlacement = placement
                            if let c = placement.corner { channelLegendCorner = c }
                            overlayControlToggled(bundle: bundle)
                        }

                        Button {
                            showRenameChannelsPopover.toggle()
                        } label: {
                            Text(verbatim: customChannelNames.isEmpty
                                 ? "Rename…"
                                 : "Rename (\(customChannelNames.count))…")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showRenameChannelsPopover || !customChannelNames.isEmpty))
                        .fixedSize()
                        .help("Customize publication channel labels shown in the legend, panel headers, and per-channel filenames")
                        .popover(isPresented: $showRenameChannelsPopover, arrowEdge: .leading) {
                            renameChannelsPopoverContent(bundle: bundle)
                        }
                    }
                    .padding(.leading, 12)
                } else if showRenameControl {
                    HStack(spacing: 6) {
                        Text("Channel Names")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer(minLength: 4)
                        Button {
                            showRenameChannelsPopover.toggle()
                        } label: {
                            Text(verbatim: customChannelNames.isEmpty
                                 ? "Rename…"
                                 : "Rename (\(customChannelNames.count))…")
                                .font(.system(size: 10.5, weight: .medium))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: showRenameChannelsPopover || !customChannelNames.isEmpty))
                        .fixedSize()
                        .help("Customize publication channel labels shown in panel headers and per-channel filenames")
                        .popover(isPresented: $showRenameChannelsPopover, arrowEdge: .leading) {
                            renameChannelsPopoverContent(bundle: bundle)
                        }
                    }
                    .padding(.leading, 12)
                }
            }

            if layout == .splitGrid || layout == .figureInset {
                DarkroomSwitchToggle(
                    "Panel / Channel Labels",
                    isOn: Binding(
                        get: { showChannelLabels },
                        set: { showChannelLabels = $0; overlayControlToggled(bundle: bundle) }
                    ),
                    compact: true,
                    fill: true
                )

                if showChannelLabels {
                    DarkroomSwitchToggle(
                        "External Panel Headers",
                        isOn: Binding(
                            get: { externalTileHeaders },
                            set: { externalTileHeaders = $0; overlayControlToggled(bundle: bundle) }
                        ),
                        compact: true,
                        helpText: "Place panel titles in clean external header bars above each tile so top-left image corners stay unobstructed",
                        fill: true
                    )
                    .padding(.leading, 12)
                }

                if layout == .figureInset {
                    DarkroomSwitchToggle(
                        "Inset Zoom Connectors",
                        isOn: Binding(
                            get: { insetZoomConnectors },
                            set: { insetZoomConnectors = $0; overlayControlToggled(bundle: bundle) }
                        ),
                        compact: true,
                        helpText: "Draw zoom-callout connector lines linking the overview crop box to the magnified inset",
                        fill: true
                    )
                    .padding(.leading, 12)
                }
            }

            if showScientificColorbar {
                DarkroomSwitchToggle(
                    "Colorbar Legend (LUT Scale)",
                    isOn: Binding(
                        get: { showColorbarLegend },
                        set: { showColorbarLegend = $0; overlayControlToggled(bundle: bundle) }
                    ),
                    compact: true,
                    helpText: "Render a calibrated min–max colorbar scale for Fire, Viridis, CyanHot, or custom Fiji LUTs",
                    fill: true
                )
            }

            if hasAnyOverlay {
                Text("Live Overlays")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Darkroom.tertiary)
                    .padding(.top, 4)

                if hasMaskData {
                    let maskCountLabel = !model.maskLayers.isEmpty
                        ? "\(model.maskLayers.count) layer\(model.maskLayers.count == 1 ? "" : "s")"
                        : "\(bundle.maskCellCount) cells"
                    DarkroomSwitchToggle(
                        "Segmentation Masks (\(maskCountLabel))",
                        isOn: Binding(
                            get: { showMasks },
                            set: { showMasks = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                        ),
                        compact: true,
                        fill: true
                    )

                    if showMasks && !model.maskLayers.isEmpty {
                        let maskLayerOptions: [(value: UUID?, title: String)] = {
                            var list: [(value: UUID?, title: String)] = [(value: nil, title: "All Visible Layers")]
                            for layer in model.maskLayers {
                                list.append((value: layer.id, title: "\(layer.name) (\(layer.activeObjectCount))"))
                            }
                            return list
                        }()
                        VStack(alignment: .leading, spacing: 5) {
                            DarkroomPopUp(
                                options: maskLayerOptions,
                                selection: $selectedMaskLayerID,
                                compact: true,
                                fill: true
                            )

                            DarkroomSegmentedSwitch(
                                options: [(value: 0, title: "Outline+Fill"), (value: 1, title: "Outlines"), (value: 2, title: "Solid")],
                                selection: maskRenderStyle,
                                compact: true,
                                fill: true
                            ) { code in
                                maskRenderStyle = code
                                overlayControlToggled(bundle: bundle, refreshBase: true)
                            }
                        }
                        .padding(.leading, 12)
                    }
                }

                if !visibleROIs.isEmpty {
                    DarkroomSwitchToggle(
                        "Managed ROIs (\(visibleROIs.count))",
                        isOn: Binding(
                            get: { showManagedROIs },
                            set: { showManagedROIs = $0; overlayControlToggled(bundle: bundle) }
                        ),
                        compact: true,
                        fill: true
                    )
                    if showManagedROIs {
                        DarkroomSwitchToggle(
                            "ROI Labels",
                            isOn: Binding(
                                get: { showROILabels },
                                set: { showROILabels = $0; overlayControlToggled(bundle: bundle) }
                            ),
                            compact: true,
                            fill: true
                        )
                        .padding(.leading, 12)
                    }
                }

                if model.thresholdEnabled {
                    DarkroomSwitchToggle(
                        "Live Threshold Overlay",
                        isOn: Binding(
                            get: { showThreshold },
                            set: { showThreshold = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                        ),
                        compact: true,
                        fill: true
                    )
                }

                if model.ruler != nil {
                    DarkroomSwitchToggle(
                        "Ruler Line & Length",
                        isOn: Binding(
                            get: { showRuler },
                            set: { showRuler = $0; overlayControlToggled(bundle: bundle) }
                        ),
                        compact: true,
                        fill: true
                    )
                }

                if hasExportableSpots {
                    let visLayers = model.visibleSpotLayers.filter { !$0.dataset.spots.isEmpty }
                    let pText = model.hasCustomPerChannelSpotThresholds ? "per-ch prob" : String(format: "prob ≥ %.2f", model.spotProbThreshold)
                    let layerSuffix = visLayers.count > 1 ? "\(visLayers.count) layers · \(pText)" : pText
                    DarkroomSwitchToggle(
                        "Spotiflow Spots (\(layerSuffix))",
                        isOn: Binding(
                            get: { showSpotiflow },
                            set: { showSpotiflow = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                        ),
                        compact: true,
                        fill: true
                    )
                }

                if bundle.stitchOverlay != nil && (!isCropped(bundle: bundle) || layout == .figureInset) {
                    DarkroomSwitchToggle(
                        "Stitching Seams & QC",
                        isOn: Binding(
                            get: { showStitchSeams },
                            set: { showStitchSeams = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                        ),
                        compact: true,
                        fill: true
                    )
                }

                if !bundle.isLabelMask {
                    DarkroomSwitchToggle(
                        "HiLo Clipping Overlay",
                        isOn: Binding(
                            get: { showClipOverlay },
                            set: { showClipOverlay = $0; overlayControlToggled(bundle: bundle, refreshBase: true) }
                        ),
                        compact: true,
                        fill: true
                    )
                }
            }
        }
    }

    private func renameChannelsPopoverContent(bundle: ChannelBundle) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Publication Channel Names")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer(minLength: 8)
                if !customChannelNames.isEmpty {
                    Button("Reset All") {
                        customChannelNames = [:]
                        overlayControlToggled(bundle: bundle)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }
            Divider().overlay(Darkroom.hairline)
            VStack(spacing: 5) {
                ForEach(Array(bundle.channels.enumerated()), id: \.element.id) { idx, ch in
                    let rgb = ch.display.representativeRGB()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b)))
                            .frame(width: 8, height: 8)
                            .opacity(ch.display.isVisible ? 1.0 : 0.35)
                        Text(verbatim: "C\(idx + 1)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 22, alignment: .leading)
                        ExportChannelNameField(
                            placeholder: ch.label,
                            storedName: customChannelNames[idx] ?? ""
                        ) { val in
                            if val.isEmpty { customChannelNames.removeValue(forKey: idx) }
                            else { customChannelNames[idx] = val }
                            overlayControlToggled(bundle: bundle)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 280)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
    }

    private func cropCoordinatesSection(bundle: ChannelBundle) -> some View {
        let cropped = isCropped(bundle: bundle)
        let c = currentCropRect(for: bundle)
        let summaryText = cropped ? "\(c.x),\(c.y) · \(c.width)×\(c.height)" : "Full (\(bundle.width)×\(bundle.height))"

        return VStack(alignment: .leading, spacing: isCropCoordinatesExpanded ? 7 : 0) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        isCropCoordinatesExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isCropCoordinatesExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                            .frame(width: 10)
                        Text("Crop Coordinates (px)")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer(minLength: 4)
                        Text(verbatim: summaryText)
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(cropped ? WorkbenchPalette.emerald : Darkroom.tertiary)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if cropped {
                    Button("Reset") { applyScope(.full, bundle: bundle) }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Reset crop box to Full Image")
                }
            }

            if isCropCoordinatesExpanded {
                HStack(spacing: 6) {
                    numField("X", value: $cropX, range: 0...max(0, bundle.width - 1), bundle: bundle)
                    numField("Y", value: $cropY, range: 0...max(0, bundle.height - 1), bundle: bundle)
                }
                HStack(spacing: 6) {
                    numField("W", value: $cropW, range: 8...max(8, bundle.width), bundle: bundle)
                    numField("H", value: $cropH, range: 8...max(8, bundle.height), bundle: bundle)
                }
            }
        }
    }

    private func numField(_ label: String, value: Binding<Int>, range: ClosedRange<Int>, bundle: ChannelBundle) -> some View {
        ExportCropIntField(label: label, value: value, range: range) { newVal in
            value.wrappedValue = min(max(newVal, range.lowerBound), range.upperBound)
            clampCrop(bundle: bundle)
            if (label == "W" || label == "H"), let ratio = aspectPreset.ratio {
                let expectedH = Double(cropW) / ratio
                let expectedW = Double(cropH) * ratio
                if abs(Double(cropH) - expectedH) > 0.5 && abs(Double(cropW) - expectedW) > 0.5 {
                    aspectPreset = .free
                }
            }
            let nowFull = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
            scope = nowFull ? .full : .custom
            if !nowFull { isCropCoordinatesExpanded = true }
            if nowFull && layout == .figureInset { layout = .composite }
            scheduleOutputPreview()
        }
    }

    // MARK: - Data & Stats Bundle Mode Workspace

    private struct ParsedTSVPreview {
        let columns: [ScientificTableColumn]
        let rows: [ScientificTableRow]
        let headerNotes: [String]
        let footerNote: String?
        let totalRowCount: Int?
        let plainMessage: String?
    }

    private static func parseTSVPreview(_ raw: String) -> ParsedTSVPreview {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ParsedTSVPreview(columns: [], rows: [], headerNotes: [], footerNote: nil, totalRowCount: nil, plainMessage: nil)
        }
        let allLines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var headerNotes: [String] = []
        var footerNote: String? = nil
        var remainingRowsFromFooter: Int? = nil
        var dataLines: [String] = []

        for line in allLines {
            let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { continue }
            if t.hasPrefix("#") {
                headerNotes.append(String(t.dropFirst()).trimmingCharacters(in: .whitespaces))
            } else if t.hasPrefix("…") {
                footerNote = t
                if let openIdx = t.firstIndex(of: "(") {
                    let afterOpen = t[t.index(after: openIdx)...]
                    let digits = afterOpen.prefix { $0.isNumber }
                    if let parsedCount = Int(digits) {
                        remainingRowsFromFooter = parsedCount
                    }
                }
            } else {
                dataLines.append(line)
            }
        }

        guard let headerLine = dataLines.first, headerLine.contains("\t") else {
            return ParsedTSVPreview(
                columns: [],
                rows: [],
                headerNotes: headerNotes,
                footerNote: footerNote,
                totalRowCount: nil,
                plainMessage: dataLines.joined(separator: "\n")
            )
        }

        let headers = headerLine.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        let bodyRowsRaw: [[String]] = dataLines.dropFirst().map { line in
            line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        }

        // Auto-detect numeric columns across first 50 rows for exact numeric sorting & right-alignment
        var isNumericCol = [Bool](repeating: false, count: headers.count)
        for c in 0..<headers.count {
            var sawNonEmpty = false
            var allNumeric = true
            for row in bodyRowsRaw.prefix(50) {
                guard c < row.count else { continue }
                let val = row[c].trimmingCharacters(in: .whitespaces)
                if val.isEmpty || val == "—" { continue }
                sawNonEmpty = true
                if Double(val) == nil {
                    allNumeric = false
                    break
                }
            }
            isNumericCol[c] = sawNonEmpty && allNumeric
        }

        let columns: [ScientificTableColumn] = headers.enumerated().map { idx, title in
            let numeric = isNumericCol[idx]
            let estimatedW: CGFloat = min(180, max(64, CGFloat(title.count) * 7.2 + 24))
            let width: ScientificColumnWidth = (idx == 0 && !numeric)
                ? .flexible(min: max(92, estimatedW), ideal: max(116, estimatedW), max: 220)
                : .fixed(estimatedW)
            return ScientificTableColumn(
                id: "col_\(idx)",
                title: title,
                width: width,
                alignment: numeric ? .trailing : .leading,
                isSortable: true
            )
        }

        let rows: [ScientificTableRow] = bodyRowsRaw.enumerated().map { rIdx, fields in
            var cells: [String: ScientificCellContent] = [:]
            cells.reserveCapacity(headers.count)
            for c in 0..<headers.count {
                let rawVal = c < fields.count ? fields[c] : ""
                let numeric = isNumericCol[c]
                if rawVal.isEmpty {
                    cells["col_\(c)"] = .dash
                } else {
                    cells["col_\(c)"] = ScientificCellContent(
                        rawVal,
                        textColor: (c == 0 || numeric) ? Darkroom.text : Darkroom.secondary,
                        isMonospaced: numeric,
                        isBold: c == 0,
                        sortNumber: numeric ? Double(rawVal) : nil
                    )
                }
            }
            return ScientificTableRow(id: "r_\(rIdx)", cells: cells)
        }

        let totalRows = remainingRowsFromFooter.map { rows.count + $0 } ?? rows.count
        return ParsedTSVPreview(
            columns: columns,
            rows: rows,
            headerNotes: headerNotes,
            footerNote: footerNote,
            totalRowCount: totalRows,
            plainMessage: nil
        )
    }

    private func suggestedSingleDatasetCSVFilename(
        for kind: DataStatsDatasetKind,
        bundle: ChannelBundle
    ) -> String {
        let stem = FilenameSlugifier.slug(from: bundle.title, fallback: "fieldglass")
        switch kind {
        case .maskObjectStats:
            let allLayers = effectiveMaskLayersForUI(bundle: bundle)
            let chosenLayers: [SegmentationMaskLayer] = {
                if let sel = model.compartmentConfig.selectedMaskLayerIDs {
                    let kept = allLayers.filter { sel.contains($0.id) }
                    if !kept.isEmpty { return kept }
                }
                return allLayers
            }()
            if chosenLayers.count > 1 {
                return "\(stem)_mask_stats.csv"
            }
            let layerSlug = chosenLayers.first.map {
                FilenameSlugifier.slug(from: $0.name.lowercased(), fallback: "mask")
            } ?? "mask"
            return "\(stem)_mask_stats_\(layerSlug).csv"
        case .roiMeasurements:
            return includeTidyLongFormROI
                ? "\(stem)_roi_measurements_long.csv"
                : "\(stem)_roi_measurements.csv"
        case .compartmentAnalysis:
            let isSpotsOnly = model.compartmentConfig.rule == .outsidePrimary
                || (model.cachedCompartmentAnalysis?.cells.isEmpty == true)
            return isSpotsOnly
                ? "\(stem)_compartment_spots.csv"
                : "\(stem)_compartment_cells.csv"
        default:
            return "\(stem)_\(kind.defaultFilename)"
        }
    }

    private func copySingleDatasetTSV(kind: DataStatsDatasetKind) {
        guard model.bundle != nil else { return }
        let selection = buildDataSelection()
        isExporting = true
        errorBanner = nil
        Task { @MainActor in
            let precomputedMaskPx = await ExportDataBridge.resolveActiveMaskPositivePixelsAsync(for: model)
            guard let input = buildExportInputForStudio(precomputedMaskPositivePixels: precomputedMaskPx) else {
                isExporting = false
                return
            }
            let fullTSV = await Task.detached(priority: .userInitiated) {
                DataStatsExporter.formatDataset(
                    kind: kind,
                    input: input,
                    selection: selection,
                    delimiter: "\t"
                )
            }.value
            await MainActor.run {
                isExporting = false
                guard let tsv = fullTSV, !tsv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    model.flashStatus("No rows available to copy for \(kind.rawValue)")
                    return
                }
                let rowCount = max(0, tsv.split(separator: "\n", omittingEmptySubsequences: true).count - 1)
                let msg = "Copied \(kind.rawValue) (\(Fmt.grouped(rowCount)) rows, TSV)"
                statusBanner = msg
                ClipboardAndSaveHelper.copyText(tsv, status: msg, model: model)
            }
        }
    }

    private func exportSingleDatasetCSV(kind: DataStatsDatasetKind, bundle: ChannelBundle) {
        guard model.bundle != nil else { return }
        let selection = buildDataSelection()
        let filename = suggestedSingleDatasetCSVFilename(for: kind, bundle: bundle)
        isExporting = true
        errorBanner = nil
        Task { @MainActor in
            let precomputedMaskPx = await ExportDataBridge.resolveActiveMaskPositivePixelsAsync(for: model)
            guard let input = buildExportInputForStudio(precomputedMaskPositivePixels: precomputedMaskPx) else {
                isExporting = false
                return
            }
            let fullCSV = await Task.detached(priority: .userInitiated) { () -> (csv: String, rowCount: Int)? in
                guard let csv = DataStatsExporter.formatDataset(
                    kind: kind,
                    input: input,
                    selection: selection,
                    delimiter: ","
                ), !csv.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                let rowCount = max(0, csv.split(separator: "\n", omittingEmptySubsequences: true).count - 1)
                return (csv, rowCount)
            }.value
            await MainActor.run {
                isExporting = false
                guard let result = fullCSV else {
                    model.flashStatus("No rows available to export for \(kind.rawValue)")
                    return
                }
                ClipboardAndSaveHelper.presentTextSavePanel(
                    title: "Export \(kind.rawValue) (CSV)",
                    defaultFilename: filename,
                    allowedContentTypes: [.commaSeparatedText],
                    content: result.csv,
                    directoryURL: bundle.sourceDirectory,
                    successStatus: { url in
                        let msg = "Exported \(kind.rawValue) (\(Fmt.grouped(result.rowCount)) rows) to \(url.lastPathComponent)"
                        statusBanner = msg
                        return msg
                    },
                    model: model
                )
            }
        }
    }

    private var effectiveSpotRunsForUI: [SpotiflowRun] {
        model.visibleSpotLayers.isEmpty ? model.allSpotiflowRuns : model.visibleSpotLayers
    }

    private func effectiveMaskLayersForUI(bundle: ChannelBundle) -> [SegmentationMaskLayer] {
        if !model.maskLayers.isEmpty { return model.maskLayers }
        if let input = ExportDataBridge.buildInput(from: model) {
            return DataStatsExporter.effectiveMaskLayers(for: input)
        }
        return []
    }

    private func effectivePrimaryMaskID(from layers: [SegmentationMaskLayer]) -> UUID? {
        guard !layers.isEmpty else { return nil }
        let eligible: [SegmentationMaskLayer] = {
            if let sel = model.compartmentConfig.selectedMaskLayerIDs {
                let kept = layers.filter { sel.contains($0.id) }
                if !kept.isEmpty { return kept }
            }
            return layers
        }()
        if let pid = model.compartmentConfig.primaryMaskLayerID, eligible.contains(where: { $0.id == pid }) {
            return pid
        }
        return eligible.first?.id
    }

    private func effectiveSecondaryMaskID(from layers: [SegmentationMaskLayer], primaryID: UUID?) -> UUID? {
        guard let sid = model.compartmentConfig.secondaryMaskLayerID, sid != primaryID else { return nil }
        let eligible: [SegmentationMaskLayer] = {
            if let sel = model.compartmentConfig.selectedMaskLayerIDs {
                let kept = layers.filter { sel.contains($0.id) }
                if !kept.isEmpty { return kept }
            }
            return layers
        }()
        return eligible.contains(where: { $0.id == sid }) ? sid : nil
    }

    private func buildCompartmentConfig(effectiveMasks: [SegmentationMaskLayer]) -> CompartmentSelectionConfig? {
        guard !effectiveMasks.isEmpty else { return nil }
        let cfg = model.compartmentConfig
        let pID = effectivePrimaryMaskID(from: effectiveMasks)
        let sID = effectiveSecondaryMaskID(from: effectiveMasks, primaryID: pID)
        var effectiveRule = cfg.rule
        if effectiveRule.requiresSecondaryMask && sID == nil {
            effectiveRule = .insidePrimary
        }
        return CompartmentSelectionConfig(
            primaryMaskLayerID: pID,
            secondaryMaskLayerID: sID,
            rule: effectiveRule,
            rimWidthPx: cfg.clampedRimWidthPx,
            restrictToROIs: cfg.restrictToROIs,
            selectedROIIDs: cfg.selectedROIIDs,
            selectedSpotLayerIDs: cfg.selectedSpotLayerIDs,
            selectedMaskLayerIDs: cfg.selectedMaskLayerIDs
        )
    }

    private func reconcileDataSelections() {
        var cfg = model.compartmentConfig
        let original = cfg

        let spotIDs = Set(effectiveSpotRunsForUI.map(\.id))
        if let sel = cfg.selectedSpotLayerIDs {
            let kept = sel.intersection(spotIDs)
            cfg.selectedSpotLayerIDs = (kept.isEmpty || kept.count == spotIDs.count) ? nil : kept
        }

        let maskIDs = Set(model.maskLayers.map(\.id))
        if let sel = cfg.selectedMaskLayerIDs {
            let kept = sel.intersection(maskIDs)
            cfg.selectedMaskLayerIDs = (kept.isEmpty || kept.count == maskIDs.count) ? nil : kept
        }

        let visibleROIIDs = Set(model.effectiveExportROIs().filter(\.isVisible).map(\.id))
        if let sel = cfg.selectedROIIDs {
            let kept = sel.intersection(visibleROIIDs)
            cfg.selectedROIIDs = (kept.isEmpty || kept.count == visibleROIIDs.count) ? nil : kept
        }
        if visibleROIIDs.isEmpty {
            cfg.restrictToROIs = false
        }

        if let pid = cfg.primaryMaskLayerID, !maskIDs.contains(pid) {
            cfg.primaryMaskLayerID = nil
        }
        if let sid = cfg.secondaryMaskLayerID, !maskIDs.contains(sid) || sid == cfg.primaryMaskLayerID {
            cfg.secondaryMaskLayerID = nil
        }
        if cfg.secondaryMaskLayerID == nil && cfg.rule.requiresSecondaryMask {
            cfg.rule = .insidePrimary
        }

        if cfg != original {
            model.compartmentConfig = cfg
        }
    }

    private func computeAvailableSummaryChannels(bundle: ChannelBundle) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean).inserted else { return }
            out.append(clean)
        }
        for ch in bundle.channels { add(ch.label) }
        for roi in model.roiMeasurements {
            for ch in roi.channels { add(ch.channelLabel) }
        }
        if let maskStats = model.lastMaskStats {
            for lbl in maskStats.channelLabels { add(lbl) }
        }
        for run in model.allSpotiflowRuns {
            for ch in run.dataset.channels { add(ch.label) }
        }
        if let comp = model.cachedCompartmentAnalysis {
            for lbl in comp.channelLabels { add(lbl) }
        }
        if let coloc = model.lastColocalization {
            add(coloc.channelALabel)
            add(coloc.channelBLabel)
        }
        return out
    }

    private func dataBundleWorkspace(bundle: ChannelBundle) -> some View {
        let effectiveMasks = effectiveMaskLayersForUI(bundle: bundle)
        let effectiveSpotRuns = effectiveSpotRunsForUI
        let hiddenSpotLayerCount = model.visibleSpotLayers.isEmpty
            ? 0
            : max(0, model.allSpotiflowRuns.count - model.visibleSpotLayers.count)
        let visibleROIs = model.effectiveExportROIs().filter(\.isVisible)
        let hiddenROICount = max(0, model.managedROIs.count - model.managedROIs.filter(\.isVisible).count)
        let checklistItems = cachedAvailability.filter { $0.kind != .manifest }
        let checkedTabularCount = checklistItems.filter { $0.isAvailable && $0.kind.isTabular && selectedDataKinds.contains($0.kind) }.count
        let checkedExportCount = checklistItems.filter { $0.isAvailable && selectedDataKinds.contains($0.kind) }.count + (includeManifestJSON ? 1 : 0)
        let hasAnyTabularDataset = checklistItems.isEmpty
            ? (availableTabularDatasetCount > 0)
            : checklistItems.contains { $0.isAvailable && $0.kind.isTabular }
        let hasAnyOtherTabularDataset = checklistItems.contains {
            $0.isAvailable && $0.kind.isTabular && $0.kind != .customSummary
        }
        let useTabularPreview = previewDataKind.isTabular || previewDataKind == .roiSetZip || previewDataKind == .maskTIFFs
        let showingLiveSummary = showExportSummaryTable || previewDataKind == .customSummary
        let showSummaryModeToggle = !(previewDataKind == .customSummary && !hasAnyOtherTabularDataset)
        let availableSummaryChannels = computeAvailableSummaryChannels(bundle: bundle)
        let summaryToggleBinding = Binding<Bool>(
            get: { showExportSummaryTable || previewDataKind == .customSummary },
            set: { wantSummary in
                if wantSummary {
                    if previewDataKind != .customSummary && previewDataKind.isTabular {
                        lastDetailPreviewKind = previewDataKind
                    }
                    showExportSummaryTable = true
                } else {
                    showExportSummaryTable = false
                    if previewDataKind == .customSummary {
                        let restored: DataStatsDatasetKind? = {
                            if let prev = lastDetailPreviewKind,
                               prev != .customSummary,
                               prev.isTabular,
                               checklistItems.contains(where: { $0.kind == prev && $0.isAvailable }) {
                                return prev
                            }
                            return checklistItems.first(where: { $0.isAvailable && $0.kind.isTabular && $0.kind != .customSummary })?.kind
                        }()
                        if let target = restored {
                            lastDetailPreviewKind = target
                            dataPreviewText = ""
                            isBuildingDataPreview = true
                            previewDataKind = target
                        }
                    } else if dataPreviewText.isEmpty {
                        isBuildingDataPreview = true
                        refreshDataPreview()
                    }
                }
            }
        )

        return HStack(spacing: 0) {
            // Left Pane: Preview Bar + Pinned Active Filter Tokens + Custom Summary Bar + Sortable ScientificDataTable / JSON Preview
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Image(systemName: showingLiveSummary ? "function" : (previewDataKind.isTabular ? "tablecells" : "doc.text"))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                    if showingLiveSummary, let customSummary = cachedCustomSummary {
                        Text("Custom Summary")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .fixedSize()
                        Text(verbatim: "· custom_summary.csv")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if !customSummary.notes.isEmpty {
                            Button {
                                showSummaryNotesPopover.toggle()
                            } label: {
                                HStack(spacing: 3.5) {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 10, weight: .semibold))
                                    Text("+\(customSummary.notes.count) note\(customSummary.notes.count == 1 ? "" : "s")")
                                        .font(.system(size: 10, weight: .semibold))
                                }
                                .foregroundStyle(Darkroom.secondary)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.07), in: Capsule())
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .help("View all \(customSummary.notes.count) summary notes")
                            .popover(isPresented: $showSummaryNotesPopover, arrowEdge: .bottom) {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text("Summary Notes (\(customSummary.notes.count))")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Darkroom.secondary)
                                    Divider().overlay(Darkroom.hairline)
                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 6) {
                                            ForEach(Array(customSummary.notes.enumerated()), id: \.offset) { idx, note in
                                                HStack(alignment: .top, spacing: 6) {
                                                    Text("\(idx + 1).")
                                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                                        .foregroundStyle(Darkroom.tertiary)
                                                        .frame(width: 18, alignment: .trailing)
                                                    Text(verbatim: note)
                                                        .font(.system(size: 11))
                                                        .foregroundStyle(Darkroom.text)
                                                        .fixedSize(horizontal: false, vertical: true)
                                                }
                                            }
                                        }
                                    }
                                    .frame(maxHeight: 240)
                                }
                                .padding(12)
                                .frame(width: 360)
                                .background(Darkroom.sidebar)
                                .preferredColorScheme(.dark)
                            }
                        }
                    } else {
                        Text(verbatim: previewDataKind.rawValue)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                        Text(verbatim: "· \(previewDataKind.defaultFilename)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)

                    if !showingLiveSummary && previewDataKind != .customSummary && previewDataKind.isTabular {
                        let previewAvailable = cachedAvailability.first(where: { $0.kind == previewDataKind })?.isAvailable ?? false
                        Button {
                            copySingleDatasetTSV(kind: previewDataKind)
                        } label: {
                            Label("Copy Table", systemImage: "doc.on.clipboard")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .disabled(!previewAvailable || isExporting || isBuildingDataPreview)
                        .help("Copy the full \(previewDataKind.rawValue) table as TSV")

                        Button {
                            exportSingleDatasetCSV(kind: previewDataKind, bundle: bundle)
                        } label: {
                            Label("Export CSV…", systemImage: "tablecells")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                        .disabled(!previewAvailable || isExporting || isBuildingDataPreview)
                        .help("Export the full \(previewDataKind.rawValue) table as CSV")
                    }
                    Button {
                        refreshDataPreview()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .help("Refresh table preview")
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(Darkroom.sidebar)

                activeFilterTokensBar(
                    maskLayers: effectiveMasks,
                    spotRuns: effectiveSpotRuns,
                    visibleROIs: visibleROIs
                )

                if model.isDepthColorProjectionActive {
                    Divider().overlay(Darkroom.hairline)
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.amber)
                        Text("Depth-Color Z-projection is visual-only — switch to Max Intensity (MIP) for quantitative fluorescence exports.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button("Max Intensity (MIP)") {
                            model.setZProjectionMode(.max)
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                        .fixedSize()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Darkroom.amber.opacity(0.11))
                }

                // Custom Summarization bar (directly drives `custom_summary.csv` & `custom_summary.md`)
                if let customSummary = cachedCustomSummary {
                    Divider().overlay(Darkroom.hairline)
                    ScientificSummaryBar(
                        summary: customSummary,
                        config: Binding(
                            get: { model.sharedSummaryConfig },
                            set: { model.sharedSummaryConfig = $0 }
                        ),
                        availableGroupings: [.byChannel, .overall, .byROI, .byFlagStatus, .byMaskLayer, .byLayerAndChannel],
                        availableChannels: availableSummaryChannels,
                        effectiveGrouping: customSummary.effectiveGrouping,
                        showCategoryToggles: true,
                        showModeToggle: showSummaryModeToggle,
                        showSummaryTable: summaryToggleBinding,
                        summarySortSpec: customSummarySortSpec,
                        hideDuplicateTSVCSV: true,
                        exportButtonPrefix: "Summary ",
                        suggestedCSVFilename: "\(FilenameSlugifier.slug(from: bundle.title, fallback: "fieldglass"))_custom_summary.csv",
                        exportDirectoryURL: bundle.sourceDirectory,
                        onFeedback: { msg in
                            statusBanner = msg
                            model.flashStatus(msg)
                        }
                    )
                }

                Divider().overlay(Darkroom.hairline)

                if !showingLiveSummary && previewDataKind == .colocalization && canConfigureExportColocalization {
                    colocalizationConfigStrip(bundle: bundle)
                    Divider().overlay(Darkroom.hairline)
                } else if !showingLiveSummary && previewDataKind == .spotOverlapClusters {
                    spotOverlapConfigStrip(bundle: bundle)
                    Divider().overlay(Darkroom.hairline)
                }

                if !hasAnyTabularDataset && !isBuildingDataPreview && !(previewDataKind == .colocalization && canConfigureExportColocalization) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "tray")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(Darkroom.amber)
                            Text("No tabular data yet")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Darkroom.text)
                        }
                        Text("Add ROIs, segment masks, detect spots, or run Threshold / Colocalization.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Darkroom.secondary)
                        HStack(spacing: 6) {
                            Button("ROI Manager…") { model.openROIManager() }
                                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                            Button("Masks Manager…") { model.openMaskManager() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            Button("Spots & RS-FISH…") { model.openSpotManager() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                            Button("Analysis Studio…") { model.openAnalysisStudio() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Darkroom.card.opacity(0.72))
                    Divider().overlay(Darkroom.hairline)
                }

                ZStack {
                    Darkroom.canvas
                    if showingLiveSummary {
                        if let customSummary = cachedCustomSummary {
                            ExportCustomSummaryTableView(result: customSummary, sortSpec: $customSummarySortSpec)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if isBuildingDataPreview {
                            VStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Generating preview…")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Darkroom.secondary)
                            }
                        } else {
                            ScientificDataTable(
                                columns: [],
                                rows: [],
                                sortSpec: $dataPreviewSortSpec,
                                emptyTitle: "Select a dataset on the right to preview",
                                emptySubtitle: nil
                            )
                        }
                    } else if isBuildingDataPreview && dataPreviewText.isEmpty {
                        VStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Generating preview…")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.secondary)
                        }
                    } else if useTabularPreview {
                        let parsed = Self.parseTSVPreview(dataPreviewText)
                        VStack(spacing: 0) {
                            if !parsed.headerNotes.isEmpty {
                                HStack(spacing: 6) {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Darkroom.secondary)
                                    Text(verbatim: parsed.headerNotes.joined(separator: " · "))
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Darkroom.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(Darkroom.card.opacity(0.65))
                                Divider().overlay(Darkroom.hairline)
                            }

                            ScientificDataTable(
                                columns: parsed.columns,
                                rows: parsed.rows,
                                sortSpec: $dataPreviewSortSpec,
                                emptyTitle: parsed.plainMessage ?? "Select a dataset on the right to preview",
                                emptySubtitle: parsed.columns.isEmpty ? nil : "0 rows match the active selection."
                            )

                            if previewDataKind != .customSummary,
                               let totalRows = parsed.totalRowCount,
                               totalRows > 180 {
                                Divider().overlay(Darkroom.hairline)
                                HStack(spacing: 6) {
                                    Image(systemName: "line.3.horizontal.decrease.circle")
                                        .font(.system(size: 10))
                                        .foregroundStyle(Darkroom.amber)
                                    Text(verbatim: "Preview shows first 180 of \(Fmt.grouped(totalRows)) rows — sorting applies to preview; export writes all \(Fmt.grouped(totalRows)) rows.")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(Darkroom.secondary)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(Darkroom.sidebar.opacity(0.65))
                            } else if let footerNote = parsed.footerNote {
                                Divider().overlay(Darkroom.hairline)
                                HStack(spacing: 6) {
                                    Text(verbatim: footerNote)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 12).padding(.vertical, 5)
                                .background(Darkroom.sidebar.opacity(0.65))
                            }
                        }
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(verbatim: dataPreviewText.isEmpty ? "Select a dataset on the right to preview." : dataPreviewText)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(Darkroom.text.opacity(0.92))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .padding(12)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)

            Rectangle().fill(Darkroom.hairline).frame(width: 1)

            // Right Pane: Quantitative Datasets (TOP) -> Bundle Options -> Collapsible Spatial Compartment Setup -> Layer & ROI Selection -> Sticky Footer
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        let tabularItems = checklistItems.filter { $0.kind.isTabular }
                        let companionItems = checklistItems.filter { !$0.kind.isTabular }
                        let availableKinds = Set(checklistItems.filter(\.isAvailable).map(\.kind))
                        let selectedAvailable = selectedDataKinds.intersection(availableKinds)
                        let allAvailableSelected = !availableKinds.isEmpty && selectedAvailable == availableKinds
                        let availableTabularCount = tabularItems.filter(\.isAvailable).count
                        HStack(spacing: 6) {
                            Text(verbatim: availableTabularCount > 0 ? "Quantitative Datasets (\(availableTabularCount))" : "Quantitative Datasets")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                            Spacer()
                            if allAvailableSelected {
                                Button("Clear") {
                                    selectedDataKinds.subtract(availableKinds)
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .help("Deselect all available datasets and companion files")
                            } else {
                                if selectedAvailable.count >= 2 {
                                    Button("Clear") {
                                        selectedDataKinds.subtract(availableKinds)
                                    }
                                    .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                                    .help("Deselect all available datasets and companion files")
                                }
                                Button("Select All") {
                                    selectedDataKinds = availableKinds
                                }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                                .disabled(availableKinds.isEmpty)
                            }
                        }

                        VStack(spacing: 0) {
                            ForEach(Array(tabularItems.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 {
                                    Rectangle()
                                        .fill(Darkroom.hairline)
                                        .frame(height: 1)
                                        .padding(.leading, 34)
                                }
                                dataChecklistRow(item)
                            }
                        }
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                                .fill(Darkroom.card)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))

                        if !companionItems.isEmpty {
                            let availableCompanionCount = companionItems.filter(\.isAvailable).count
                            HStack(spacing: 6) {
                                Text(verbatim: availableCompanionCount > 0 ? "Companion Files (\(availableCompanionCount))" : "Companion Files")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Darkroom.secondary)
                                Spacer()
                            }

                            VStack(spacing: 0) {
                                ForEach(Array(companionItems.enumerated()), id: \.element.id) { idx, item in
                                    if idx > 0 {
                                        Rectangle()
                                            .fill(Darkroom.hairline)
                                            .frame(height: 1)
                                            .padding(.leading, 34)
                                    }
                                    dataChecklistRow(item)
                                }
                            }
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                                    .fill(Darkroom.card)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("Bundle Options")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Darkroom.secondary)
                            DarkroomSwitchToggle(
                                "Tidy Long-Form ROI CSV (R / ggplot2 / seaborn)",
                                isOn: $includeTidyLongFormROI,
                                compact: true,
                                fill: true
                            )
                            DarkroomSwitchToggle(
                                "Include metadata JSON",
                                isOn: $includeManifestJSON,
                                compact: true,
                                fill: true
                            )
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))

                        if !effectiveMasks.isEmpty {
                            spatialCompartmentCard(
                                maskLayers: effectiveMasks,
                                hasVisibleROIs: !visibleROIs.isEmpty
                            )
                        }

                        if !effectiveSpotRuns.isEmpty || !effectiveMasks.isEmpty || !visibleROIs.isEmpty {
                            selectionBuilderCard(
                                spotRuns: effectiveSpotRuns,
                                hiddenSpotLayerCount: hiddenSpotLayerCount,
                                maskLayers: effectiveMasks,
                                visibleROIs: visibleROIs,
                                hiddenROICount: hiddenROICount
                            )
                        }
                    }
                    .padding(12)
                    .padding(.bottom, 24)
                }
                .scrollIndicators(.automatic)
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: 12)
                    }
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                measurementsFooter(
                    bundle: bundle,
                    checkedTabularCount: checkedTabularCount,
                    checkedExportCount: checkedExportCount
                )
            }
            .frame(width: 392)
        }
    }

    private struct ActiveExportFilterToken: Identifiable {
        let id: String
        let label: String
        let accent: Color
        let onClear: () -> Void
    }

    private func compartmentRuleTokenName(_ rule: CompartmentRule, rimWidth: Int) -> String {
        switch rule {
        case .all: return "All"
        case .insidePrimary: return "Inside A"
        case .outsidePrimary: return "Outside A"
        case .cytoplasm: return "Cytoplasm"
        case .both: return "Overlap (A ∩ B)"
        case .primaryRim: return "Rim (\(rimWidth) px)"
        case .primaryInterior: return "Interior (\(rimWidth) px)"
        }
    }

    @ViewBuilder
    private func activeFilterTokensBar(
        maskLayers: [SegmentationMaskLayer],
        spotRuns: [SpotiflowRun],
        visibleROIs: [ImageJROI]
    ) -> some View {
        let cfg = model.compartmentConfig
        let tokens: [ActiveExportFilterToken] = {
            var list: [ActiveExportFilterToken] = []
            if let maskSel = cfg.selectedMaskLayerIDs {
                let kept = maskLayers.filter { maskSel.contains($0.id) }
                let label = kept.count == 1
                    ? "Mask: \(kept[0].name)"
                    : "\(kept.count)/\(maskLayers.count) Mask Layers"
                list.append(ActiveExportFilterToken(id: "mask", label: label, accent: WorkbenchPalette.emerald) {
                    model.compartmentConfig.selectedMaskLayerIDs = nil
                })
            }
            if let spotSel = cfg.selectedSpotLayerIDs {
                let kept = spotRuns.filter { spotSel.contains($0.id) }
                let label = kept.count == 1
                    ? "Spots: \(model.spotLayerDisplayName(kept[0]))"
                    : "\(kept.count)/\(spotRuns.count) Spot Layers"
                list.append(ActiveExportFilterToken(id: "spots", label: label, accent: WorkbenchPalette.emerald) {
                    model.compartmentConfig.selectedSpotLayerIDs = nil
                })
            }
            if let roiSel = cfg.selectedROIIDs {
                let kept = visibleROIs.filter { roiSel.contains($0.id) }
                let label = kept.count == 1
                    ? kept[0].name
                    : "\(kept.count)/\(visibleROIs.count) ROIs"
                list.append(ActiveExportFilterToken(id: "roi", label: label, accent: Darkroom.amber) {
                    model.compartmentConfig.selectedROIIDs = nil
                })
            }
            if cfg.rule != .all && !maskLayers.isEmpty {
                let ruleLabel = compartmentRuleTokenName(cfg.rule, rimWidth: cfg.clampedRimWidthPx)
                list.append(ActiveExportFilterToken(id: "rule", label: "Rule: \(ruleLabel)", accent: Darkroom.amber) {
                    model.compartmentConfig.rule = .all
                })
            }
            if cfg.restrictToROIs && !visibleROIs.isEmpty {
                list.append(ActiveExportFilterToken(id: "roiRestrict", label: "Compartments: ROIs Only", accent: Darkroom.amber) {
                    model.compartmentConfig.restrictToROIs = false
                })
            }
            return list
        }()

        if !tokens.isEmpty {
            Divider().overlay(Darkroom.hairline)
            HStack(spacing: 6) {
                Image(systemName: "line.3.horizontal.decrease.circle")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.amber)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(tokens) { token in
                            Button {
                                token.onClear()
                            } label: {
                                HStack(spacing: 4) {
                                    Text(verbatim: token.label)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Darkroom.text)
                                        .lineLimit(1)
                                    Image(systemName: "xmark")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(Darkroom.secondary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(token.accent.opacity(0.16)))
                                .overlay(Capsule().strokeBorder(token.accent.opacity(0.42), lineWidth: 0.75))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Clear filter: \(token.label)")
                        }
                    }
                }
                if tokens.count >= 2 {
                    Button("Clear All") {
                        model.compartmentConfig.selectedMaskLayerIDs = nil
                        model.compartmentConfig.selectedSpotLayerIDs = nil
                        model.compartmentConfig.selectedROIIDs = nil
                        model.compartmentConfig.rule = .all
                        model.compartmentConfig.restrictToROIs = false
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Darkroom.card.opacity(0.72))
        }
    }

    private func measurementsFooter(
        bundle: ChannelBundle,
        checkedTabularCount: Int,
        checkedExportCount: Int
    ) -> some View {
        let bundleSlug = Self.bundleStemSlug(from: bundle.title, maxLength: 48)
        let plannedCount = cachedPlannedFiles.count
        let isResolvingPlanned = (isBuildingDataPreview || isResolvingPlannedFiles || !hasResolvedPlannedFiles) && plannedCount == 0

        return VStack(alignment: .leading, spacing: 8) {
            Button {
                updatePlannedBundleFiles()
                showPlannedFilesPopover.toggle()
            } label: {
                HStack(spacing: 5) {
                    if isResolvingPlanned {
                        Text("Preparing file list…")
                            .lineLimit(1)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                    } else {
                        HStack(spacing: 0) {
                            Text(verbatim: "→ \(bundleSlug)")
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(verbatim: "_data_bundle/")
                                .lineLimit(1)
                                .fixedSize()
                            Text(verbatim: " · \(plannedCount) file\(plannedCount == 1 ? "" : "s")")
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(plannedCount > 0 ? Darkroom.secondary : Darkroom.amber)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.white.opacity(0.04)))
                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairline))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Preview the exact files that will be exported into \(bundleSlug)_data_bundle/")
            .popover(isPresented: $showPlannedFilesPopover, arrowEdge: .top) {
                plannedFilesPopoverContent(bundleSlug: bundleSlug)
            }

            HStack(spacing: 8) {
                Button {
                    copyCombinedTSV()
                } label: {
                    Label("Copy Checked", systemImage: "doc.on.clipboard")
                        .lineLimit(1)
                }
                .buttonStyle(DarkroomButtonStyle(compact: false, fill: false))
                .fixedSize(horizontal: true, vertical: false)
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(checkedTabularCount == 0 || isExporting)
                .help(checkedTabularCount == 0
                      ? "Select at least 1 tabular dataset (ROIs, Mask Stats, Spots, Compartments, Coloc, Particles) to copy TSV"
                      : "Copy all checked tabular datasets as combined TSV for Excel / Prism / R (⇧⌘C)")

                Button {
                    showMeasurementsExportPopover.toggle()
                } label: {
                    if isExportingLabReport {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Exporting…")
                        }
                    } else {
                        HStack(spacing: 5) {
                            Image(systemName: "square.and.arrow.up")
                            Text("Export…")
                            Image(systemName: "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .lineLimit(1)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true, fill: true))
                .disabled(isExporting || isExportingLabReport)
                .help("Export checked data bundle folder or self-contained HTML5 Lab Report")
                .popover(isPresented: $showMeasurementsExportPopover, arrowEdge: .top) {
                    measurementsExportPopoverContent(
                        bundle: bundle,
                        bundleSlug: bundleSlug,
                        plannedCount: plannedCount,
                        checkedExportCount: checkedExportCount
                    )
                }
            }
        }
        .padding(12)
        .background(Darkroom.card.opacity(0.6))
    }

    private func measurementsExportPopoverContent(
        bundle: ChannelBundle,
        bundleSlug: String,
        plannedCount: Int,
        checkedExportCount: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                showMeasurementsExportPopover = false
                exportDataBundleFolder()
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(checkedExportCount > 0 ? Darkroom.text : Darkroom.tertiary)
                        .frame(width: 16, alignment: .center)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Export Data Bundle…")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(checkedExportCount > 0 ? Darkroom.text : Darkroom.tertiary)
                        HStack(spacing: 0) {
                            Text(verbatim: bundleSlug)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text(verbatim: "_data_bundle/ · \(plannedCount) file\(plannedCount == 1 ? "" : "s")")
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(checkedExportCount == 0 || isExporting || isExportingLabReport)

            Divider().overlay(Darkroom.hairline)

            Button {
                showMeasurementsExportPopover = false
                exportLabNotebookHTMLReport(bundle: bundle)
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .frame(width: 16, alignment: .center)
                        .padding(.top, 1)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Lab Report (.html)…")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Text("Offline HTML5 report with annotated figure & tables")
                            .font(.system(size: 10))
                            .foregroundStyle(Darkroom.tertiary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isExporting || isExportingLabReport)
        }
        .padding(8)
        .frame(width: 280)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func plannedFilesPopoverContent(bundleSlug: String) -> some View {
        let isResolvingPlanned = (isBuildingDataPreview || isResolvingPlannedFiles || !hasResolvedPlannedFiles) && cachedPlannedFiles.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                HStack(spacing: 0) {
                    Text(verbatim: bundleSlug)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(verbatim: "_data_bundle/")
                        .lineLimit(1)
                        .fixedSize()
                }
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                Spacer(minLength: 8)
                Text(verbatim: isResolvingPlanned ? "Preparing…" : "\(cachedPlannedFiles.count) file\(cachedPlannedFiles.count == 1 ? "" : "s")")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(isResolvingPlanned ? Darkroom.secondary : WorkbenchPalette.emerald)
            }
            Divider().overlay(Darkroom.hairline)
            if isResolvingPlanned {
                Text("Preparing file list…")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.secondary)
            } else if cachedPlannedFiles.isEmpty {
                Text("Select at least one dataset to preview exported files.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(cachedPlannedFiles, id: \.self) { file in
                            let icon: String = {
                                if file.hasSuffix(".json") { return "curlybraces" }
                                if file.hasSuffix(".zip") { return "archivebox" }
                                if file.hasSuffix(".tif") || file.hasSuffix(".tiff") { return "square.stack.3d.up" }
                                if file.hasSuffix(".md") { return "doc.richtext" }
                                return "tablecells"
                            }()
                            HStack(spacing: 6) {
                                Image(systemName: icon)
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.tertiary)
                                    .frame(width: 14)
                                Text(verbatim: file)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(12)
        .frame(width: 310)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
    }

    private func selectionBuilderCard(
        spotRuns: [SpotiflowRun],
        hiddenSpotLayerCount: Int,
        maskLayers: [SegmentationMaskLayer],
        visibleROIs: [ImageJROI],
        hiddenROICount: Int
    ) -> some View {
        let selectedSpotIDs = model.compartmentConfig.selectedSpotLayerIDs
        let selectedMaskIDs = model.compartmentConfig.selectedMaskLayerIDs
        let selectedROIIDs = model.compartmentConfig.selectedROIIDs
        let hasAnyFilter = selectedSpotIDs != nil
            || selectedMaskIDs != nil
            || selectedROIIDs != nil

        return VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Layer & ROI Selection")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                Spacer()
                if hasAnyFilter {
                    Button("Reset All") {
                        model.compartmentConfig.selectedSpotLayerIDs = nil
                        model.compartmentConfig.selectedMaskLayerIDs = nil
                        model.compartmentConfig.selectedROIIDs = nil
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
            }

            // Spot Layers multi-select chips
            if !spotRuns.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text("Spot Layers")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        if hiddenSpotLayerCount > 0 {
                            Text(verbatim: "(\(hiddenSpotLayerCount) hidden excluded)")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        Spacer()
                        Button {
                            model.compartmentConfig.selectedSpotLayerIDs = nil
                        } label: {
                            Text("All")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(selectedSpotIDs == nil ? Darkroom.tertiary : Darkroom.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedSpotIDs == nil)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(spotRuns) { run in
                            let on = selectedSpotIDs?.contains(run.id) ?? true
                            let argb = model.spotLayerColorARGB(run)
                            let col = Color(
                                red: Double((argb >> 16) & 0xFF) / 255.0,
                                green: Double((argb >> 8) & 0xFF) / 255.0,
                                blue: Double(argb & 0xFF) / 255.0
                            )
                            Button {
                                var next = selectedSpotIDs ?? Set(spotRuns.map(\.id))
                                if next.contains(run.id) {
                                    if next.count > 1 { next.remove(run.id) }
                                } else {
                                    next.insert(run.id)
                                }
                                model.compartmentConfig.selectedSpotLayerIDs = (next.count == spotRuns.count) ? nil : next
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(col).frame(width: 6, height: 6).opacity(on ? 1 : 0.3)
                                    Text(verbatim: model.spotLayerDisplayName(run))
                                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 2)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(on ? Color.white.opacity(0.10) : Color.black.opacity(0.20)))
                                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(on ? col.opacity(0.45) : Darkroom.hairline))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Mask Layers multi-select chips
            if !maskLayers.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Mask Layers")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Spacer()
                        Button {
                            model.compartmentConfig.selectedMaskLayerIDs = nil
                        } label: {
                            Text("All")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(selectedMaskIDs == nil ? Darkroom.tertiary : Darkroom.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedMaskIDs == nil)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 112), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(maskLayers) { layer in
                            let on = selectedMaskIDs?.contains(layer.id) ?? true
                            let col = Color(
                                red: Double((layer.colorARGB >> 16) & 0xFF) / 255.0,
                                green: Double((layer.colorARGB >> 8) & 0xFF) / 255.0,
                                blue: Double(layer.colorARGB & 0xFF) / 255.0
                            )
                            Button {
                                var next = selectedMaskIDs ?? Set(maskLayers.map(\.id))
                                if next.contains(layer.id) {
                                    if next.count > 1 { next.remove(layer.id) }
                                } else {
                                    next.insert(layer.id)
                                }
                                model.compartmentConfig.selectedMaskLayerIDs = (next.count == maskLayers.count) ? nil : next
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(col).frame(width: 6, height: 6).opacity(on ? 1 : 0.3)
                                    Text(verbatim: layer.name)
                                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 2)
                                    Text(verbatim: "\(layer.activeObjectCount)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(on ? Color.white.opacity(0.10) : Color.black.opacity(0.20)))
                                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(on ? col.opacity(0.45) : Darkroom.hairline))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // ROIs multi-select chips
            if !visibleROIs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text("ROIs")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        if hiddenROICount > 0 {
                            Text(verbatim: "(\(hiddenROICount) hidden excluded)")
                                .font(.system(size: 10))
                                .foregroundStyle(Darkroom.tertiary)
                        }
                        Spacer()
                        Button {
                            model.compartmentConfig.selectedROIIDs = nil
                        } label: {
                            Text("All")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(selectedROIIDs == nil ? Darkroom.tertiary : Darkroom.secondary)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(selectedROIIDs == nil)
                    }
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 5)], alignment: .leading, spacing: 5) {
                        ForEach(visibleROIs) { roi in
                            let on = selectedROIIDs?.contains(roi.id) ?? true
                            let col = Color(
                                red: Double((roi.strokeColorARGB >> 16) & 0xFF) / 255.0,
                                green: Double((roi.strokeColorARGB >> 8) & 0xFF) / 255.0,
                                blue: Double(roi.strokeColorARGB & 0xFF) / 255.0
                            )
                            Button {
                                var next = selectedROIIDs ?? Set(visibleROIs.map(\.id))
                                if next.contains(roi.id) {
                                    if next.count > 1 { next.remove(roi.id) }
                                } else {
                                    next.insert(roi.id)
                                }
                                model.compartmentConfig.selectedROIIDs = (next.count == visibleROIs.count) ? nil : next
                            } label: {
                                HStack(spacing: 4) {
                                    Circle().fill(col).frame(width: 6, height: 6).opacity(on ? 1 : 0.3)
                                    Text(verbatim: roi.name)
                                        .font(.system(size: 10.5, weight: on ? .semibold : .regular))
                                        .foregroundStyle(on ? Darkroom.text : Darkroom.tertiary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 2)
                                }
                                .padding(.horizontal, 6).padding(.vertical, 3.5)
                                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(on ? Color.white.opacity(0.10) : Color.black.opacity(0.20)))
                                .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(on ? col.opacity(0.45) : Darkroom.hairline))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func compartmentRuleButton(_ rule: CompartmentRule, hasDistinctMaskB: Bool) -> some View {
        let blocked = rule.requiresSecondaryMask && !hasDistinctMaskB
        let active = (model.compartmentConfig.rule == rule) && !blocked
        return Button {
            guard !blocked else { return }
            model.compartmentConfig.rule = rule
        } label: {
            Text(verbatim: rule.shortLabel)
                .font(.system(size: 10.5, weight: active ? .semibold : .regular))
                .lineLimit(1)
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: active, fill: true))
        .disabled(blocked)
        .help(blocked ? "Select a distinct Mask B to enable \(rule.rawValue)" : rule.rawValue)
    }

    private func spatialCompartmentCard(
        maskLayers: [SegmentationMaskLayer],
        hasVisibleROIs: Bool
    ) -> some View {
        let eligibleMasks: [SegmentationMaskLayer] = {
            if let sel = model.compartmentConfig.selectedMaskLayerIDs {
                let kept = maskLayers.filter { sel.contains($0.id) }
                if !kept.isEmpty { return kept }
            }
            return maskLayers
        }()
        let resolvedPrimaryID = effectivePrimaryMaskID(from: eligibleMasks)
        let resolvedSecondaryID = effectiveSecondaryMaskID(from: eligibleMasks, primaryID: resolvedPrimaryID)
        let secondaryChoices = eligibleMasks.filter { $0.id != resolvedPrimaryID }
        let hasDistinctMaskB = (resolvedSecondaryID != nil)
        let allRules: [CompartmentRule] = [.all, .insidePrimary, .outsidePrimary, .cytoplasm, .both, .primaryRim, .primaryInterior]
        let isExpanded = isCompartmentSetupExpanded
        let activeRuleLabel = model.compartmentConfig.rule.shortLabel

        return VStack(alignment: .leading, spacing: isExpanded ? 8 : 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.14)) {
                    isCompartmentSetupExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                        .frame(width: 10)
                    Image(systemName: "circle.lefthalf.filled.righthalf.striped.horizontal")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                    Text("Spatial Compartment Setup")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if model.isComputingCompartmentAnalysis {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(verbatim: activeRuleLabel)
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(model.compartmentConfig.rule == .all ? Darkroom.secondary : Darkroom.text)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(model.compartmentConfig.rule == .all ? 0.06 : 0.13)))
                        if let comp = model.cachedCompartmentAnalysis {
                            Text(verbatim: "\(Fmt.grouped(comp.matchingSpots.count)) spots")
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Darkroom.secondary)
                                .fixedSize()
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Collapse spatial compartment settings" : "Expand to configure Mask A, Mask B, and compartment filter rules")

            if isExpanded {
                // Primary Mask A picker
                let primaryMaskOptions: [(value: UUID?, title: String)] =
                    eligibleMasks.map { (value: Optional($0.id), title: "\($0.name) (\($0.activeObjectCount))") }
                let secondaryMaskOptions: [(value: UUID?, title: String)] = {
                    var list: [(value: UUID?, title: String)] = [(value: nil, title: "None")]
                    for layer in secondaryChoices {
                        list.append((value: layer.id, title: "\(layer.name) (\(layer.activeObjectCount))"))
                    }
                    return list
                }()

                HStack(spacing: 6) {
                    Text("Mask A")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 48, alignment: .leading)
                    DarkroomPopUp(
                        options: primaryMaskOptions,
                        selection: resolvedPrimaryID,
                        compact: true,
                        fill: true
                    ) { next in
                        model.compartmentConfig.primaryMaskLayerID = next
                        if model.compartmentConfig.secondaryMaskLayerID == next {
                            model.compartmentConfig.secondaryMaskLayerID = nil
                            if model.compartmentConfig.rule.requiresSecondaryMask {
                                model.compartmentConfig.rule = .insidePrimary
                            }
                        }
                    }
                }

                // Optional Secondary Mask B picker
                HStack(spacing: 6) {
                    Text("Mask B")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 48, alignment: .leading)
                    DarkroomPopUp(
                        options: secondaryMaskOptions,
                        selection: resolvedSecondaryID,
                        compact: true,
                        fill: true
                    ) { next in
                        hasExplicitSecondaryMaskChoice = true
                        model.compartmentConfig.secondaryMaskLayerID = next
                        if next == nil && model.compartmentConfig.rule.requiresSecondaryMask {
                            model.compartmentConfig.rule = .insidePrimary
                        }
                    }
                }

                // Balanced Compartment Rule grid (calm tonal active styling, zero stray blue!)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Rule")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: 3),
                        alignment: .leading,
                        spacing: 5
                    ) {
                        ForEach(allRules) { rule in
                            compartmentRuleButton(rule, hasDistinctMaskB: hasDistinctMaskB)
                        }
                    }
                }

                if model.compartmentConfig.rule == .primaryRim || model.compartmentConfig.rule == .primaryInterior {
                    let rimPx = model.compartmentConfig.clampedRimWidthPx
                    HStack(spacing: 8) {
                        Text("Rim Width")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Darkroom.secondary)
                        Spacer()
                        HStack(spacing: 0) {
                            Button {
                                model.compartmentConfig.rimWidthPx = min(32, max(1, rimPx - 1))
                            } label: {
                                Image(systemName: "minus")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                            .disabled(rimPx <= 1)
                            .accessibilityLabel("Decrease rim width")

                            Rectangle()
                                .fill(Darkroom.hairline)
                                .frame(width: 1, height: 14)

                            Text(verbatim: "\(rimPx) px")
                                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Darkroom.text)
                                .frame(minWidth: 44, alignment: .center)
                                .padding(.horizontal, 4)

                            Rectangle()
                                .fill(Darkroom.hairline)
                                .frame(width: 1, height: 14)

                            Button {
                                model.compartmentConfig.rimWidthPx = min(32, max(1, rimPx + 1))
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                            .disabled(rimPx >= 32)
                            .accessibilityLabel("Increase rim width")
                        }
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                .fill(Darkroom.well)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
                        .overlay(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                                .strokeBorder(Darkroom.hairline, lineWidth: 1)
                        )
                    }
                }

                if hasVisibleROIs {
                    DarkroomSwitchToggle(
                        "Restrict to selected ROIs",
                        isOn: Binding(
                            get: { model.compartmentConfig.restrictToROIs },
                            set: { model.compartmentConfig.restrictToROIs = $0 }
                        ),
                        compact: true,
                        fill: true
                    )
                }

                // Live compact compartment counts pill (shared from AppModel.cachedCompartmentAnalysis)
                if let comp = model.cachedCompartmentAnalysis {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 5) {
                            Text(verbatim: "\(Fmt.grouped(comp.cells.count)) cell\(comp.cells.count == 1 ? "" : "s")")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(WorkbenchPalette.emerald)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(WorkbenchPalette.emerald.opacity(0.14)))
                            Text(verbatim: "\(Fmt.grouped(comp.matchingSpots.count)) matching spot\(comp.matchingSpots.count == 1 ? "" : "s")")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(Color(hex: 0x56B4D3))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Capsule().fill(Color(hex: 0x56B4D3).opacity(0.14)))
                            Spacer(minLength: 0)
                        }
                        if !comp.countsByCompartment.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 5) {
                                    ForEach(Array(comp.countsByCompartment.enumerated()), id: \.offset) { _, entry in
                                        Text(verbatim: "\(entry.compartment): \(Fmt.grouped(entry.count))")
                                            .font(.system(size: 10, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(Darkroom.secondary)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(Capsule().fill(Color.white.opacity(0.06)))
                                    }
                                }
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private var hasExternalPartnerChannels: Bool {
        model.compareSource == .externalPartner && !(model.compareBundle?.channels.isEmpty ?? true)
    }

    private var canConfigureExportColocalization: Bool {
        guard let b = model.bundle, !b.isLabelMask, !model.isDepthColorProjectionActive else { return false }
        return b.channels.count >= 2 || (!b.channels.isEmpty && hasExternalPartnerChannels)
    }

    private var effectiveExportColocalizations: [ColocalizationResult] {
        if colocExcludedFromExport { return [] }
        if colocExportMode == 0 {
            if !exportAllPairsColoc.isEmpty { return exportAllPairsColoc }
            return model.lastColocalization.map { [$0] } ?? []
        } else {
            if let single = exportSinglePairColoc { return [single] }
            return model.lastColocalization.map { [$0] } ?? []
        }
    }

    private func buildExportInputForStudio(precomputedMaskPositivePixels: Int? = nil) -> DataExportInput? {
        let colocsOverride: [ColocalizationResult]? = {
            if colocExcludedFromExport { return [] }
            if colocExportMode == 0 && !exportAllPairsColoc.isEmpty {
                return exportAllPairsColoc
            }
            if colocExportMode == 1, let single = exportSinglePairColoc {
                return [single]
            }
            return nil
        }()
        return ExportDataBridge.buildInput(
            from: model,
            colocalizationsOverride: colocsOverride,
            precomputedMaskPositivePixels: precomputedMaskPositivePixels
        )
    }

    private static func isNuclearOrBrightfield(_ ch: LoadedChannel) -> Bool {
        if let nm = ch.wavelengthNm, nm > 0 { return nm < 450 }
        let lower = ch.label.lowercased()
        return lower.contains("dapi") || lower.contains("hoechst") || lower.contains("405")
            || lower.contains("brightfield") || lower.contains("transmitted")
    }

    private func initializeSmartExportColocPair(bundle b: ChannelBundle) {
        guard b.channels.count >= 2 else {
            colocPairA = 0
            colocPairB = 0
            return
        }
        let visNonNuc = b.channels.indices.filter { b.channels[$0].display.isVisible && !Self.isNuclearOrBrightfield(b.channels[$0]) }
        if visNonNuc.count >= 2 {
            colocPairA = visNonNuc[0]
            colocPairB = visNonNuc[1]
            return
        }
        let visAll = b.channels.indices.filter { b.channels[$0].display.isVisible }
        if visAll.count >= 2 {
            colocPairA = visAll[0]
            colocPairB = visAll[1]
            return
        }
        colocPairA = 0
        colocPairB = 1
    }

    private func reconcileExportColocPairIndices() {
        guard let b = model.bundle, !b.channels.isEmpty else {
            colocPairA = 0
            colocPairB = 0
            colocUsePartnerB = false
            return
        }
        if !b.channels.indices.contains(colocPairA) { colocPairA = 0 }
        if colocUsePartnerB {
            if model.compareSource == .externalPartner,
               let pb = model.compareBundle,
               !pb.channels.isEmpty {
                if !pb.channels.indices.contains(colocPairB) { colocPairB = 0 }
                return
            }
            colocUsePartnerB = false
            colocPairB = b.channels.count >= 2 ? (colocPairA == 0 ? 1 : 0) : 0
            return
        }
        if !b.channels.indices.contains(colocPairB) {
            colocPairB = b.channels.count >= 2 ? (colocPairA == 0 ? 1 : 0) : 0
        }
        if b.channels.count < 2 && hasExternalPartnerChannels {
            colocUsePartnerB = true
            colocPairB = 0
        }
    }

    private func syncExportColocPairIndices(to result: ColocalizationResult) {
        guard let b = model.bundle, !b.channels.isEmpty else { return }
        if let idxA = b.channels.firstIndex(where: { $0.label == result.channelALabel }) {
            colocPairA = idxA
        }
        if result.channelBLabel.hasPrefix("Partner:"),
           model.compareSource == .externalPartner,
           let pb = model.compareBundle,
           !pb.channels.isEmpty {
            colocUsePartnerB = true
            let stripped = result.channelBLabel
                .dropFirst("Partner:".count)
                .trimmingCharacters(in: .whitespaces)
            if let idxB = pb.channels.firstIndex(where: { $0.label == stripped }) {
                colocPairB = idxB
            } else if !pb.channels.indices.contains(colocPairB) {
                colocPairB = 0
            }
        } else {
            colocUsePartnerB = false
            if let idxB = b.channels.firstIndex(where: { $0.label == result.channelBLabel }) {
                colocPairB = idxB
            }
        }
        reconcileExportColocPairIndices()
    }

    private func computeExportColocalization() {
        exportColocTask?.cancel()
        exportColocTask = nil
        colocNeedsRecompute = false
        guard let b = model.bundle, !b.channels.isEmpty, !b.isLabelMask, !model.isDepthColorProjectionActive else {
            isComputingExportColoc = false
            return
        }
        reconcileExportColocPairIndices()
        let partnerBundle: ChannelBundle? = (model.compareSource == .externalPartner && !(model.compareBundle?.channels.isEmpty ?? true))
            ? model.compareBundle
            : nil
        if colocExportMode == 0 && b.channels.count < 2 {
            if partnerBundle != nil {
                colocExportMode = 1
                colocUsePartnerB = true
                reconcileExportColocPairIndices()
            } else {
                isComputingExportColoc = false
                return
            }
        }
        let mode = colocExportMode
        let usePartnerB = (mode == 1 && colocUsePartnerB && partnerBundle != nil)
        guard b.channels.count >= 2 || usePartnerB else {
            isComputingExportColoc = false
            return
        }
        colocExcludedFromExport = false
        exportColocToken &+= 1
        let token = exportColocToken
        let useRaw = model.showRaw
        let colocROI = model.resolvedAnalysisROI
        let partnerTransform = model.activePartnerSamplingTransform

        let workPairs: [(labelA: String, planeA: TIFFPlane, labelB: String, planeB: TIFFPlane, isPartner: Bool)]
        if mode == 0 {
            let visible = b.channels.indices.filter { b.channels[$0].display.isVisible }
            let base = visible.count >= 2 ? visible : Array(b.channels.indices)
            let capped = Array(base.prefix(8))
            var pairs: [(String, TIFFPlane, String, TIFFPlane, Bool)] = []
            for a in 0..<capped.count {
                for bIdx in (a + 1)..<capped.count {
                    let chA = b.channels[capped[a]]
                    let chB = b.channels[capped[bIdx]]
                    let pA = useRaw ? (chA.rawPlane ?? chA.plane) : chA.plane
                    let pB = useRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
                    pairs.append((chA.label, pA, chB.label, pB, false))
                }
            }
            workPairs = pairs
        } else if usePartnerB, let pb = partnerBundle {
            let safeA = min(max(0, colocPairA), b.channels.count - 1)
            let chA = b.channels[safeA]
            let chB: LoadedChannel = {
                if pb.channels.indices.contains(colocPairB) {
                    return pb.channels[colocPairB]
                }
                if let lastLabel = model.lastColocalization?.channelBLabel,
                   lastLabel.hasPrefix("Partner:") {
                    let stripped = lastLabel.dropFirst("Partner:".count).trimmingCharacters(in: .whitespaces)
                    if let matched = pb.channels.first(where: { $0.label == stripped }) {
                        return matched
                    }
                }
                return pb.channels[0]
            }()
            let pA = useRaw ? (chA.rawPlane ?? chA.plane) : chA.plane
            let pB = useRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            workPairs = [(chA.label, pA, "Partner: \(chB.label)", pB, true)]
        } else {
            let safeA = min(max(0, colocPairA), b.channels.count - 1)
            let safeB = min(max(0, colocPairB), b.channels.count - 1)
            guard safeA != safeB else {
                isComputingExportColoc = false
                exportSinglePairColoc = nil
                refreshDataPreview()
                return
            }
            let chA = b.channels[safeA]
            let chB = b.channels[safeB]
            let pA = useRaw ? (chA.rawPlane ?? chA.plane) : chA.plane
            let pB = useRaw ? (chB.rawPlane ?? chB.plane) : chB.plane
            workPairs = [(chA.label, pA, chB.label, pB, false)]
        }

        guard !workPairs.isEmpty else {
            isComputingExportColoc = false
            return
        }

        isComputingExportColoc = true
        isBuildingDataPreview = true
        exportColocTask = Task {
            let computed = await Task.detached(priority: .userInitiated) { () -> [ColocalizationResult] in
                var out: [ColocalizationResult] = []
                out.reserveCapacity(workPairs.count)
                for pair in workPairs {
                    if Task.isCancelled { return [] }
                    let res: ColocalizationResult?
                    if pair.isPartner {
                        res = ColocalizationEngine.analyze(
                            planeA: pair.planeA,
                            labelA: pair.labelA,
                            planeB: pair.planeB,
                            labelB: pair.labelB,
                            partnerTransform: partnerTransform,
                            roi: colocROI
                        )
                    } else {
                        res = ColocalizationEngine.analyze(
                            planeA: pair.planeA,
                            labelA: pair.labelA,
                            planeB: pair.planeB,
                            labelB: pair.labelB,
                            roi: colocROI
                        )
                    }
                    if let res {
                        out.append(res)
                    }
                }
                return out
            }.value
            await MainActor.run {
                guard exportColocToken == token, !Task.isCancelled else { return }
                isComputingExportColoc = false
                if mode == 0 {
                    exportAllPairsColoc = computed
                } else {
                    exportSinglePairColoc = computed.first
                }
                refreshDataPreview()
            }
        }
    }

    private func resetAndExcludeExportColocalization() {
        exportColocTask?.cancel()
        exportColocTask = nil
        isComputingExportColoc = false
        colocExcludedFromExport = true
        colocUsePartnerB = false
        colocNeedsRecompute = false
        exportAllPairsColoc = []
        exportSinglePairColoc = nil
        colocExportMode = 0
        selectedDataKinds.remove(.colocalization)
        refreshDataPreview()
        let msg = "Excluded 2D Colocalization from export"
        statusBanner = msg
        model.flashStatus(msg)
    }

    private func colocalizationConfigStrip(bundle: ChannelBundle) -> some View {
        let visibleIndices = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
        let effectiveCount = visibleIndices.count >= 2 ? visibleIndices.count : bundle.channels.count
        let cappedCount = min(8, effectiveCount)
        let expectedPairs = (cappedCount * max(0, cappedCount - 1)) / 2
        let isIncluded = selectedDataKinds.contains(.colocalization)
        let partnerChannels: [LoadedChannel] = (model.compareSource == .externalPartner ? model.compareBundle?.channels : nil) ?? []
        let canAllPairs = bundle.channels.count >= 2
        let usingPartnerB = (colocUsePartnerB || !canAllPairs) && !partnerChannels.isEmpty

        return HStack(spacing: 8) {
            if canAllPairs {
                DarkroomSegmentedSwitch(
                    options: [(0, "All Visible Pairs"), (1, "Single Pair")],
                    selection: Binding(
                        get: { colocExportMode },
                        set: { next in
                            colocExportMode = next
                            colocExcludedFromExport = false
                            selectedDataKinds.insert(.colocalization)
                            computeExportColocalization()
                        }
                    ),
                    compact: true,
                    helpText: "Compute all visible channel pairs or a specific single pair for colocalization.csv"
                )
            }

            if colocExportMode == 0 && canAllPairs {
                if isComputingExportColoc {
                    ProgressView().controlSize(.mini)
                    Text(verbatim: "Computing \(expectedPairs) pair\(expectedPairs == 1 ? "" : "s")…")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                } else {
                    let capNote = effectiveCount > 8 ? " (capped to 8 ch)" : ""
                    let scopeWord = visibleIndices.count >= 2 ? "visible ch" : "ch"
                    Text(verbatim: "\(expectedPairs) pair\(expectedPairs == 1 ? "" : "s") · \(cappedCount) \(scopeWord)\(capNote)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            } else {
                let colocChannelAOptions: [(value: Int, title: String)] =
                    Array(bundle.channels.enumerated()).map { idx, ch in
                        (value: idx, title: "Ch \(idx + 1) · \(ch.label)")
                    }
                let colocChannelBOptions: [(value: Int, title: String)] = usingPartnerB
                    ? Array(partnerChannels.enumerated()).map { idx, ch in
                        (value: idx, title: "Partner \(idx + 1) · \(ch.label)")
                    }
                    : colocChannelAOptions
                let safeSelA = bundle.channels.indices.contains(colocPairA) ? colocPairA : 0
                let safeSelB = usingPartnerB
                    ? (partnerChannels.indices.contains(colocPairB) ? colocPairB : 0)
                    : (bundle.channels.indices.contains(colocPairB) ? colocPairB : 0)
                let isSameChannelPair = !usingPartnerB && (safeSelA == safeSelB)
                DarkroomPopUp(
                    options: colocChannelAOptions,
                    selection: safeSelA,
                    compact: true,
                    fill: true
                ) { next in
                    colocPairA = next
                    if usingPartnerB { colocUsePartnerB = true }
                    colocExcludedFromExport = false
                    selectedDataKinds.insert(.colocalization)
                    computeExportColocalization()
                }
                .frame(maxWidth: 148)

                Text("vs")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.tertiary)

                DarkroomPopUp(
                    options: colocChannelBOptions,
                    selection: safeSelB,
                    compact: true,
                    fill: true
                ) { next in
                    colocPairB = next
                    if usingPartnerB { colocUsePartnerB = true }
                    colocExcludedFromExport = false
                    selectedDataKinds.insert(.colocalization)
                    computeExportColocalization()
                }
                .frame(maxWidth: 148)

                if !partnerChannels.isEmpty {
                    Button("Partner B") {
                        if usingPartnerB {
                            guard canAllPairs else { return }
                            colocUsePartnerB = false
                            colocPairB = (colocPairA == 0 ? 1 : 0)
                        } else {
                            colocUsePartnerB = true
                            colocPairB = 0
                        }
                        colocExcludedFromExport = false
                        selectedDataKinds.insert(.colocalization)
                        computeExportColocalization()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: usingPartnerB))
                    .fixedSize()
                    .disabled(usingPartnerB && !canAllPairs)
                    .help(usingPartnerB
                          ? (canAllPairs ? "Using external Partner channel for B — click to switch back to Primary channel" : "Single-channel primary requires external Partner channel for B")
                          : "Compare Channel A against an external Partner channel")
                }

                if !usingPartnerB && canAllPairs {
                    Button {
                        let tmp = colocPairA
                        colocPairA = colocPairB
                        colocPairB = tmp
                        colocExcludedFromExport = false
                        selectedDataKinds.insert(.colocalization)
                        computeExportColocalization()
                    } label: {
                        Label("Swap", systemImage: "arrow.left.arrow.right")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(isSameChannelPair)
                    .help("Swap Channel A and Channel B")
                }

                if isSameChannelPair {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Pick two different channels")
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(Darkroom.amber)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Darkroom.amber.opacity(0.14)))
                } else if isComputingExportColoc {
                    ProgressView().controlSize(.mini)
                }
            }

            if model.analysisScope != .fullImage {
                HStack(spacing: 4) {
                    Image(systemName: "crop")
                        .font(.system(size: 10, weight: .semibold))
                    Text(verbatim: model.analysisScopeDisplayLabel)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .lineLimit(1)
                }
                .foregroundStyle(Darkroom.amber)
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge).fill(Darkroom.amber.opacity(0.14)))
                .help("2D Colocalization is restricted to \(model.analysisScopeDisplayLabel) (change scope in Analysis Studio)")
            }

            Spacer(minLength: 4)

            if !isIncluded && !effectiveExportColocalizations.isEmpty {
                Button("Include") {
                    colocExcludedFromExport = false
                    selectedDataKinds.insert(.colocalization)
                    updatePlannedBundleFiles()
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Include 2D Colocalization in the exported measurements bundle")
            }

            Button("Reset / Exclude") {
                resetAndExcludeExportColocalization()
            }
            .buttonStyle(DarkroomButtonStyle(compact: true))
            .fixedSize()
            .help("Clear local 2D Colocalization pairs and uncheck from export")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.card.opacity(0.72))
    }

    private func spotOverlapConfigStrip(bundle: ChannelBundle) -> some View {
        let presets: [Double] = [1.5, 2.5, 4.0]
        let physicalNote: String? = {
            guard bundle.hasValidCalibration, let pxUm = bundle.physicalSizeXUm, pxUm > 0 else { return nil }
            let nm = model.spotOverlapRadiusPx * pxUm * 1000.0
            return nm >= 1000.0
                ? String(format: "%.2f µm", nm / 1000.0)
                : String(format: "%.0f nm", nm)
        }()
        return HStack(spacing: 8) {
            Image(systemName: "circle.dashed")
                .font(.system(size: 11))
                .foregroundStyle(Darkroom.secondary)
            Text("Overlap Radius")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Darkroom.text)
            DarkroomSegmentedSwitch(
                options: presets.map { (value: $0, title: String(format: "%.1f px", $0)) },
                selection: presets.min(by: { abs($0 - model.spotOverlapRadiusPx) < abs($1 - model.spotOverlapRadiusPx) }) ?? 2.5,
                compact: true,
                helpText: "Set multi-color spot overlap tolerance radius"
            ) { radius in
                if abs(model.spotOverlapRadiusPx - radius) >= 0.001 {
                    model.spotOverlapRadiusPx = radius
                }
            }
            .fixedSize()
            Text(verbatim: physicalNote.map { String(format: "Active: %.1f px (%@)", model.spotOverlapRadiusPx, $0) }
                 ?? String(format: "Active: %.1f px", model.spotOverlapRadiusPx))
                .font(.system(size: 10.5, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Darkroom.card.opacity(0.72))
    }

    private func dataChecklistRow(_ item: DataDatasetAvailability) -> some View {
        let isConfigurableColoc = (item.kind == .colocalization && canConfigureExportColocalization)
        let canInteract = item.isAvailable || isConfigurableColoc
        let isChecked = selectedDataKinds.contains(item.kind) && item.isAvailable
        let isPreviewing = (item.kind == .customSummary && (showExportSummaryTable || previewDataKind == .customSummary))
            || (!showExportSummaryTable && previewDataKind == item.kind)
        let titleColor: Color = canInteract ? Darkroom.text : Darkroom.secondary.opacity(0.82)
        let detailColor: Color = canInteract ? Darkroom.tertiary : Darkroom.secondary.opacity(0.68)
        let countColor: Color = item.isAvailable ? Darkroom.secondary : (isConfigurableColoc ? Darkroom.secondary : Darkroom.secondary.opacity(0.68))

        return HStack(spacing: 7) {
            Button {
                guard canInteract else { return }
                if item.kind == .colocalization {
                    if selectedDataKinds.contains(.colocalization) {
                        selectedDataKinds.remove(.colocalization)
                    } else {
                        colocExcludedFromExport = false
                        selectedDataKinds.insert(.colocalization)
                        showExportSummaryTable = false
                        previewDataKind = .colocalization
                        lastDetailPreviewKind = .colocalization
                        if effectiveExportColocalizations.isEmpty {
                            computeExportColocalization()
                        }
                    }
                    updatePlannedBundleFiles()
                    return
                }
                if selectedDataKinds.contains(item.kind) {
                    selectedDataKinds.remove(item.kind)
                } else {
                    selectedDataKinds.insert(item.kind)
                }
            } label: {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 12))
                    .foregroundStyle(isChecked ? Color.white.opacity(0.90) : (canInteract ? Darkroom.tertiary : Darkroom.secondary.opacity(0.55)))
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canInteract)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(verbatim: item.kind.rawValue)
                        .font(.system(size: 11, weight: isPreviewing ? .semibold : .medium))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    let badgeText: String = item.isAvailable
                        ? Fmt.grouped(item.itemCount)
                        : (isConfigurableColoc ? "Setup" : "0")
                    Text(verbatim: badgeText)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(countColor)
                }
                let detailText = (!item.isAvailable && isConfigurableColoc)
                    ? "Click to compute all visible pairs or pick a pair"
                    : item.detail
                Text(verbatim: detailText)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(detailColor)
                    .lineLimit(item.kind == .customSummary ? 2 : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: item.kind == .customSummary)
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4.5)
        .frame(minHeight: 38, alignment: .leading)
        .background(isPreviewing ? Color.white.opacity(0.10) : Color.clear)
        .overlay(alignment: .leading) {
            if isPreviewing {
                Rectangle()
                    .fill(Color.white.opacity(0.92))
                    .frame(width: 2)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard canInteract else { return }
            let wantSummary = (item.kind == .customSummary)
            if !wantSummary && item.kind.isTabular {
                lastDetailPreviewKind = item.kind
            }
            if previewDataKind != item.kind {
                if !wantSummary {
                    dataPreviewText = ""
                    isBuildingDataPreview = true
                }
                previewDataKind = item.kind
            } else if !wantSummary && dataPreviewText.isEmpty {
                isBuildingDataPreview = true
                refreshDataPreview()
            }
            showExportSummaryTable = wantSummary
            if item.kind == .colocalization && effectiveExportColocalizations.isEmpty && canConfigureExportColocalization {
                colocExcludedFromExport = false
                selectedDataKinds.insert(.colocalization)
                computeExportColocalization()
            }
        }
    }

    private func buildDataSelection() -> DataExportSelection {
        var kinds = selectedDataKinds
        if includeManifestJSON { kinds.insert(.manifest) } else { kinds.remove(.manifest) }
        let masks: [SegmentationMaskLayer] = model.bundle.map { effectiveMaskLayersForUI(bundle: $0) } ?? model.maskLayers
        let cfg = model.compartmentConfig
        return DataExportSelection(
            includedKinds: kinds,
            includeTidyLongFormROI: includeTidyLongFormROI,
            includeManifest: includeManifestJSON,
            selectedMaskLayerIDs: cfg.selectedMaskLayerIDs,
            customChannelNames: customChannelNames,
            summaryConfig: model.sharedSummaryConfig,
            selectedSpotLayerIDs: cfg.selectedSpotLayerIDs,
            selectedROIIDs: cfg.selectedROIIDs,
            compartmentConfig: buildCompartmentConfig(effectiveMasks: masks)
        )
    }

    private func refreshDataPreview() {
        lastDataVisMask = currentChannelVisMask
        guard model.bundle != nil else {
            dataPreviewText = ""
            cachedAvailability = []
            cachedCustomSummary = nil
            cachedPlannedFiles = []
            hasResolvedPlannedFiles = false
            isResolvingPlannedFiles = false
            return
        }
        reconcileDataSelections()
        dataPreviewToken += 1
        let token = dataPreviewToken
        isBuildingDataPreview = true
        isResolvingPlannedFiles = true
        Task { @MainActor in
            let precomputedMaskPx = await ExportDataBridge.resolveActiveMaskPositivePixelsAsync(for: model)
            guard dataPreviewToken == token else { return }
            guard let input = buildExportInputForStudio(precomputedMaskPositivePixels: precomputedMaskPx) else {
                isBuildingDataPreview = false
                isResolvingPlannedFiles = false
                dataPreviewText = ""
                cachedAvailability = []
                cachedCustomSummary = nil
                cachedPlannedFiles = []
                return
            }
            let kind = previewDataKind
            let tidy = includeTidyLongFormROI
            let selection = buildDataSelection()
            let sumCfg = model.sharedSummaryConfig
            let compCfg = selection.compartmentConfig
            let compSignature = compartmentInputSignature
            let canReuseCachedComp = (
                model.cachedCompartmentAnalysis != nil
                && compSignature == lastComputedCompSignature
                && model.cachedCompartmentAnalysis?.config == compCfg
            )
            let result = await Task.detached(priority: .userInitiated) { () -> (
                preview: String,
                availability: [DataDatasetAvailability],
                customSummary: SummaryTableResult,
                compartment: CompartmentAnalysisResult?,
                plannedFiles: [String]
            ) in
                // Compute compartment BFS AT MOST ONCE (or 0× when signature & config match cached analysis!),
                // preserving full 32-bit `maskPlanes32ByID` so >65,535 cell IDs are NEVER clamped to 16-bit!
                let comp: CompartmentAnalysisResult? = {
                    if canReuseCachedComp, let pre = input.precomputedCompartmentAnalysis {
                        return pre
                    }
                    let allMasks = DataStatsExporter.effectiveMaskLayers(for: input)
                    guard !allMasks.isEmpty else { return nil }
                    let sources = DataStatsExporter.effectiveSpotSources(for: input)
                    let cfg = compCfg ?? CompartmentSelectionConfig()
                    let hasSpots = sources.contains { !$0.spots.isEmpty }
                    let hasSecond = cfg.secondaryMaskLayerID != nil || (cfg.primaryMaskLayerID == nil && allMasks.count >= 2)
                    guard hasSpots || hasSecond else { return nil }
                    return CompartmentAnalysisEngine.analyze(
                        bundle: input.bundle,
                        spotSources: sources,
                        maskLayers: allMasks,
                        rois: input.managedROIs,
                        config: cfg,
                        maskPlanes32ByID: input.maskPlanes32ByID
                    )
                }()

                let resolvedCompMap = comp != nil
                    ? ExportDataBridge.buildSpotCompartmentByKey(from: comp)
                    : input.spotCompartmentByKey
                let resolvedOverlapMap: [String: String] = {
                    if !input.spotOverlapByKey.isEmpty { return input.spotOverlapByKey }
                    let ov = DataStatsExporter.resolvedSpotOverlapAnalysis(for: input, selection: selection)
                    return ExportDataBridge.buildSpotOverlapByKey(from: ov, spotRuns: input.spotRuns)
                }()

                let resolvedInput = DataExportInput(
                    bundle: input.bundle,
                    partner: input.partner,
                    showRaw: input.showRaw,
                    managedROIs: input.managedROIs,
                    roiMeasurements: input.roiMeasurements,
                    maskLayers: input.maskLayers,
                    cachedMaskStats: input.cachedMaskStats,
                    spots: input.spots,
                    spotModelName: input.spotModelName,
                    colocalization: input.colocalization,
                    lineProfile: input.lineProfile,
                    timeSeries: input.timeSeries,
                    thresholdParticles: input.thresholdParticles,
                    thresholdChannelLabel: input.thresholdChannelLabel,
                    showScaleBar: input.showScaleBar,
                    showMasks: input.showMasks,
                    showClipOverlay: input.showClipOverlay,
                    spotRuns: input.spotRuns,
                    spotOverlapRadiusPx: input.spotOverlapRadiusPx,
                    precomputedCompartmentAnalysis: comp,
                    psfResults: input.psfResults,
                    cachedMaskStatsFingerprint: input.cachedMaskStatsFingerprint,
                    maskPlanes32ByID: input.maskPlanes32ByID,
                    imagePixelGeneration: input.imagePixelGeneration,
                    roiMeasurementsFingerprint: input.roiMeasurementsFingerprint,
                    spotCompartmentByKey: resolvedCompMap,
                    spotOverlapByKey: resolvedOverlapMap,
                    exportProvenanceNote: input.exportProvenanceNote,
                    colocalizations: input.colocalizations,
                    csrDomainAreaPx: input.csrDomainAreaPx,
                    inCellsOnly: input.inCellsOnly,
                    spotCurationVersion: input.spotCurationVersion,
                    spotChannelThresholds: input.spotChannelThresholds,
                    partnerTransform: input.partnerTransform,
                    partnerTransformSummary: input.partnerTransformSummary,
                    counterClassNames: input.counterClassNames
                )

                let avail = DataStatsExporter.availability(for: resolvedInput, selection: selection)
                let customSum = DataStatsExporter.buildCustomSummaryResult(
                    for: resolvedInput,
                    selection: selection
                )
                let planned = DataStatsExporter.plannedBundleFileNames(for: resolvedInput, selection: selection)
                let preview: String = (kind == .customSummary)
                    ? ""
                    : DataStatsExporter.previewTable(
                        for: kind,
                        input: resolvedInput,
                        maxRows: 180,
                        includeTidyLongFormROI: tidy,
                        summaryConfig: sumCfg,
                        selection: selection
                    )
                return (preview, avail, customSum, comp, planned)
            }.value
            await MainActor.run {
                guard dataPreviewToken == token else { return }
                isBuildingDataPreview = false
                isResolvingPlannedFiles = false
                hasResolvedPlannedFiles = true
                plannedFilesToken &+= 1
                dataPreviewText = result.preview
                cachedAvailability = result.availability
                cachedCustomSummary = result.customSummary
                cachedPlannedFiles = result.plannedFiles
                lastComputedCompSignature = compSignature
                if model.cachedCompartmentAnalysis != result.compartment {
                    model.cachedCompartmentAnalysis = result.compartment
                }
                onPreviewReady?()

                let currentAvail = Set(result.availability.filter { $0.isAvailable && $0.kind != .manifest }.map(\.kind))
                var newlyAdded = currentAvail.subtracting(previouslyAvailableKinds)
                if effectiveExportColocalizations.isEmpty || colocExcludedFromExport {
                    newlyAdded.remove(.colocalization)
                }
                if !newlyAdded.isEmpty {
                    selectedDataKinds.formUnion(newlyAdded)
                    updatePlannedBundleFiles()
                }
                if previouslyAvailableKinds.isEmpty,
                   !currentAvail.contains(previewDataKind),
                   let first = result.availability.first(where: { $0.kind != .manifest && $0.isAvailable && $0.kind.isTabular && $0.kind != .customSummary })
                       ?? result.availability.first(where: { $0.kind != .manifest && $0.isAvailable && $0.kind.isTabular })
                       ?? result.availability.first(where: { $0.kind != .manifest && $0.isAvailable }) {
                    if first.kind != .customSummary && first.kind.isTabular {
                        lastDetailPreviewKind = first.kind
                    }
                    if first.kind == .customSummary {
                        showExportSummaryTable = true
                    } else if previewDataKind != first.kind {
                        dataPreviewText = ""
                        isBuildingDataPreview = true
                    }
                    previewDataKind = first.kind
                    lastPreviewDataKind = first.kind
                } else if previewDataKind != .customSummary && previewDataKind.isTabular && currentAvail.contains(previewDataKind) {
                    lastDetailPreviewKind = previewDataKind
                }
                previouslyAvailableKinds = currentAvail
            }
        }
    }

    private func updatePlannedBundleFiles() {
        guard let input = buildExportInputForStudio() else {
            cachedPlannedFiles = []
            isResolvingPlannedFiles = false
            return
        }
        let selection = buildDataSelection()
        plannedFilesToken &+= 1
        let token = plannedFilesToken
        isResolvingPlannedFiles = true
        Task {
            let planned = await Task.detached(priority: .utility) {
                DataStatsExporter.plannedBundleFileNames(for: input, selection: selection)
            }.value
            await MainActor.run {
                guard plannedFilesToken == token else { return }
                cachedPlannedFiles = planned
                hasResolvedPlannedFiles = true
                isResolvingPlannedFiles = false
            }
        }
    }

    private func copyCombinedTSV() {
        guard model.bundle != nil else { return }
        let selection = buildDataSelection()
        isExporting = true
        errorBanner = nil
        Task { @MainActor in
            let precomputedMaskPx = await ExportDataBridge.resolveActiveMaskPositivePixelsAsync(for: model)
            guard let input = buildExportInputForStudio(precomputedMaskPositivePixels: precomputedMaskPx) else {
                isExporting = false
                return
            }
            let tsv = await Task.detached(priority: .userInitiated) {
                DataStatsExporter.buildCombinedSummaryTSV(input: input, selection: selection)
            }.value
            await MainActor.run {
                isExporting = false
                let msg = "Copied combined TSV to clipboard"
                statusBanner = msg
                ClipboardAndSaveHelper.copyText(tsv, status: msg, model: model)
            }
        }
    }

    private func exportDataBundleFolder() {
        errorBanner = nil
        let selection = buildDataSelection()
        let colocsOverride: [ColocalizationResult]? = {
            if colocExcludedFromExport { return [] }
            if colocExportMode == 0 && !exportAllPairsColoc.isEmpty {
                return exportAllPairsColoc
            }
            if colocExportMode == 1, let single = exportSinglePairColoc {
                return [single]
            }
            return nil
        }()
        ExportDataBridge.presentDataBundleFolderExport(
            model: model,
            selection: selection,
            colocalizationsOverride: colocsOverride,
            onComplete: { msg in statusBanner = msg },
            onError: { err in errorBanner = err }
        )
    }

    // MARK: - Logic & Helpers (Image Figure Mode)

    private func syncNewlyAvailableDataKinds(selectInitialPreview: Bool = false) {
        availabilitySyncTask?.cancel()
        guard let input = buildExportInputForStudio() else { return }
        let selection = buildDataSelection()
        availabilitySyncToken &+= 1
        let token = availabilitySyncToken
        isResolvingPlannedFiles = true
        availabilitySyncTask = Task {
            let (avail, planned) = await Task.detached(priority: .userInitiated) { () -> ([DataDatasetAvailability], [String]) in
                let a = DataStatsExporter.availability(for: input, selection: selection)
                let p = DataStatsExporter.plannedBundleFileNames(for: input, selection: selection)
                return (a, p)
            }.value
            await MainActor.run {
                guard availabilitySyncToken == token, !Task.isCancelled else { return }
                cachedAvailability = avail
                cachedPlannedFiles = planned
                hasResolvedPlannedFiles = true
                isResolvingPlannedFiles = false
                plannedFilesToken &+= 1
                let nonManifest = avail.filter { $0.kind != .manifest }
                let currentAvail = Set(nonManifest.filter(\.isAvailable).map(\.kind))
                if selectInitialPreview {
                    previouslyAvailableKinds = currentAvail
                    selectedDataKinds = (!effectiveExportColocalizations.isEmpty && !colocExcludedFromExport)
                        ? currentAvail
                        : currentAvail.subtracting([.colocalization])
                    if let first = nonManifest.first(where: { $0.isAvailable && $0.kind.isTabular && $0.kind != .customSummary })
                        ?? nonManifest.first(where: { $0.isAvailable && $0.kind.isTabular })
                        ?? nonManifest.first(where: \.isAvailable) {
                        previewDataKind = first.kind
                        lastPreviewDataKind = first.kind
                        if first.kind != .customSummary && first.kind.isTabular {
                            lastDetailPreviewKind = first.kind
                        }
                    }
                } else {
                    var newlyAdded = currentAvail.subtracting(previouslyAvailableKinds)
                    if effectiveExportColocalizations.isEmpty || colocExcludedFromExport {
                        newlyAdded.remove(.colocalization)
                    }
                    if !newlyAdded.isEmpty {
                        selectedDataKinds.formUnion(newlyAdded)
                        let shouldAutoSwitchPreview = !currentAvail.contains(previewDataKind) || !previouslyAvailableKinds.isEmpty
                        if shouldAutoSwitchPreview,
                           let firstTabular = nonManifest.first(where: { newlyAdded.contains($0.kind) && $0.kind.isTabular && $0.kind != .customSummary })?.kind
                            ?? nonManifest.first(where: { newlyAdded.contains($0.kind) && $0.kind.isTabular })?.kind {
                            previewDataKind = firstTabular
                            if firstTabular != .customSummary && firstTabular.isTabular {
                                lastDetailPreviewKind = firstTabular
                            }
                        }
                    }
                    previouslyAvailableKinds = currentAvail
                }
            }
        }
    }

    @discardableResult
    private func applyPendingPreviewKindIfPresent(triggerRefresh: Bool = true) -> Bool {
        guard let requested = model.pendingExportInitialPreviewKind else { return false }
        model.pendingExportInitialPreviewKind = nil
        model.lastAppliedExportPreviewKind = requested
        studioMode = .dataStats
        if requested == .compartmentAnalysis {
            isCompartmentSetupExpanded = true
        }
        let wantSummary = (requested == .customSummary)
        if !wantSummary && requested.isTabular {
            lastDetailPreviewKind = requested
        }
        if previewDataKind != requested && !wantSummary {
            dataPreviewText = ""
            isBuildingDataPreview = true
        }
        previewDataKind = requested
        lastPreviewDataKind = requested
        showExportSummaryTable = wantSummary
        if triggerRefresh {
            if requested == .colocalization && effectiveExportColocalizations.isEmpty && canConfigureExportColocalization {
                colocExcludedFromExport = false
                selectedDataKinds.insert(.colocalization)
                computeExportColocalization()
            } else {
                refreshDataPreview()
            }
        }
        return true
    }

    private func applyPendingExportRequest() {
        if let mode = model.pendingExportInitialMode {
            model.pendingExportInitialMode = nil
            studioMode = mode
        }
        if applyPendingPreviewKindIfPresent(triggerRefresh: true) {
            return
        }
        guard let b = model.bundle else { return }
        if let pendingRect = model.pendingExportCropRect, pendingRect.width >= 4, pendingRect.height >= 4 {
            model.pendingExportCropRect = nil
            model.pendingExportInitialScope = nil
            snapCrop(to: pendingRect, bundle: b)
            return
        }
        if let requestedScope = model.pendingExportInitialScope {
            model.pendingExportInitialScope = nil
            applyScope(requestedScope, bundle: b)
        }
    }

    private func bootstrap() {
        let startMode = model.pendingExportInitialMode ?? initialMode
        model.pendingExportInitialMode = nil
        studioMode = startMode
        stageTab = initialStageTab
        guard let b = model.bundle else {
            pendingLoadReset = true
            return
        }
        lastResetLoadToken = model.loadToken
        lastResetBundleWidth = b.width
        lastResetBundleHeight = b.height
        pendingLoadReset = model.isLoading
        model.syncMaskLayersFromBundle()
        lastDataVisMask = currentChannelVisMask
        basePreviewNeedsRefresh = false
        if !batchContrastUserOverridden {
            batchUseLockedContrast = model.isContrastLocked
        }
        let visibleROIs = model.managedROIs.filter(\.isVisible)
        cropX = 0; cropY = 0; cropW = b.width; cropH = b.height
        showScaleBar = model.showScaleBar && b.hasValidCalibration
        showMasks = model.showMasks && (!model.maskLayers.isEmpty || b.hasMaskOverlay || b.isLabelMask)
        showManagedROIs = model.showManagedROIs && !visibleROIs.isEmpty
        showROILabels = visibleROIs.count <= 25
        showThreshold = model.thresholdEnabled
        showRuler = model.ruler != nil
        showSpotiflow = model.showSpotiflowOverlay && hasExportableSpots
        showStitchSeams = model.showStitchSeams
        showClipOverlay = model.showClipOverlay && !b.isLabelMask
        externalTileHeaders = true
        insetZoomConnectors = true
        showColorbarLegend = false
        splitGridVisibleOnly = true
        splitGridIncludePartner = (model.compareBundle != nil)
        maskRenderStyle = model.maskRenderStyle
        reconcileSelectedMaskLayerID()

        if model.activeCompare == .difference && (model.compareBundle != nil || b.hasAnyRawSibling) {
            layout = .stageDifference
        } else if model.splitGrid && !b.isLabelMask && (b.channels.count >= 2 || model.compareBundle != nil) {
            layout = .splitGrid
            if showChannelLabels {
                showChannelLegend = false
            }
        } else {
            layout = .composite
        }
        let startScope = model.pendingExportInitialScope ?? initialScope
        model.pendingExportInitialScope = nil
        applyScope(startScope, bundle: b)
        isCropCoordinatesExpanded = isCropped(bundle: b)

        // Initialize shared compartment defaults ONLY when freshly uninitialized (both Mask A and Mask B nil),
        // so an explicit "Mask B = None" choice is NEVER overwritten on reopen or tab switch!
        let initialMasks = effectiveMaskLayersForUI(bundle: b)
        let wasFreshCompartmentConfig = (
            model.compartmentConfig.primaryMaskLayerID == nil
            && model.compartmentConfig.secondaryMaskLayerID == nil
        )
        if wasFreshCompartmentConfig, let firstMask = initialMasks.first {
            model.compartmentConfig.primaryMaskLayerID = firstMask.id
            if !hasExplicitSecondaryMaskChoice,
               initialMasks.count >= 2,
               initialMasks[1].id != firstMask.id {
                model.compartmentConfig.secondaryMaskLayerID = initialMasks[1].id
            }
        }
        if model.maskStatsScope != .fullImage {
            let visibleROIs = model.effectiveExportROIs().filter(\.isVisible)
            let visibleIDs = Set(visibleROIs.map(\.id))
            let resolved = model.resolveROIsForScope(model.maskStatsScope).rois.filter { visibleIDs.contains($0.id) }
            if !resolved.isEmpty {
                model.compartmentConfig.restrictToROIs = true
                if model.maskStatsScope == .selectedROIs || model.maskStatsScope == .activeRegion {
                    let selSet = Set(resolved.map(\.id))
                    model.compartmentConfig.selectedROIIDs = (selSet.count == visibleIDs.count) ? nil : selSet
                }
            }
        }

        let resolvedInitialKind: DataStatsDatasetKind? = initialPreviewKind
            ?? initialDataDatasetID.flatMap(Self.resolveInitialDataDatasetKind(for:))
        if resolvedInitialKind == .compartmentAnalysis || model.compartmentConfig.rule != .all {
            isCompartmentSetupExpanded = true
        }
        if applyPendingPreviewKindIfPresent(triggerRefresh: false) {
            // Direct preview target (e.g. `.compartmentAnalysis`) already configured `studioMode`, `previewDataKind`, and `showExportSummaryTable`.
        } else if let initialKind = resolvedInitialKind {
            previewDataKind = initialKind
            lastPreviewDataKind = initialKind
            selectedDataKinds.insert(initialKind)
            if initialKind != .customSummary && initialKind.isTabular {
                lastDetailPreviewKind = initialKind
            }
            showExportSummaryTable = (initialKind == .customSummary)
        }

        // Initialize transparent 2D Colocalization state: only auto-checked if already computed in Analysis Studio
        lastSeenModelColoc = model.lastColocalization
        colocExcludedFromExport = false
        colocUsePartnerB = false
        colocNeedsRecompute = false
        exportAllPairsColoc = []
        if let existingColoc = model.lastColocalization {
            colocExportMode = 1
            exportSinglePairColoc = existingColoc
            syncExportColocPairIndices(to: existingColoc)
            selectedDataKinds.insert(.colocalization)
        } else {
            colocExportMode = 0
            exportSinglePairColoc = nil
            initializeSmartExportColocPair(bundle: b)
            if resolvedInitialKind != .colocalization {
                selectedDataKinds.remove(.colocalization)
            }
        }

        if studioMode == .dataStats {
            if previewDataKind == .colocalization && effectiveExportColocalizations.isEmpty && canConfigureExportColocalization {
                colocExcludedFromExport = false
                selectedDataKinds.insert(.colocalization)
                computeExportColocalization()
            } else {
                refreshDataPreview()
            }
        } else {
            syncNewlyAvailableDataKinds(selectInitialPreview: resolvedInitialKind == nil)
        }
        if studioMode == .imageFigure {
            basePreviewNeedsRefresh = false
            if stageTab == .preview {
                scheduleOutputPreview()
            } else {
                refreshBasePreviewImage(bundle: b, triggerOutputPreviewWhenDone: true)
            }
        } else {
            basePreviewNeedsRefresh = true
        }
        DispatchQueue.main.async {
            didCompleteBootstrap = true
        }
    }

    private static func resolveInitialDataDatasetKind(for rawID: String) -> DataStatsDatasetKind? {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let exact = DataStatsDatasetKind(rawValue: trimmed) {
            return exact
        }
        if let caseInsensitive = DataStatsDatasetKind.allCases.first(where: {
            $0.rawValue.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return caseInsensitive
        }
        let normalized = trimmed
            .lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
        if let byFilename = DataStatsDatasetKind.allCases.first(where: { kind in
            let file = kind.defaultFilename.lowercased()
            let stem = (file as NSString).deletingPathExtension
            return normalized == file || normalized == stem
        }) {
            return byFilename
        }
        switch normalized {
        case "custom_summary", "customsummary", "summary":
            return .customSummary
        case "roi", "rois", "roi_measurements", "roimeasurements":
            return .roiMeasurements
        case "mask", "masks", "mask_stats", "mask_object_stats", "maskobjectstats":
            return .maskObjectStats
        case "spot", "spots", "spot_detections", "spotdetections":
            return .spotDetections
        case "compartment", "compartments", "compartment_analysis", "compartmentanalysis",
             "compartment_breakdown", "compartment_cells", "compartment_spots":
            return .compartmentAnalysis
        case "spot_overlaps", "spot_overlap_clusters", "spotoverlapclusters", "overlaps":
            return .spotOverlapClusters
        case "coloc", "colocalization", "2d_colocalization":
            return .colocalization
        case "line_profile", "lineprofile":
            return .lineProfile
        case "time_series", "timeseries":
            return .timeSeries
        case "particles", "threshold_particles", "thresholdparticles":
            return .thresholdParticles
        case "roi_coordinates", "roicoordinates":
            return .roiCoordinates
        case "roiset", "roi_set", "roiset_zip", "roisetzip":
            return .roiSetZip
        case "mask_tiffs", "masktiffs":
            return .maskTIFFs
        case "display_recipe", "displayrecipe", "recipe":
            return .displayRecipe
        case "manifest", "dataset_manifest":
            return .manifest
        default:
            return nil
        }
    }

    private func reconcileSelectedMaskLayerID() {
        if let selID = selectedMaskLayerID,
           !model.maskLayers.contains(where: { $0.id == selID }) {
            selectedMaskLayerID = nil
        }
    }

    private func overlayControlToggled(bundle: ChannelBundle, refreshBase: Bool = false) {
        if refreshBase {
            refreshBasePreviewImage(bundle: bundle, triggerOutputPreviewWhenDone: stageTab == .preview)
        } else if stageTab == .preview {
            scheduleOutputPreview()
        }
    }

    private func refreshBasePreviewImage(bundle b: ChannelBundle, triggerOutputPreviewWhenDone: Bool) {
        basePreviewToken += 1
        let token = basePreviewToken
        var cfg = buildConfig(bundle: b)
        cfg.layout = .composite
        cfg.format = .png
        cfg.cropRect = nil
        cfg.showScaleBar = false
        cfg.scaleBarInExternalStrip = false
        cfg.showChannelLegend = false
        cfg.channelLegendPlacement = nil
        cfg.showChannelLabels = false
        cfg.externalTileHeaders = false
        cfg.showColorbarLegend = false
        cfg.insetZoomConnectors = false
        cfg.showManagedROIs = false
        cfg.showRuler = false
        cfg.outputScale = 1
        cfg.maxOutputEdge = 1200
        let immutableCfg = cfg
        let partner = model.compareBundle
        Task {
            let img = await Task.detached(priority: .userInitiated) {
                try? HeadlessExporter.renderConfiguredCGImage(bundle: b, partner: partner, config: immutableCfg)
            }.value
            await MainActor.run {
                guard basePreviewToken == token else { return }
                basePreviewImage = img
                if triggerOutputPreviewWhenDone && stageTab == .preview { scheduleOutputPreview() }
            }
        }
    }

    private func isScopeEnabled(_ s: ExportCropScope, bundle: ChannelBundle) -> Bool {
        switch s {
        case .full, .custom: return true
        case .viewport: return model.visibleImageRect() != nil
        case .cell:
            let hasCell = (model.selectedCellID32 != nil || model.selectedCellID != nil)
            let hasMask = (model.activeMask32Plane(for: bundle) != nil
                || bundle.maskPlane != nil
                || bundle.isLabelMask
                || !model.maskLayers.isEmpty)
            return hasCell && hasMask
        }
    }

    private func resolvedSelectedCellCropRect(bundle: ChannelBundle) -> CGRect? {
        guard let cid32 = model.selectedCellID32 ?? model.selectedCellID.map(UInt32.init) else { return nil }
        if let mask32 = model.activeMask32Plane(for: bundle) {
            return mask32.boundingRect(of: cid32, padPx: 28)
        }
        if cid32 <= UInt32(UInt16.max) {
            let maskPlane = model.activeMaskLayer?.effectivePlane()
                ?? (bundle.isLabelMask ? bundle.channels.first?.plane : bundle.maskPlane)
            if let mask = maskPlane {
                return ZOrthoExtractor.cellBoundingRect(in: mask, cellID: UInt16(cid32), padPx: 28)
            }
        }
        return nil
    }

    private func activateFigureInsetLayout(bundle: ChannelBundle) {
        if !isCropped(bundle: bundle) {
            func rectIsSubcrop(_ r: CGRect) -> Bool {
                guard r.width >= 8, r.height >= 8 else { return false }
                let candidate = ExportCropRect(
                    x: Int(r.minX.rounded(.down)),
                    y: Int(r.minY.rounded(.down)),
                    width: max(16, Int(r.width.rounded(.up))),
                    height: max(16, Int(r.height.rounded(.up)))
                )
                return !candidate.coversFullImage(width: bundle.width, height: bundle.height)
            }

            if isScopeEnabled(.cell, bundle: bundle),
               let cellRect = resolvedSelectedCellCropRect(bundle: bundle),
               rectIsSubcrop(cellRect) {
                snapCrop(to: cellRect, bundle: bundle)
                scope = .cell
            } else if let ctx = model.activeRegionContext, rectIsSubcrop(ctx.rect) {
                snapCrop(to: ctx.rect, bundle: bundle)
            } else if let firstROI = model.managedROIs.first(where: {
                $0.isVisible && $0.type != .noRoi && rectIsSubcrop($0.bounds)
            }) {
                snapCrop(to: firstROI.bounds, bundle: bundle)
            } else {
                let w = max(16, min(bundle.width, Int((Double(bundle.width) * 0.35).rounded())))
                let h = max(16, min(bundle.height, Int((Double(bundle.height) * 0.35).rounded())))
                cropW = w
                cropH = h
                cropX = max(0, (bundle.width - w) / 2)
                cropY = max(0, (bundle.height - h) / 2)
                clampCrop(bundle: bundle)
                let nowCropped = isCropped(bundle: bundle)
                scope = nowCropped ? .custom : .full
                isCropCoordinatesExpanded = nowCropped
            }
        }
        layout = .figureInset
        if stageTab == .crop {
            stageTab = .preview
        } else {
            scheduleOutputPreview()
        }
    }

    private func snapCrop(to rect: CGRect, bundle: ChannelBundle) {
        cropX = Int(rect.minX.rounded(.down))
        cropY = Int(rect.minY.rounded(.down))
        cropW = max(16, Int(rect.width.rounded(.up)))
        cropH = max(16, Int(rect.height.rounded(.up)))
        clampCrop(bundle: bundle)
        let nowFull = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
        scope = nowFull ? .full : .custom
        isCropCoordinatesExpanded = !nowFull
        scheduleOutputPreview()
    }

    private func applyScope(_ s: ExportCropScope, bundle: ChannelBundle) {
        scope = s
        switch s {
        case .full:
            cropX = 0; cropY = 0; cropW = bundle.width; cropH = bundle.height
            outputScale = 1
            isCropCoordinatesExpanded = false
            if layout == .figureInset { layout = .composite }
        case .viewport:
            if let vr = model.visibleImageRect() {
                cropX = vr.x; cropY = vr.y; cropW = vr.width; cropH = vr.height
                clampCrop(bundle: bundle)
            }
            outputScale = 1
        case .cell:
            if let r = resolvedSelectedCellCropRect(bundle: bundle) {
                cropX = Int(r.minX.rounded(.down))
                cropY = Int(r.minY.rounded(.down))
                cropW = max(16, Int(r.width.rounded(.up)))
                cropH = max(16, Int(r.height.rounded(.up)))
                clampCrop(bundle: bundle)
                if outputScale == 1 && max(cropW, cropH) <= 320 { outputScale = 2 }
            }
        case .custom:
            if let pending = model.pendingExportCropRect, pending.width >= 4, pending.height >= 4 {
                model.pendingExportCropRect = nil
                snapCrop(to: pending, bundle: bundle)
                return
            } else if let roi = model.spotROIRect, roi.width >= AppModel.minROISizePx, roi.height >= AppModel.minROISizePx {
                snapCrop(to: roi, bundle: bundle)
                return
            } else if let ctx = model.activeRegionContext, ctx.rect.width >= 4, ctx.rect.height >= 4 {
                snapCrop(to: ctx.rect, bundle: bundle)
                return
            } else if !isCropped(bundle: bundle) {
                cropW = max(16, bundle.width / 2)
                cropH = max(16, bundle.height / 2)
                cropX = (bundle.width - cropW) / 2
                cropY = (bundle.height - cropH) / 2
            }
        }
        let cropped = isCropped(bundle: bundle)
        if cropped { isCropCoordinatesExpanded = true }
        if !cropped && layout == .figureInset { layout = .composite }
        scheduleOutputPreview()
    }

    private func enforceAspect(_ preset: ExportAspectPreset, bundle: ChannelBundle) {
        guard let r = preset.ratio else { return }
        let cx = Double(cropX) + Double(cropW) * 0.5
        let cy = Double(cropY) + Double(cropH) * 0.5
        var newW = Double(cropW)
        var newH = newW / r
        if newH > Double(bundle.height) {
            newH = Double(bundle.height)
            newW = newH * r
        }
        if newW > Double(bundle.width) {
            newW = Double(bundle.width)
            newH = newW / r
        }
        cropW = max(16, Int(newW.rounded()))
        cropH = max(16, Int(newH.rounded()))
        cropX = Int((cx - Double(cropW) * 0.5).rounded())
        cropY = Int((cy - Double(cropH) * 0.5).rounded())
        clampCrop(bundle: bundle)
        let nowFull = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
        scope = nowFull ? .full : .custom
        if !nowFull { isCropCoordinatesExpanded = true }
        scheduleOutputPreview()
    }

    private func clampCrop(bundle: ChannelBundle) {
        let c = ExportCropRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .clamped(toWidth: bundle.width, height: bundle.height)
        cropX = c.x; cropY = c.y; cropW = c.width; cropH = c.height
    }

    private func currentCropRect(for bundle: ChannelBundle) -> ExportCropRect {
        ExportCropRect(x: cropX, y: cropY, width: cropW, height: cropH)
            .clamped(toWidth: bundle.width, height: bundle.height)
    }

    private func isCropped(bundle: ChannelBundle) -> Bool {
        !currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
    }

    private func handleCropDrag(_ g: DragGesture.Value, imgRect: CGRect, boxRect: CGRect, bundle: ChannelBundle) {
        let scaleX = CGFloat(bundle.width) / max(1, imgRect.width)
        let scaleY = CGFloat(bundle.height) / max(1, imgRect.height)

        if activeDrag == nil {
            let p = g.startLocation
            let hitR: CGFloat = 14
            if hypot(p.x - boxRect.minX, p.y - boxRect.minY) <= hitR { activeDrag = .topLeft }
            else if hypot(p.x - boxRect.maxX, p.y - boxRect.minY) <= hitR { activeDrag = .topRight }
            else if hypot(p.x - boxRect.minX, p.y - boxRect.maxY) <= hitR { activeDrag = .bottomLeft }
            else if hypot(p.x - boxRect.maxX, p.y - boxRect.maxY) <= hitR { activeDrag = .bottomRight }
            else if boxRect.contains(p) && isCropped(bundle: bundle) { activeDrag = .move }
            else {
                let ax = Double((p.x - imgRect.minX) * scaleX)
                let ay = Double((p.y - imgRect.minY) * scaleY)
                activeDrag = .drawNew(anchorX: min(max(0, ax), Double(bundle.width)),
                                      anchorY: min(max(0, ay), Double(bundle.height)))
            }
            dragStartCrop = currentCropRect(for: bundle)
        }
        guard let mode = activeDrag, let start = dragStartCrop else { return }

        let dxImg = Int((g.translation.width * scaleX).rounded())
        let dyImg = Int((g.translation.height * scaleY).rounded())
        let minEdge = 16

        switch mode {
        case .move:
            cropX = min(max(0, start.x + dxImg), bundle.width - start.width)
            cropY = min(max(0, start.y + dyImg), bundle.height - start.height)
            cropW = start.width; cropH = start.height
        case .topLeft:
            let right = start.x + start.width
            let bottom = start.y + start.height
            let nx = min(max(0, start.x + dxImg), right - minEdge)
            let ny = min(max(0, start.y + dyImg), bottom - minEdge)
            cropX = nx; cropY = ny; cropW = right - nx; cropH = bottom - ny
        case .topRight:
            let bottom = start.y + start.height
            let nw = min(max(minEdge, start.width + dxImg), bundle.width - start.x)
            let ny = min(max(0, start.y + dyImg), bottom - minEdge)
            cropX = start.x; cropY = ny; cropW = nw; cropH = bottom - ny
        case .bottomLeft:
            let right = start.x + start.width
            let nx = min(max(0, start.x + dxImg), right - minEdge)
            let nh = min(max(minEdge, start.height + dyImg), bundle.height - start.y)
            cropX = nx; cropY = start.y; cropW = right - nx; cropH = nh
        case .bottomRight:
            cropX = start.x; cropY = start.y
            cropW = min(max(minEdge, start.width + dxImg), bundle.width - start.x)
            cropH = min(max(minEdge, start.height + dyImg), bundle.height - start.y)
        case .drawNew(let ax, let ay):
            let curX = min(max(0, Double((g.location.x - imgRect.minX) * scaleX)), Double(bundle.width))
            let curY = min(max(0, Double((g.location.y - imgRect.minY) * scaleY)), Double(bundle.height))
            let x0 = Int(min(ax, curX).rounded(.down))
            let y0 = Int(min(ay, curY).rounded(.down))
            let x1 = Int(max(ax, curX).rounded(.up))
            let y1 = Int(max(ay, curY).rounded(.up))
            cropX = x0; cropY = y0
            cropW = max(minEdge, x1 - x0)
            cropH = max(minEdge, y1 - y0)
            clampCrop(bundle: bundle)
        }
        if let ratio = aspectPreset.ratio {
            switch mode {
            case .move:
                break
            case .topLeft:
                let right = start.x + start.width
                let bottom = start.y + start.height
                var nw = min(cropW, right)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if nh > bottom {
                    nh = bottom
                    nw = max(minEdge, min(right, Int((Double(nh) * ratio).rounded())))
                }
                cropX = max(0, right - nw); cropY = max(0, bottom - nh); cropW = nw; cropH = nh
            case .topRight:
                let bottom = start.y + start.height
                var nw = min(cropW, bundle.width - start.x)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if nh > bottom { nh = bottom; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropX = start.x; cropY = max(0, bottom - nh); cropW = nw; cropH = nh
            case .bottomLeft:
                let right = start.x + start.width
                var nw = min(cropW, right)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if start.y + nh > bundle.height { nh = bundle.height - start.y; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropX = max(0, right - nw); cropY = start.y; cropW = nw; cropH = nh
            case .bottomRight:
                var nw = min(cropW, bundle.width - cropX)
                var nh = max(minEdge, Int((Double(nw) / ratio).rounded()))
                if cropY + nh > bundle.height { nh = bundle.height - cropY; nw = max(minEdge, Int((Double(nh) * ratio).rounded())) }
                cropW = max(minEdge, nw); cropH = max(minEdge, nh)
            case .drawNew(let ax, let ay):
                let curX = min(max(0, Double((g.location.x - imgRect.minX) * scaleX)), Double(bundle.width))
                let curY = min(max(0, Double((g.location.y - imgRect.minY) * scaleY)), Double(bundle.height))
                let dx = curX - ax
                let dy = curY - ay
                let signX: Double = dx >= 0 ? 1.0 : -1.0
                let signY: Double = dy >= 0 ? 1.0 : -1.0
                let availW = signX > 0 ? (Double(bundle.width) - ax) : ax
                let availH = signY > 0 ? (Double(bundle.height) - ay) : ay
                var nw = max(Double(minEdge), min(abs(dx), availW))
                var nh = nw / ratio
                if nh > availH {
                    nh = max(Double(minEdge), availH)
                    nw = min(availW, nh * ratio)
                }
                let endX = ax + signX * nw
                let endY = ay + signY * nh
                cropX = max(0, Int(min(ax, endX).rounded(.down)))
                cropY = max(0, Int(min(ay, endY).rounded(.down)))
                cropW = max(minEdge, Int(abs(endX - ax).rounded()))
                cropH = max(minEdge, Int(abs(endY - ay).rounded()))
            }
            clampCrop(bundle: bundle)
        }
        let nowFull = currentCropRect(for: bundle).coversFullImage(width: bundle.width, height: bundle.height)
        scope = nowFull ? .full : .custom
        if !nowFull && !isCropCoordinatesExpanded { isCropCoordinatesExpanded = true }
        if nowFull && layout == .figureInset { layout = .composite }
    }

    private func buildMaskLayerSpecs() -> [ExportMaskLayerSpec] {
        guard showMasks, !model.maskLayers.isEmpty else { return [] }
        let chosen: [SegmentationMaskLayer]
        if let specificID = selectedMaskLayerID,
           let match = model.maskLayers.first(where: { $0.id == specificID }) {
            chosen = [match]
        } else {
            let visible = model.maskLayers.filter(\.isVisible)
            chosen = visible.isEmpty ? (model.activeMaskLayer.map { [$0] } ?? []) : visible
        }
        return chosen.map { layer in
            let eff32 = model.effectiveMask32Plane(for: layer)
            let resolvedColor: UInt32 = (chosen.count > 1 || model.customColoredMaskLayerIDs.contains(layer.id))
                ? layer.colorARGB
                : 0
            return ExportMaskLayerSpec(
                plane: eff32?.toUInt16TIFFPlane() ?? layer.effectivePlane(),
                mask32: eff32,
                colorARGB: resolvedColor,
                opacity: model.maskOpacity,
                style: maskRenderStyle
            )
        }
    }

    private func buildThresholdSpec(bundle: ChannelBundle) -> ExportThresholdSpec? {
        guard showThreshold && model.thresholdEnabled && !bundle.isLabelMask else { return nil }
        let activeROI = model.resolvedAnalysisROI
        let roiCrop: ExportCropRect? = activeROI.map { roi in
            let r = roi.bounds
            return ExportCropRect(
                x: Int(r.minX.rounded(.down)),
                y: Int(r.minY.rounded(.down)),
                width: max(1, Int(r.width.rounded(.up))),
                height: max(1, Int(r.height.rounded(.up)))
            ).clamped(toWidth: bundle.width, height: bundle.height)
        }
        return ExportThresholdSpec(
            channelIndex: model.thresholdChannelIndex,
            lower: model.thresholdLower,
            upper: model.thresholdUpper,
            mode: model.thresholdOverlayMode,
            opacity: model.thresholdOpacity,
            roiBounds: roiCrop,
            roiShape: activeROI
        )
    }

    private func buildPartnerSpec(bundle: ChannelBundle) -> ExportPartnerSpec? {
        let partnerDisplays: [ChannelDisplaySettings] = model.partnerChannelStates.map { st in
            ChannelDisplaySettings(
                blackPoint: st.blackPoint,
                whitePoint: st.whitePoint,
                gamma: st.gamma,
                tint: st.tint,
                lut: st.lut,
                isVisible: st.isVisible,
                customLUTName: st.customLUTName,
                customLUTPath: st.customLUTPath
            )
        }
        let partnerOpacities = model.partnerChannelStates.map(\.opacity)
        let useRawSibling = (model.compareBundle == nil && bundle.hasAnyRawSibling && (model.compareSource == .rawSibling || layout == .stageDifference))

        let mode: ExportPartnerMode? = {
            if layout == .stageDifference {
                return .difference(gain: model.diffGain)
            }
            if model.showPartnerBlink && model.compareBundle != nil {
                return .blinkPartner
            }
            switch model.activeCompare {
            case .off:
                if layout == .splitGrid && splitGridIncludePartner && model.compareBundle != nil {
                    return .partnerOverlay(opacity: model.partnerOverlayOpacity)
                }
                return nil
            case .wipe:
                return .wipe(position: model.wipePosition)
            case .anaglyph:
                return .anaglyph
            case .partnerOverlay:
                return .partnerOverlay(opacity: model.partnerOverlayOpacity)
            case .difference:
                return .difference(gain: model.diffGain)
            }
        }()

        guard let mode else { return nil }
        let activeAffineFit: Affine2DFitResult? = (model.partnerLiveWarpMode == .landmarkAffine
            || (model.partnerLiveWarpMode == .landmarkTPS && model.activeWarpField == nil))
            ? model.lastAffineFit
            : nil
        return ExportPartnerSpec(
            mode: mode,
            partnerNudge: model.partnerNudge,
            partnerChannelDisplay: partnerDisplays,
            partnerChannelOpacities: partnerOpacities,
            useRawSiblingAsPartner: useRawSibling,
            fullImageWidth: bundle.width,
            fullImageHeight: bundle.height,
            warpField: model.isPartnerWarpFieldActive ? model.activeWarpField : nil,
            affineFit: activeAffineFit
        )
    }

    private func formatRulerBadge(_ m: (px: Double, um: Double?, angle: Double), widthPx: Int) -> String {
        var parts: [String] = []
        if let um = m.um {
            parts.append(um >= 100 ? String(format: "%.1f µm", um) : String(format: "%.2f µm", um))
        }
        parts.append(String(format: "%.1f px", m.px))
        if widthPx > 1 { parts.append("w=\(widthPx)") }
        parts.append(String(format: "%.1f°", m.angle))
        return parts.joined(separator: " · ")
    }

    private func buildConfig(bundle: ChannelBundle) -> ExportConfiguration {
        let crop = isCropped(bundle: bundle) ? currentCropRect(for: bundle) : nil
        let cellFilterMode: Int = switch model.spotCellFilter {
        case .all: 0
        case .inCell: 1
        case .outsideCell: 2
        }
        let activeCompHighlightIDs: Set<Int>? = {
            guard !model.spotCompartmentHighlightIDs.isEmpty else { return nil }
            if let targetRunID = model.spotCompartmentHighlightRunID,
               let activeRunID = model.activeSpotiflowRun?.id,
               targetRunID != activeRunID {
                return nil
            }
            return model.spotCompartmentHighlightIDs
        }()
        let colocAllowed: Set<Int>? = {
            let colocIDs: Set<Int>? = (model.spotColocOnlyOverlay && !model.spotColocHighlightIDs.isEmpty)
                ? model.spotColocHighlightIDs : nil
            switch (colocIDs, activeCompHighlightIDs) {
            case let (c?, h?):
                return c.intersection(h)
            case let (c?, nil):
                return c
            case let (nil, h?):
                return h
            case (nil, nil):
                return nil
            }
        }()
        let rulerLbl: String? = model.rulerMeasurement.map { formatRulerBadge($0, widthPx: model.rulerLineWidthPx) }
        let visibleROIs = model.managedROIs.filter(\.isVisible)
        let liveSpotLayers: [ExportSpotLayerSpec] = showSpotiflow
            ? model.buildLiveSpotLayerSpecs(ignoringImageSync: false)
            : []
        let hasSpotsForExport = !liveSpotLayers.isEmpty || (model.effectiveSpotiflow?.spots.isEmpty == false)

        var cfg = ExportConfiguration(
            layout: layout,
            format: format,
            cropRect: crop,
            showRaw: model.showRaw,
            showClipOverlay: showClipOverlay && !bundle.isLabelMask,
            showMasks: showMasks && (!model.maskLayers.isEmpty || bundle.hasMaskOverlay || bundle.isLabelMask),
            showScaleBar: showScaleBar && bundle.hasValidCalibration,
            scaleBarCorner: scaleBarCorner,
            showScaleBarLabel: showScaleBarLabel,
            showStitchSeams: showStitchSeams && (crop == nil || layout == .figureInset),
            showSpotiflow: showSpotiflow && hasSpotsForExport,
            spotProbThreshold: model.spotProbThreshold,
            spotChannelThresholds: model.spotChannelThresholds,
            hiddenSpotChannels: model.effectiveSpotiflow.map { model.effectiveHiddenSpotChannelLabels(for: $0) } ?? [],
            overrideSpotiflow: model.effectiveSpotiflow,
            spotCellFilterMode: cellFilterMode,
            spotColocAllowedIDs: colocAllowed,
            showChannelLabels: showChannelLabels,
            showChannelLegend: showChannelLegend && !bundle.isLabelMask && !bundle.isStandardRGB,
            channelLegendCorner: channelLegendPlacement.corner ?? channelLegendCorner,
            customChannelNames: customChannelNames,
            outputScale: outputScale,
            maxOutputEdge: maxOutputEdge,
            dpi: dpi,
            saveRecipeSidecar: saveRecipeSidecar,
            diffGain: model.diffGain,
            labelSize: labelSize,
            splitGridVisibleOnly: splitGridVisibleOnly,
            splitGridIncludePartner: splitGridIncludePartner,
            raw16PreserveAllChannels: raw16PreserveAllChannels,
            maskLayers: buildMaskLayerSpecs(),
            showManagedROIs: showManagedROIs && !visibleROIs.isEmpty,
            managedROIs: showManagedROIs ? visibleROIs : [],
            showROILabels: showROILabels,
            thresholdOverlay: buildThresholdSpec(bundle: bundle),
            showRuler: showRuler && model.ruler != nil,
            rulerStart: showRuler ? model.ruler?.start : nil,
            rulerEnd: showRuler ? model.ruler?.end : nil,
            rulerWidthPx: model.rulerLineWidthPx,
            rulerLabel: rulerLbl,
            partnerSpec: buildPartnerSpec(bundle: bundle)
        )
        cfg.externalTileHeaders = externalTileHeaders
        cfg.showColorbarLegend = showColorbarLegend && hasScientificLUT(in: bundle) && !bundle.isLabelMask && !bundle.isStandardRGB
        cfg.spotLayers = liveSpotLayers
        cfg.manualHiddenSpotChannels = model.hiddenSpotChannels
        cfg.insetZoomConnectors = insetZoomConnectors
        cfg.channelLegendPlacement = channelLegendPlacement
        cfg.scaleBarInExternalStrip = scaleBarInExternalStrip
        cfg.figureBackground = figureBackground
        return cfg
    }

    private static func stripOverlaysForRaw16Preview(_ cfg: inout ExportConfiguration) {
        cfg.format = .png
        cfg.showScaleBar = false
        cfg.scaleBarInExternalStrip = false
        cfg.showChannelLegend = false
        cfg.channelLegendPlacement = nil
        cfg.showChannelLabels = false
        cfg.showColorbarLegend = false
        cfg.insetZoomConnectors = false
        cfg.showMasks = false
        cfg.maskLayers = []
        cfg.showManagedROIs = false
        cfg.managedROIs = []
        cfg.showStitchSeams = false
        cfg.showSpotiflow = false
        cfg.spotLayers = []
        cfg.showClipOverlay = false
        cfg.thresholdOverlay = nil
        cfg.showRuler = false
        cfg.rulerStart = nil
        cfg.rulerEnd = nil
        cfg.partnerSpec = nil
    }

    private func scheduleOutputPreview() {
        guard studioMode == .imageFigure, stageTab == .preview, let bundle = model.bundle else { return }
        previewToken += 1
        let token = previewToken
        var cfg = buildConfig(bundle: bundle)
        let isRaw16 = (cfg.format == .rawTIFF16)
        if isRaw16 {
            Self.stripOverlaysForRaw16Preview(&cfg)
        }
        if cfg.layout == .individualChannels {
            if !bundle.isLabelMask && bundle.channels.count >= 2 {
                cfg.layout = .splitGrid
                cfg.splitGridIncludePartner = false
                if isRaw16 {
                    cfg.splitGridVisibleOnly = !raw16PreserveAllChannels
                }
                cfg.showChannelLabels = true
                cfg.externalTileHeaders = true
                let chosenIndices: [Int] = {
                    if cfg.splitGridVisibleOnly {
                        let vis = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
                        if !vis.isEmpty { return vis }
                    }
                    return Array(bundle.channels.indices)
                }()
                let ext = format.fileExtension
                var previewNames = cfg.customChannelNames
                for idx in chosenIndices {
                    let ch = bundle.channels[idx]
                    let custom = cfg.customChannelNames[idx]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayLabel = (custom?.isEmpty == false ? custom! : ch.label)
                    let slug = FilenameSlugifier.slug(from: displayLabel, fallback: "ch")
                    previewNames[idx] = "\(displayLabel) (_C\(idx + 1)_\(slug).\(ext))"
                }
                cfg.customChannelNames = previewNames
            } else {
                cfg.layout = .composite
            }
        }
        cfg.maxOutputEdge = min(cfg.maxOutputEdge ?? 1200, 1200)
        let immutableCfg = cfg
        let partner = model.compareBundle
        isRenderingPreview = true
        Task {
            let img = await Task.detached(priority: .userInitiated) {
                try? HeadlessExporter.renderConfiguredCGImage(bundle: bundle, partner: partner, config: immutableCfg)
            }.value
            await MainActor.run {
                guard previewToken == token else { return }
                isRenderingPreview = false
                outputPreviewImage = img
                onPreviewReady?()
            }
        }
    }

    private func cropDimensionReadout(bundle: ChannelBundle) -> String {
        let c = currentCropRect(for: bundle)
        if let umX = bundle.physicalSizeXUm, umX.isFinite, umX > 0 {
            let umY = bundle.physicalSizeYUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? umX
            return String(format: "%d × %d px (%.1f × %.1f µm)", c.width, c.height, Double(c.width) * umX, Double(c.height) * umY)
        }
        return "\(c.width) × \(c.height) px"
    }

    private var activeFigureComposerSeedCropRect: CGRect? {
        guard let b = model.bundle, isCropped(bundle: b) else { return nil }
        let c = currentCropRect(for: b)
        return CGRect(x: CGFloat(c.x), y: CGFloat(c.y), width: CGFloat(c.width), height: CGFloat(c.height))
    }

    private func outputResolutionDetailLine(bundle: ChannelBundle) -> String {
        let cfg = buildConfig(bundle: bundle)
        let pred = HeadlessExporter.predictedOutputLayout(
            bundle: bundle,
            partner: model.compareBundle,
            config: cfg
        )
        let isClampedByMaxEdge: Bool = {
            guard cfg.maxOutputEdge != nil else { return false }
            var unclampedCfg = cfg
            unclampedCfg.maxOutputEdge = nil
            let unclamped = HeadlessExporter.predictedOutputLayout(
                bundle: bundle,
                partner: model.compareBundle,
                config: unclampedCfg
            )
            return pred.width < unclamped.width || pred.height < unclamped.height
        }()
        let clampNote = isClampedByMaxEdge ? " · clamped by Max Edge" : ""
        let perFileNote = layout == .individualChannels ? " / file" : ""
        return "Output \(Fmt.grouped(pred.width)) × \(Fmt.grouped(pred.height)) px\(perFileNote) · \(dpi) DPI\(clampNote)"
    }

    private func predictedExportLayout(for bundle: ChannelBundle) -> PredictedOutputLayout {
        HeadlessExporter.predictedOutputLayout(
            bundle: bundle,
            partner: model.compareBundle,
            config: buildConfig(bundle: bundle)
        )
    }

    private func outputSummaryLine(bundle: ChannelBundle) -> String {
        let pred = predictedExportLayout(for: bundle)
        let visibleCount = bundle.channels.filter(\.display.isVisible).count
        let effectiveVisibleCount = visibleCount > 0 ? visibleCount : bundle.channels.count
        if format == .rawTIFF16 {
            let chCount = raw16PreserveAllChannels ? bundle.channels.count : effectiveVisibleCount
            let perFileTag = layout == .individualChannels ? " per file" : ""
            let files = layout == .individualChannels ? "\(chCount) \(chCount == 1 ? "file" : "files")" : "1 multi-page file"
            return "Lossless 16-bit uint16 · \(pred.width) × \(pred.height) px\(perFileTag) · \(chCount) ch · \(files)"
        }
        if layout == .splitGrid {
            let gridTag: String
            if let cols = pred.gridCols, let rows = pred.gridRows, cols > 0, rows > 0 {
                gridTag = "\(layout.rawValue) (\(cols)×\(rows))"
            } else {
                gridTag = layout.rawValue
            }
            return "\(gridTag) · \(format.rawValue) · \(pred.width) × \(pred.height) px · \(dpi) DPI"
        }
        if layout == .individualChannels {
            let chCount = splitGridVisibleOnly ? effectiveVisibleCount : bundle.channels.count
            let fileCount = chCount + 1
            return "\(layout.rawValue) · \(format.rawValue) · \(pred.width) × \(pred.height) px per file · \(dpi) DPI · \(fileCount) \(fileCount == 1 ? "file" : "files")"
        }
        return "\(layout.rawValue) · \(format.rawValue) · \(pred.width) × \(pred.height) px · \(dpi) DPI"
    }

    private func exportButtonTitle(bundle: ChannelBundle) -> String {
        if layout == .individualChannels {
            let visible = bundle.channels.filter(\.display.isVisible)
            let rawCh = raw16PreserveAllChannels ? bundle.channels.count : (visible.isEmpty ? bundle.channels.count : visible.count)
            let displayCh = splitGridVisibleOnly ? (visible.isEmpty ? bundle.channels.count : visible.count) : bundle.channels.count
            let n = format == .rawTIFF16 ? rawCh : (displayCh + 1)
            return "Export \(n) \(n == 1 ? "File" : "Files")…"
        }
        return "Export \(format.rawValue)…"
    }

    // MARK: - One-Click Export Presets

    private func applyPublicationFigurePreset(bundle: ChannelBundle) {
        studioMode = .imageFigure
        format = .png
        dpi = 300
        showScaleBar = bundle.hasValidCalibration
        scaleBarCorner = .bottomRight
        showScaleBarLabel = true
        scaleBarInExternalStrip = true
        showChannelLegend = !bundle.isLabelMask && !bundle.isStandardRGB && !(layout == .splitGrid && showChannelLabels)
        channelLegendPlacement = .bottomStrip
        channelLegendCorner = .topLeft
        showChannelLabels = true
        externalTileHeaders = true
        showColorbarLegend = hasScientificLUT(in: bundle) && !bundle.isLabelMask && !bundle.isStandardRGB
        labelSize = .standard
        stageTab = .preview
        scheduleOutputPreview()
        let msg = "Applied Pub Figure preset (PNG · 300 DPI · Footer Strip)"
        statusBanner = msg
        model.flashStatus(msg)
    }

    private func applyFullBundlePreset() {
        studioMode = .dataStats
        var fullKinds = Set(DataStatsDatasetKind.allCases)
        if effectiveExportColocalizations.isEmpty {
            fullKinds.remove(.colocalization)
        }
        selectedDataKinds = fullKinds
        includeManifestJSON = true
        refreshDataPreview()
        let msg = "Selected Full Data Bundle"
        statusBanner = msg
        model.flashStatus(msg)
    }

    private func exportFijiPackFolder(bundle: ChannelBundle) {
        guard model.bundle != nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Export Fiji Pack"
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = bundle.sourceDirectory
        guard panel.runModal() == .OK, let parentDir = panel.url else { return }

        let slug = FilenameSlugifier.slug(from: bundle.title, fallback: "fieldglass", maxLength: 64)
        let packFolder = parentDir.appendingPathComponent("\(slug)_fiji_pack", isDirectory: true)
        let showRawSnap = model.showRaw
        let channelNamesSnap = customChannelNames
        let fijiSelection = DataExportSelection(
            includedKinds: [.roiSetZip, .roiCoordinates, .maskTIFFs, .spotDetections],
            includeTidyLongFormROI: false,
            includeManifest: false,
            selectedMaskLayerIDs: nil,
            customChannelNames: channelNamesSnap,
            summaryConfig: model.sharedSummaryConfig,
            selectedSpotLayerIDs: nil,
            selectedROIIDs: nil,
            compartmentConfig: nil
        )
        isExporting = true
        errorBanner = nil
        Task { @MainActor in
            do {
                let precomputedMaskPx = await ExportDataBridge.resolveActiveMaskPositivePixelsAsync(for: model)
                guard let input = buildExportInputForStudio(precomputedMaskPositivePixels: precomputedMaskPx) else {
                    isExporting = false
                    return
                }
                let writtenCount = try await Task.detached(priority: .userInitiated) { () throws -> Int in
                    try FileManager.default.createDirectory(at: packFolder, withIntermediateDirectories: true)
                    let rawTIFFURL = packFolder.appendingPathComponent("\(slug)_raw16.tif")
                    try HeadlessExporter.writeRaw16BitTIFF(
                        bundle: bundle,
                        to: rawTIFFURL,
                        showRaw: showRawSnap,
                        preserveAllChannels: true,
                        customChannelNames: channelNamesSnap
                    )
                    let extras = try DataStatsExporter.exportBundle(
                        input: input,
                        selection: fijiSelection,
                        to: packFolder
                    )
                    return 1 + extras.count
                }.value
                await MainActor.run {
                    isExporting = false
                    let msg = "Exported Fiji Pack (\(writtenCount) file\(writtenCount == 1 ? "" : "s")) → \(packFolder.lastPathComponent)/"
                    statusBanner = msg
                    model.flashStatus(msg)
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorBanner = error.localizedDescription
                    model.errorMessage = "Fiji Pack export failed: \(error.localizedDescription)"
                }
            }
        }
    }

    private func copyConfiguredToClipboard(bundle: ChannelBundle) {
        var cfg = buildConfig(bundle: bundle)
        let isRaw16 = (cfg.format == .rawTIFF16)
        if isRaw16 {
            Self.stripOverlaysForRaw16Preview(&cfg)
        }
        if cfg.layout == .individualChannels {
            if !bundle.isLabelMask && bundle.channels.count >= 2 {
                cfg.layout = .splitGrid
                cfg.splitGridIncludePartner = false
                if isRaw16 {
                    cfg.splitGridVisibleOnly = !raw16PreserveAllChannels
                }
                cfg.showChannelLabels = true
                cfg.externalTileHeaders = true
            } else {
                cfg.layout = .composite
            }
        }
        let finalCfg = cfg
        let targetDPI = Double(dpi)
        let displayDPI = dpi
        let partner = model.compareBundle
        isExporting = true
        errorBanner = nil
        Task {
            do {
                let (pngData, w, h) = try await Task.detached(priority: .userInitiated) { () throws -> (Data, Int, Int) in
                    let img = try HeadlessExporter.renderConfiguredCGImage(bundle: bundle, partner: partner, config: finalCfg)
                    guard let data = HeadlessExporter.encodePNGData(img, dpi: targetDPI) else {
                        throw FieldglassError.exportFailed("PNG encoding failed.")
                    }
                    return (data, img.width, img.height)
                }.value
                await MainActor.run {
                    isExporting = false
                    statusBanner = "Copied \(w) × \(h) PNG (\(displayDPI) DPI)"
                    ClipboardAndSaveHelper.copyData(
                        pngData,
                        type: .png,
                        status: "Copied \(w) × \(h) PNG (\(displayDPI) DPI) to clipboard",
                        model: model
                    )
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    private func runExportSavePanel(bundle: ChannelBundle) {
        let cfg = buildConfig(bundle: bundle)
        let panel = NSSavePanel()
        panel.title = layout == .individualChannels ? "Export Per-Channel Files (Choose Base Name)" : "Export \(layout.rawValue) (\(format.rawValue))"
        panel.allowedContentTypes = [format.utType]
        panel.canCreateDirectories = true
        panel.directoryURL = bundle.sourceDirectory

        var suffixParts: [String] = []
        switch layout {
        case .composite: suffixParts.append(format == .rawTIFF16 ? "16bit" : (model.showRaw ? "raw" : "composite"))
        case .splitGrid: suffixParts.append("split_grid")
        case .figureInset: suffixParts.append("inset")
        case .individualChannels: suffixParts.append("channels")
        case .stageDifference: suffixParts.append("residual")
        }
        if let crop = cfg.cropRect {
            suffixParts.append("crop_\(crop.width)x\(crop.height)")
        }
        let safeBase = FilenameSlugifier.slug(from: bundle.title, fallback: "fieldglass", maxLength: 64)
        let stem = "\(safeBase)_\(suffixParts.joined(separator: "_"))"
        panel.nameFieldStringValue = "\(stem).\(format.fileExtension)"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        let partner = model.compareBundle
        isExporting = true
        errorBanner = nil
        Task {
            do {
                let written = try await Task.detached(priority: .userInitiated) {
                    try HeadlessExporter.exportConfigured(bundle: bundle, partner: partner, config: cfg, to: outURL)
                }.value
                await MainActor.run {
                    isExporting = false
                    let msg = written.count == 1
                        ? "Exported \(written[0].lastPathComponent)"
                        : "Exported \(written.count) files to \(outURL.deletingLastPathComponent().lastPathComponent)/"
                    statusBanner = msg
                    model.flashStatus(msg)
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    // MARK: - Multi-FOV Figure Composer & Self-Contained Lab Notebook HTML Report

    private func openFigureComposerFromStudio(bundle: ChannelBundle) {
        var seeds: [URL] = []
        var seen = Set<String>()

        let activeURLs = bundle.sourceURLs.isEmpty
            ? bundle.channels.map(\.plane.url)
            : bundle.sourceURLs
        let reserveMultiFileSiblings = activeURLs.count > 1

        func appendIfNew(_ url: URL, knownSiblings: [URL]? = nil) {
            let std = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard !seen.contains(std) else { return }
            let siblings: [URL] = {
                if let knownSiblings, !knownSiblings.isEmpty { return knownSiblings }
                let ext = url.pathExtension.lowercased()
                if reserveMultiFileSiblings && (ext == "tif" || ext == "tiff" || ext == "btf" || ext == "tf8") {
                    return ChannelLoader.findSiblingChannelURLs(for: url)
                }
                return [url]
            }()
            for sibling in siblings {
                seen.insert(sibling.standardizedFileURL.resolvingSymlinksInPath().path)
            }
            seen.insert(std)
            seeds.append(siblings.first ?? url)
        }

        if let cur = activeURLs.first {
            appendIfNew(cur, knownSiblings: activeURLs)
        }
        let manifest = model.folderTriageManifest
        for url in model.folderTIFFs where seeds.count < 4 {
            if manifest.entry(for: url).flag == .picked {
                appendIfNew(url)
            }
        }
        if seeds.count < 4, !model.folderTIFFs.isEmpty {
            let startIdx = model.folderIndex ?? 0
            for offset in 1..<model.folderTIFFs.count where seeds.count < 4 {
                appendIfNew(model.folderTIFFs[(startIdx + offset) % model.folderTIFFs.count])
            }
        }
        model.openFigureComposer(seedURLs: seeds)
    }

    private func exportLabNotebookHTMLReport(bundle: ChannelBundle) {
        guard !isExportingLabReport else { return }

        let safeBase = FilenameSlugifier.slug(from: bundle.title, fallback: "fieldglass", maxLength: 64)
        let panel = NSSavePanel()
        panel.title = "Export Self-Contained Lab Notebook Report (HTML)"
        panel.allowedContentTypes = [.html]
        panel.canCreateDirectories = true
        panel.directoryURL = bundle.sourceDirectory
        panel.nameFieldStringValue = "\(safeBase)_lab_report.html"
        guard panel.runModal() == .OK, let outURL = panel.url else { return }

        // Snapshot live state cleanly on MainActor before off-main rendering & quantification
        var snapshotCfg = buildConfig(bundle: bundle)
        snapshotCfg.format = .png
        snapshotCfg.layout = .composite
        snapshotCfg.cropRect = nil
        snapshotCfg.outputScale = 1
        snapshotCfg.maxOutputEdge = 1600
        let finalSnapshotCfg = snapshotCfg

        let partner = model.compareBundle
        let showRawSnap = model.showRaw
        let dataInput = buildExportInputForStudio()
        let dataSelection = buildDataSelection()
        let allExportROIs = model.effectiveExportROIs()
        let visibleROIs = allExportROIs.filter(\.isVisible)
        let visibleROIIDs = Set(visibleROIs.map(\.id))
        let cachedROIs = model.roiMeasurements.filter { visibleROIIDs.contains($0.roiID) }
        let activeMaskLayer = model.activeMaskLayer
        let activeMask32 = model.activeMask32Plane(for: bundle)
        let bgMeans: [Int: Double] = model.hasBackgroundROI ? model.backgroundMeanByChannel : [:]
        let colocs: [ColocalizationResult] = {
            guard !colocExcludedFromExport else { return [] }
            let eff = effectiveExportColocalizations
            if !eff.isEmpty { return eff }
            return model.lastColocalization.map { [$0] } ?? []
        }()
        let cellCounters = model.cellCounterSummaries
        let counterClassNamesSnap = model.counterClassNames
        let partnerTransform = model.activePartnerSamplingTransform
        let partnerTransformSummary: String? = partner != nil ? partnerTransform.summaryDescription : nil
        let activeSpots = dataInput?.spots ?? []
        let spotRuns = dataInput?.spotRuns ?? []
        let spotRadiusPx = model.spotOverlapRadiusPx
        let customNamesSnap = customChannelNames
        let imagePixelGen = model.imagePixelGeneration
        let spotProbThreshold = model.spotProbThreshold
        let spotCurationVersion = model.spotCurationVersion
        let spotChannelThresholds = model.spotChannelThresholds
        let snapPxX = bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil
        let snapPxY = bundle.hasValidCalibration ? bundle.effectivePhysicalSizeYUm : nil
        let expectedActiveMaskFP: String? = activeMaskLayer.map {
            DataStatsExporter.maskStatsFingerprint(
                for: $0,
                bundle: bundle,
                showRaw: showRawSnap,
                spots: activeSpots,
                imagePixelGeneration: imagePixelGen,
                physicalSizeXUm: snapPxX,
                physicalSizeYUm: snapPxY,
                spotCurationVersion: spotCurationVersion,
                spotChannelThresholds: spotChannelThresholds,
                partnerTransformSummary: partnerTransformSummary
            )
        }
        let validCachedMaskStats: MaskStatsSummary? = {
            guard model.maskStatsScope == .fullImage,
                  let cached = model.lastMaskStats,
                  cached.scopeLabel == "Full Image",
                  let layer = activeMaskLayer,
                  let expectedFP = expectedActiveMaskFP,
                  let providedFP = model.lastMaskStatsFingerprint,
                  providedFP == expectedFP,
                  cached.layerName == layer.name,
                  !cached.objects.isEmpty,
                  cached.objectCount == layer.activeObjectCount,
                  cached.channelLabels == bundle.channels.map(\.label) else {
                return nil
            }
            let activeFlagged = layer.flaggedCellIDs.subtracting(layer.excludedCellIDs)
            let cachedFlagged = Set(cached.objects.filter(\.isFlagged).map(\.id))
            guard cached.objects.filter(\.isFlagged).count == activeFlagged.count,
                  cachedFlagged == activeFlagged else {
                return nil
            }
            if !layer.excludedCellIDs.isEmpty,
               cached.objects.contains(where: { layer.excludedCellIDs.contains($0.id) }) {
                return nil
            }
            if let firstObj = cached.objects.first {
                for ch in firstObj.channels {
                    let expectedBG = bgMeans[ch.channelIndex]
                    switch (ch.backgroundMean, expectedBG) {
                    case (nil, nil):
                        continue
                    case let (a?, b?):
                        if abs(a - b) > 1e-6 { return nil }
                    default:
                        return nil
                    }
                }
            } else if !bgMeans.isEmpty {
                return nil
            }
            return cached
        }()
        let validCachedROIs: [ROIMeasurementResult] = {
            guard !visibleROIs.isEmpty,
                  cachedROIs.count == visibleROIs.count,
                  let providedROIFP = model.lastROIMeasurementsFingerprint else {
                return []
            }
            let cachedByID = Dictionary(uniqueKeysWithValues: cachedROIs.map { ($0.roiID, $0) })
            for roi in visibleROIs {
                guard let m = cachedByID[roi.id],
                      m.roiName == roi.name,
                      m.isFlagged == roi.isFlagged,
                      m.isBackground == roi.isBackground,
                      m.roiType == roi.type else {
                    return []
                }
                for ch in m.channels where !ch.isPartner {
                    let expectedBG = bgMeans[ch.channelIndex]
                    switch (ch.backgroundMean, expectedBG) {
                    case (nil, nil):
                        continue
                    case let (a?, b?):
                        if abs(a - b) > 1e-6 { return [] }
                    default:
                        return []
                    }
                }
            }
            let expectedAllFP = DataStatsExporter.roiMeasurementsFingerprint(
                rois: allExportROIs,
                imagePixelGeneration: imagePixelGen,
                showRaw: showRawSnap,
                maskFingerprint: expectedActiveMaskFP,
                spotCount: activeSpots.count,
                spotThreshold: spotProbThreshold,
                physicalSizeXUm: snapPxX,
                physicalSizeYUm: snapPxY,
                spotCurationVersion: spotCurationVersion,
                spotChannelThresholds: spotChannelThresholds,
                partnerTransformSummary: partnerTransformSummary
            )
            let expectedVisibleFP = DataStatsExporter.roiMeasurementsFingerprint(
                rois: visibleROIs,
                imagePixelGeneration: imagePixelGen,
                showRaw: showRawSnap,
                maskFingerprint: expectedActiveMaskFP,
                spotCount: activeSpots.count,
                spotThreshold: spotProbThreshold,
                physicalSizeXUm: snapPxX,
                physicalSizeYUm: snapPxY,
                spotCurationVersion: spotCurationVersion,
                spotChannelThresholds: spotChannelThresholds,
                partnerTransformSummary: partnerTransformSummary
            )
            guard providedROIFP == expectedAllFP || providedROIFP == expectedVisibleFP else {
                return []
            }
            return cachedROIs
        }()

        let filePath = (bundle.sourceURLs.first ?? bundle.channels.first?.plane.url)?.path ?? bundle.sourceDirectory.path
        let fileFormat = bundle.fileFormat ?? "TIFF"
        let bitDepthSummary: String = {
            guard let meta = bundle.channels.first?.plane.metadata else { return "16-bit uint16" }
            if bundle.isStandardRGB { return "\(meta.bitsPerSample)-bit RGB" }
            return "\(meta.bitsPerSample)-bit \(meta.intensityCalibration.sourceType)"
        }()
        let sourceStage: String = {
            if showRawSnap { return "Raw" }
            if let stage = bundle.dipsInfo?.stageName, !stage.isEmpty { return stage }
            return bundle.hasAnyRawSibling ? "Corrected" : "Source"
        }()
        let zSpacingUm = bundle.stackDimensions?.spacingZUm ?? model.manualCalibrationZUm
        let notesText = dataInput?.exportProvenanceNote

        let channelSummaries: [(index: Int, label: String, wavelengthNm: Int?, black: UInt16, white: UInt16, gamma: Double, lut: String, visible: Bool)] =
            bundle.channels.map { ch in
                let rawCustom = customNamesSnap[ch.index]?.trimmingCharacters(in: .whitespacesAndNewlines)
                let label = (rawCustom?.isEmpty == false ? rawCustom! : ch.label)
                let lutName: String = {
                    if let custom = ch.display.customLUTName, !custom.isEmpty {
                        return custom
                    }
                    if ch.display.lut == .tint {
                        let r = Int((min(1, max(0, ch.display.tint.r)) * 255).rounded())
                        let g = Int((min(1, max(0, ch.display.tint.g)) * 255).rounded())
                        let b = Int((min(1, max(0, ch.display.tint.b)) * 255).rounded())
                        return String(format: "Tint (#%02X%02X%02X)", r, g, b)
                    }
                    return ch.display.lut.shortLabel
                }()
                return (
                    index: ch.index,
                    label: label,
                    wavelengthNm: ch.wavelengthNm,
                    black: ch.display.blackPoint,
                    white: ch.display.whitePoint,
                    gamma: Double(ch.display.gamma),
                    lut: lutName,
                    visible: ch.display.isVisible
                )
            }

        isExportingLabReport = true
        errorBanner = nil

        Task { @MainActor in
            do {
                let precomputedMaskPx = await ExportDataBridge.resolveActiveMaskPositivePixelsAsync(for: model)
                let resolvedDataInput: DataExportInput? = {
                    guard let precomputedMaskPx, let base = dataInput, base.csrDomainAreaPx == nil else {
                        return dataInput
                    }
                    return buildExportInputForStudio(precomputedMaskPositivePixels: precomputedMaskPx) ?? base
                }()
                try await Task.detached(priority: .userInitiated) { () throws in
                    // 1. Render annotated composite Retina snapshot
                    let snapshotPNG: Data? = {
                        guard let img = try? HeadlessExporter.renderConfiguredCGImage(
                            bundle: bundle,
                            partner: partner,
                            config: finalSnapshotCfg
                        ) else {
                            return nil
                        }
                        return HeadlessExporter.encodePNGData(img, dpi: 144.0)
                    }()

                    // 2. Live Channel Optical QC
                    let qcReports = bundle.isLabelMask
                        ? []
                        : ImageQCEngine.analyzeBundle(bundle, useRaw: showRawSnap)

                    // 3. ROI Measurements (including BG-subtracted CTCF)
                    let finalROIs: [ROIMeasurementResult] = {
                        if !validCachedROIs.isEmpty {
                            return validCachedROIs
                        }
                        guard !visibleROIs.isEmpty else { return [] }
                        let effectiveMask16 = activeMaskLayer?.effectivePlane() ?? bundle.maskPlane
                        return ROIMeasurementEngine.measure(
                            rois: visibleROIs,
                            in: bundle,
                            partner: partner,
                            showRaw: showRawSnap,
                            maskPlane: effectiveMask16,
                            mask32: activeMask32,
                            spots: activeSpots.isEmpty ? nil : activeSpots,
                            partnerTransform: partnerTransform
                        )
                    }()

                    // 4. Mask Quantification (including BG-subtracted CTCF)
                    let finalMaskStats: MaskStatsSummary? = {
                        if let cached = validCachedMaskStats { return cached }
                        guard let layer = activeMaskLayer else { return nil }
                        let bgParam: [Int: Double]? = bgMeans.isEmpty ? nil : bgMeans
                        if let m32 = activeMask32, m32.width == bundle.width, m32.height == bundle.height {
                            return MaskStatsEngine.extract(
                                maskPlane32: m32,
                                layerName: layer.name,
                                bundle: bundle,
                                showRaw: showRawSnap,
                                spots: activeSpots.isEmpty ? nil : activeSpots,
                                excludedIDs: layer.excludedCellIDs,
                                flaggedIDs: layer.flaggedCellIDs,
                                backgroundMeanByChannel: bgParam,
                                cellClasses: layer.cellClasses,
                                counterClassNames: counterClassNamesSnap
                            )
                        }
                        return MaskStatsEngine.extract(
                            maskPlane: layer.plane,
                            layerName: layer.name,
                            bundle: bundle,
                            showRaw: showRawSnap,
                            spots: activeSpots.isEmpty ? nil : activeSpots,
                            excludedIDs: layer.excludedCellIDs,
                            flaggedIDs: layer.flaggedCellIDs,
                            backgroundMeanByChannel: bgParam,
                            cellClasses: layer.cellClasses,
                            counterClassNames: counterClassNamesSnap
                        )
                    }()

                    // 5. Spots, Overlaps & Spatial Compartments summary lines
                    var spotLines: [String] = []
                    if !activeSpots.isEmpty {
                        if spotRuns.count > 1 {
                            for run in spotRuns {
                                spotLines.append("Layer \(run.name): \(run.dataset.spots.count) spots")
                            }
                        }
                        var byChannel: [String: Int] = [:]
                        for sp in activeSpots {
                            let key = sp.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                            let resolved = key.isEmpty
                                ? (sp.wavelengthNm.flatMap { $0 > 0 ? "\($0) nm" : nil } ?? "Unassigned")
                                : key
                            byChannel[resolved, default: 0] += 1
                        }
                        for key in byChannel.keys.sorted() {
                            if let cnt = byChannel[key] {
                                spotLines.append("Channel \(key): \(cnt) spots")
                            }
                        }
                        if let dIn = resolvedDataInput {
                            if let comp = dIn.precomputedCompartmentAnalysis
                                ?? DataStatsExporter.resolvedCompartmentAnalysis(for: dIn, selection: dataSelection),
                               !comp.countsByCompartment.isEmpty {
                                for entry in comp.countsByCompartment {
                                    spotLines.append("Compartment (\(entry.compartment)): \(entry.count) spots")
                                }
                            }
                            if let ov = DataStatsExporter.resolvedSpotOverlapAnalysis(for: dIn, selection: dataSelection),
                               !ov.combinations.isEmpty {
                                let radiusStr = ov.radiusNm.map { String(format: "%.0f nm", $0) }
                                    ?? String(format: "%.1f px", spotRadiusPx)
                                spotLines.append("Multi-color overlap clusters (r ≤ \(radiusStr)): \(ov.clusters.count) clusters")
                                for combo in ov.combinations.prefix(6) {
                                    let enrich = combo.enrichmentRatio.map { String(format: " (%.2f× CSR)", $0) } ?? ""
                                    spotLines.append("Overlap \(combo.signature): \(combo.clusterCount) clusters\(enrich)")
                                }
                            }
                        }
                    }

                    let input = LabReportInput(
                        title: bundle.title,
                        filePath: filePath,
                        generatedAt: Date(),
                        widthPx: bundle.width,
                        heightPx: bundle.height,
                        originalWidthPx: bundle.originalWidth ?? bundle.width,
                        originalHeightPx: bundle.originalHeight ?? bundle.height,
                        overviewDownsampleFactor: bundle.overviewDownsampleFactor,
                        physicalSizeXUm: bundle.hasValidCalibration ? bundle.physicalSizeXUm : nil,
                        physicalSizeYUm: bundle.hasValidCalibration ? bundle.effectivePhysicalSizeYUm : nil,
                        physicalSizeZUm: zSpacingUm,
                        fileFormat: fileFormat,
                        bitDepthSummary: bitDepthSummary,
                        sourceStage: sourceStage,
                        partnerTransformSummary: partnerTransformSummary,
                        channelSummaries: channelSummaries,
                        snapshotPNGData: snapshotPNG,
                        qcReports: qcReports,
                        roiMeasurements: finalROIs,
                        maskStats: finalMaskStats,
                        colocalizations: colocs,
                        cellCounterSummaries: cellCounters,
                        spotTotalCount: activeSpots.count,
                        spotSummaryLines: spotLines,
                        notes: notesText
                    )
                    let html = LabReportGenerator.generateHTML(input)
                    try html.write(to: outURL, atomically: true, encoding: .utf8)
                }.value

                await MainActor.run {
                    self.isExportingLabReport = false
                    self.lastExportedLabReportURL = outURL
                    let msg = "Saved Lab Report → \(outURL.lastPathComponent)"
                    self.statusBanner = msg
                    self.model.flashStatus(msg)
                }
            } catch {
                await MainActor.run {
                    self.isExportingLabReport = false
                    self.errorBanner = "Lab Report failed: \(error.localizedDescription)"
                    self.model.flashStatus("Lab Report failed: \(error.localizedDescription)")
                }
            }
        }
    }

    // MARK: - Batch Folder Export

    private func batchExportPopoverContent(bundle: ChannelBundle) -> some View {
        let folderCount = model.folderTIFFs.count
        let effectiveBatchLayout: ExportLayout = (layout == .stageDifference || layout == .figureInset) ? .composite : layout
        let cropNote = isCropped(bundle: bundle) ? " · Full FOV" : ""
        let activeHasZ = (bundle.stackDimensions?.sizeZ ?? 1) > 1
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.down.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(WorkbenchPalette.emerald)
                Text(verbatim: "Batch Export Folder (\(folderCount) FOVs)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer(minLength: 0)
            }

            Text(verbatim: "\(effectiveBatchLayout.rawValue) · \(format.rawValue)\(format == .rawTIFF16 ? "" : " · \(dpi) DPI · \(outputScale)×")\(cropNote)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(Darkroom.secondary)
                .lineLimit(1)

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            VStack(alignment: .leading, spacing: 6) {
                Text("Contrast Policy")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)

                DarkroomSegmentedSwitch(
                    options: [(true, "Locked B/W/γ"), (false, "Auto 1–99%")],
                    selection: batchUseLockedContrast,
                    compact: true,
                    helpText: "Choose whether every FOV uses the active image's locked B/W/γ or per-FOV 1–99% contrast"
                ) { next in
                    batchContrastUserOverridden = true
                    batchUseLockedContrast = next
                }

                Text(batchUseLockedContrast
                     ? "Applies the active image's exact B/W, γ, LUTs, tints & channel visibility to every FOV."
                     : "Preserves active LUTs, tints & channel visibility with per-FOV 1–99% contrast stretch.")
                    .font(.system(size: 10))
                    .foregroundStyle(Darkroom.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Rectangle().fill(Darkroom.hairline).frame(height: 1)

            if !activeHasZ {
                VStack(alignment: .leading, spacing: 6) {
                    Text("3D Stacks in Folder")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Darkroom.secondary)

                    DarkroomSegmentedSwitch(
                        options: [(true, "Max Projection (MIP)"), (false, "Middle Z Slice")],
                        selection: batch3DStackUseMIP,
                        compact: true,
                        fill: true,
                        helpText: "How multi-Z 3D stacks in the folder are flattened when the active image is 2D"
                    ) { next in
                        batch3DStackUseMIP = next
                    }

                    Text(batch3DStackUseMIP
                         ? "Applies Max Intensity Projection (MIP) to any multi-Z stack in the folder."
                         : "Exports the middle Z slice of any multi-Z stack in the folder.")
                        .font(.system(size: 10))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)
            } else {
                let zPolicyNote = (bundle.stackDimensions?.isMIP == true)
                    ? "Active Z policy: \(model.zProjectionMode.rawValue)"
                    : "Active Z policy: Z slice \(model.displayZ + 1)/\(bundle.stackDimensions?.sizeZ ?? 1)"
                Text(verbatim: zPolicyNote)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)

                Rectangle().fill(Darkroom.hairline).frame(height: 1)
            }

            HStack(spacing: 8) {
                Button("Cancel") {
                    showBatchExportPopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                Spacer(minLength: 0)
                Button {
                    showBatchExportPopover = false
                    runBatchFolderExport(bundle: bundle)
                } label: {
                    Label("Choose Folder & Export…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            }
        }
        .padding(12)
        .frame(width: 316)
        .background(Darkroom.sidebar)
        .preferredColorScheme(.dark)
    }

    private nonisolated static func applyBatchDisplay(
        to fovBundle: ChannelBundle,
        from recipe: DisplayRecipe,
        lockedContrast: Bool
    ) -> ChannelBundle {
        var out = fovBundle
        for i in out.channels.indices {
            let ch = out.channels[i]
            let match: DisplayRecipeChannel? = {
                if let nm = ch.wavelengthNm,
                   let byNm = recipe.channels.first(where: { $0.wavelengthNm == nm }) {
                    return byNm
                }
                if !ch.label.isEmpty,
                   let byLabel = recipe.channels.first(where: { candidate in
                       guard candidate.label == ch.label else { return false }
                       if let targetNm = ch.wavelengthNm, let sourceNm = candidate.wavelengthNm {
                           return targetNm == sourceNm
                       }
                       return true
                   }) {
                    return byLabel
                }
                if recipe.channels.indices.contains(i) {
                    let candidate = recipe.channels[i]
                    if let targetNm = ch.wavelengthNm, let sourceNm = candidate.wavelengthNm {
                        return targetNm == sourceNm ? candidate : nil
                    }
                    return candidate
                }
                return nil
            }()
            if let match {
                if lockedContrast {
                    out.channels[i].display = match.displaySettings
                } else {
                    var disp = out.channels[i].display
                    disp.tint = match.tint
                    disp.lut = match.lut
                    disp.isVisible = match.isVisible
                    disp.customLUTName = match.customLUTName
                    disp.customLUTPath = match.customLUTPath
                    if !out.isStandardRGB {
                        let lo = ch.stats.p01
                        let hi = ch.stats.p99 > lo ? ch.stats.p99 : max(ch.stats.maxValue, min(65534, lo) + 1)
                        disp.blackPoint = lo
                        disp.whitePoint = max(hi, min(65534, lo) + 1)
                        disp.gamma = 1.0
                    }
                    out.channels[i].display = disp
                }
            } else if !lockedContrast && !out.isStandardRGB {
                let lo = ch.stats.p01
                let hi = ch.stats.p99 > lo ? ch.stats.p99 : max(ch.stats.maxValue, min(65534, lo) + 1)
                out.channels[i].display.blackPoint = lo
                out.channels[i].display.whitePoint = max(hi, min(65534, lo) + 1)
                out.channels[i].display.gamma = 1.0
            }
        }
        return out
    }

    private nonisolated static func batchCandidateOutputURLs(
        stem: String,
        destDir: URL,
        ext: String,
        bundle: ChannelBundle,
        config: ExportConfiguration
    ) -> [URL] {
        var candidates: [URL] = [destDir.appendingPathComponent("\(stem).\(ext)")]
        if config.format == .rawTIFF16 {
            let chosenPairs: [(Int, LoadedChannel)] = {
                if config.raw16PreserveAllChannels {
                    return Array(bundle.channels.enumerated())
                }
                let vis = bundle.channels.enumerated().filter { $0.element.display.isVisible }
                return vis.isEmpty ? Array(bundle.channels.enumerated()) : vis
            }()
            if config.layout == .individualChannels && chosenPairs.count > 1 {
                for (origIdx, ch) in chosenPairs {
                    let rawCustom = config.customChannelNames[ch.index] ?? config.customChannelNames[origIdx]
                    let custom = rawCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayLabel = (custom?.isEmpty == false ? custom! : ch.label)
                    let safeName = FilenameSlugifier.slug(from: displayLabel, fallback: "ch")
                    candidates.append(destDir.appendingPathComponent("\(stem)_C\(origIdx + 1)_\(safeName).tif"))
                }
            }
        } else if config.layout == .individualChannels && bundle.channels.count > 1 && !bundle.isLabelMask {
            let chosenIndices: [Int] = {
                if config.splitGridVisibleOnly {
                    let vis = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
                    if !vis.isEmpty { return vis }
                }
                return Array(bundle.channels.indices)
            }()
            for idx in chosenIndices {
                let ch = bundle.channels[idx]
                let rawCustom = config.customChannelNames[ch.index] ?? config.customChannelNames[idx]
                let custom = rawCustom?.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayLabel = (custom?.isEmpty == false ? custom! : ch.label)
                let safeName = FilenameSlugifier.slug(from: displayLabel, fallback: "ch")
                candidates.append(destDir.appendingPathComponent("\(stem)_C\(idx + 1)_\(safeName).\(ext)"))
            }
            candidates.append(destDir.appendingPathComponent("\(stem)_composite.\(ext)"))
        }
        if config.saveRecipeSidecar {
            candidates.append(destDir.appendingPathComponent("\(stem).fieldglass.json"))
        }
        return candidates
    }

    private func runBatchFolderExport(bundle: ChannelBundle) {
        let urls = model.folderTIFFs
        guard urls.count > 1, !isBatchExporting else { return }

        let fm = FileManager.default
        let suggestedSubfolder = bundle.sourceDirectory.appendingPathComponent("Fieldglass_Exports", isDirectory: true)
        var createdSuggestedSubfolder = false
        if !fm.fileExists(atPath: suggestedSubfolder.path) {
            if (try? fm.createDirectory(at: suggestedSubfolder, withIntermediateDirectories: true)) != nil {
                createdSuggestedSubfolder = true
            }
        }

        let panel = NSOpenPanel()
        panel.title = "Batch Export Folder (\(urls.count) FOVs)"
        panel.message = "Defaults to a Fieldglass_Exports subfolder. Original source files and existing files are never overwritten."
        panel.prompt = "Export Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = fm.fileExists(atPath: suggestedSubfolder.path) ? suggestedSubfolder : bundle.sourceDirectory
        guard panel.runModal() == .OK, let destDir = panel.url else {
            if createdSuggestedSubfolder,
               let contents = try? fm.contentsOfDirectory(atPath: suggestedSubfolder.path),
               contents.isEmpty {
                try? fm.removeItem(at: suggestedSubfolder)
            }
            return
        }
        if createdSuggestedSubfolder,
           destDir.standardizedFileURL.resolvingSymlinksInPath().path != suggestedSubfolder.standardizedFileURL.resolvingSymlinksInPath().path,
           let contents = try? fm.contentsOfDirectory(atPath: suggestedSubfolder.path),
           contents.isEmpty {
            try? fm.removeItem(at: suggestedSubfolder)
        }

        var cfg = buildConfig(bundle: bundle)
        // Strip single-image-specific buffers and crop rects that belong only to the active FOV
        cfg.cropRect = nil
        cfg.maskLayers = []
        cfg.overrideSpotiflow = nil
        cfg.spotLayers = []
        cfg.partnerSpec = nil
        cfg.showRuler = false
        cfg.rulerStart = nil
        cfg.rulerEnd = nil
        cfg.rulerLabel = nil
        cfg.showManagedROIs = false
        cfg.managedROIs = []
        cfg.thresholdOverlay = nil
        if cfg.layout == .stageDifference || cfg.layout == .figureInset {
            cfg.layout = .composite
        }
        let immutableCfg = cfg
        let activeRecipe = DisplayRecipe.capture(
            from: bundle,
            showScaleBar: showScaleBar,
            showMasks: showMasks,
            showClipOverlay: showClipOverlay
        )
        let lockedContrast = batchUseLockedContrast
        let activeStackDims = bundle.stackDimensions
        let activeHasZ = (activeStackDims?.sizeZ ?? 1) > 1
        let activeHasT = (activeStackDims?.sizeT ?? 1) > 1
        let activeSliceZ: Int? = activeHasZ ? model.displayZ : nil
        let activeSliceT: Int = activeHasT ? model.displayT : 0
        let activeIsMIP: Bool = (activeStackDims?.isMIP == true) && activeHasZ
        let activeProjectionMode: ZProjectionKind = model.zProjectionMode
        let activeProjectionRange: ClosedRange<Int>? = activeIsMIP
            ? (model.zProjectionRange ?? activeStackDims?.zProjectionRange)
            : nil
        let useMIPFor3DInFolder = batch3DStackUseMIP
        let ext = immutableCfg.format.fileExtension
        let total = urls.count

        // Build a complete set of all standardized source paths so batch export can NEVER overwrite a source image.
        let sourceFilePaths: Set<String> = {
            var set = Set<String>()
            func record(_ u: URL) {
                let std = u.standardizedFileURL.path
                let resolved = u.standardizedFileURL.resolvingSymlinksInPath().path
                set.insert(std)
                set.insert(std.lowercased())
                set.insert(resolved)
                set.insert(resolved.lowercased())
            }
            for u in bundle.sourceURLs { record(u) }
            for ch in bundle.channels { record(ch.plane.url) }
            for u in urls { record(u) }
            return set
        }()

        let activeFOVPaths: Set<String> = {
            var set = Set<String>()
            for u in bundle.sourceURLs {
                set.insert(u.standardizedFileURL.resolvingSymlinksInPath().path)
            }
            if set.isEmpty, let first = bundle.channels.first?.plane.url {
                set.insert(first.standardizedFileURL.resolvingSymlinksInPath().path)
            }
            return set
        }()

        isBatchExporting = true
        batchCurrentIndex = 1
        batchCompleted = 0
        batchTotal = total
        batchCurrentFilename = urls.first?.lastPathComponent ?? ""
        statusBanner = nil
        errorBanner = nil

        let (progressStream, progressContinuation) = AsyncStream<(Int, Int, String)>.makeStream(bufferingPolicy: .bufferingNewest(4))

        batchExportTask = Task { @MainActor in
            let progressTask = Task { @MainActor in
                for await (currentIndex, completedCount, fileName) in progressStream {
                    batchCurrentIndex = currentIndex
                    batchCompleted = completedCount
                    batchCurrentFilename = fileName
                }
            }
            defer { progressTask.cancel() }

            let worker = Task.detached(priority: .userInitiated) { () -> (exported: Int, failed: Int, cancelled: Bool, lastError: String?, flattened3DCount: Int) in
                defer { progressContinuation.finish() }
                let workerFM = FileManager.default
                var exportedCount = 0
                var failedCount = 0
                var flattened3DCount = 0
                var lastError: String? = nil
                var usedOutputPaths = Set<String>()

                for (idx, fileURL) in urls.enumerated() {
                    if Task.isCancelled {
                        return (exportedCount, failedCount, true, lastError, flattened3DCount)
                    }
                    let fileName = fileURL.lastPathComponent
                    progressContinuation.yield((idx + 1, idx, fileName))

                    do {
                        let loaded: ChannelBundle
                        if activeIsMIP {
                            if activeProjectionMode == .max && activeProjectionRange == nil {
                                loaded = try ChannelLoader.load(
                                    urls: [fileURL],
                                    zIndex: activeSliceZ,
                                    tIndex: activeSliceT,
                                    mip: true
                                )
                            } else {
                                let base = try ChannelLoader.load(
                                    urls: [fileURL],
                                    zIndex: activeSliceZ,
                                    tIndex: activeSliceT,
                                    mip: false
                                )
                                if Task.isCancelled {
                                    return (exportedCount, failedCount, true, lastError, flattened3DCount)
                                }
                                if let dims = base.stackDimensions, dims.sizeZ > 1 {
                                    let clampedZ = min(max(0, activeSliceZ ?? dims.currentZ), dims.sizeZ - 1)
                                    let clampedT = min(max(0, activeSliceT), max(0, dims.sizeT - 1))
                                    let clampedRange = activeProjectionRange.map {
                                        ZProjectionEngine.clampedRange($0, sliceCount: dims.sizeZ)
                                    }
                                    loaded = try ChannelLoader.loadSlice(
                                        of: base,
                                        zIndex: clampedZ,
                                        tIndex: clampedT,
                                        mip: true,
                                        projectionKind: activeProjectionMode,
                                        zRange: clampedRange
                                    )
                                } else {
                                    loaded = base
                                }
                            }
                        } else if activeSliceZ != nil {
                            let initial = try ChannelLoader.load(
                                urls: [fileURL],
                                zIndex: activeSliceZ,
                                tIndex: activeSliceT,
                                mip: false
                            )
                            if let dims = initial.stackDimensions {
                                let clampedZ = min(max(0, activeSliceZ ?? dims.currentZ), max(0, dims.sizeZ - 1))
                                let clampedT = min(max(0, activeSliceT), max(0, dims.sizeT - 1))
                                if clampedZ != dims.currentZ || clampedT != dims.currentT {
                                    loaded = try ChannelLoader.loadSlice(
                                        of: initial,
                                        zIndex: clampedZ,
                                        tIndex: clampedT,
                                        mip: false
                                    )
                                } else {
                                    loaded = initial
                                }
                            } else {
                                loaded = initial
                            }
                        } else {
                            // Active image is 2D (`depth == 1`): apply explicit user-selected Z policy (`Max Projection (MIP)` or `Middle Z Slice`) to any 3D stacks in the folder
                            loaded = try ChannelLoader.load(
                                urls: [fileURL],
                                zIndex: nil,
                                tIndex: activeSliceT,
                                mip: useMIPFor3DInFolder
                            )
                            if (loaded.stackDimensions?.sizeZ ?? 1) > 1 {
                                flattened3DCount += 1
                            }
                        }
                        if Task.isCancelled {
                            return (exportedCount, failedCount, true, lastError, flattened3DCount)
                        }
                        let styled = Self.applyBatchDisplay(
                            to: loaded,
                            from: activeRecipe,
                            lockedContrast: lockedContrast
                        )
                        let isActiveFOV = activeFOVPaths.contains(fileURL.standardizedFileURL.resolvingSymlinksInPath().path)
                        var fovCfg = immutableCfg
                        if !isActiveFOV {
                            fovCfg.spotColocAllowedIDs = nil
                        }

                        var itemSourcePaths = Set<String>()
                        for u in loaded.sourceURLs {
                            let std = u.standardizedFileURL.path
                            let resolved = u.standardizedFileURL.resolvingSymlinksInPath().path
                            itemSourcePaths.insert(std)
                            itemSourcePaths.insert(std.lowercased())
                            itemSourcePaths.insert(resolved)
                            itemSourcePaths.insert(resolved.lowercased())
                        }
                        for ch in loaded.channels {
                            let std = ch.plane.url.standardizedFileURL.path
                            let resolved = ch.plane.url.standardizedFileURL.resolvingSymlinksInPath().path
                            itemSourcePaths.insert(std)
                            itemSourcePaths.insert(std.lowercased())
                            itemSourcePaths.insert(resolved)
                            itemSourcePaths.insert(resolved.lowercased())
                        }

                        func checkCollision(for candidateStem: String) -> (collides: Bool, urls: [URL]) {
                            let candidates = Self.batchCandidateOutputURLs(
                                stem: candidateStem,
                                destDir: destDir,
                                ext: ext,
                                bundle: styled,
                                config: fovCfg
                            )
                            for candidate in candidates {
                                let stdPath = candidate.standardizedFileURL.path
                                let resolvedPath = candidate.standardizedFileURL.resolvingSymlinksInPath().path
                                if sourceFilePaths.contains(stdPath)
                                    || sourceFilePaths.contains(stdPath.lowercased())
                                    || sourceFilePaths.contains(resolvedPath)
                                    || sourceFilePaths.contains(resolvedPath.lowercased())
                                    || itemSourcePaths.contains(stdPath)
                                    || itemSourcePaths.contains(stdPath.lowercased())
                                    || itemSourcePaths.contains(resolvedPath)
                                    || itemSourcePaths.contains(resolvedPath.lowercased())
                                    || usedOutputPaths.contains(stdPath.lowercased())
                                    || usedOutputPaths.contains(resolvedPath.lowercased())
                                    || workerFM.fileExists(atPath: candidate.path) {
                                    return (true, candidates)
                                }
                            }
                            return (false, candidates)
                        }

                        let rawStem = fileURL.deletingPathExtension().lastPathComponent
                        let baseStem = rawStem.isEmpty ? "fov_\(idx + 1)" : rawStem
                        var stem = baseStem
                        var check = checkCollision(for: stem)
                        if check.collides {
                            stem = "\(baseStem)_export"
                            check = checkCollision(for: stem)
                            var suffix = 2
                            while check.collides {
                                stem = "\(baseStem)_export_\(suffix)"
                                check = checkCollision(for: stem)
                                suffix += 1
                            }
                        }
                        for reserved in check.urls {
                            usedOutputPaths.insert(reserved.standardizedFileURL.path.lowercased())
                            usedOutputPaths.insert(reserved.standardizedFileURL.resolvingSymlinksInPath().path.lowercased())
                        }
                        let outURL = destDir.appendingPathComponent("\(stem).\(ext)")
                        try HeadlessExporter.exportConfigured(
                            bundle: styled,
                            partner: nil,
                            config: fovCfg,
                            to: outURL
                        )
                        exportedCount += 1
                        progressContinuation.yield((idx + 1, idx + 1, fileName))
                    } catch is CancellationError {
                        return (exportedCount, failedCount, true, lastError, flattened3DCount)
                    } catch {
                        failedCount += 1
                        lastError = "\(fileName): \(error.localizedDescription)"
                        progressContinuation.yield((idx + 1, idx + 1, fileName))
                    }
                }
                return (exportedCount, failedCount, Task.isCancelled, lastError, flattened3DCount)
            }

            let summary = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
                progressContinuation.finish()
            }

            isBatchExporting = false
            batchExportTask = nil
            batchCurrentFilename = ""

            if summary.cancelled {
                let msg = "Batch export cancelled (\(summary.exported) / \(total) FOVs)"
                statusBanner = msg
                model.flashStatus(msg)
            } else {
                let zSuffix = (!activeHasZ && summary.flattened3DCount > 0)
                    ? " · \(summary.flattened3DCount) 3D stack\(summary.flattened3DCount == 1 ? "" : "s") via \(useMIPFor3DInFolder ? "MIP" : "middle Z")"
                    : ""
                let msg = summary.failed > 0
                    ? "Batch exported \(summary.exported) / \(total) FOVs (\(summary.failed) failed)\(zSuffix)"
                    : "Batch exported \(summary.exported) / \(total) FOVs\(zSuffix)"
                statusBanner = msg
                model.flashStatus(msg)
                if let err = summary.lastError {
                    errorBanner = err
                }
                if summary.exported > 0 {
                    model.revealInFinder(destDir)
                }
            }
        }
    }
}

// MARK: - Optical Graphite 2×2 Recessed Grid Tile & Grouped Custom Summary Preview

private struct ExportRecessedGridTile: View {
    let title: String
    let isSelected: Bool
    let isDisabled: Bool
    var helpText: String? = nil
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered = false

    var body: some View {
        let effectiveEnabled = isEnabled && !isDisabled
        let fillColor: Color = isSelected
            ? Color.white.opacity(0.16)
            : (isHovered && effectiveEnabled ? Color.white.opacity(0.06) : Color.clear)
        let textColor: Color = isSelected
            ? Color.white.opacity(0.96)
            : (isDisabled ? Darkroom.tertiary.opacity(0.60) : Darkroom.secondary)

        let btn = Button(action: action) {
            Text(verbatim: title)
                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(textColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                        .fill(fillColor)
                        .shadow(color: isSelected ? Color.black.opacity(0.35) : .clear, radius: 1, y: 0.5)
                )
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.14), .clear],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.5
                            )
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { isHovered = $0 }

        if let helpText, !helpText.isEmpty {
            btn.help(helpText)
        } else {
            btn
        }
    }
}

/// Custom Summary table preview with grouped dataset labels (printed once per consecutive group)
/// and consistent thousands separators across all numeric columns (`>= 1,000`, e.g., `8,804.07`).
private struct ExportCustomSummaryTableView: View {
    let result: SummaryTableResult
    @Binding var sortSpec: ScientificSortSpec?

    private var columnIDs: [String] {
        result.columns.map(\.id)
    }

    private var activeSortSpec: ScientificSortSpec? {
        guard let spec = sortSpec, result.columns.contains(where: { $0.id == spec.columnID }) else {
            return nil
        }
        return spec
    }

    private static func formatGroupedNumber(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        let isNegative = raw.hasPrefix("-")
        let body = isNegative ? raw.dropFirst() : raw[...]
        let dotIdx = body.firstIndex(of: ".")
        let intPart = dotIdx.map { body[..<$0] } ?? body
        guard intPart.count >= 4, intPart.allSatisfy(\.isASCII), intPart.allSatisfy(\.isNumber) else {
            return raw
        }
        let fracPart: Substring
        if let dotIdx {
            let afterDot = body[body.index(after: dotIdx)...]
            guard afterDot.allSatisfy(\.isASCII), afterDot.allSatisfy(\.isNumber) else { return raw }
            fracPart = body[dotIdx...]
        } else {
            fracPart = ""
        }
        var grouped = String()
        grouped.reserveCapacity(raw.count + (intPart.count - 1) / 3)
        if isNegative { grouped.append("-") }
        let totalDigits = intPart.count
        for (offset, ch) in intPart.enumerated() {
            let remaining = totalDigits - offset
            if offset > 0 && remaining % 3 == 0 {
                grouped.append(",")
            }
            grouped.append(ch)
        }
        grouped.append(contentsOf: fracPart)
        return grouped
    }

    private func formattedCellText(for row: SummaryRow, at idx: Int, column: SummaryColumn) -> String {
        let raw = row.displayValue(at: idx, placeholder: "—")
        guard raw != "—", column.isNumeric, column.id != "cell_id" else {
            return raw
        }
        let colIDLower = column.id.lowercased()
        let colTitleLower = column.title.lowercased()
        let isContinuousStatCol = [
            "mean", "sd", "stddev", "sem", "median", "iqr", "p10", "p90", "cv%"
        ].contains(colIDLower) || [
            "mean", "sd", "sem", "median", "iqr", "p10", "p90", "cv%"
        ].contains(colTitleLower)
        if isContinuousStatCol,
           row.metricLabel.localizedCaseInsensitiveContains("Spot"),
           let numericVal = (idx < row.sortValues.count ? row.sortValues[idx] : nil) ?? Double(raw),
           numericVal.isFinite,
           !raw.contains(".") {
            return Self.formatGroupedNumber(String(format: "%.2f", numericVal))
        }
        return Self.formatGroupedNumber(raw)
    }

    private var columns: [ScientificTableColumn] {
        result.columns.enumerated().map { idx, col in
            let accent: Color? = col.accentARGB.map { argb in
                Color(
                    red: Double((argb >> 16) & 0xFF) / 255.0,
                    green: Double((argb >> 8) & 0xFF) / 255.0,
                    blue: Double(argb & 0xFF) / 255.0
                )
            }
            let titleWidth = CGFloat(col.title.count) * 6.8 + 26
            let width: ScientificColumnWidth = {
                if idx == 0 {
                    let minW = max(92, min(170, ceil(titleWidth)))
                    return .flexible(min: minW, ideal: max(118, minW + 12), max: 220)
                }
                if !col.isNumeric {
                    let minW = max(78, min(180, ceil(titleWidth)))
                    return .flexible(min: minW, ideal: minW + 16, max: 220)
                }
                let maxCellChars = result.rows.prefix(120).reduce(0) { best, row in
                    max(best, formattedCellText(for: row, at: idx, column: col).count)
                }
                let contentWidth = CGFloat(maxCellChars) * 6.9 + 18
                let floorW: CGFloat = (col.title == "N") ? 46 : 78
                let numericW = max(floorW, min(158, ceil(max(titleWidth, contentWidth))))
                return .fixed(numericW)
            }()
            return ScientificTableColumn(
                id: col.id,
                title: col.title,
                width: width,
                alignment: col.isNumeric ? .trailing : .leading,
                isSortable: true,
                accentColor: accent
            )
        }
    }

    private var groupedRows: [ScientificTableRow] {
        let sorted = ScientificSummaryTableSorter.sortedResult(result, by: activeSortSpec)
        let cols = sorted.columns
        let collapseDatasetCol = cols.first?.id == "dataset"
        var lastDatasetLabel: String? = nil

        return sorted.rows.map { row in
            var map: [String: ScientificCellContent] = [:]
            map.reserveCapacity(cols.count)
            for (idx, col) in cols.enumerated() {
                let rawText = formattedCellText(for: row, at: idx, column: col)
                let isPlaceholder = (rawText == "—")
                let num: Double? = isPlaceholder ? nil : (idx < row.sortValues.count ? row.sortValues[idx] : nil)

                if idx == 0 && collapseDatasetCol && !isPlaceholder {
                    let isNewGroup = (rawText != lastDatasetLabel)
                    lastDatasetLabel = rawText
                    map[col.id] = ScientificCellContent(
                        isNewGroup ? rawText : "",
                        textColor: isNewGroup ? Darkroom.text : Darkroom.tertiary,
                        isMonospaced: false,
                        isBold: isNewGroup,
                        sortNumber: nil,
                        sortText: rawText
                    )
                } else {
                    map[col.id] = ScientificCellContent(
                        rawText,
                        textColor: isPlaceholder
                            ? Darkroom.tertiary
                            : (col.isNumeric ? Darkroom.text : (idx == 0 ? Darkroom.text : Darkroom.secondary)),
                        isMonospaced: col.isNumeric || isPlaceholder,
                        isBold: idx == 0 && !isPlaceholder,
                        sortNumber: num
                    )
                }
            }
            return ScientificTableRow(id: row.id, cells: map)
        }
    }

    var body: some View {
        ScientificDataTable(
            columns: columns,
            rows: groupedRows,
            sortSpec: $sortSpec,
            emptyTitle: "No summary statistics yet",
            emptySubtitle: "Select metrics or broaden filters to summarize this dataset.",
            preSorted: true
        )
        .onChange(of: columnIDs) { _, _ in
            sortSpec = nil
        }
    }
}

private struct ExportChannelNameField: View {
    let placeholder: String
    let storedName: String
    let onLiveChange: (String) -> Void

    @ViewState private var snapshotName: String = ""
    @ViewState private var hasSnapshot = false
    @ViewState private var isCancelling = false
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: Binding(
            get: { storedName },
            set: { val in
                guard !isCancelling else { return }
                if !hasSnapshot {
                    snapshotName = storedName
                    hasSnapshot = true
                }
                onLiveChange(val)
            }
        ))
        .font(.system(size: 11, design: .monospaced))
        .foregroundStyle(Darkroom.text)
        .darkroomField(height: 24)
        .focused($isFocused)
        .onChange(of: isFocused) { _, focused in
            if focused {
                isCancelling = false
                snapshotName = storedName
                hasSnapshot = true
            } else if !isCancelling {
                snapshotName = storedName
                hasSnapshot = false
            }
        }
        .onSubmit {
            snapshotName = storedName
            hasSnapshot = false
            isFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
        }
        .onExitCommand {
            isCancelling = true
            let restored = hasSnapshot ? snapshotName : storedName
            hasSnapshot = false
            if restored != storedName {
                onLiveChange(restored)
            }
            isFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            Task { @MainActor in
                isCancelling = false
            }
        }
    }
}

private struct ExportCropIntField: View {
    let label: String
    let value: Binding<Int>
    let range: ClosedRange<Int>
    let onCommit: (Int) -> Void

    @ViewState private var draftText: String = ""
    @ViewState private var snapshotValue: Int = 0
    @ViewState private var isCancelling = false
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Text(verbatim: label)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(Darkroom.tertiary)
                .frame(width: 14, alignment: .leading)
            TextField("", text: Binding(
                get: { draftText },
                set: { newText in
                    guard !isCancelling else { return }
                    draftText = newText
                }
            ))
            .font(.system(size: 11, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(Darkroom.text)
            .darkroomField(height: 24)
            .focused($isFocused)
            .onAppear {
                let current = value.wrappedValue
                draftText = String(current)
                snapshotValue = current
            }
            .onChange(of: value.wrappedValue) { _, newVal in
                if !isFocused {
                    draftText = String(newVal)
                    snapshotValue = newVal
                }
            }
            .onChange(of: isFocused) { _, focused in
                if focused {
                    isCancelling = false
                    let current = value.wrappedValue
                    snapshotValue = current
                    draftText = String(current)
                } else if isCancelling {
                    draftText = String(snapshotValue)
                } else {
                    commitDraft()
                }
            }
            .onSubmit {
                commitDraft()
                isFocused = false
                NSApp.keyWindow?.makeFirstResponder(nil)
            }
            .onExitCommand {
                isCancelling = true
                draftText = String(snapshotValue)
                isFocused = false
                NSApp.keyWindow?.makeFirstResponder(nil)
                Task { @MainActor in
                    isCancelling = false
                    draftText = String(snapshotValue)
                }
            }
        }
    }

    private func commitDraft() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = Int(trimmed) else {
            draftText = String(snapshotValue)
            return
        }
        let clamped = min(max(parsed, range.lowerBound), range.upperBound)
        if clamped != value.wrappedValue {
            onCommit(clamped)
        }
        let actual = value.wrappedValue
        snapshotValue = actual
        draftText = String(actual)
    }
}
