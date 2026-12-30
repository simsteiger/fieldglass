import AppKit
import Foundation
import FieldglassCore

// MARK: - Quiet Contextual Scientific Quality Warnings & Universal Measurement Provenance

extension AppModel {

    /// Audits the current workspace for active scientific quality caveats (zero side effects; cached O(C + R)).
    func currentScientificQualityWarnings() -> [ScientificQualityWarning] {
        guard let b = bundle else { return [] }

        let saturatedChannels: [(label: String, percent: Double)] = {
            guard !b.isStandardRGB, !b.isLabelMask else { return [] }
            return b.channels.compactMap { ch in
                guard ch.display.isVisible else { return nil }
                let pct = cachedChannelSaturationPercent(for: ch, useRaw: showRaw)
                guard pct >= 0.1 else { return nil }
                return (ch.label, pct)
            }
        }()

        let legacyMaskNames = maskLayers
            .filter(\.hasUnverifiedLegacyCellClasses)
            .map(\.name)

        var partialOverlapPartnerROICount = 0
        var zeroOverlapPartnerROICount = 0
        for res in roiMeasurements {
            let partnerChs = res.channels.filter(\.isPartner)
            guard !partnerChs.isEmpty else { continue }
            if partnerChs.contains(where: { $0.pixelCount == 0 }) {
                zeroOverlapPartnerROICount += 1
            } else if partnerChs.contains(where: { $0.pixelCount < res.pixelCount }) {
                partialOverlapPartnerROICount += 1
            }
        }

        let registrationMedianResidualPx: Double? = {
            guard compareSource == .externalPartner, compareBundle != nil,
                  let residuals = lastAffineFit?.residualsPx, !residuals.isEmpty else {
                return nil
            }
            let sorted = residuals.sorted()
            let mid = sorted.count / 2
            return sorted.count % 2 == 1 ? sorted[mid] : 0.5 * (sorted[mid - 1] + sorted[mid])
        }()

        let isMaskStatsStale: Bool = {
            guard let stats = lastMaskStats,
                  stats.scopeLabel == "Full Image",
                  let active = activeMaskLayer,
                  stats.layerName == active.name,
                  !isExtractingMaskStats else {
                return false
            }
            guard let fp = lastMaskStatsFingerprint else { return true }
            return fp != cachedCurrentMaskStatsFingerprint(for: active, bundle: b)
        }()

        let input = ScientificQualityAuditInput(
            isLabelMask: b.isLabelMask,
            isStandardRGB: b.isStandardRGB,
            hasValidCalibration: b.hasValidCalibration,
            overviewDownsampleFactor: b.overviewDownsampleFactor,
            originalWidth: b.originalWidth,
            originalHeight: b.originalHeight,
            saturatedChannels: saturatedChannels,
            legacyUnverifiedMaskNames: legacyMaskNames,
            partialOverlapPartnerROICount: partialOverlapPartnerROICount,
            zeroOverlapPartnerROICount: zeroOverlapPartnerROICount,
            registrationMedianResidualPx: registrationMedianResidualPx,
            isDepthColorProjectionActive: isDepthColorProjectionActive,
            isEnhancePreviewActive: enhanceConfig.isActive && !showRaw && !isDepthColorProjectionActive,
            isMaskStatsStale: isMaskStatsStale,
            unassignedBatchFOVCount: lastBatchQCUnassignedFOVCount,
            batchWellOnlyWarning: lastBatchQCWellOnlyWarning
        )
        return ScientificQualityAuditor.audit(input)
    }

    /// Computes and caches saturation percentage for `ch` on the active data plane (`rawPlane` when `useRaw`),
    /// checking 16-bit (`65535`), 14-bit (`16383`), and 12-bit (`4095`) sensor ceiling spikes.
    private func cachedChannelSaturationPercent(for ch: LoadedChannel, useRaw: Bool) -> Double {
        if let cache = channelSaturationPercentCache,
           cache.loadToken == loadToken,
           cache.pixelGen == imagePixelGeneration,
           cache.showRaw == useRaw,
           let pct = cache.perChannelPct[ch.id] {
            return pct
        }

        let pct = Self.computeChannelSaturationPercent(for: ch, useRaw: useRaw)
        if var cache = channelSaturationPercentCache,
           cache.loadToken == loadToken,
           cache.pixelGen == imagePixelGeneration,
           cache.showRaw == useRaw {
            cache.perChannelPct[ch.id] = pct
            channelSaturationPercentCache = cache
        } else {
            channelSaturationPercentCache = (
                loadToken: loadToken,
                pixelGen: imagePixelGeneration,
                showRaw: useRaw,
                perChannelPct: [ch.id: pct]
            )
        }
        return pct
    }

