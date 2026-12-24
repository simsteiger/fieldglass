import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Multi-Layer Segmentation Mask Manager, Direct Mask Object Stats & Optional Auto-Save Sidecar

extension AppModel {

    // MARK: Mask Manager Window

    var showMaskManager: Bool {
        get { openWorkbenchWindows.contains(.maskManager) }
        set { if newValue { presentSheet(.maskManager) } else { closeSubwindow(.maskManager) } }
    }

    func openMaskManager() {
        presentSheet(.maskManager)
    }

    func toggleMaskManager() {
        if showMaskManager { closeSubwindow(.maskManager) } else { openMaskManager() }
    }

    var activeMaskLayer: SegmentationMaskLayer? {
        if let id = activeMaskLayerID, let hit = maskLayers.first(where: { $0.id == id }) {
            return hit
        }
        return maskLayers.first
    }

    // MARK: Auto-Discovery of All Mask Layers for Stacks, DIPS & Combined Datasets

    /// Synchronizes the primary mask plane already attached to `bundle` into `maskLayers` (idempotent).
    func syncMaskLayersFromBundle() {
        guard let b = bundle else {
            maskLayers = []
            activeMaskLayerID = nil
            return
        }
        if let plane = b.isLabelMask ? b.channels.first?.plane : b.maskPlane {
            let url = b.maskURL ?? plane.url
            let stdPath = url.standardizedFileURL.path
            if let existingIdx = maskLayers.firstIndex(where: { $0.url?.standardizedFileURL.path == stdPath }) {
                maskLayers[existingIdx].plane = plane
                maskLayers[existingIdx].objectCount = b.maskCellCount > 0 ? b.maskCellCount : DIPSInspector.countUniqueLabels(in: plane.pixels)
                if activeMaskLayerID == nil { activeMaskLayerID = maskLayers[existingIdx].id }
            } else {
                let rawName = url.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "_mask", with: "")
                    .replacingOccurrences(of: "_cp_masks", with: "")
                let friendly = b.dipsOverview != nil ? "Nuclei / Cells (DIPS)" : (rawName.isEmpty ? "Primary Mask" : rawName)
                let layer = SegmentationMaskLayer(
                    name: friendly,
                    source: b.dipsOverview != nil ? .dips : .imported,
                    url: url,
                    plane: plane,
                    objectCount: b.maskCellCount > 0 ? b.maskCellCount : DIPSInspector.countUniqueLabels(in: plane.pixels),
                    isVisible: true,
                    colorARGB: SegmentationMaskLayer.defaultPaletteARGB[maskLayers.count % SegmentationMaskLayer.defaultPaletteARGB.count],
                    roiScopeLabel: "Full Image"
                )
                maskLayers.insert(layer, at: 0)
                if activeMaskLayerID == nil { activeMaskLayerID = layer.id }
            }
        }
    }

    /// Scans the active image's directory and `_masks/` sibling for additional same-dimension `*_mask.tif`, `*_masks.tif`,
    /// or `*_cp_masks.tif` files (e.g. CellposeSAM, Cyto3, multi-ROI masks, or saved Fieldglass mask layers) off `@MainActor`.
    func discoverAdditionalMaskLayers() {
        guard let b = bundle, !b.isLabelMask else { return }
        let token = loadToken
        let width = b.width
        let height = b.height
        let dir = b.sourceDirectory
        let firstURL = b.sourceURLs.first ?? b.channels.first?.plane.url ?? dir
        let stem = DIPSInspector.tiffStem(of: firstURL).lowercased()
        let alreadyLoaded = Set(maskLayers.compactMap { $0.url?.standardizedFileURL.path })

        Task { [weak self] in
            let discovered = await Task.detached(priority: .utility) { () -> [SegmentationMaskLayer] in
                let fm = FileManager.default
                var searchDirs = [
                    dir,
                    dir.appendingPathComponent("_fieldglass_masks", isDirectory: true),
                    dir.deletingLastPathComponent().appendingPathComponent("_fieldglass_masks", isDirectory: true),
                    dir.appendingPathComponent("_masks", isDirectory: true),
                    dir.deletingLastPathComponent().appendingPathComponent("_masks", isDirectory: true),
                ]
                var seenDirs = Set<String>()
                searchDirs = searchDirs.filter { seenDirs.insert($0.standardizedFileURL.path).inserted }

                var candidateURLs: [URL] = []
                for sd in searchDirs {
                    guard let entries = try? fm.contentsOfDirectory(at: sd, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
                    let folderLower = sd.lastPathComponent.lowercased()
                    for url in entries {
                        let lower = url.lastPathComponent.lowercased()
                        guard (lower.hasSuffix(".tif") || lower.hasSuffix(".tiff")), !lower.hasPrefix("._") else { continue }
                        let isMaskName = lower.contains("_mask") || lower.contains("_cp_masks") || lower.contains("_seg_mask")
                        guard isMaskName else { continue }
                        let matchesFolder = folderLower == "_masks" || (folderLower == "_fieldglass_masks" && (stem.isEmpty || lower.contains(stem)))
                        guard lower.contains(stem) || matchesFolder else { continue }
                        let std = url.standardizedFileURL.path
                        guard !alreadyLoaded.contains(std) else { continue }
                        // Skip huge (>80 MB) remote masks in automatic scan to keep load instant
                        let fsz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                        if fsz > 80_000_000 { continue }
                        candidateURLs.append(url)
                    }
                }
                candidateURLs.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                var found: [SegmentationMaskLayer] = []
                for (i, url) in candidateURLs.prefix(12).enumerated() {
                    guard let plane = try? TIFFReader.read(url: url),
                          plane.width == width, plane.height == height else { continue }
                    let count = DIPSInspector.countUniqueLabels(in: plane.pixels)
                    let base = url.deletingPathExtension().lastPathComponent
                    var label = base
                    if label.lowercased().hasPrefix(stem + "_") {
                        label = String(label.dropFirst(stem.count + 1))
                    }
                    if label.lowercased().hasPrefix("fg_") {
                        label = String(label.dropFirst(3))
                    }
                    label = label
                        .replacingOccurrences(of: "_cp_masks", with: "")
                        .replacingOccurrences(of: "_mask", with: "")
                        .trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
                    if label.isEmpty { label = "Mask \(i + 1)" }
                    let src: MaskLayerSource = base.localizedCaseInsensitiveContains("cpsam") ? .cellposeSAM
                        : (base.localizedCaseInsensitiveContains("cyto") || base.localizedCaseInsensitiveContains("nuclei") ? .cellpose
                        : (base.localizedCaseInsensitiveContains("thresh") ? .threshold : .imported))
                    found.append(SegmentationMaskLayer(
                        name: label,
                        source: src,
                        url: url,
                        plane: plane,
                        objectCount: count,
                        isVisible: false,
                        colorARGB: SegmentationMaskLayer.defaultPaletteARGB[(i + 1) % SegmentationMaskLayer.defaultPaletteARGB.count]
                    ))
                }
                return found
            }.value

            await MainActor.run {
                guard let self, self.loadToken == token, !discovered.isEmpty else { return }
                let existingPaths = Set(self.maskLayers.compactMap { $0.url?.standardizedFileURL.path })
                var added = 0
                for layer in discovered {
                    if let p = layer.url?.standardizedFileURL.path, existingPaths.contains(p) { continue }
                    self.maskLayers.append(layer)
                    added += 1
                }
                if self.activeMaskLayerID == nil, let first = self.maskLayers.first {
                    self.selectMaskLayer(first.id)
                }
                if added > 0 {
                    self.flashStatus("Discovered \(added) additional mask layer\(added == 1 ? "" : "s")")
                }
            }
        }
    }

    // MARK: Multi-Layer Manipulation

    func addMaskLayer(
        plane: TIFFPlane,
        name: String,
        source: MaskLayerSource,
        url: URL? = nil,
        objectCount: Int? = nil,
        roiScopeLabel: String? = nil,
        modelLabel: String? = nil,
        mode: CellposeOutputMode = .addNewLayer
    ) {
        guard let b = bundle, plane.width == b.width, plane.height == b.height else {
            flashStatus("Mask dimensions don't match active image")
            return
        }
        let count = objectCount ?? DIPSInspector.countUniqueLabels(in: plane.pixels)
        switch mode {
        case .mergeIntoActive:
            if let activeID = activeMaskLayerID,
               let idx = maskLayers.firstIndex(where: { $0.id == activeID }),
               let merged = SegmentationMaskLayer.merge(base: maskLayers[idx].plane, incoming: plane) {
                maskLayers[idx].plane = merged.plane
                maskLayers[idx].objectCount = merged.objectCount
                maskLayers[idx].url = url ?? maskLayers[idx].url
                attachMaskPlane(merged.plane, url: maskLayers[idx].url ?? plane.url, cellCount: merged.objectCount)
                lastMaskStats = nil
                scheduleAutoSaveSidecarIfEnabled()
                flashStatus("Merged into “\(maskLayers[idx].name)” (\(Fmt.grouped(merged.objectCount)) objects total)")
                return
            }
            // Fall through to add new layer if no active layer exists
            fallthrough
        case .addNewLayer:
            let col = SegmentationMaskLayer.defaultPaletteARGB[maskLayers.count % SegmentationMaskLayer.defaultPaletteARGB.count]
            let layer = SegmentationMaskLayer(
                name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Mask \(maskLayers.count + 1)" : name,
                source: source,
                url: url,
                plane: plane,
                objectCount: count,
                isVisible: true,
                colorARGB: col,
                roiScopeLabel: roiScopeLabel,
                modelLabel: modelLabel
            )
            maskLayers.append(layer)
            activeMaskLayerID = layer.id
            attachMaskPlane(plane, url: url ?? plane.url, cellCount: count)
            lastMaskStats = nil
            scheduleAutoSaveSidecarIfEnabled()
            flashStatus("Added mask layer “\(layer.name)” (\(Fmt.grouped(count)) objects)")
        case .replaceActive:
            if let activeID = activeMaskLayerID,
               let idx = maskLayers.firstIndex(where: { $0.id == activeID }) {
                maskLayers[idx].plane = plane
                maskLayers[idx].objectCount = count
                maskLayers[idx].url = url ?? maskLayers[idx].url
                maskLayers[idx].source = source
                if !name.isEmpty { maskLayers[idx].name = name }
                attachMaskPlane(plane, url: url ?? plane.url, cellCount: count)
                lastMaskStats = nil
                scheduleAutoSaveSidecarIfEnabled()
                flashStatus("Replaced “\(maskLayers[idx].name)” (\(Fmt.grouped(count)) objects)")
            } else {
                addMaskLayer(plane: plane, name: name, source: source, url: url, objectCount: count,
                             roiScopeLabel: roiScopeLabel, modelLabel: modelLabel, mode: .addNewLayer)
            }
        }
    }

    func selectMaskLayer(_ id: UUID) {
        guard let layer = maskLayers.first(where: { $0.id == id }) else { return }
        activeMaskLayerID = id
        selectedCellID = nil
        lastMaskStats = nil
        attachMaskPlane(layer.plane, url: layer.url ?? layer.plane.url, cellCount: layer.objectCount)
        if !showMasks { showMasks = true }
        if !managedROIs.isEmpty { measureManagedROIs() }
        requestRedraw()
    }

    func toggleMaskLayerVisibility(_ id: UUID) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        maskLayers[idx].isVisible.toggle()
        if id == activeMaskLayerID {
            showMasks = maskLayers[idx].isVisible
        }
        requestRedraw()
    }

    func renameMaskLayer(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        maskLayers[idx].name = trimmed
    }

    func setMaskLayerColor(_ id: UUID, argb: UInt32) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        maskLayers[idx].colorARGB = argb
        requestRedraw()
    }

    func removeMaskLayer(_ id: UUID) {
        maskLayers.removeAll { $0.id == id }
        if maskLayers.isEmpty {
            activeMaskLayerID = nil
            lastMaskStats = nil
            clearMaskPlane()
        } else if activeMaskLayerID == id, let next = maskLayers.first {
            selectMaskLayer(next.id)
        }
        scheduleAutoSaveSidecarIfEnabled()
        flashStatus("Removed mask layer")
    }

    func mergeMaskLayerIntoActive(_ layerID: UUID) {
        guard let incoming = maskLayers.first(where: { $0.id == layerID }) else { return }
        guard let activeID = activeMaskLayerID,
              activeID != layerID,
              let activeIdx = maskLayers.firstIndex(where: { $0.id == activeID }) else {
            flashStatus("Select a different active mask layer to merge into")
            return
        }
        guard let merged = SegmentationMaskLayer.merge(base: maskLayers[activeIdx].plane, incoming: incoming.plane) else {
            flashStatus("Could not merge mask layers (dimension mismatch)")
            return
        }
        maskLayers[activeIdx].plane = merged.plane
        maskLayers[activeIdx].objectCount = merged.objectCount
        attachMaskPlane(merged.plane, url: maskLayers[activeIdx].url ?? merged.plane.url, cellCount: merged.objectCount)
        lastMaskStats = nil
        scheduleAutoSaveSidecarIfEnabled()
        flashStatus("Merged “\(incoming.name)” into “\(maskLayers[activeIdx].name)” (\(Fmt.grouped(merged.objectCount)) objects total)")
    }

    func presentImportMaskLayerPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Segmentation Mask Layer (*_mask.tif)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.tiff]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            attachMaskOverlay(from: url, mode: .addNewLayer)
        }
    }

    func saveMaskLayer(_ id: UUID) {
        guard let layer = maskLayers.first(where: { $0.id == id }) else { return }
        let panel = NSSavePanel()
        panel.title = "Save Segmentation Mask Layer (16-bit Label TIFF)"
        let safe = layer.name.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        panel.nameFieldStringValue = "\(bundle?.title ?? "Fieldglass")_\(safe)_mask.tif"
        panel.allowedContentTypes = [.tiff]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try Self.writeUint16LabelTIFF(plane: layer.plane, physicalSizeXUm: bundle?.physicalSizeXUm, to: dest)
            if let idx = maskLayers.firstIndex(where: { $0.id == id }) {
                maskLayers[idx].url = dest
            }
            flashStatus("Saved mask “\(layer.name)” -> \(dest.lastPathComponent)")
        } catch {
            errorMessage = "Mask save failed: \(error.localizedDescription)"
        }
    }

    static func writeUint16LabelTIFF(plane: TIFFPlane, physicalSizeXUm: Double?, to dest: URL) throws {
        let ch = LoadedChannel(
            index: 0, label: "Mask", wavelengthNm: nil, plane: plane,
            stats: HistogramMath.computeStats(pixels: plane.pixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, gamma: 1.0, tint: .gray, lut: .grayscale)
        )
        let b = ChannelBundle(
            title: dest.lastPathComponent,
            sourceDirectory: dest.deletingLastPathComponent(),
            width: plane.width, height: plane.height,
            channels: [ch],
            physicalSizeXUm: physicalSizeXUm,
            isLabelMask: true,
            maskCellCount: DIPSInspector.countUniqueLabels(in: plane.pixels)
        )
        try HeadlessExporter.writeRaw16BitTIFF(bundle: b, to: dest, showRaw: false, preserveAllChannels: true)
    }

    // MARK: Direct Mask Object Quantification (NO ROI conversion required!)

    func resolveROIsForScope(_ scope: ROIRunScope) -> (rois: [ImageJROI], label: String) {
        switch scope {
        case .fullImage:
            return ([], "Full Image")
        case .activeRegion:
            if let ctx = activeRegionContext {
                if let rid = ctx.roiID, let roi = managedROIs.first(where: { $0.id == rid }) {
                    return ([roi], "ROI: \(roi.name)")
                }
                return ([ImageJROI.rectangle(name: ctx.title, rect: ctx.rect)], ctx.title)
            }
            return ([], "Full Image")
        case .selectedROIs:
            let sel = managedROIs.filter { selectedROIIDs.contains($0.id) || $0.id == selectedROIID }
            if !sel.isEmpty {
                return (sel, sel.count == 1 ? "ROI: \(sel[0].name)" : "\(sel.count) Selected ROIs")
            }
            return resolveROIsForScope(.activeRegion)
        case .allManagedROIs:
            let vis = managedROIs.filter(\.isVisible)
            let list = vis.isEmpty ? managedROIs : vis
            if !list.isEmpty {
                return (list, "All \(list.count) ROIs")
            }
            return ([], "Full Image")
        }
    }

    func resolveROIGeometries(for scope: ROIRunScope) -> [ROIScopeGeometry] {
        guard let b = bundle else { return [] }
        let resolved = resolveROIsForScope(scope)
        return resolved.rois.compactMap { ROIScopeGeometry.from(roi: $0, imageWidth: b.width, imageHeight: b.height) }
    }

    func extractActiveMaskStats(scope: ROIRunScope? = nil) {
        guard let b = bundle else { return }
        syncMaskLayersFromBundle()
        let activeScope = scope ?? maskStatsScope
        maskStatsScope = activeScope
        let layer = activeMaskLayer
        let maskPlane: TIFFPlane? = layer?.plane ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane)
        guard let maskPlane else {
            flashStatus("No segmentation mask loaded — run Cellpose/SAM or import a *_mask.tif first")
            return
        }
        let layerName = layer?.name ?? "Primary Mask"
        let resolved = resolveROIsForScope(activeScope)
        let rawFlag = showRaw
        let spots = effectiveSpotiflow != nil ? filteredSpotiflowSpots() : nil
        let token = loadToken
        isExtractingMaskStats = true

        Task { [weak self] in
            let summary = await Task.detached(priority: .userInitiated) {
                MaskStatsEngine.extract(
                    maskPlane: maskPlane,
                    layerName: layerName,
                    bundle: b,
                    showRaw: rawFlag,
                    scopeROIs: resolved.rois,
                    scopeLabel: resolved.label,
                    spots: spots
                )
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                self.isExtractingMaskStats = false
                self.lastMaskStats = summary
                self.flashStatus(String(format: "Extracted stats for %@ objects (%.0f ms)", Fmt.grouped(summary.objectCount), summary.elapsedMs))
            }
        }
    }

    func copyMaskStatsTSV() {
        guard let stats = lastMaskStats, !stats.objects.isEmpty else {
            flashStatus("Click Extract Stats first")
            return
        }
        let tsv = MaskStatsEngine.formatTable(stats, delimiter: "\t")
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(tsv, forType: .string)
        flashStatus("Copied \(Fmt.grouped(stats.objectCount)) mask object stats (TSV — paste into Excel/Prism/R)")
    }

    func exportMaskStatsCSV() {
        guard let stats = lastMaskStats, !stats.objects.isEmpty else {
            flashStatus("Click Extract Stats first")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Mask Object Statistics (CSV)"
        let safeLayer = stats.layerName.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        panel.nameFieldStringValue = "\(bundle?.title ?? "Fieldglass")_\(safeLayer)_stats.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            let csv = MaskStatsEngine.formatTable(stats, delimiter: ",")
            try csv.write(to: dest, atomically: true, encoding: .utf8)
            flashStatus("Exported \(Fmt.grouped(stats.objectCount)) objects to \(dest.lastPathComponent)")
        } catch {
            errorMessage = "CSV export failed: \(error.localizedDescription)"
        }
    }

    func zoomToMaskObject(_ obj: MaskObjectStat) {
        if obj.id <= UInt32(UInt16.max) {
            selectedCellID = UInt16(obj.id)
        }
        let pad = max(24.0, max(obj.bbox.width, obj.bbox.height) * 0.9)
        let targetW = max(48.0, obj.bbox.width + pad * 2)
        let targetH = max(48.0, obj.bbox.height + pad * 2)
        let vp = contentPixelSize
        if vp.width > 0 && vp.height > 0 {
            let newScale = min(16.0, max(0.5, min(Double(vp.width) / targetW, Double(vp.height) / targetH)))
            focus(onImage: CGPoint(x: obj.centroidX, y: obj.centroidY), atScale: newScale)
        } else {
            focus(onImage: CGPoint(x: obj.centroidX, y: obj.centroidY), atScale: max(scale, 2.0))
        }
        if !showMasks { showMasks = true }
        requestRedraw()
    }

    // MARK: Unified ROI + Mask Sidecar Saving & Optional Auto-Save Beside Image

    func sidecarROIArchiveURL(for bundle: ChannelBundle) -> URL {
        let first = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url ?? bundle.sourceDirectory.appendingPathComponent(bundle.title)
        let stem = DIPSInspector.tiffStem(of: first)
        return bundle.sourceDirectory.appendingPathComponent("\(stem).fieldglass_rois.zip")
    }

    func setAutoSaveROIsAndMasks(_ enabled: Bool) {
        autoSaveROIsAndMasks = enabled
        UserDefaults.standard.set(enabled, forKey: "FGAutoSaveROIsAndMasks")
        if enabled {
            saveSidecarROIsAndMasksNow(silent: false)
        } else {
            flashStatus("Auto-Save ROIs & Masks OFF")
        }
    }

    func scheduleAutoSaveSidecarIfEnabled() {
        guard autoSaveROIsAndMasks, bundle != nil else { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.saveSidecarROIsAndMasksNow(silent: true)
        }
    }

    func saveSidecarROIsAndMasksNow(silent: Bool = false) {
        guard let b = bundle else { return }
        let rois = effectiveExportROIs()
        let roiURL = sidecarROIArchiveURL(for: b)
        var savedParts: [String] = []
        if !rois.isEmpty {
            if (try? ImageJROICodec.save(rois, to: roiURL)) != nil {
                savedParts.append("\(rois.count) ROI\(rois.count == 1 ? "" : "s")")
            }
        } else if FileManager.default.fileExists(atPath: roiURL.path) {
            try? FileManager.default.removeItem(at: roiURL)
        }
        // Save any unsaved/in-memory mask layers ONLY into sibling `_fieldglass_masks/<stem>_fg_<slug>[_<n>]_mask.tif`
        // (auto-incrementing if exists — NEVER overwriting any existing file or DIPS `_masks/` file!).
        let first = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent(b.title)
        let stem = DIPSInspector.tiffStem(of: first)
        let fgMasksDir = b.sourceDirectory.appendingPathComponent("_fieldglass_masks", isDirectory: true)
        let fm = FileManager.default
        var maskSaves = 0
        for i in maskLayers.indices {
            let layer = maskLayers[i]
            let needsWrite = (layer.url == nil) || !fm.fileExists(atPath: layer.url!.path)
            if needsWrite {
                let rawSlug = layer.name
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
                let slug = rawSlug.isEmpty ? "layer\(i + 1)" : rawSlug
                try? fm.createDirectory(at: fgMasksDir, withIntermediateDirectories: true)
                var dest = fgMasksDir.appendingPathComponent("\(stem)_fg_\(slug)_mask.tif")
                if fm.fileExists(atPath: dest.path) {
                    var n = 2
                    while fm.fileExists(atPath: dest.path) {
                        dest = fgMasksDir.appendingPathComponent("\(stem)_fg_\(slug)_\(n)_mask.tif")
                        n += 1
                    }
                }
                if (try? Self.writeUint16LabelTIFF(plane: layer.plane, physicalSizeXUm: b.physicalSizeXUm, to: dest)) != nil {
                    maskLayers[i].url = dest
                    maskSaves += 1
                }
            }
        }
        if maskSaves > 0 { savedParts.append("\(maskSaves) mask\(maskSaves == 1 ? "" : "s")") }
        if !silent {
            if savedParts.isEmpty {
                flashStatus("ROIs & Masks already up to date beside \(b.title)")
            } else {
                flashStatus("Saved \(savedParts.joined(separator: " + ")) beside \(b.title)")
            }
        }
    }

    /// Exports a complete folder or sidecar package containing `RoiSet.zip`, every mask layer `*_mask.tif`,
    /// ROI measurements CSV, and Mask Object Stats CSV in one click!
    func presentSaveROIsAndMasksPackagePanel() {
        guard let b = bundle else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Save ROIs + Mask Layers + Stats"
        panel.prompt = "Save Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = b.sourceDirectory
        guard panel.runModal() == .OK, let dir = panel.url else { return }

        let first = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent(b.title)
        let stem = DIPSInspector.tiffStem(of: first)
        var saved: [String] = []
        do {
            let rois = effectiveExportROIs()
            if !rois.isEmpty {
                let roiZip = dir.appendingPathComponent("\(stem)_RoiSet.zip")
                try ImageJROICodec.save(rois, to: roiZip)
                saved.append("RoiSet.zip (\(rois.count))")
            }
            if !roiMeasurements.isEmpty {
                let measURL = dir.appendingPathComponent("\(stem)_roi_measurements.csv")
                try ROIMeasurementEngine.formatTable(roiMeasurements, delimiter: ",").write(to: measURL, atomically: true, encoding: .utf8)
                saved.append("ROI CSV")
            }
            syncMaskLayersFromBundle()
            for (idx, layer) in maskLayers.enumerated() {
                let safe = layer.name.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
                let maskURL = dir.appendingPathComponent("\(stem)_\(safe.isEmpty ? "layer\(idx + 1)" : safe)_mask.tif")
                try Self.writeUint16LabelTIFF(plane: layer.plane, physicalSizeXUm: b.physicalSizeXUm, to: maskURL)
                saved.append(maskURL.lastPathComponent)
            }
            if let stats = lastMaskStats, !stats.objects.isEmpty {
                let statsURL = dir.appendingPathComponent("\(stem)_mask_object_stats.csv")
                try MaskStatsEngine.formatTable(stats, delimiter: ",").write(to: statsURL, atomically: true, encoding: .utf8)
                saved.append("Mask Stats CSV")
            }
            if saved.isEmpty {
                flashStatus("Nothing to save yet — draw an ROI or generate a mask first")
            } else {
                flashStatus("Saved \(saved.joined(separator: " · "))")
            }
        } catch {
            errorMessage = "Save ROIs + Masks failed: \(error.localizedDescription)"
        }
    }

    /// Restores `<stem>.fieldglass_rois.zip` sidecar ONLY if it exists right beside the newly loaded image!
    func restoreSavedSidecarROIsIfPresent() {
        guard let b = bundle, managedROIs.isEmpty else { return }
        let url = sidecarROIArchiveURL(for: b)
        guard FileManager.default.fileExists(atPath: url.path),
              let loaded = try? ImageJROICodec.load(from: url), !loaded.isEmpty else { return }
        managedROIs = loaded
        selectedROIID = loaded.first?.id
        showManagedROIs = true
        measureManagedROIs()
        flashStatus("Restored \(loaded.count) saved ROI\(loaded.count == 1 ? "" : "s") from sidecar")
    }
}
