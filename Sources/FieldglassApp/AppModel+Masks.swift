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

    /// Resolves the raw 32-bit `MaskPlane` backing `layer` (ignoring `excludedCellIDs`), or nil if none.
    func rawMask32Plane(for layer: SegmentationMaskLayer) -> MaskPlane? {
        if let mapped = maskPlanes32ByID[layer.id],
           mapped.width == layer.plane.width, mapped.height == layer.plane.height {
            return mapped
        }
        guard !dirtyMaskLayerIDs.contains(layer.id),
              let url = layer.url?.standardizedFileURL else {
            return nil
        }
        if let mA = spatialMaskA, mA.width == layer.plane.width, mA.height == layer.plane.height,
           url == mA.url.standardizedFileURL {
            return mA
        }
        if let mB = spatialMaskB, mB.width == layer.plane.width, mB.height == layer.plane.height,
           url == mB.url.standardizedFileURL {
            return mB
        }
        return nil
    }

    /// Returns a 32-bit `MaskPlane` with `excludedCellIDs` zeroed out (O(1) when empty).
    nonisolated static func effectiveMask32Plane(from raw: MaskPlane, excludedCellIDs: Set<UInt32>) -> MaskPlane {
        raw.applyingExclusions(excludedCellIDs)
    }

    /// Resolves the effective 32-bit `MaskPlane` for `layer` (applying `excludedCellIDs` with memoized caching).
    func effectiveMask32Plane(for layer: SegmentationMaskLayer) -> MaskPlane? {
        guard let raw = rawMask32Plane(for: layer) else { return nil }
        guard !layer.excludedCellIDs.isEmpty else { return raw }
        if let cached = effectiveMask32Cache[layer.id],
           cached.excluded == layer.excludedCellIDs,
           cached.rawCount == raw.uniqueCellCount,
           cached.rawMax == raw.maxLabelID,
           cached.plane.width == raw.width, cached.plane.height == raw.height {
            return cached.plane
        }
        let filtered = Self.effectiveMask32Plane(from: raw, excludedCellIDs: layer.excludedCellIDs)
        effectiveMask32Cache[layer.id] = (layer.excludedCellIDs, raw.uniqueCellCount, raw.maxLabelID, filtered)
        return filtered
    }

    /// Resolves the 32-bit `MaskPlane` ONLY when the active mask layer truly owns a 32-bit plane
    /// (never letting `spatialMaskA` shadow a switched/created Cellpose, Threshold, Clean, Merged, or Imported layer!).
    func activeMask32Plane(for b: ChannelBundle) -> MaskPlane? {
        if maskLayers.isEmpty {
            guard let mA = spatialMaskA, mA.width == b.width, mA.height == b.height else { return nil }
            return mA
        }
        guard let active = activeMaskLayer else { return nil }
        guard let eff = effectiveMask32Plane(for: active),
              eff.width == b.width, eff.height == b.height else {
            return nil
        }
        return eff
    }

    /// Visible mask layers matching the active image dimensions for live WYSIWYG compositing.
    var visibleMaskLayersForLiveComposite: [SegmentationMaskLayer] {
        guard showMasks, let b = bundle, !b.isLabelMask, !showDualMaskOverlay else { return [] }
        return maskLayers.filter { $0.isVisible && $0.plane.width == b.width && $0.plane.height == b.height }
    }

    /// True whenever multiple mask layers are visible simultaneously, a non-active layer is visible,
    /// or any visible layer uses an explicit custom tint color (matches Export Studio WYSIWYG!).
    var usesMultiLayerMaskComposite: Bool {
        let vis = visibleMaskLayersForLiveComposite
        guard !vis.isEmpty else { return false }
        if vis.count > 1 { return true }
        if vis[0].id != activeMaskLayerID { return true }
        return customColoredMaskLayerIDs.contains(vis[0].id)
    }

    // MARK: Auto-Discovery of All Mask Layers for Stacks, DIPS & Combined Datasets

    /// Synchronizes the primary mask plane already attached to `bundle` into `maskLayers` (idempotent).
    func syncMaskLayersFromBundle() {
        guard let b = bundle else {
            maskLayers = []
            activeMaskLayerID = nil
            bundleMaskSourceLayerID = nil
            dirtyMaskLayerIDs = []
            return
        }
        if let srcID = bundleMaskSourceLayerID,
           maskLayers.contains(where: { $0.id == srcID }) {
            return
        }

        let primaryPlane = b.isLabelMask ? b.channels.first?.plane : b.maskPlane
        if maskLayers.isEmpty {
            if let plane = primaryPlane {
                let url = b.maskURL ?? plane.url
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
                    colorARGB: SegmentationMaskLayer.defaultPaletteARGB[0],
                    roiScopeLabel: "Full Image"
                )
                maskLayers.insert(layer, at: 0)
                activeMaskLayerID = layer.id
                bundleMaskSourceLayerID = layer.id
            } else if let mA = spatialMaskA {
                let plane16 = mA.toUInt16TIFFPlane()
                let scopeLabel = mA.maxLabelID > UInt32(UInt16.max) ? "32-bit Spatial" : "Full Image"
                let layer = SegmentationMaskLayer(
                    name: "Spatial Mask A",
                    source: .spatial,
                    url: mA.url,
                    plane: plane16,
                    objectCount: mA.uniqueCellCount,
                    isVisible: showMasks,
                    colorARGB: SegmentationMaskLayer.defaultPaletteARGB[0],
                    roiScopeLabel: scopeLabel
                )
                maskLayers.insert(layer, at: 0)
                activeMaskLayerID = layer.id
                bundleMaskSourceLayerID = layer.id
                maskPlanes32ByID[layer.id] = mA
            }
            return
        }

        // Non-empty `maskLayers`: bind `bundleMaskSourceLayerID` without blindly overwriting dirty/curated layers
        // or inserting phantom duplicate layers.
        if let plane = primaryPlane {
            let url = b.maskURL ?? plane.url
            let stdPath = url.standardizedFileURL.path
            if let existingIdx = maskLayers.firstIndex(where: { $0.url?.standardizedFileURL.path == stdPath }) {
                let existingID = maskLayers[existingIdx].id
                if !dirtyMaskLayerIDs.contains(existingID) && maskLayers[existingIdx].excludedCellIDs.isEmpty {
                    maskLayers[existingIdx].plane = plane
                    maskLayers[existingIdx].objectCount = b.maskCellCount > 0
                        ? b.maskCellCount
                        : DIPSInspector.countUniqueLabels(in: plane.pixels)
                }
                bundleMaskSourceLayerID = existingID
                if activeMaskLayerID == nil { activeMaskLayerID = existingID }
            } else if let active = activeMaskLayer,
                      active.plane.width == plane.width, active.plane.height == plane.height {
                bundleMaskSourceLayerID = active.id
                if activeMaskLayerID == nil { activeMaskLayerID = active.id }
            }
        }
    }

    /// Strips trailing wavelength/channel suffixes (e.g. `_405nm`, `_ch0`, `_C1`, `_dapi`) for cross-folder `_detect/` stem matching.
    private nonisolated static func cleanMaskStem(_ stem: String) -> String {
        var s = stem.lowercased()
        let patterns = [
            #"[_\-.](?:ch|c)?\d{3,4}nm$"#,
            #"[_\-.](?:ch|c)\d+$"#,
            #"[_\-.](?:dapi|hoechst|fitc|gfp|cy3|cy5|tritc|txred|af\d{3})$"#,
        ]
        for pat in patterns {
            if let r = s.range(of: pat, options: .regularExpression) {
                let trimmed = String(s[..<r.lowerBound])
                if !trimmed.isEmpty { s = trimmed }
            }
        }
        return s
    }

    /// Formats friendly layer names for `chromasuite detect` `_labels_*.tif` masks (e.g. `"Compartments (405nm)"`, `"Dense Regions"`).
    private nonisolated static func friendlyDetectMaskLabel(baseName: String, fallbackIndex: Int) -> String {
        let lower = baseName.lowercased()
        let suffixRaw: String = {
            if let r = lower.range(of: "_labels_") {
                return String(baseName[r.upperBound...])
            }
            if let r = lower.range(of: "_labels") {
                return String(baseName[r.upperBound...])
            }
            return baseName
        }()
        let cleaned = suffixRaw.trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
        let cleanLower = cleaned.lowercased()

        let nmToken: String? = {
            if let r = cleanLower.range(of: #"\b\d{3,4}nm\b"#, options: .regularExpression) {
                return String(cleanLower[r])
            }
            if let r = cleanLower.range(of: #"(?:^|[_\-])(\d{3,4})nm(?:$|[_\-])"#, options: .regularExpression) {
                let matched = String(cleanLower[r]).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
                return matched
            }
            return nil
        }()

        if cleanLower.contains("dense") {
            return nmToken.map { "Dense Regions (\($0))" } ?? "Dense Regions"
        }
        if cleanLower.contains("compartment") || cleanLower.contains("nuclei") || cleanLower.contains("cell") || cleanLower.hasPrefix("l1") {
            return nmToken.map { "Compartments (\($0))" } ?? "Compartments"
        }
        if cleanLower.contains("puncta") || cleanLower.hasPrefix("l2") {
            return nmToken.map { "Puncta Regions (\($0))" } ?? "Puncta Regions"
        }
        if let nm = nmToken, cleanLower == nm || cleanLower == "ch_\(nm)" || cleanLower == "ch\(nm)" {
            return "Compartments (\(nm))"
        }
        if cleaned.isEmpty {
            return "Detect Mask \(fallbackIndex + 1)"
        }
        let words = cleaned
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { tok -> String in
                let s = String(tok)
                if s.lowercased().hasSuffix("nm") && s.dropLast(2).allSatisfy(\.isNumber) {
                    return s.lowercased()
                }
                return s.prefix(1).uppercased() + s.dropFirst().lowercased()
            }
        return words.joined(separator: " ")
    }

    /// True when `url` lives inside Fieldglass's own auto-generated `_fieldglass_masks/` directory.
    nonisolated static func isFieldglassGeneratedMaskURL(_ url: URL) -> Bool {
        url.deletingLastPathComponent().lastPathComponent.lowercased() == "_fieldglass_masks"
    }

    /// True when the mask layer comes from an important upstream/external source (DIPS `_masks/`,
    /// Spatial bundle, standalone label mask, or user-imported file outside `_fieldglass_masks/`)
    /// that should never be silently moved to Trash without explicit user confirmation.
    func isProtectedMaskLayer(_ layer: SegmentationMaskLayer) -> Bool {
        if bundle?.isLabelMask == true { return true }
        if layer.source == .dips || layer.source == .spatial { return true }
        if let url = layer.url, !Self.isFieldglassGeneratedMaskURL(url) { return true }
        return false
    }

    /// Tiny JSON sidecar inside `<sourceDir>/_fieldglass_masks/` remembering dismissed mask file paths
    /// across image reopens so removed upstream masks do not silently resurrect next time the TIFF opens.
    nonisolated static func dismissedMasksSidecarURL(for b: ChannelBundle) -> URL {
        let first = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent(b.title)
        let stem = DIPSInspector.tiffStem(of: first)
        let safeStem = stem.isEmpty ? "fieldglass" : stem
        return b.sourceDirectory
            .appendingPathComponent("_fieldglass_masks", isDirectory: true)
            .appendingPathComponent("\(safeStem)_dismissed_masks.json")
    }

    nonisolated static func loadDismissedMaskPaths(from url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(arr)
    }

    func persistDismissedMaskPaths() {
        guard let b = bundle, !isUnsavedCropWorkspace, !b.isLabelMask else { return }
        let sidecarURL = Self.dismissedMasksSidecarURL(for: b)
        let paths = Array(removedMaskLayerPaths).sorted()
        Task.detached(priority: .utility) {
            let fm = FileManager.default
            if paths.isEmpty {
                if fm.fileExists(atPath: sidecarURL.path) {
                    try? fm.removeItem(at: sidecarURL)
                }
                return
            }
            try? fm.createDirectory(at: sidecarURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(paths) {
                try? data.write(to: sidecarURL, options: .atomic)
            }
        }
    }

    /// True when the user has removed one or more disk-backed mask layers that can be restored from disk.
    var hasRemovedDiscoveredMaskLayers: Bool {
        guard !removedMaskLayerPaths.isEmpty else { return false }
        let loadedPaths = Set(maskLayers.compactMap { $0.url?.standardizedFileURL.path })
        let fm = FileManager.default
        return removedMaskLayerPaths.contains { !loadedPaths.contains($0) && fm.fileExists(atPath: $0) }
    }

    /// Restores user-removed disk-backed mask layers cleanly (undoable).
    func restoreDiscoveredMaskLayers() {
        guard !removedMaskLayerPaths.isEmpty else { return }
        recordUndo("Restore Discovered Masks")
        let restoredPaths = removedMaskLayerPaths
        removedMaskLayerPaths.removeAll()
        restoredProjectMaskExternalPaths.subtract(restoredPaths)
        persistDismissedMaskPaths()
        bumpMaskLayerVersion()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Restoring discovered mask layers…")
        discoverAdditionalMaskLayers(extraCandidatePaths: restoredPaths, isExplicitRestore: true)
    }

    /// Scans the active image's directory, `_masks/`, and sibling `_detect/` for additional same-dimension
    /// `*_mask.tif`, `*_masks.tif`, `*_cp_masks.tif`, and `chromasuite detect` `<stem>_labels_*.tif` masks off `@MainActor`.
    func discoverAdditionalMaskLayers() {
        discoverAdditionalMaskLayers(extraCandidatePaths: [], isExplicitRestore: false)
    }

    private func discoverAdditionalMaskLayers(extraCandidatePaths: Set<String>, isExplicitRestore: Bool) {
        guard let b = bundle, !b.isLabelMask else { return }
        let token = loadToken
        let width = b.width
        let height = b.height
        let dir = b.sourceDirectory
        let firstURL = b.sourceURLs.first ?? b.channels.first?.plane.url ?? dir
        let stem = DIPSInspector.tiffStem(of: firstURL).lowercased()
        let cleanStem = Self.cleanMaskStem(stem)
        let dismissedSidecarURL = Self.dismissedMasksSidecarURL(for: b)
        let initialAlreadyLoaded = Set(maskLayers.compactMap { $0.url?.standardizedFileURL.path })
            .union(restoredProjectMaskExternalPaths)
            .union(removedMaskLayerPaths)
        let spatialMaskDescriptorsByPath: [String: SpatialMaskDescriptor] = {
            guard let sb = spatialBundle else { return [:] }
            var map: [String: SpatialMaskDescriptor] = [:]
            for desc in sb.maskDescriptors {
                let resolved = sb.bundleURL.appendingPathComponent(desc.path).standardizedFileURL.path
                map[resolved] = desc
            }
            return map
        }()
        let spatialBundleURL = spatialBundle?.bundleURL

        Task { [weak self] in
            let (discovered, persistedDismissed) = await Task.detached(priority: .utility) { () -> ([(layer: SegmentationMaskLayer, mask32: MaskPlane?)], Set<String>) in
                let fm = FileManager.default
                let persistedDismissed: Set<String> = isExplicitRestore
                    ? []
                    : AppModel.loadDismissedMaskPaths(from: dismissedSidecarURL)
                let alreadyLoaded = initialAlreadyLoaded.union(persistedDismissed)
                let parentDir = dir.deletingLastPathComponent()
                let grandParentDir = parentDir.deletingLastPathComponent()
                var searchDirs = [
                    dir,
                    dir.appendingPathComponent("_fieldglass_masks", isDirectory: true),
                    parentDir.appendingPathComponent("_fieldglass_masks", isDirectory: true),
                    dir.appendingPathComponent("_masks", isDirectory: true),
                    parentDir.appendingPathComponent("_masks", isDirectory: true),
                    dir.appendingPathComponent("_detect", isDirectory: true),
                    parentDir.appendingPathComponent("_detect", isDirectory: true),
                    grandParentDir.appendingPathComponent("_detect", isDirectory: true),
                ]
                var seenDirs = Set<String>()
                searchDirs = searchDirs.filter { seenDirs.insert($0.standardizedFileURL.path).inserted }

                let matchStems = cleanStem != stem && !cleanStem.isEmpty ? [stem, cleanStem] : [stem]
                var candidateURLs: [(url: URL, isDetectLabels: Bool)] = []
                var seenFiles = Set<String>()
                if !stem.isEmpty {
                    for sd in searchDirs {
                        let isDetectDir = sd.lastPathComponent.lowercased() == "_detect"
                        guard let entries = try? fm.contentsOfDirectory(at: sd, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
                        for url in entries {
                            let lower = url.lastPathComponent.lowercased()
                            guard (lower.hasSuffix(".tif") || lower.hasSuffix(".tiff")), !lower.hasPrefix("._") else { continue }
                            let isMaskName = lower.contains("_mask") || lower.contains("_cp_masks") || lower.contains("_seg_mask")
                            let isDetectLabels = isDetectDir && (lower.contains("_labels_") || lower.hasSuffix("_labels.tif") || lower.hasSuffix("_labels.tiff"))
                            guard isMaskName || isDetectLabels else { continue }
                            let baseLower = url.deletingPathExtension().lastPathComponent.lowercased()
                            let matchesStem = matchStems.contains { s in
                                baseLower == s
                                    || baseLower.hasPrefix(s + "_")
                                    || baseLower.hasPrefix(s + "-")
                                    || baseLower.hasPrefix(s + ".")
                            }
                            guard matchesStem else { continue }
                            let std = url.standardizedFileURL.path
                            guard !alreadyLoaded.contains(std), seenFiles.insert(std).inserted else { continue }
                            // Skip huge (>80 MB) remote masks in automatic scan to keep load instant
                            let fsz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                            if !isExplicitRestore && fsz > 80_000_000 { continue }
                            candidateURLs.append((url, isDetectLabels))
                        }
                    }
                }
                for rawPath in extraCandidatePaths.sorted() {
                    let url = URL(fileURLWithPath: rawPath)
                    let std = url.standardizedFileURL.path
                    guard !alreadyLoaded.contains(std), seenFiles.insert(std).inserted else { continue }
                    guard fm.fileExists(atPath: std) else { continue }
                    let isDetectDir = url.deletingLastPathComponent().lastPathComponent.lowercased() == "_detect"
                    let lower = url.lastPathComponent.lowercased()
                    let isDetectLabels = isDetectDir && (lower.contains("_labels_") || lower.hasSuffix("_labels.tif") || lower.hasSuffix("_labels.tiff"))
                    candidateURLs.append((url, isDetectLabels))
                }
                candidateURLs.sort { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
                var found: [(layer: SegmentationMaskLayer, mask32: MaskPlane?)] = []
                for (i, item) in candidateURLs.prefix(16).enumerated() {
                    let url = item.url
                    let stdURLPath = url.standardizedFileURL.path
                    let spatialDesc = spatialMaskDescriptorsByPath[stdURLPath]
                    let decoded: (plane: TIFFPlane, count: Int, mask32: MaskPlane?)? = {
                        if let desc = spatialDesc, let sbURL = spatialBundleURL,
                           let mask32 = try? SpatialCompanionLoader.loadMask(desc, bundleURL: sbURL, fallbackWidth: width, fallbackHeight: height),
                           mask32.width == width, mask32.height == height {
                            let plane16 = mask32.toUInt16TIFFPlane()
                            let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                            return (plane16, mask32.uniqueCellCount, preserved32)
                        }
                        if let mask32 = try? TIFFReader.readMaskUInt32(url: url),
                           mask32.width == width, mask32.height == height {
                            let plane16 = mask32.toUInt16TIFFPlane()
                            let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                            return (plane16, mask32.uniqueCellCount, preserved32)
                        }
                        if let p = try? TIFFReader.read(url: url),
                           p.width == width, p.height == height {
                            return (p, DIPSInspector.countUniqueLabels(in: p.pixels), nil)
                        }
                        if isExplicitRestore,
                           let mask32 = try? MaskReader.read(url: url, expectedWidth: width, expectedHeight: height),
                           mask32.width == width, mask32.height == height {
                            let plane16 = mask32.toUInt16TIFFPlane()
                            let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                            return (plane16, mask32.uniqueCellCount, preserved32)
                        }
                        return nil
                    }()
                    guard let (plane, count, preserved32) = decoded else { continue }
                    let base = url.deletingPathExtension().lastPathComponent
                    let isSpatial = (spatialDesc != nil)
                    let label: String
                    if item.isDetectLabels {
                        label = Self.friendlyDetectMaskLabel(baseName: base, fallbackIndex: i)
                    } else if isSpatial {
                        label = "Spatial Mask A"
                    } else {
                        var raw = base
                        for s in matchStems where !s.isEmpty && raw.lowercased().hasPrefix(s + "_") {
                            raw = String(raw.dropFirst(s.count + 1))
                            break
                        }
                        if raw.lowercased().hasPrefix("fg_") {
                            raw = String(raw.dropFirst(3))
                        }
                        raw = raw
                            .replacingOccurrences(of: "_cp_masks", with: "")
                            .replacingOccurrences(of: "_mask", with: "")
                            .trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
                        label = raw.isEmpty ? "Mask \(i + 1)" : raw
                    }
                    let src: MaskLayerSource = isSpatial ? .spatial
                        : (base.localizedCaseInsensitiveContains("cpsam") ? .cellposeSAM
                        : (base.localizedCaseInsensitiveContains("cyto") || base.localizedCaseInsensitiveContains("nuclei") ? .cellpose
                        : (base.localizedCaseInsensitiveContains("thresh") ? .threshold : .imported)))
                    let layer = SegmentationMaskLayer(
                        name: label,
                        source: src,
                        url: url,
                        plane: plane,
                        objectCount: count,
                        isVisible: false,
                        colorARGB: SegmentationMaskLayer.defaultPaletteARGB[(i + 1) % SegmentationMaskLayer.defaultPaletteARGB.count],
                        modelLabel: item.isDetectLabels ? "chromasuite" : nil
                    )
                    found.append((layer, preserved32))
                }
                return (found, persistedDismissed)
            }.value

            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                if !isExplicitRestore && !persistedDismissed.isEmpty {
                    self.removedMaskLayerPaths.formUnion(persistedDismissed)
                    // Also honor persisted dismissals for any primary mask layer auto-attached at load time.
                    let dismissedLoadedIDs = self.maskLayers.compactMap { layer -> UUID? in
                        guard let p = layer.url?.standardizedFileURL.path,
                              persistedDismissed.contains(p) else { return nil }
                        return layer.id
                    }
                    if !dismissedLoadedIDs.isEmpty {
                        self.maskLayers.removeAll { dismissedLoadedIDs.contains($0.id) }
                        for id in dismissedLoadedIDs {
                            self.maskPlanes32ByID.removeValue(forKey: id)
                            self.customColoredMaskLayerIDs.remove(id)
                            self.dirtyMaskLayerIDs.remove(id)
                        }
                        if self.maskLayers.isEmpty {
                            self.activeMaskLayerID = nil
                            self.clearMaskPlane()
                        } else if let act = self.activeMaskLayerID, dismissedLoadedIDs.contains(act),
                                  let next = self.maskLayers.first(where: \.isVisible) ?? self.maskLayers.first {
                            self.activeMaskLayerID = next.id
                            let eff = self.effectiveMask32Plane(for: next)?.toUInt16TIFFPlane() ?? next.effectivePlane()
                            self.attachMaskPlane(eff, url: next.url, cellCount: next.activeObjectCount, sourceLayerID: next.id, forceShowMasks: false)
                        }
                        self.bumpMaskLayerVersion()
                        self.requestRedraw()
                    }
                }
                guard !discovered.isEmpty else {
                    if isExplicitRestore {
                        self.flashStatus("No discoverable mask files remain on disk")
                    }
                    return
                }
                let existingPaths = Set(self.maskLayers.compactMap { $0.url?.standardizedFileURL.path })
                    .union(self.removedMaskLayerPaths)
                let hadNoLayersBefore = self.maskLayers.isEmpty
                var added = 0
                for item in discovered {
                    let layer = item.layer
                    if let p = layer.url?.standardizedFileURL.path, existingPaths.contains(p) { continue }
                    self.maskLayers.append(layer)
                    if let m32 = item.mask32 {
                        self.maskPlanes32ByID[layer.id] = m32
                    }
                    added += 1
                }
                // Never auto-activate discovered secondary mask layers over an existing primary mask,
                // EXCEPT when `bundle.maskPlane == nil` and `_detect/` (`chromasuite`) discovers a
                // Compartments (or first `_detect/`) mask layer, OR on explicit user Restore when empty.
                if added > 0 {
                    var autoActivatedLabel: String? = nil
                    if self.bundle?.maskPlane == nil, self.spatialMaskA == nil {
                        let preferredIdx = self.maskLayers.firstIndex(where: {
                            $0.modelLabel == "chromasuite" && $0.name.localizedCaseInsensitiveContains("compartment")
                        }) ?? self.maskLayers.firstIndex(where: { $0.modelLabel == "chromasuite" })
                            ?? ((isExplicitRestore && hadNoLayersBefore) ? self.maskLayers.indices.first : nil)
                        if let idx = preferredIdx {
                            self.maskLayers[idx].isVisible = true
                            let layer = self.maskLayers[idx]
                            self.activeMaskLayerID = layer.id
                            let eff = self.effectiveMask32Plane(for: layer)?.toUInt16TIFFPlane() ?? layer.effectivePlane()
                            self.attachMaskPlane(
                                eff,
                                url: layer.url,
                                cellCount: layer.activeObjectCount,
                                sourceLayerID: layer.id,
                                forceShowMasks: true
                            )
                            self.rebindSpotCellIDsToActiveMask()
                            if self.showMaskManager {
                                self.extractActiveMaskStats()
                            }
                            autoActivatedLabel = layer.name
                        }
                    }
                    self.resolveWorkspaceModeIfAuto(allowDowngrade: false)
                    self.bumpMaskLayerVersion()
                    if self.cachedCompartmentAnalysis != nil || self.openWorkbenchWindows.contains(.exportStudio) {
                        self.refreshCompartmentAnalysis()
                    }
                    self.requestRedraw()
                    if isExplicitRestore {
                        self.flashStatus("Restored \(added) discovered mask layer\(added == 1 ? "" : "s")")
                    } else if let activeLabel = autoActivatedLabel {
                        self.flashStatus("Discovered \(added) mask layer\(added == 1 ? "" : "s") · active: \(activeLabel)")
                    } else {
                        self.flashStatus("Discovered \(added) additional mask layer\(added == 1 ? "" : "s")")
                    }
                } else if isExplicitRestore {
                    self.flashStatus("All discoverable mask layers are already loaded")
                }
            }
        }
    }

    // MARK: Canonical Mask Mutation Commit Pipeline & Shared 32-Bit Merge

    /// Canonical commit pipeline for every mask layer mutation (curation, erase, bake, rename,
    /// color, merge, replace, add, select, visibility, and removal) so cache invalidation, dirty
    /// tracking, overlay sync, spot rebinding, revision bumps, and auto-save never drift.
    func commitMaskLayerMutation(
        layerID: UUID? = nil,
        invalidateEffectiveCache: Bool = true,
        markDirty: Bool = false,
        clearStats: Bool = true,
        reattachActiveOverlay: Bool = false,
        rebindSpots: Bool = false,
        scheduleAutoSave: Bool = false,
        forceShowMasks: Bool? = nil,
        refreshStats: Bool = false
    ) {
        let targetID = layerID ?? activeMaskLayerID
        if invalidateEffectiveCache {
            if let id = targetID {
                effectiveMask32Cache.removeValue(forKey: id)
            } else {
                effectiveMask32Cache.removeAll()
            }
        }
        if markDirty, let id = targetID {
            dirtyMaskLayerIDs.insert(id)
        }
        if clearStats {
            maskStatsRequestToken &+= 1
            isExtractingMaskStats = false
            lastMaskStats = nil
            lastMaskStatsFingerprint = nil
        }
        var didBumpVersion = false
        if reattachActiveOverlay, let active = activeMaskLayer {
            if let m32 = maskPlanes32ByID[active.id], m32.maxLabelID <= UInt32(UInt16.max) {
                maskPlanes32ByID.removeValue(forKey: active.id)
            }
            let eff = effectiveMask32Plane(for: active)?.toUInt16TIFFPlane() ?? active.effectivePlane()
            attachMaskPlane(
                eff,
                url: active.url,
                cellCount: active.activeObjectCount,
                sourceLayerID: active.id,
                forceShowMasks: forceShowMasks ?? showMasks
            )
            didBumpVersion = true
        }
        if rebindSpots {
            rebindSpotCellIDsToActiveMask()
        }
        if !didBumpVersion {
            bumpMaskLayerVersion()
        }
        if refreshStats {
            extractActiveMaskStats()
        }
        if scheduleAutoSave {
            scheduleAutoSaveSidecarIfEnabled()
        }
        bumpDisplayRevision()
        requestRedraw()
    }

    /// Merges `incomingPlane` / `incomingMask32` into `maskLayers[idx]` using FieldglassCore's canonical
    /// 32-bit `MaskPlane.merged(with:)` (with collision-free label offsetting and overflow protection)
    /// and commits through `commitMaskLayerMutation(...)`.
    @discardableResult
    private func mergePlanesIntoActiveLayer(
        activeIndex idx: Int,
        incomingPlane: TIFFPlane,
        incomingMask32: MaskPlane?,
        undoActionName: String,
        forceShowMasks: Bool,
        statusMessage: (String, Int) -> String
    ) -> Bool {
        let activeID = maskLayers[idx].id
        let activeName = maskLayers[idx].name
        let base32 = effectiveMask32Plane(for: maskLayers[idx])
        let basePlane = maskLayers[idx].effectivePlane()
        let maxBase: UInt32 = base32?.maxLabelID ?? UInt32(basePlane.pixels.max() ?? 0)
        let maxInc: UInt32 = incomingMask32?.maxLabelID ?? UInt32(incomingPlane.pixels.max() ?? 0)

        let mergedPlane: TIFFPlane
        let totalCount: Int
        let merged32ToStore: MaskPlane?

        if base32 != nil || incomingMask32 != nil || UInt64(maxBase) + UInt64(maxInc) > UInt64(UInt16.max) {
            let resolvedBase32 = base32 ?? MaskPlane(
                url: basePlane.url,
                width: basePlane.width,
                height: basePlane.height,
                labels: basePlane.pixels.map(UInt32.init),
                sourceFormat: "tiff16"
            )
            let resolvedIncoming32 = incomingMask32 ?? MaskPlane(
                url: incomingPlane.url,
                width: incomingPlane.width,
                height: incomingPlane.height,
                labels: incomingPlane.pixels.map(UInt32.init),
                sourceFormat: "tiff16"
            )
            let outcome: MaskMergeOutcome
            do {
                outcome = try resolvedBase32.merged(with: resolvedIncoming32)
            } catch let mergeError as MaskMergeError {
                let msg = mergeError.localizedDescription
                errorMessage = msg
                flashStatus(msg)
                return false
            } catch {
                let msg = "Could not merge into “\(activeName)”: \(error.localizedDescription)"
                errorMessage = msg
                flashStatus(msg)
                return false
            }
            let merged32 = outcome.plane
            mergedPlane = merged32.toUInt16TIFFPlane()
            totalCount = merged32.uniqueCellCount
            merged32ToStore = merged32.maxLabelID > UInt32(UInt16.max) ? merged32 : nil
        } else {
            guard let merged = SegmentationMaskLayer.merge(base: basePlane, incoming: incomingPlane) else {
                flashStatus("Could not merge mask layers (dimension mismatch)")
                return false
            }
            mergedPlane = merged.plane
            totalCount = merged.objectCount
            merged32ToStore = nil
        }

        let priorFlagged = maskLayers[idx].flaggedCellIDs.subtracting(maskLayers[idx].excludedCellIDs)
        let survivingFlagged: Set<UInt32>
        if priorFlagged.isEmpty {
            survivingFlagged = []
        } else {
            var remaining = priorFlagged
            var found = Set<UInt32>()
            if let m32 = merged32ToStore {
                for label in m32.labels where label > 0 {
                    if remaining.remove(label) != nil {
                        found.insert(label)
                        if remaining.isEmpty { break }
                    }
                }
            } else {
                for px in mergedPlane.pixels where px > 0 {
                    let label = UInt32(px)
                    if remaining.remove(label) != nil {
                        found.insert(label)
                        if remaining.isEmpty { break }
                    }
                }
            }
            survivingFlagged = found
        }

        recordUndo(undoActionName)
        maskLayers[idx].plane = mergedPlane
        maskLayers[idx].objectCount = totalCount
        maskLayers[idx].excludedCellIDs.removeAll()
        maskLayers[idx].flaggedCellIDs = survivingFlagged
        maskLayers[idx].url = nil
        if let merged32ToStore {
            maskPlanes32ByID[activeID] = merged32ToStore
        } else {
            maskPlanes32ByID.removeValue(forKey: activeID)
        }
        if forceShowMasks && !maskLayers[idx].isVisible {
            maskLayers[idx].isVisible = true
        }
        activeMaskLayerID = activeID
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: forceShowMasks, refreshStats: showMaskManager
        )
        flashStatus(statusMessage(activeName, totalCount))
        return true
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
        mode: CellposeOutputMode = .addNewLayer,
        mask32: MaskPlane? = nil
    ) {
        guard let b = bundle, plane.width == b.width, plane.height == b.height else {
            flashStatus("Mask dimensions don't match active image")
            return
        }
        // Preserve any pre-existing primary mask plane in `maskLayers` before appending/merging
        // so ROI-cropped or follow-up segmentations NEVER wipe out the original mask layer!
        syncMaskLayersFromBundle()
        let preserved32: MaskPlane? = (mask32?.maxLabelID ?? 0) > UInt32(UInt16.max) ? mask32 : nil
        let count = objectCount ?? (preserved32?.uniqueCellCount ?? DIPSInspector.countUniqueLabels(in: plane.pixels))
        switch mode {
        case .mergeIntoActive:
            if let activeID = activeMaskLayer?.id,
               let idx = maskLayers.firstIndex(where: { $0.id == activeID }) {
                mergePlanesIntoActiveLayer(
                    activeIndex: idx,
                    incomingPlane: plane,
                    incomingMask32: preserved32,
                    undoActionName: "Merge into “\(maskLayers[idx].name)”",
                    forceShowMasks: true,
                    statusMessage: { activeName, totalCount in
                        "Merged into “\(activeName)” (\(Fmt.grouped(totalCount)) objects total)"
                    }
                )
                return
            }
            // Fall through to add new layer if no active layer exists
            fallthrough
        case .addNewLayer:
            let col = SegmentationMaskLayer.defaultPaletteARGB[maskLayers.count % SegmentationMaskLayer.defaultPaletteARGB.count]
            let rawBase = name.trimmingCharacters(in: .whitespacesAndNewlines)
            var baseName = rawBase.isEmpty ? "Mask \(maskLayers.count + 1)" : rawBase
            if let scope = roiScopeLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !scope.isEmpty, scope != "Full Image",
               !baseName.localizedCaseInsensitiveContains(scope) {
                baseName = "\(baseName) (\(scope))"
            }
            let existingNames = Set(maskLayers.map(\.name))
            var uniqueName = baseName
            if existingNames.contains(uniqueName) {
                var n = 2
                while existingNames.contains("\(baseName) #\(n)") { n += 1 }
                uniqueName = "\(baseName) #\(n)"
            }
            let layer = SegmentationMaskLayer(
                name: uniqueName,
                source: source,
                url: url,
                plane: plane,
                objectCount: count,
                isVisible: true,
                colorARGB: col,
                roiScopeLabel: roiScopeLabel,
                modelLabel: modelLabel
            )
            recordUndo("Add Mask Layer")
            maskLayers.append(layer)
            if let preserved32 {
                maskPlanes32ByID[layer.id] = preserved32
            }
            activeMaskLayerID = layer.id
            commitMaskLayerMutation(
                layerID: layer.id, invalidateEffectiveCache: false, markDirty: url == nil,
                reattachActiveOverlay: true, rebindSpots: true, scheduleAutoSave: true,
                forceShowMasks: true, refreshStats: showMaskManager
            )
            flashStatus("Added mask layer “\(layer.name)” (\(Fmt.grouped(count)) object\(count == 1 ? "" : "s"))")
        case .replaceActive:
            if let activeID = activeMaskLayer?.id,
               let idx = maskLayers.firstIndex(where: { $0.id == activeID }) {
                recordUndo("Replace Mask Layer")
                maskLayers[idx].plane = plane
                maskLayers[idx].objectCount = count
                maskLayers[idx].url = url
                maskLayers[idx].source = source
                maskLayers[idx].excludedCellIDs.removeAll()
                maskLayers[idx].flaggedCellIDs.removeAll()
                if let preserved32 {
                    maskPlanes32ByID[activeID] = preserved32
                } else {
                    maskPlanes32ByID.removeValue(forKey: activeID)
                }
                if !name.isEmpty { maskLayers[idx].name = name }
                if !maskLayers[idx].isVisible { maskLayers[idx].isVisible = true }
                activeMaskLayerID = activeID
                commitMaskLayerMutation(
                    layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
                    scheduleAutoSave: true, forceShowMasks: true, refreshStats: showMaskManager
                )
                flashStatus("Replaced “\(maskLayers[idx].name)” (\(Fmt.grouped(count)) object\(count == 1 ? "" : "s"))")
            } else {
                addMaskLayer(plane: plane, name: name, source: source, url: url, objectCount: count,
                             roiScopeLabel: roiScopeLabel, modelLabel: modelLabel, mode: .addNewLayer, mask32: preserved32)
            }
        }
    }

    func selectMaskLayer(_ id: UUID) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        activeMaskLayerID = id
        if (showMasks && !maskLayers[idx].isVisible) || !maskLayers.contains(where: \.isVisible) {
            maskLayers[idx].isVisible = true
        }
        setSelectedCell(id32: nil)
        commitMaskLayerMutation(
            layerID: id, invalidateEffectiveCache: false, reattachActiveOverlay: true,
            rebindSpots: true, forceShowMasks: false
        )
    }

    // MARK: Smart Mask Cell Curation (Non-Destructive Flag & Hide/Exclude + Undoable Erase)

    func isMaskCellFlagged(_ cellID: UInt32) -> Bool {
        activeMaskLayer?.flaggedCellIDs.contains(cellID) == true
    }

    func isMaskCellExcluded(_ cellID: UInt32) -> Bool {
        activeMaskLayer?.excludedCellIDs.contains(cellID) == true
    }

    var activeMaskFlaggedCount: Int {
        activeMaskLayer.map { $0.flaggedCellIDs.subtracting($0.excludedCellIDs).count } ?? 0
    }

    var activeMaskExcludedCount: Int {
        activeMaskLayer?.excludedCellIDs.count ?? 0
    }

    func toggleFlagMaskCell(_ cellID: UInt32) {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        let wasFlagged = maskLayers[idx].flaggedCellIDs.contains(cellID)
        recordUndo(wasFlagged ? "Unflag Cell #\(cellID)" : "Flag Cell #\(cellID)")
        let nowFlagged: Bool
        if wasFlagged {
            maskLayers[idx].flaggedCellIDs.remove(cellID)
            nowFlagged = false
        } else {
            maskLayers[idx].flaggedCellIDs.insert(cellID)
            nowFlagged = true
        }
        // Refresh in-memory stats flag immediately without full pixel rescan
        if let stats = lastMaskStats {
            let updated = stats.objects.map { obj -> MaskObjectStat in
                guard obj.id == cellID else { return obj }
                return MaskObjectStat(
                    id: obj.id, layerName: obj.layerName, roiName: obj.roiName,
                    areaPx: obj.areaPx, areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX, centroidY: obj.centroidY,
                    bbox: obj.bbox, perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity, spotCount: obj.spotCount,
                    channels: obj.channels, isFlagged: nowFlagged
                )
            }
            lastMaskStats = MaskStatsSummary(
                layerName: stats.layerName, scopeLabel: stats.scopeLabel,
                objectCount: stats.objectCount, totalAreaPx: stats.totalAreaPx,
                totalAreaUm2: stats.totalAreaUm2, objects: updated,
                channelLabels: stats.channelLabels, elapsedMs: stats.elapsedMs
            )
            if let b = bundle {
                let spotsForFP = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : []
                lastMaskStatsFingerprint = DataStatsExporter.maskStatsFingerprint(
                    for: maskLayers[idx],
                    bundle: b,
                    showRaw: showRaw,
                    spots: spotsForFP,
                    imagePixelGeneration: imagePixelGeneration
                )
            }
        }
        commitMaskLayerMutation(layerID: activeID, invalidateEffectiveCache: false, clearStats: false, scheduleAutoSave: true)
        flashStatus(nowFlagged ? "Flagged Cell #\(cellID)" : "Unflagged Cell #\(cellID)")
    }

    func toggleExcludeMaskCell(_ cellID: UInt32) {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if maskPlanes32ByID[activeID] == nil, let raw32 = rawMask32Plane(for: maskLayers[idx]), raw32.maxLabelID > UInt32(UInt16.max) {
            maskPlanes32ByID[activeID] = raw32
        }
        let wasExcluded = maskLayers[idx].excludedCellIDs.contains(cellID)
        recordUndo(wasExcluded ? "Restore Cell #\(cellID)" : "Hide Cell #\(cellID)")
        let nowExcluded: Bool
        if wasExcluded {
            maskLayers[idx].excludedCellIDs.remove(cellID)
            nowExcluded = false
        } else {
            maskLayers[idx].excludedCellIDs.insert(cellID)
            nowExcluded = true
            if selectedCellID32 == cellID || selectedCellID.map(UInt32.init) == cellID {
                setSelectedCell(id32: nil)
            }
        }
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus(nowExcluded
            ? "Hidden Cell #\(cellID) (excluded from overlay, stats & exports — restore anytime)"
            : "Restored Cell #\(cellID)")
    }

    func hideFlaggedMaskCells() {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if maskPlanes32ByID[activeID] == nil, let raw32 = rawMask32Plane(for: maskLayers[idx]), raw32.maxLabelID > UInt32(UInt16.max) {
            maskPlanes32ByID[activeID] = raw32
        }
        let toHide = maskLayers[idx].flaggedCellIDs.subtracting(maskLayers[idx].excludedCellIDs)
        guard !toHide.isEmpty else {
            flashStatus("No visible flagged cells in active mask")
            return
        }
        recordUndo("Hide \(toHide.count) Flagged Cell\(toHide.count == 1 ? "" : "s")")
        maskLayers[idx].excludedCellIDs.formUnion(toHide)
        if let sel32 = selectedCellID32 ?? selectedCellID.map(UInt32.init), toHide.contains(sel32) {
            setSelectedCell(id32: nil)
        }
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Hidden \(toHide.count) flagged cell\(toHide.count == 1 ? "" : "s")")
    }

    func unhideAllMaskCells() {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if maskPlanes32ByID[activeID] == nil, let raw32 = rawMask32Plane(for: maskLayers[idx]), raw32.maxLabelID > UInt32(UInt16.max) {
            maskPlanes32ByID[activeID] = raw32
        }
        let count = maskLayers[idx].excludedCellIDs.count
        guard count > 0 else { return }
        recordUndo("Restore \(count) Hidden Cell\(count == 1 ? "" : "s")")
        maskLayers[idx].excludedCellIDs.removeAll()
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Restored \(count) hidden cell\(count == 1 ? "" : "s")")
    }

    func eraseMaskCellPermanently(_ cellID: UInt32) {
        syncMaskLayersFromBundle()
        guard cellID > 0,
              let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if let raw32 = rawMask32Plane(for: maskLayers[idx]) {
            var labels = raw32.labels
            var erasedPx = 0
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<buf.count where ptr[i] == cellID {
                    ptr[i] = 0
                    erasedPx += 1
                }
            }
            guard erasedPx > 0 else { return }
            recordUndo("Erase Cell #\(cellID)")
            let updated32 = MaskPlane(
                url: raw32.url,
                width: raw32.width,
                height: raw32.height,
                labels: labels,
                sourceFormat: raw32.sourceFormat
            )
            let updated16 = updated32.toUInt16TIFFPlane()
            maskLayers[idx].plane = updated16
            maskLayers[idx].excludedCellIDs.remove(cellID)
            maskLayers[idx].flaggedCellIDs.remove(cellID)
            maskLayers[idx].objectCount = updated32.uniqueCellCount
            if updated32.maxLabelID > UInt32(UInt16.max) {
                maskPlanes32ByID[activeID] = updated32
            } else {
                maskPlanes32ByID.removeValue(forKey: activeID)
            }
            if selectedCellID32 == cellID || selectedCellID.map(UInt32.init) == cellID {
                setSelectedCell(id32: nil)
            }
            let shouldRefreshStats = (lastMaskStats != nil || showMaskManager)
            commitMaskLayerMutation(
                layerID: activeID,
                invalidateEffectiveCache: true,
                markDirty: true,
                clearStats: true,
                reattachActiveOverlay: true,
                rebindSpots: true,
                scheduleAutoSave: true,
                forceShowMasks: showMasks,
                refreshStats: shouldRefreshStats
            )
            flashStatus("Erased Cell #\(cellID) (\(Fmt.grouped(erasedPx)) px) from “\(maskLayers[idx].name)” (⌘Z to undo)")
            return
        }
        guard cellID <= UInt32(UInt16.max) else { return }
        let target = UInt16(cellID)
        var pixels = maskLayers[idx].plane.pixels
        var erasedPx = 0
        pixels.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for i in 0..<buf.count where ptr[i] == target {
                ptr[i] = 0
                erasedPx += 1
            }
        }
        guard erasedPx > 0 else { return }
        recordUndo("Erase Cell #\(cellID)")
        let updatedPlane = TIFFPlane(url: maskLayers[idx].plane.url, metadata: maskLayers[idx].plane.metadata, pixels: pixels)
        maskLayers[idx].plane = updatedPlane
        maskLayers[idx].excludedCellIDs.remove(cellID)
        maskLayers[idx].flaggedCellIDs.remove(cellID)
        maskLayers[idx].objectCount = DIPSInspector.countUniqueLabels(in: pixels)
        maskPlanes32ByID.removeValue(forKey: activeID)
        if selectedCellID32 == cellID || selectedCellID.map(UInt32.init) == cellID {
            setSelectedCell(id32: nil)
        }
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Erased Cell #\(cellID) (\(Fmt.grouped(erasedPx)) px) from “\(maskLayers[idx].name)” (⌘Z to undo)")
    }

    func eraseHiddenMaskCells() {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        let toErase = maskLayers[idx].excludedCellIDs
        let count = toErase.count
        guard count > 0 else {
            flashStatus("No hidden cells to erase in active mask")
            return
        }
        let layerName = maskLayers[idx].name
        recordUndo("Erase \(count) Hidden Cell\(count == 1 ? "" : "s")")

        if let raw32 = rawMask32Plane(for: maskLayers[idx]) {
            var labels = raw32.labels
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<buf.count {
                    let v = ptr[i]
                    if v > 0 && toErase.contains(v) {
                        ptr[i] = 0
                    }
                }
            }
            let updated32 = MaskPlane(
                url: raw32.url,
                width: raw32.width,
                height: raw32.height,
                labels: labels,
                sourceFormat: raw32.sourceFormat
            )
            let updated16 = updated32.toUInt16TIFFPlane()
            maskLayers[idx].plane = updated16
            maskLayers[idx].excludedCellIDs.removeAll()
            maskLayers[idx].flaggedCellIDs.subtract(toErase)
            maskLayers[idx].objectCount = updated32.uniqueCellCount
            if updated32.maxLabelID > UInt32(UInt16.max) {
                maskPlanes32ByID[activeID] = updated32
            } else {
                maskPlanes32ByID.removeValue(forKey: activeID)
            }
        } else {
            let excluded16 = Set(toErase.compactMap { $0 <= UInt32(UInt16.max) ? UInt16($0) : nil })
            var pixels = maskLayers[idx].plane.pixels
            if !excluded16.isEmpty {
                pixels.withUnsafeMutableBufferPointer { buf in
                    guard let ptr = buf.baseAddress else { return }
                    for i in 0..<buf.count {
                        let v = ptr[i]
                        if v > 0 && excluded16.contains(v) {
                            ptr[i] = 0
                        }
                    }
                }
            }
            let updatedPlane = TIFFPlane(
                url: maskLayers[idx].plane.url,
                metadata: maskLayers[idx].plane.metadata,
                pixels: pixels
            )
            maskLayers[idx].plane = updatedPlane
            maskLayers[idx].excludedCellIDs.removeAll()
            maskLayers[idx].flaggedCellIDs.subtract(toErase)
            maskLayers[idx].objectCount = DIPSInspector.countUniqueLabels(in: pixels)
            maskPlanes32ByID.removeValue(forKey: activeID)
        }

        if let sel32 = selectedCellID32 ?? selectedCellID.map(UInt32.init), toErase.contains(sel32) {
            setSelectedCell(id32: nil)
        }
        commitMaskLayerMutation(
            layerID: activeID,
            invalidateEffectiveCache: true,
            markDirty: true,
            clearStats: true,
            reattachActiveOverlay: true,
            rebindSpots: true,
            scheduleAutoSave: true,
            forceShowMasks: showMasks,
            refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Erased \(count) hidden cell\(count == 1 ? "" : "s") from \"\(layerName)\" (⌘Z to undo)")
    }

    func bakeCleanMaskLayer() {
        syncMaskLayersFromBundle()
        guard let active = activeMaskLayer, !active.excludedCellIDs.isEmpty else {
            flashStatus("No hidden cells to bake into a clean mask layer")
            return
        }
        if let eff32 = effectiveMask32Plane(for: active), eff32.maxLabelID > UInt32(UInt16.max) {
            let cleaned16 = eff32.toUInt16TIFFPlane()
            let count = eff32.uniqueCellCount
            addMaskLayer(
                plane: cleaned16,
                name: "\(active.name) (Cleaned)",
                source: active.source,
                url: nil,
                objectCount: count,
                roiScopeLabel: active.roiScopeLabel,
                modelLabel: active.modelLabel,
                mode: .addNewLayer,
                mask32: eff32
            )
            flashStatus("Created cleaned 32-bit mask layer “\(active.name) (Cleaned)” (\(Fmt.grouped(count)) objects)")
            return
        }
        let cleaned = active.effectivePlane()
        let count = DIPSInspector.countUniqueLabels(in: cleaned.pixels)
        addMaskLayer(
            plane: cleaned,
            name: "\(active.name) (Cleaned)",
            source: active.source,
            url: nil,
            objectCount: count,
            roiScopeLabel: active.roiScopeLabel,
            modelLabel: active.modelLabel,
            mode: .addNewLayer
        )
        flashStatus("Created cleaned mask layer “\(active.name) (Cleaned)” (\(Fmt.grouped(count)) objects)")
    }

    func toggleMaskLayerVisibility(_ id: UUID) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        let effectivelyVisible = showMasks && maskLayers[idx].isVisible
        recordUndo(effectivelyVisible ? "Hide Mask Layer" : "Show Mask Layer")
        var needsReattach = false
        var activeChanged = false
        if !showMasks {
            // Global masks are off, so every layer appears hidden; clicking one layer's eye solo-reveals ONLY that layer.
            for i in maskLayers.indices {
                maskLayers[i].isVisible = (i == idx)
            }
            showMasks = true
            if activeMaskLayerID != id || bundle?.maskPlane == nil {
                activeChanged = (activeMaskLayerID != id)
                activeMaskLayerID = id
                needsReattach = true
            }
        } else {
            maskLayers[idx].isVisible.toggle()
            let anyVisible = maskLayers.contains(where: \.isVisible)
            if maskLayers[idx].isVisible {
                if bundle?.maskPlane == nil || activeMaskLayerID == nil {
                    activeChanged = (activeMaskLayerID != maskLayers[idx].id)
                    activeMaskLayerID = maskLayers[idx].id
                    needsReattach = true
                }
            } else if !anyVisible {
                showMasks = false
            }
        }
        commitMaskLayerMutation(
            layerID: id,
            invalidateEffectiveCache: false,
            clearStats: activeChanged,
            reattachActiveOverlay: needsReattach,
            rebindSpots: activeChanged,
            forceShowMasks: needsReattach ? true : nil,
            refreshStats: activeChanged && showMaskManager
        )
    }

    func renameMaskLayer(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        guard maskLayers[idx].name != trimmed else { return }
        recordUndo("Rename Mask Layer")
        maskLayers[idx].name = trimmed
        if activeMaskLayer?.id == id, let stats = lastMaskStats {
            let renamedObjects = stats.objects.map { obj in
                MaskObjectStat(
                    id: obj.id,
                    layerName: trimmed,
                    roiName: obj.roiName,
                    areaPx: obj.areaPx,
                    areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX,
                    centroidY: obj.centroidY,
                    bbox: obj.bbox,
                    perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity,
                    spotCount: obj.spotCount,
                    channels: obj.channels,
                    isFlagged: obj.isFlagged
                )
            }
            lastMaskStats = MaskStatsSummary(
                layerName: trimmed,
                scopeLabel: stats.scopeLabel,
                objectCount: stats.objectCount,
                totalAreaPx: stats.totalAreaPx,
                totalAreaUm2: stats.totalAreaUm2,
                objects: renamedObjects,
                channelLabels: stats.channelLabels,
                elapsedMs: stats.elapsedMs
            )
            if let b = bundle {
                let spotsForFP = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : []
                lastMaskStatsFingerprint = DataStatsExporter.maskStatsFingerprint(
                    for: maskLayers[idx],
                    bundle: b,
                    showRaw: showRaw,
                    spots: spotsForFP,
                    imagePixelGeneration: imagePixelGeneration
                )
            }
        }
        commitMaskLayerMutation(layerID: id, invalidateEffectiveCache: false, clearStats: false, scheduleAutoSave: true)
    }

    func setMaskLayerColor(_ id: UUID, argb: UInt32) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        recordUndo("Change Mask Layer Color")
        maskLayers[idx].colorARGB = argb
        customColoredMaskLayerIDs.insert(id)
        if !maskLayers[idx].isVisible { maskLayers[idx].isVisible = true }
        if !showMasks { showMasks = true }
        commitMaskLayerMutation(layerID: id, invalidateEffectiveCache: false, clearStats: false, scheduleAutoSave: true)
    }

    func resetMaskLayerColorToPerCell(_ id: UUID) {
        guard maskLayers.contains(where: { $0.id == id }) else { return }
        guard customColoredMaskLayerIDs.contains(id) else {
            flashStatus("Already using per-cell rainbow colors")
            return
        }
        recordUndo("Reset Mask Layer Color")
        customColoredMaskLayerIDs.remove(id)
        commitMaskLayerMutation(layerID: id, invalidateEffectiveCache: false, clearStats: false)
        flashStatus("Restored per-cell rainbow colors")
    }

    func duplicateMaskLayer(_ id: UUID) {
        guard bundle?.isLabelMask != true,
              let layer = maskLayers.first(where: { $0.id == id }) else { return }
        let eff32 = effectiveMask32Plane(for: layer)
        let preserved32: MaskPlane? = (eff32?.maxLabelID ?? 0) > UInt32(UInt16.max) ? eff32 : nil
        let eff16 = eff32?.toUInt16TIFFPlane() ?? layer.effectivePlane()
        let count = eff32?.uniqueCellCount ?? layer.activeObjectCount
        let newName = layer.excludedCellIDs.isEmpty ? "\(layer.name) Copy" : "\(layer.name) (Cleaned)"
        addMaskLayer(
            plane: eff16,
            name: newName,
            source: layer.source,
            url: nil,
            objectCount: count,
            roiScopeLabel: layer.roiScopeLabel,
            modelLabel: layer.modelLabel,
            mode: .addNewLayer,
            mask32: preserved32
        )
    }

    func removeMaskLayer(_ id: UUID) {
        if bundle?.isLabelMask == true {
            flashStatus("Cannot remove the primary mask from a standalone label mask file")
            return
        }
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        let removedLayer = maskLayers[idx]
        let matchesSpatialA: Bool = {
            if removedLayer.source == .spatial || removedLayer.name == "Spatial Mask A" {
                return true
            }
            if let layerPath = removedLayer.url?.standardizedFileURL.path,
               let spatialPath = spatialMaskA?.url.standardizedFileURL.path,
               layerPath == spatialPath {
                return true
            }
            return false
        }()

        recordUndo("Remove Mask Layer")
        let wasActive = (activeMaskLayer?.id == id)
        if let stdPath = removedLayer.url?.standardizedFileURL.path {
            removedMaskLayerPaths.insert(stdPath)
        }
        if matchesSpatialA {
            if let spatialPath = spatialMaskA?.url.standardizedFileURL.path {
                removedMaskLayerPaths.insert(spatialPath)
            }
            spatialMaskA = nil
            spatialMaskAId = nil
            showDualMaskOverlay = false
            spatialMaskGeneration += 1
        }
        maskLayers.removeAll { $0.id == id }
        maskPlanes32ByID.removeValue(forKey: id)
        customColoredMaskLayerIDs.remove(id)
        dirtyMaskLayerIDs.remove(id)
        if maskLayers.isEmpty {
            activeMaskLayerID = nil
            clearMaskPlane()
        persistDismissedMaskPaths()
            commitMaskLayerMutation(layerID: id, scheduleAutoSave: true)
        } else if wasActive, let next = maskLayers.first(where: \.isVisible) ?? maskLayers.first {
            activeMaskLayerID = next.id
            if !maskLayers.contains(where: \.isVisible) {
                showMasks = false
            }
            setSelectedCell(id32: nil)
            commitMaskLayerMutation(
                layerID: id, reattachActiveOverlay: true, rebindSpots: true,
                scheduleAutoSave: true, forceShowMasks: false, refreshStats: showMaskManager
            )
        } else {
            if !maskLayers.contains(where: \.isVisible) {
                showMasks = false
            }
            commitMaskLayerMutation(layerID: id, clearStats: false, scheduleAutoSave: true)
        }
        persistDismissedMaskPaths()
        flashStatus("Removed \"\(removedLayer.name)\" from view (⌘Z to undo)")
    }

    /// Removes a mask layer AND moves its underlying mask file on disk to the macOS Trash
    /// (recoverable from Finder Trash). Protected upstream files should be confirmed in the UI first.
    func trashMaskLayerFile(_ id: UUID) {
        if bundle?.isLabelMask == true {
            flashStatus("Cannot delete the primary mask from a standalone label mask file")
            return
        }
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        let layer = maskLayers[idx]
        let fileURL = layer.url
        removeMaskLayer(id)

        guard let fileURL else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        do {
            try fm.trashItem(at: fileURL, resultingItemURL: nil)
            let stdPath = fileURL.standardizedFileURL.path
            removedMaskLayerPaths.remove(stdPath)
            persistDismissedMaskPaths()
            flashStatus("Removed \"\(layer.name)\" & moved \(fileURL.lastPathComponent) to Trash")
        } catch {
            flashStatus("Removed from view, but could not trash file: \(error.localizedDescription)")
        }
    }

    func clearAllMaskLayers() {
        if bundle?.isLabelMask == true {
            flashStatus("Cannot clear the primary mask from a standalone label mask file")
            return
        }
        syncMaskLayersFromBundle()
        let count = maskLayers.count
        let hadSpatialA = (spatialMaskA != nil || spatialMaskAId != nil || showDualMaskOverlay)
        guard count > 0 || hadSpatialA || bundle?.hasMaskOverlay == true else { return }

        recordUndo("Clear All Masks")
        for layer in maskLayers {
            if let stdPath = layer.url?.standardizedFileURL.path {
                removedMaskLayerPaths.insert(stdPath)
            }
        }
        if let spatialPath = spatialMaskA?.url.standardizedFileURL.path {
            removedMaskLayerPaths.insert(spatialPath)
        }
        maskLayers.removeAll()
        maskPlanes32ByID.removeAll()
        effectiveMask32Cache.removeAll()
        customColoredMaskLayerIDs.removeAll()
        dirtyMaskLayerIDs.removeAll()
        activeMaskLayerID = nil
        if hadSpatialA {
            spatialMaskA = nil
            spatialMaskAId = nil
            showDualMaskOverlay = false
            spatialMaskGeneration += 1
        }
        clearMaskPlane()
        persistDismissedMaskPaths()
        commitMaskLayerMutation(scheduleAutoSave: true)
        let removedCount = max(count, 1)
        flashStatus("Cleared \(removedCount) mask layer\(removedCount == 1 ? "" : "s") from view (⌘Z to undo)")
    }

    func mergeMaskLayerIntoActive(_ layerID: UUID) {
        guard let incoming = maskLayers.first(where: { $0.id == layerID }) else { return }
        guard let activeID = activeMaskLayer?.id,
              activeID != layerID,
              let activeIdx = maskLayers.firstIndex(where: { $0.id == activeID }) else {
            flashStatus("Select a different active mask layer to merge into")
            return
        }
        mergePlanesIntoActiveLayer(
            activeIndex: activeIdx,
            incomingPlane: incoming.effectivePlane(),
            incomingMask32: effectiveMask32Plane(for: incoming),
            undoActionName: "Merge Mask Layer",
            forceShowMasks: showMasks,
            statusMessage: { activeName, totalCount in
                "Merged “\(incoming.name)” into “\(activeName)” (\(Fmt.grouped(totalCount)) objects total)"
            }
        )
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
            attachMaskOverlay(from: url, mode: .addNewLayer, source: .imported)
        }
    }

    func saveMaskLayer(_ id: UUID) {
        guard let layer = maskLayers.first(where: { $0.id == id }) else { return }
        let effectiveMask32 = effectiveMask32Plane(for: layer)
        let needs32Bit = (effectiveMask32?.maxLabelID ?? 0) > UInt32(UInt16.max)
        if !needs32Bit && layer.activeObjectCount > Int(UInt16.max) {
            errorMessage = "Mask “\(layer.name)” has \(Fmt.grouped(layer.activeObjectCount)) objects (>65,535) and cannot be saved losslessly as 16-bit TIFF without merging labels."
            return
        }
        let panel = NSSavePanel()
        panel.title = needs32Bit ? "Save Segmentation Mask Layer (32-bit Label TIFF)" : "Save Segmentation Mask Layer (16-bit Label TIFF)"
        let safe = layer.name.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        panel.nameFieldStringValue = "\(bundle?.title ?? "Fieldglass")_\(safe)_mask.tif"
        panel.allowedContentTypes = [.tiff]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try Self.writeEffectiveLabelTIFF(
                for: layer,
                mask32: rawMask32Plane(for: layer),
                physicalSizeXUm: bundle?.hasValidCalibration == true ? bundle?.physicalSizeXUm : nil,
                physicalSizeYUm: bundle?.hasValidCalibration == true ? bundle?.effectivePhysicalSizeYUm : nil,
                to: dest
            )
            if let idx = maskLayers.firstIndex(where: { $0.id == id }) {
                maskLayers[idx].url = dest
                dirtyMaskLayerIDs.remove(id)
            }
            flashStatus("Saved \(needs32Bit ? "32-bit " : "")mask “\(layer.name)” → \(dest.lastPathComponent)")
        } catch {
            errorMessage = "Mask save failed: \(error.localizedDescription)"
        }
    }

    /// Writes a lossless 32-bit UInt32 TIFF when `mask32` (after applying `layer.excludedCellIDs`) has labels >65,535,
    /// otherwise writes a lossless 16-bit UInt16 label TIFF.
    nonisolated static func writeEffectiveLabelTIFF(
        for layer: SegmentationMaskLayer,
        mask32: MaskPlane?,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        if let raw32 = mask32 {
            let eff32 = effectiveMask32Plane(from: raw32, excludedCellIDs: layer.excludedCellIDs)
            if eff32.maxLabelID > UInt32(UInt16.max) {
                try FieldglassProjectSession.writeUInt32LabelTIFF(
                    labels: eff32.labels,
                    width: eff32.width,
                    height: eff32.height,
                    physicalSizeXUm: physicalSizeXUm,
                    physicalSizeYUm: physicalSizeYUm ?? physicalSizeXUm,
                    to: dest
                )
                return
            }
            try writeUint16LabelTIFF(
                plane: eff32.toUInt16TIFFPlane(),
                physicalSizeXUm: physicalSizeXUm,
                physicalSizeYUm: physicalSizeYUm,
                to: dest
            )
            return
        }
        try writeUint16LabelTIFF(
            plane: layer.effectivePlane(),
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            to: dest
        )
    }

    nonisolated static func writeLabelTIFF(
        maskPlane: MaskPlane,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        if maskPlane.maxLabelID > UInt32(UInt16.max) {
            try writeUint32LabelTIFF(
                labels: maskPlane.labels,
                width: maskPlane.width,
                height: maskPlane.height,
                physicalSizeXUm: physicalSizeXUm,
                physicalSizeYUm: physicalSizeYUm,
                to: dest
            )
            return
        }
        try writeUint16LabelTIFF(
            plane: maskPlane.toUInt16TIFFPlane(),
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            to: dest
        )
    }

    nonisolated static func writeUint16LabelTIFF(
        plane: TIFFPlane,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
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
            physicalSizeYUm: physicalSizeYUm ?? physicalSizeXUm,
            isLabelMask: true,
            maskCellCount: DIPSInspector.countUniqueLabels(in: plane.pixels)
        )
        try HeadlessExporter.writeRaw16BitTIFF(bundle: b, to: dest, showRaw: false, preserveAllChannels: true)
    }

    /// Writes a lossless uncompressed 32-bit unsigned integer (`UInt32`) classic TIFF for label masks exceeding 65,535 objects.
    nonisolated static func writeUint32LabelTIFF(
        labels: [UInt32],
        width: Int,
        height: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        let pixelCount = width * height
        guard width > 0, height > 0, labels.count >= pixelCount else {
            throw FieldglassError.exportFailed("Invalid 32-bit mask dimensions (\(width)×\(height)).")
        }
        let stripByteCount = UInt64(pixelCount) * 4
        guard stripByteCount < 3_900_000_000 else {
            throw FieldglassError.exportFailed("32-bit label mask (\(width)×\(height)) exceeds the 4 GB classic TIFF limit.")
        }

        let hasCal = (physicalSizeXUm ?? 0) > 0
        let descStr: String? = hasCal ? "ImageJ=1.54f\nunit=um\n" : nil
        let descBytes: Data? = descStr.map { Data(($0 + "\0").utf8) }

        var entryCount: UInt16 = 11 // standard uncompressed uint32 TIFF tags
        if hasCal { entryCount += 3 } // XResolution, YResolution, ResolutionUnit
        if descBytes != nil { entryCount += 1 }

        let headerSize = 8
        let ifdOffset: UInt32 = UInt32(headerSize)
        let ifdSize = 2 + Int(entryCount) * 12 + 4
        var cursor = headerSize + ifdSize

        let xResOffset = UInt32(cursor)
        if hasCal { cursor += 8 }
        let yResOffset = UInt32(cursor)
        if hasCal { cursor += 8 }
        let descOffset = UInt32(cursor)
        if let descBytes { cursor += descBytes.count }
        if cursor % 4 != 0 { cursor += 4 - (cursor % 4) }
        let pixelDataOffset = UInt32(cursor)

        var out = Data(capacity: Int(pixelDataOffset) + Int(stripByteCount))
        func appendU16(_ v: UInt16) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 2)) }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 4)) }
        func appendTag(_ tag: UInt16, type: UInt16, count: UInt32, value: UInt32) {
            appendU16(tag); appendU16(type); appendU32(count); appendU32(value)
        }

        // Little-endian classic TIFF header
        out.append(contentsOf: [0x49, 0x49]) // "II"
        appendU16(42)
        appendU32(ifdOffset)

        // IFD entries MUST be strictly sorted by ascending tag ID.
        appendU16(entryCount)
        appendTag(256, type: 4, count: 1, value: UInt32(width))             // ImageWidth
        appendTag(257, type: 4, count: 1, value: UInt32(height))            // ImageLength
        appendTag(258, type: 3, count: 1, value: 32)                        // BitsPerSample = 32
        appendTag(259, type: 3, count: 1, value: 1)                         // Compression = None
        appendTag(262, type: 3, count: 1, value: 1)                         // Photometric = MinIsBlack
        if let descBytes {
            appendTag(270, type: 2, count: UInt32(descBytes.count), value: descOffset) // ImageDescription
        }
        appendTag(273, type: 4, count: 1, value: pixelDataOffset)           // StripOffsets
        appendTag(277, type: 3, count: 1, value: 1)                         // SamplesPerPixel = 1
        appendTag(278, type: 4, count: 1, value: UInt32(height))            // RowsPerStrip
        appendTag(279, type: 4, count: 1, value: UInt32(stripByteCount))    // StripByteCounts
        if hasCal {
            appendTag(282, type: 5, count: 1, value: xResOffset)            // XResolution
            appendTag(283, type: 5, count: 1, value: yResOffset)            // YResolution
        }
        appendTag(284, type: 3, count: 1, value: 1)                         // PlanarConfiguration = Chunky
        if hasCal {
            appendTag(296, type: 3, count: 1, value: 1)                     // ResolutionUnit = None (ImageJ µm)
        }
        appendTag(339, type: 3, count: 1, value: 1)                         // SampleFormat = Unsigned Integer
        appendU32(0)                                                        // Next IFD = 0

        if let um = physicalSizeXUm, um > 0 {
            let yUm = (physicalSizeYUm ?? 0) > 0 ? physicalSizeYUm! : um
            let denom: UInt32 = 1_000_000
            let xNumer = UInt32(min(Double(UInt32.max), max(1.0, ((1.0 / um) * Double(denom)).rounded())))
            let yNumer = UInt32(min(Double(UInt32.max), max(1.0, ((1.0 / yUm) * Double(denom)).rounded())))
            appendU32(xNumer); appendU32(denom)
            appendU32(yNumer); appendU32(denom)
        }
        if let descBytes { out.append(descBytes) }
        while out.count < Int(pixelDataOffset) { out.append(0) }

        labels.prefix(pixelCount).withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                out.append(contentsOf: UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: Int(stripByteCount)))
            }
        }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try out.write(to: dest, options: .atomic)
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
            let sel = managedROIs.filter { $0.isVisible && (selectedROIIDs.contains($0.id) || $0.id == selectedROIID) }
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
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            lastMaskStats = nil
            return
        }
        syncMaskLayersFromBundle()
        let activeScope = scope ?? maskStatsScope
        maskStatsScope = activeScope
        let layer = activeMaskLayer
        let maskPlane32: MaskPlane? = layer.flatMap { rawMask32Plane(for: $0) }
            ?? (maskLayers.isEmpty ? activeMask32Plane(for: b) : nil)
        let maskPlane: TIFFPlane? = layer?.plane ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane)
        guard maskPlane32 != nil || maskPlane != nil else {
            flashStatus("No segmentation mask loaded — run Cellpose/SAM or import a *_mask.tif first")
            return
        }
        let layerName = layer?.name ?? "Primary Mask"
        let excludedIDs = layer?.excludedCellIDs ?? []
        let flaggedIDs = layer?.flaggedCellIDs ?? []
        let resolved = resolveROIsForScope(activeScope)
        let rawFlag = showRaw
        let spots = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let startPixelGen = imagePixelGeneration
        let statsFingerprint: String? = layer.map {
            DataStatsExporter.maskStatsFingerprint(
                for: $0,
                bundle: b,
                showRaw: rawFlag,
                spots: spots ?? [],
                imagePixelGeneration: startPixelGen
            )
        }
        let token = loadToken
        maskStatsRequestToken += 1
        let reqToken = maskStatsRequestToken
        isExtractingMaskStats = true

        Task { [weak self] in
            let summary = await Task.detached(priority: .userInitiated) {
                if let maskPlane32 {
                    return MaskStatsEngine.extract(
                        maskPlane32: maskPlane32,
                        layerName: layerName,
                        bundle: b,
                        showRaw: rawFlag,
                        scopeROIs: resolved.rois,
                        scopeLabel: resolved.label,
                        spots: spots,
                        excludedIDs: excludedIDs,
                        flaggedIDs: flaggedIDs
                    )
                }
                return MaskStatsEngine.extract(
                    maskPlane: maskPlane!,
                    layerName: layerName,
                    bundle: b,
                    showRaw: rawFlag,
                    scopeROIs: resolved.rois,
                    scopeLabel: resolved.label,
                    spots: spots,
                    excludedIDs: excludedIDs,
                    flaggedIDs: flaggedIDs
                )
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token, self.maskStatsRequestToken == reqToken else { return }
                self.isExtractingMaskStats = false
                guard self.imagePixelGeneration == startPixelGen else { return }
                self.lastMaskStats = summary
                self.lastMaskStatsFingerprint = statsFingerprint
                self.flashStatus(String(format: "Extracted stats for %@ objects (%.0f ms)", Fmt.grouped(summary.objectCount), summary.elapsedMs))
            }
        }
    }

    private func buildMaskStatsExportSummary(objects: [MaskObjectStat]?) -> MaskStatsSummary? {
        guard let stats = lastMaskStats else { return nil }
        let list = objects ?? stats.objects
        guard !list.isEmpty else { return nil }
        guard objects != nil else { return stats }
        let totalPx = list.reduce(0) { $0 + $1.areaPx }
        let umAreas = list.compactMap(\.areaUm2)
        let totalUm2: Double? = umAreas.count == list.count ? umAreas.reduce(0, +) : nil
        return MaskStatsSummary(
            layerName: stats.layerName,
            scopeLabel: stats.scopeLabel,
            objectCount: list.count,
            totalAreaPx: totalPx,
            totalAreaUm2: totalUm2,
            objects: list,
            channelLabels: stats.channelLabels,
            elapsedMs: stats.elapsedMs
        )
    }

    func copyMaskStatsTSV(objects: [MaskObjectStat]? = nil) {
        guard let summary = buildMaskStatsExportSummary(objects: objects) else {
            flashStatus("No visible mask objects to copy")
            return
        }
        let tsv = MaskStatsEngine.formatTable(summary, delimiter: "\t")
        let isSubset = (lastMaskStats.map { summary.objectCount < $0.objectCount } ?? false)
        let prefix = isSubset ? "Copied \(Fmt.grouped(summary.objectCount)) filtered" : "Copied \(Fmt.grouped(summary.objectCount))"
        ClipboardAndSaveHelper.copyText(tsv, status: "\(prefix) mask object stats (TSV)", model: self)
    }

    func exportMaskStatsCSV(objects: [MaskObjectStat]? = nil) {
        guard let summary = buildMaskStatsExportSummary(objects: objects) else {
            flashStatus("No visible mask objects to export")
            return
        }
        let isSubset = (lastMaskStats.map { summary.objectCount < $0.objectCount } ?? false)
        let safeLayer = FilenameSlugifier.slug(from: summary.layerName, fallback: "mask")
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: isSubset ? "Export Filtered Mask Object Statistics (CSV)" : "Export Mask Object Statistics (CSV)",
            defaultFilename: "\(bundle?.title ?? "Fieldglass")_\(safeLayer)\(isSubset ? "_filtered" : "")_stats.csv",
            allowedContentTypes: [.commaSeparatedText],
            content: MaskStatsEngine.formatTable(summary, delimiter: ","),
            successStatus: { dest in
                "Exported \(Fmt.grouped(summary.objectCount)) objects to \(dest.lastPathComponent)"
            },
            model: self
        )
    }

    func zoomToMaskObject(_ obj: MaskObjectStat) {
        setSelectedCell(id32: obj.id)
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
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
        if enabled {
            saveSidecarROIsAndMasksNow(silent: false)
        } else {
            flashStatus("Auto-Save ROIs & Masks OFF")
        }
    }

    private struct SidecarMaskEntrySnapshot: Sendable {
        let index: Int
        let layer: SegmentationMaskLayer
        let raw32: MaskPlane?
        let isDirty: Bool
    }

    private struct SidecarSaveSnapshot: Sendable {
        let bundleTitle: String
        let rois: [ImageJROI]
        let roiURL: URL
        let stem: String
        let fgMasksDir: URL
        let physicalSizeXUm: Double?
        let physicalSizeYUm: Double?
        let maskEntries: [SidecarMaskEntrySnapshot]
        let removedMaskPaths: Set<String>
    }

    private struct SidecarSaveOutcome: Sendable {
        let savedParts: [String]
        let updatedMaskURLs: [(id: UUID, url: URL)]
        let trashedPaths: [String]
    }

    private func captureSidecarSaveSnapshot(for b: ChannelBundle) -> SidecarSaveSnapshot {
        let first = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent(b.title)
        let stem = DIPSInspector.tiffStem(of: first)
        let fgMasksDir = b.sourceDirectory.appendingPathComponent("_fieldglass_masks", isDirectory: true)
        let entries = maskLayers.enumerated().map { idx, layer in
            SidecarMaskEntrySnapshot(
                index: idx,
                layer: layer,
                raw32: rawMask32Plane(for: layer),
                isDirty: dirtyMaskLayerIDs.contains(layer.id)
            )
        }
        return SidecarSaveSnapshot(
            bundleTitle: b.title,
            rois: effectiveExportROIs(),
            roiURL: sidecarROIArchiveURL(for: b),
            stem: stem,
            fgMasksDir: fgMasksDir,
            physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
            physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
            maskEntries: entries,
            removedMaskPaths: removedMaskLayerPaths
        )
    }

    private nonisolated static func performSidecarSave(_ snap: SidecarSaveSnapshot) -> SidecarSaveOutcome {
        let fm = FileManager.default
        var savedParts: [String] = []
        if !snap.rois.isEmpty {
            if (try? ImageJROICodec.save(snap.rois, to: snap.roiURL)) != nil {
                savedParts.append("\(snap.rois.count) ROI\(snap.rois.count == 1 ? "" : "s")")
            }
        } else if fm.fileExists(atPath: snap.roiURL.path) {
            try? fm.removeItem(at: snap.roiURL)
        }

        let fgMasksDirStd = snap.fgMasksDir.standardizedFileURL.path
        var usedDestPaths = Set<String>()
        var updatedMaskURLs: [(id: UUID, url: URL)] = []
        var maskSaves = 0
        for entry in snap.maskEntries {
            let layer = entry.layer
            let existingURL = layer.url
            let existsOnDisk = existingURL.map { fm.fileExists(atPath: $0.path) } ?? false
            let needsWrite = (existingURL == nil) || !existsOnDisk || entry.isDirty
            if !needsWrite {
                if let existingURL { usedDestPaths.insert(existingURL.standardizedFileURL.path) }
                continue
            }

            try? fm.createDirectory(at: snap.fgMasksDir, withIntermediateDirectories: true)
            let dest: URL
            if let existingURL,
               existingURL.deletingLastPathComponent().standardizedFileURL.path == fgMasksDirStd,
               !usedDestPaths.contains(existingURL.standardizedFileURL.path) {
                // Safe to update Fieldglass's own sidecar file in `_fieldglass_masks/`
                dest = existingURL
            } else {
                let slug = FilenameSlugifier.slug(from: layer.name, fallback: "layer\(entry.index + 1)")
                var candidate = snap.fgMasksDir.appendingPathComponent("\(snap.stem)_fg_\(slug)_mask.tif")
                var n = 2
                while fm.fileExists(atPath: candidate.path) || usedDestPaths.contains(candidate.standardizedFileURL.path) {
                    candidate = snap.fgMasksDir.appendingPathComponent("\(snap.stem)_fg_\(slug)_\(n)_mask.tif")
                    n += 1
                }
                dest = candidate
            }
            usedDestPaths.insert(dest.standardizedFileURL.path)

            if (try? writeEffectiveLabelTIFF(
                for: layer,
                mask32: entry.raw32,
                physicalSizeXUm: snap.physicalSizeXUm,
                physicalSizeYUm: snap.physicalSizeYUm,
                to: dest
            )) != nil {
                updatedMaskURLs.append((id: layer.id, url: dest))
                maskSaves += 1
            }
        }

        // Trash stale Fieldglass-owned auto-saved sidecars inside `<sourceDir>/_fieldglass_masks/`
        // matching `<stem>_fg_*_mask.tif` that are no longer present in `maskLayers`.
        // NEVER touches `_masks/`, `_detect/`, or user-imported TIFFs outside `_fieldglass_masks/`.
        let activeLayerPaths = Set(snap.maskEntries.compactMap { $0.layer.url?.standardizedFileURL.path }).union(usedDestPaths)
        var trashedPaths: [String] = []
        var isFGMasksDir: ObjCBool = false
        if !snap.stem.isEmpty,
           fm.fileExists(atPath: snap.fgMasksDir.path, isDirectory: &isFGMasksDir),
           isFGMasksDir.boolValue,
           let entries = try? fm.contentsOfDirectory(
               at: snap.fgMasksDir,
               includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
               options: [.skipsHiddenFiles]
           ) {
            let expectedPrefix = "\(snap.stem)_fg_".lowercased()
            let expectedSuffix = "_mask.tif"
            for candidate in entries {
                guard candidate.deletingLastPathComponent().standardizedFileURL.path == fgMasksDirStd else { continue }
                let fname = candidate.lastPathComponent.lowercased()
                let stdPath = candidate.standardizedFileURL.path
                let isExplicitlyRemovedFGMask = snap.removedMaskPaths.contains(stdPath) && (fname.hasSuffix(".tif") || fname.hasSuffix(".tiff"))
                let isOrphanFGMask = fname.hasPrefix(expectedPrefix) && fname.hasSuffix(expectedSuffix)
                guard isOrphanFGMask || isExplicitlyRemovedFGMask else { continue }
                let vals = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard vals?.isRegularFile == true, vals?.isSymbolicLink != true else { continue }
                guard !activeLayerPaths.contains(stdPath) else { continue }
                try? fm.trashItem(at: candidate, resultingItemURL: nil)
                trashedPaths.append(stdPath)
            }
        }
        if maskSaves > 0 { savedParts.append("\(maskSaves) mask\(maskSaves == 1 ? "" : "s")") }
        return SidecarSaveOutcome(savedParts: savedParts, updatedMaskURLs: updatedMaskURLs, trashedPaths: trashedPaths)
    }

    private func applySidecarSaveOutcome(_ outcome: SidecarSaveOutcome, bundleTitle: String, silent: Bool) {
        if !outcome.updatedMaskURLs.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: outcome.updatedMaskURLs.map { ($0.id, $0.url) })
            for i in maskLayers.indices {
                let lid = maskLayers[i].id
                if let url = byID[lid] {
                    maskLayers[i].url = url
                    dirtyMaskLayerIDs.remove(lid)
                }
            }
        }
        for path in outcome.trashedPaths {
            removedMaskLayerPaths.remove(path)
        }
        if !silent {
            if outcome.savedParts.isEmpty {
                flashStatus("ROIs & Masks already up to date beside \(bundleTitle)")
            } else {
                flashStatus("Saved \(outcome.savedParts.joined(separator: " + ")) beside \(bundleTitle)")
            }
        }
    }

    func scheduleAutoSaveSidecarIfEnabled() {
        guard autoSaveROIsAndMasks, bundle != nil else { return }
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.autoSaveTask = nil
            self?.saveSidecarROIsAndMasksAsync(silent: true)
        }
    }

    /// Snapshots immutable `(rois, dirtyMasks, metadata)` synchronously in `< 1 ms`, clears dirty flags,
    /// and runs ZIP/TIFF encoding + directory scan + `trashItem` off `@MainActor` (unless `synchronous: true` on app quit).
    func flushPendingAutoSaveSidecarIfNeeded(synchronous: Bool = false) {
        guard autoSaveTask != nil else { return }
        autoSaveTask?.cancel()
        autoSaveTask = nil
        guard autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace else { return }
        if synchronous {
            saveSidecarROIsAndMasksNow(silent: true)
        } else {
            saveSidecarROIsAndMasksAsync(silent: true)
        }
    }

    private func saveSidecarROIsAndMasksAsync(silent: Bool = true) {
        guard let b = bundle, !isUnsavedCropWorkspace else { return }
        let snap = captureSidecarSaveSnapshot(for: b)
        let snapToken = loadToken
        for entry in snap.maskEntries where entry.isDirty {
            dirtyMaskLayerIDs.remove(entry.layer.id)
        }
        Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                AppModel.performSidecarSave(snap)
            }.value
            guard let self, self.loadToken == snapToken else { return }
            self.applySidecarSaveOutcome(outcome, bundleTitle: snap.bundleTitle, silent: silent)
        }
    }

    func saveSidecarROIsAndMasksNow(silent: Bool = false) {
        guard let b = bundle else { return }
        if isUnsavedCropWorkspace {
            if !silent {
                presentSaveDatasetPanel()
            }
            return
        }
        let snap = captureSidecarSaveSnapshot(for: b)
        let outcome = Self.performSidecarSave(snap)
        applySidecarSaveOutcome(outcome, bundleTitle: snap.bundleTitle, silent: silent)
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
            var usedSlugs = Set<String>()
            for (idx, layer) in maskLayers.enumerated() {
                let slug = FilenameSlugifier.uniqueSlug(from: layer.name, fallback: "layer\(idx + 1)", used: &usedSlugs)
                let maskURL = dir.appendingPathComponent("\(stem)_\(slug)_mask.tif")
                try Self.writeEffectiveLabelTIFF(
                    for: layer,
                    mask32: rawMask32Plane(for: layer),
                    physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                    physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
                    to: maskURL
                )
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

    /// Restores `<stem>.fieldglass_rois.zip` sidecar asynchronously off `@MainActor` ONLY if it exists right beside the newly loaded image!
    func restoreSavedSidecarROIsIfPresent() {
        guard let b = bundle, managedROIs.isEmpty else { return }
        let token = loadToken
        let url = sidecarROIArchiveURL(for: b)
        Task { [weak self] in
            let loaded = await Task.detached(priority: .utility) { () -> [ImageJROI]? in
                guard FileManager.default.fileExists(atPath: url.path),
                      let rois = try? ImageJROICodec.load(from: url), !rois.isEmpty else { return nil }
                return rois
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token, self.managedROIs.isEmpty, let loaded else { return }
                self.managedROIs = loaded
                self.selectedROIID = loaded.first?.id
                self.selectedROIIDs = loaded.first.map { [$0.id] } ?? []
                self.showManagedROIs = true
                self.bumpROIGeometryRevision()
                self.measureManagedROIs()
                self.flashStatus("Restored \(loaded.count) saved ROI\(loaded.count == 1 ? "" : "s") from sidecar")
            }
        }
    }
}