    private static func computeChannelSaturationPercent(for ch: LoadedChannel, useRaw: Bool) -> Double {
        if useRaw, let rawPlane = ch.rawPlane {
            return computePlaneCeilingPercent(pixels: rawPlane.pixels)
        }
        let stats = ch.stats
        guard stats.totalPixels > 0 else { return 0 }
        if stats.maxValue == 65535 {
            guard stats.clippedHighCount > 0 else { return 0 }
            return (Double(stats.clippedHighCount) / Double(stats.totalPixels)) * 100.0
        }
        if stats.maxValue == 16383 || stats.maxValue == 4095 {
            let ceiling = stats.maxValue
            let pixels = ch.plane.pixels
            if !pixels.isEmpty {
                let count = countExactPixelValue(ceiling, in: pixels)
                return (Double(count) / Double(pixels.count)) * 100.0
            }
            return stats.p999 == ceiling ? 0.1 : 0.0
        }
        return 0
    }

    private static func computePlaneCeilingPercent(pixels: [UInt16]) -> Double {
        let total = pixels.count
        guard total > 0 else { return 0 }
        var maxVal: UInt16 = 0
        var c65535 = 0
        var c16383 = 0
        var c4095 = 0
        pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<total {
                let v = base[i]
                if v > maxVal { maxVal = v }
                if v == 65535 {
                    c65535 &+= 1
                } else if v == 16383 {
                    c16383 &+= 1
                } else if v == 4095 {
                    c4095 &+= 1
                }
            }
        }
        let count: Int
        if maxVal == 65535 {
            count = c65535
        } else if maxVal == 16383 {
            count = c16383
        } else if maxVal == 4095 {
            count = c4095
        } else {
            return 0
        }
        guard count > 0 else { return 0 }
        return (Double(count) / Double(total)) * 100.0
    }

    private static func countExactPixelValue(_ target: UInt16, in pixels: [UInt16]) -> Int {
        let total = pixels.count
        var count = 0
        pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for i in 0..<total where base[i] == target {
                count &+= 1
            }
        }
        return count
    }

    /// Executes the 1-click remediation action associated with a `ScientificQualityWarning`.
    func performScientificQualityAction(_ action: ScientificQualityAction) {
        switch action {
        case .openCalibration:
            openCalibrationPopover()
        case .toggleClipOverlay:
            if !showClipOverlay { toggleClipOverlay() }
            flashStatus("Clip highlight ON — saturated pixels highlighted on canvas")
        case .openMaskManager:
            openMaskManager()
        case .refreshMeasurements:
            if isDepthColorProjectionActive {
                flashStatus("Switch out of Depth-Color Z first to refresh measurements")
                return
            }
            var startedAsync = false
            if activeMaskLayer != nil {
                extractActiveMaskStats()
                startedAsync = true
            }
            if !managedROIs.isEmpty || spotROIRect != nil {
                measureManagedROIs()
                startedAsync = true
            }
            if startedAsync {
                flashStatus("Refreshing measurements…")
            }
        case .openRegistration:
            if spatialBundle != nil {
                openSpatialWorkbench(tab: .registration)
            } else {
                if cleanView { setCleanView(false) }
                if isSimpleMode { setWorkspaceMode(.advanced, userInitiated: true) }
                activeInspectorTab = .layers
                flashStatus("Inspect partner alignment and landmark residuals in Layers")
            }
        case .disableDisplayPreview:
            if isDepthColorProjectionActive {
                setZProjectionMode(.max)
            } else if enhanceConfig.isActive {
                resetEnhancePreview()
            }
        }
    }

    private func isNativeRadialSymmetryRun(_ run: SpotiflowRun?) -> Bool {
        guard let run else { return false }
        let model = (run.modelName ?? run.dataset.modelName ?? "").lowercased()
        return model.contains("radialsymmetry") || model.contains("dog")
    }

    private func spotCutoffSummary(for run: SpotiflowRun?, channelLabel: String? = nil) -> String {
        let metric = isNativeRadialSymmetryRun(run) ? "SNR score" : "prob"
        if let chLabel = channelLabel, !chLabel.isEmpty, let override = spotChannelThresholds[chLabel] {
            return String(format: "%@ ≥ %.2f (%@ override)", metric, override, chLabel)
        }
        let base = String(format: "%@ ≥ %.2f", metric, spotProbThreshold)
        guard !spotChannelThresholds.isEmpty else { return base }
        let overrides = spotChannelThresholds.keys.sorted().compactMap { key -> String? in
            guard let val = spotChannelThresholds[key] else { return nil }
            return String(format: "%@ ≥ %.2f", key, val)
        }
        guard !overrides.isEmpty else { return base }
        return "\(base); channel overrides: \(overrides.joined(separator: ", "))"
    }

    /// Builds a structured universal provenance summary for the currently selected Cell, ROI, or Spot
    /// (returning `nil` when nothing specific is selected so the Info popover stays clean).
    func currentSelectionProvenance() -> MeasurementProvenanceSummary? {
        guard let b = bundle else { return nil }

        let calText: String = {
            if b.hasValidCalibration, let sx = b.physicalSizeXUm {
                let sy = b.effectivePhysicalSizeYUm ?? sx
                let xy = abs(sy - sx) > sx * 0.001
                    ? String(format: "%.4f × %.4f µm/px", sx, sy)
                    : String(format: "%.4f µm/px", sx)
                let srcTag = hasManualCalibrationOverride ? " (manual override)" : ""
                if let sz = effectivePhysicalSizeZUm, sz.isFinite, sz > 0 {
                    return "\(xy) · Z \(String(format: "%.3g", sz)) µm\(srcTag)"
                }
                return "\(xy)\(srcTag)"
            }
            return "Uncalibrated (pixels only)"
        }()

        let planeContext: String = {
            var parts: [String] = []
            if showRaw {
                let missingRaw = b.channels.filter { $0.rawPlane == nil }.map(\.label)
                if missingRaw.isEmpty {
                    parts.append("Raw sibling pixels")
                } else if missingRaw.count == b.channels.count {
                    parts.append("Loaded pixels (no raw sibling)")
                } else {
                    let preview = missingRaw.prefix(3).joined(separator: ", ")
                    let more = missingRaw.count > 3 ? " +\(missingRaw.count - 3)" : ""
                    parts.append("Raw sibling pixels (loaded fallback: \(preview)\(more))")
                }
            } else if let stageName = b.dipsStages.first(where: \.isCurrent)?.displayName {
                parts.append(stageName)
            } else {
                parts.append(b.dipsStages.isEmpty ? "Loaded pixels" : "Processed pixels")
            }
            if let d = b.stackDimensions, d.hasZ || d.hasT {
                if d.isMIP {
                    parts.append("\(zProjectionMode.rawValue) Z-projection")
                } else {
                    parts.append("Z \(d.currentZ + 1)/\(d.sizeZ) · T \(d.currentT + 1)/\(d.sizeT)")
                }
            }
            if b.overviewDownsampleFactor > 1 {
                parts.append("\(b.overviewDownsampleFactor)× overview")
            }
            if enhanceConfig.isActive && !showRaw {
                parts.append("Display enhance ON (stats use raw values)")
            }
            return parts.joined(separator: " · ")
        }()

        var searchOrder: [InspectableSelectionKind] = [.cell, .roi, .spot]
        if let preferred = lastInspectableSelectionKind {
            searchOrder.removeAll(where: { $0 == preferred })
            searchOrder.insert(preferred, at: 0)
        }

        for kind in searchOrder {
            switch kind {
            case .cell:
                if let summary = buildSelectedCellProvenance(bundle: b, calText: calText, planeContext: planeContext) {
                    return summary
                }
            case .roi:
                if let summary = buildSelectedROIProvenance(bundle: b, calText: calText, planeContext: planeContext) {
                    return summary
                }
            case .spot:
                if let summary = buildSelectedSpotProvenance(bundle: b, calText: calText) {
                    return summary
                }
            }
        }

        return nil
    }

    private func buildSelectedCellProvenance(
        bundle b: ChannelBundle,
        calText: String,
        planeContext: String
    ) -> MeasurementProvenanceSummary? {
        guard let cid = selectedCellID32 ?? selectedCellID.map(UInt32.init),
              let layer = activeMaskLayer else {
            return nil
        }

        var rows: [MeasurementProvenanceRow] = []
        rows.append(.init(label: "Source Image", value: b.title))
        rows.append(.init(label: "Intensity Basis", value: planeContext))
        rows.append(.init(label: "Calibration", value: calText))

        let maskFile = layer.url?.lastPathComponent ?? "in-memory"
        let sourceAlreadyInName = layer.name.localizedCaseInsensitiveContains(layer.source.rawValue)
        let segDetail = sourceAlreadyInName ? maskFile : "\(layer.source.rawValue) · \(maskFile)"
        rows.append(.init(label: "Segmentation", value: "\(layer.name) (\(segDetail))"))

        if !layer.excludedCellIDs.isEmpty {
            rows.append(.init(label: "Exclusions", value: "\(Fmt.grouped(layer.excludedCellIDs.count)) hidden object\(layer.excludedCellIDs.count == 1 ? "" : "s") excluded"))
        }

        let freshStats = freshFullImageMaskStats(for: layer, bundle: b)
        let activeStats: MaskStatsSummary?
        let statsAreStale: Bool
        if let freshStats {
            activeStats = freshStats
            statsAreStale = false
        } else if let cached = lastMaskStats, cached.layerName == layer.name {
            activeStats = cached
            if cached.scopeLabel == "Full Image" {
                statsAreStale = true
            } else if let fp = lastMaskStatsFingerprint {
                statsAreStale = (fp != cachedCurrentMaskStatsFingerprint(for: layer, bundle: b))
            } else {
                statsAreStale = true
            }
        } else {
            activeStats = nil
            statsAreStale = false
        }
        let staleSuffix = statsAreStale ? " (stale — refresh)" : ""

        if let obj = activeStats?.objects.first(where: { $0.id == cid }) {
            let geom: String = {
                if let areaUm = obj.areaUm2 {
                    return String(format: "%.2f µm² (%@ px) · Circularity %.2f", areaUm, Fmt.grouped(obj.areaPx), obj.circularity)
                }
                return "\(Fmt.grouped(obj.areaPx)) px · Circularity \(String(format: "%.2f", obj.circularity))"
            }()
            let borderText = obj.touchesBorder ? "\(geom) · Touches border" : geom
            rows.append(.init(label: "Geometry", value: "\(borderText)\(staleSuffix)"))
            if let spotsN = obj.spotCount {
                rows.append(.init(label: "Spots Inside", value: "\(Fmt.grouped(spotsN)) (\(spotCutoffSummary(for: activeSpotiflowRun)))\(staleSuffix)"))
            }
        }

        if let cls = layer.cellClasses[cid] {
            let name = counterClassName(for: cls)
            if layer.predictedCellIDs.contains(cid) {
                let conf = cellPrediction(for: cid)?.confidence ?? layer.predictedCellConfidences[cid]
                let confStr = conf.map { String(format: " (%.0f%% conf.)", $0 * 100.0) } ?? ""
                rows.append(.init(label: "Classification", value: "\(name) · Predicted (Random Forest)\(confStr)"))
            } else if layer.hasUnverifiedLegacyCellClasses {
                rows.append(.init(label: "Classification", value: "\(name) · Unverified legacy provenance"))
            } else {
                rows.append(.init(label: "Classification", value: "\(name) · Manual ground truth"))
            }
        } else {
            rows.append(.init(label: "Classification", value: "Unclassified"))
        }

        if hasBackgroundROI {
            let bgCount = managedROIs.filter { $0.isBackground && $0.isVisible }.count
            rows.append(.init(label: "Background / CTCF", value: "Active (\(bgCount) visible Bg ROI\(bgCount == 1 ? "" : "s"))"))
        }
        if compareSource == .externalPartner, compareBundle != nil {
            rows.append(.init(label: "Partner Transform", value: activePartnerSamplingTransform.summaryDescription))
        }
        return MeasurementProvenanceSummary(
            kindBadge: "CELL",
            title: "Cell #\(cid)",
            subtitle: "\(layer.name) · \(b.title)",
            rows: rows
        )
    }

    private func buildSelectedROIProvenance(
        bundle b: ChannelBundle,
        calText: String,
        planeContext: String
    ) -> MeasurementProvenanceSummary? {
        guard let roiID = selectedROIID,
              let roi = managedROIs.first(where: { $0.id == roiID }) else {
            return nil
        }

        let roiPlaneContext: String = {
            guard showRaw,
                  let meas = roiMeasurements.first(where: { $0.roiID == roiID }),
                  meas.channels.contains(where: \.isPartner),
                  let pb = compareBundle else {
                return planeContext
            }
            let missingPartner = pb.channels.filter { $0.rawPlane == nil }.map(\.label)
            guard !missingPartner.isEmpty else { return planeContext }
            let preview = missingPartner.prefix(2).joined(separator: ", ")
            let more = missingPartner.count > 2 ? " +\(missingPartner.count - 2)" : ""
            return "\(planeContext) · partner fallback: \(preview)\(more)"
        }()

        var rows: [MeasurementProvenanceRow] = []
        rows.append(.init(label: "Source Image", value: b.title))
        rows.append(.init(label: "Intensity Basis", value: roiPlaneContext))
        rows.append(.init(label: "Calibration", value: calText))
        rows.append(.init(label: "ROI Definition", value: "\(roi.type.displayName)\(roi.isBackground ? " · Background reference" : "")\(roi.isFlagged ? " · Flagged" : "")"))

        let meas = roiMeasurements.first(where: { $0.roiID == roiID })
        if let meas {
            let areaStr = meas.areaUm2.map { String(format: "%.2f µm² (%@ px)", $0, Fmt.grouped(meas.pixelCount)) }
                ?? "\(Fmt.grouped(meas.pixelCount)) px"
            rows.append(.init(label: "Sampled Area", value: areaStr))
            if let pCh = meas.channels.first(where: \.isPartner) {
                let overlapStr = pCh.pixelCount == meas.pixelCount
                    ? "Full (\(Fmt.grouped(pCh.pixelCount)) px)"
                    : "Partial (\(Fmt.grouped(pCh.pixelCount)) / \(Fmt.grouped(meas.pixelCount)) px)"
                rows.append(.init(label: "Partner Overlap", value: overlapStr))
                if let summary = meas.partnerTransformSummary ?? pCh.partnerTransformSummary {
                    rows.append(.init(label: "Partner Transform", value: summary))
                }
            }
            if let cc = meas.cellCount {
                rows.append(.init(label: "Mask Cells", value: "\(Fmt.grouped(cc)) (\(activeMaskLayer?.name ?? "Mask"))"))
            }
            if let sc = meas.spotCount {
                rows.append(.init(label: "Spots Inside", value: "\(Fmt.grouped(sc)) (\(spotCutoffSummary(for: activeSpotiflowRun)))"))
            }
        }
        if hasBackgroundROI && !roi.isBackground,
           let meas,
           meas.channels.contains(where: { $0.backgroundMean != nil }) {
            let bgCount = managedROIs.filter { $0.isBackground && $0.isVisible }.count
            let hasUnsubtractedPartner = meas.channels.contains(where: { $0.isPartner && $0.backgroundMean == nil })
            let suffix = hasUnsubtractedPartner ? " (primary only; partner unsubtracted)" : ""
            rows.append(.init(label: "Background / CTCF", value: "Subtracted using \(bgCount) visible Bg ROI\(bgCount == 1 ? "" : "s")\(suffix)"))
        }
        return MeasurementProvenanceSummary(
            kindBadge: "ROI",
            title: roi.name,
            subtitle: "\(roi.type.displayName) · \(b.title)",
            rows: rows
        )
    }

    private func buildSelectedSpotProvenance(
        bundle b: ChannelBundle,
        calText: String
    ) -> MeasurementProvenanceSummary? {
        let resolvedRun: SpotiflowRun? = selectedSpotRunID.flatMap { runID in
            allSpotiflowRuns.first(where: { $0.id == runID })
        } ?? activeSpotiflowRun
        guard let sid = selectedSpotID,
              let run = resolvedRun,
              let spot = run.dataset.spots.first(where: { $0.id == sid }) else {
            return nil
        }

        var rows: [MeasurementProvenanceRow] = []
        rows.append(.init(label: "Source Image", value: b.title))
        rows.append(.init(label: "Spot Layer", value: spotLayerDisplayName(run)))
        rows.append(.init(label: "Channel", value: spot.channelLabel.isEmpty ? "Unassigned" : spot.channelLabel))

        let coordStr: String = {
            let pxStr = String(format: "(%.2f, %.2f) px", spot.xPx, spot.yPx)
            if b.hasValidCalibration, let sx = b.physicalSizeXUm {
                let sy = b.effectivePhysicalSizeYUm ?? sx
                return "\(pxStr) · \(String(format: "(%.2f, %.2f) µm", spot.xPx * sx, spot.yPx * sy))"
            }
            return pxStr
        }()
        rows.append(.init(label: "Position", value: coordStr))

        let cutoffText = spotCutoffSummary(for: run, channelLabel: spot.channelLabel)
        let scoreLabel = isNativeRadialSymmetryRun(run) ? "SNR score" : "prob"
        rows.append(.init(label: "Confidence", value: String(format: "%@ = %.3f (active %@)", scoreLabel, spot.probability, cutoffText)))

        let liveAssignedCellID: UInt32? = {
            if let layer = activeMaskLayer {
                if let m32 = rawMask32Plane(for: layer) {
                    guard spot.xPx.isFinite, spot.yPx.isFinite,
                          spot.xPx >= -0.5, spot.xPx < Double(m32.width) - 0.5,
                          spot.yPx >= -0.5, spot.yPx < Double(m32.height) - 0.5 else {
                        return nil
                    }
                    let ix = Int(spot.xPx.rounded())
                    let iy = Int(spot.yPx.rounded())
                    guard ix >= 0, ix < m32.width, iy >= 0, iy < m32.height else { return nil }
                    let cid = m32.labels[iy * m32.width + ix]
                    return (cid > 0 && !layer.excludedCellIDs.contains(cid)) ? cid : nil
                }
                let plane = layer.plane
                guard spot.xPx.isFinite, spot.yPx.isFinite,
                      spot.xPx >= -0.5, spot.xPx < Double(plane.width) - 0.5,
                      spot.yPx >= -0.5, spot.yPx < Double(plane.height) - 0.5 else {
                    return nil
                }
                let ix = Int(spot.xPx.rounded())
                let iy = Int(spot.yPx.rounded())
                guard ix >= 0, ix < plane.width, iy >= 0, iy < plane.height else { return nil }
                let cid = UInt32(plane.pixels[iy * plane.width + ix])
                return (cid > 0 && !layer.excludedCellIDs.contains(cid)) ? cid : nil
            }
            if let cid = spot.cellID, cid > 0 { return UInt32(cid) }
            return nil
        }()
        if let cid = liveAssignedCellID {
            rows.append(.init(label: "Assigned Cell", value: "Cell #\(cid) (\(activeMaskLayer?.name ?? "Mask"))"))
        } else if activeMaskLayer != nil {
            rows.append(.init(label: "Assigned Cell", value: "Outside active mask (cell 0)"))
        } else {
            rows.append(.init(label: "Assigned Cell", value: "No mask loaded"))
        }
        rows.append(.init(label: "Calibration", value: calText))
        return MeasurementProvenanceSummary(
            kindBadge: "SPOT",
            title: "Spot #\(spot.id)",
            subtitle: "\(spot.channelLabel) · \(spotLayerDisplayName(run))",
            rows: rows
        )
    }
}
