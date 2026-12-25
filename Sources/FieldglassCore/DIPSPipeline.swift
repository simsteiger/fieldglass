import Foundation

/// Discovers a DIPS experiment on disk and the six ordered pipeline steps.
public enum DIPSPipeline {
    public static func inspectOverview(
        for urls: [URL],
        currentMaskURL: URL?,
        currentMaskCellCount: Int
    ) -> DIPSDatasetOverview? {
        guard let current = urls.first else { return nil }
        guard let experiment = DIPSFiles.experimentRoot(containing: current) else { return nil }
        let projection = DIPSFiles.projectionRoot(for: current, experiment: experiment)
        let yamlURL = experiment.appendingPathComponent("experiment.yaml")
        let yaml = DIPSFiles.isFile(yamlURL) ? DIPSYAML.parse(yamlURL) : nil
        let fov = DIPSFiles.fovToken(current)
        let view = DIPSFiles.View(url: current)

        let ims = DIPSFiles.files(experiment).filter { $0.pathExtension.lowercased() == "ims" }
        let stitchableIMS = IMSTileGridLoader.discoverStitchableTiles(from: ims)
        let matchedIMS = DIPSFiles.pickFOV(ims, fov: fov).first ?? ims.first
        let raw = DIPSPipelineStep(
            step: .rawIMS,
            isPresent: !ims.isEmpty,
            isCurrent: view.isIMS,
            badge: ims.isEmpty ? nil : "\(ims.count) .ims",
            openURLs: stitchableIMS.count >= 2 ? stitchableIMS : (matchedIMS.map { [$0] } ?? [])
        )

        let processed = projection.map { processedFiles(in: $0, fov: fov) } ?? []
        let processBadge = projection?.lastPathComponent.replacingOccurrences(of: "_TIF_", with: "")
        let process = DIPSPipelineStep(
            step: .process,
            isPresent: !processed.isEmpty,
            isCurrent: view.isProcessedTile,
            badge: processed.isEmpty ? nil : processBadge,
            openURLs: processed
        )

        let denoised = projection.map { denoisedFiles(in: $0, fov: fov) } ?? []
        let qc = projection.flatMap { denoiseQC(in: $0, fov: fov) }
        let denoiseBadge: String?
        if denoised.isEmpty {
            denoiseBadge = nil
        } else if qc?.failed == true {
            denoiseBadge = "QC fail"
        } else if qc?.warned == true {
            denoiseBadge = "QC warn"
        } else {
            denoiseBadge = "Denoised"
        }
        let denoise = DIPSPipelineStep(
            step: .denoise,
            isPresent: !denoised.isEmpty,
            isCurrent: view.isDenoisedTile,
            badge: denoiseBadge,
            openURLs: denoised,
            detailPath: qc?.url
        )

        let stitched = stitchSelection(current: current, experiment: experiment, projection: projection)
        let stitch = DIPSPipelineStep(
            step: .stitch,
            isPresent: !stitched.images.isEmpty,
            isCurrent: view.isStitchedImage,
            badge: stitched.images.isEmpty ? nil : stitched.badge,
            openURLs: stitched.images,
            detailPath: stitched.metadata
        )

        let masks = maskFiles(current: current, experiment: experiment, projection: projection, stitchDir: stitched.directory)
        let matchedMask = currentMaskURL ?? DIPSFiles.pickFOV(masks, fov: fov).first ?? masks.first
        let segmentBadge: String?
        if currentMaskCellCount > 0 {
            segmentBadge = "\(currentMaskCellCount) cells"
        } else if !masks.isEmpty {
            segmentBadge = "\(masks.count) masks"
        } else {
            segmentBadge = nil
        }
        let segment = DIPSPipelineStep(
            step: .segment,
            isPresent: matchedMask != nil || !masks.isEmpty,
            isCurrent: view.isMask,
            badge: segmentBadge,
            openURLs: matchedMask.map { [$0] } ?? []
        )

        let table = DIPSStatsReader.findAndLoadCellTable(for: current, maskURL: currentMaskURL)
        let statsBadge = table.map { $0.cellCount > 0 ? "CSV (\($0.cellCount) cells)" : "CSV" }
        let stats = DIPSPipelineStep(
            step: .stats,
            isPresent: table != nil,
            isCurrent: current.pathExtension.lowercased() == "csv",
            badge: statsBadge,
            openURLs: [],
            detailPath: table?.csvURL
        )

        let name = yaml?.experimentName.flatMap { $0.isEmpty ? nil : $0 } ?? experiment.lastPathComponent
        return DIPSDatasetOverview(
            experimentRoot: experiment,
            projectionRoot: projection,
            experimentName: name,
            experimentYAMLURL: yaml == nil ? nil : yamlURL,
            steps: [raw, process, denoise, stitch, segment, stats],
            experimentChannelTargets: yaml?.channelTargets ?? [:]
        )
    }

    public static func readStitchOverlay(
        for urls: [URL],
        imageWidth: Int,
        imageHeight: Int,
        includePreStitchSources: Bool = true
    ) -> DIPSStitchOverlay? {
        guard imageWidth >= 0, imageHeight >= 0, let current = urls.first else { return nil }
        guard let metadata = stitchMetadata(for: current) else { return nil }
        return parseStitch(
            metadata,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            includePreStitchSources: includePreStitchSources
        )?.overlay
    }

    /// Directly reads a `stitching_metadata.json` file (supports authoritative `dips-coords/v2` and legacy `v1`).
    public static func readStitchOverlay(
        fromMetadataURL metadataURL: URL,
        imageWidth: Int = 0,
        imageHeight: Int = 0,
        includePreStitchSources: Bool = true
    ) -> DIPSStitchOverlay? {
        guard imageWidth >= 0, imageHeight >= 0 else { return nil }
        return parseStitch(
            metadataURL,
            imageWidth: imageWidth,
            imageHeight: imageHeight,
            includePreStitchSources: includePreStitchSources
        )?.overlay
    }

    /// Deterministically maps any stitched mosaic pixel `(x, y)` back to its originating tile ID,
    /// field token, local tile coordinates `(localX, localY)`, physical µm coordinates, and source channel URLs.
    /// Zero solver re-execution: consumes authoritative `dips-coords/v2` coordinates directly (or v1 solved positions).
    public static func reconstructPixelProvenance(
        overlay: DIPSStitchOverlay,
        x: Double,
        y: Double
    ) -> DIPSPixelProvenance? {
        guard x.isFinite, y.isFinite, !overlay.tiles.isEmpty else { return nil }
        var candidates: [(tile: DIPSStitchTile, localX: Double, localY: Double, centerDistSq: Double)] = []
        for tile in overlay.tiles {
            let tw = Double(tile.widthPx > 0 ? tile.widthPx : overlay.tileWidthPx)
            let th = Double(tile.heightPx > 0 ? tile.heightPx : overlay.tileHeightPx)
            guard tw > 0, th > 0 else { continue }
            let lx = x - tile.solvedX
            let ly = y - tile.solvedY
            if lx >= 0, ly >= 0, lx < tw, ly < th {
                let cx = lx - tw * 0.5
                let cy = ly - th * 0.5
                candidates.append((tile, lx, ly, cx * cx + cy * cy))
            }
        }
        guard !candidates.isEmpty else { return nil }
        // In overlap corridors, choose the tile whose center is closest to the pixel (lowest tile ID breaks ties).
        candidates.sort { lhs, rhs in
            if abs(lhs.centerDistSq - rhs.centerDistSq) > 1e-9 {
                return lhs.centerDistSq < rhs.centerDistSq
            }
            return lhs.tile.id < rhs.tile.id
        }
        let primary = candidates[0]
        let tile = primary.tile
        let overlappingIDs = candidates.map(\.tile.id)

        let dxUm: Double? = overlay.pixelSizeUm.indices.contains(0) ? overlay.pixelSizeUm[0] : nil
        let dyUm: Double? = overlay.pixelSizeUm.indices.contains(1) ? (overlay.pixelSizeUm[1] ?? dxUm) : dxUm
        var physX: Double?
        var physY: Double?
        var physZ: Double?
        if let originUm = tile.physicalOriginUm, originUm.count >= 2 {
            if let dxUm, let dyUm {
                physX = originUm[0] + primary.localX * dxUm
                physY = originUm[1] + primary.localY * dyUm
            } else {
                physX = originUm[0]
                physY = originUm[1]
            }
            if originUm.count >= 3 {
                physZ = originUm[2]
            }
        } else if let dxUm, let dyUm {
            physX = (x + overlay.originOffsetX) * dxUm
            physY = (y + overlay.originOffsetY) * dyUm
        }

        var channelURLs: [String: URL] = [:]
        if !tile.sourceChannelPaths.isEmpty {
            for (ch, relPath) in tile.sourceChannelPaths {
                channelURLs[ch] = resolveSourceChannelURL(relPath, baseDirectory: overlay.metadataBaseDirectory)
            }
        } else {
            for (idx, url) in tile.sourceURLs.enumerated() {
                let key = DIPSFiles.wavelengthNm(url).map(String.init) ?? "ch\(idx)"
                channelURLs[key] = url
            }
        }

        return DIPSPixelProvenance(
            mosaicX: x,
            mosaicY: y,
            tileID: tile.id,
            fieldToken: tile.fieldToken,
            gridCol: tile.gridCol,
            gridRow: tile.gridRow,
            localX: primary.localX,
            localY: primary.localY,
            physicalXUm: physX,
            physicalYUm: physY,
            physicalZUm: physZ,
            sourceChannelURLs: channelURLs,
            overlappingTileIDs: overlappingIDs
        )
    }

    public static func reconstructPixelProvenance(
        fromMetadataURL metadataURL: URL,
        x: Double,
        y: Double
    ) -> DIPSPixelProvenance? {
        guard let overlay = readStitchOverlay(fromMetadataURL: metadataURL, includePreStitchSources: false) else {
            return nil
        }
        return reconstructPixelProvenance(overlay: overlay, x: x, y: y)
    }

    /// Lazily resolves pre-stitch source tile URLs on demand (used when `readStitchOverlay` skipped
    /// directory scans on remote SMB shares until the user opens the Pre-Stitch Inspector).
    public static func populatePreStitchSources(for overlay: DIPSStitchOverlay, near url: URL) -> DIPSStitchOverlay {
        guard overlay.tiles.allSatisfy({ $0.sourceURLs.isEmpty }) else { return overlay }
        guard let expRoot = DIPSFiles.experimentRoot(containing: url),
              let projRoot = DIPSFiles.projectionRoot(for: url, experiment: expRoot) else { return overlay }
        var preferredStages: [String] = []
        for stage in overlay.channelSources.values where !preferredStages.contains(stage) {
            preferredStages.append(stage)
        }
        for fallback in ["_denoised", "_corrected", "_uncorrected", "_raw"] where !preferredStages.contains(fallback) {
            preferredStages.append(fallback)
        }
        let sourceMap = discoverPreStitchTiles(in: projRoot, preferredStages: preferredStages, tileCount: overlay.tileCount)
        guard !sourceMap.isEmpty else { return overlay }
        let updatedTiles = overlay.tiles.map { t in
            DIPSStitchTile(
                id: t.id, gridCol: t.gridCol, gridRow: t.gridRow,
                nominalX: t.nominalX, nominalY: t.nominalY,
                solvedX: t.solvedX, solvedY: t.solvedY,
                normX: t.normX, normY: t.normY, normW: t.normW, normH: t.normH,
                sourceURLs: sourceMap[t.id] ?? t.sourceURLs,
                fieldToken: t.fieldToken,
                widthPx: t.widthPx, heightPx: t.heightPx,
                physicalOriginUm: t.physicalOriginUm,
                sourceChannelPaths: t.sourceChannelPaths
            )
        }
        return DIPSStitchOverlay(
            gridRows: overlay.gridRows, gridCols: overlay.gridCols, tileCount: overlay.tileCount,
            overlapPercent: overlay.overlapPercent, strategy: overlay.strategy,
            meanConfidence: overlay.meanConfidence, minConfidence: overlay.minConfidence,
            seams: overlay.seams, tiles: updatedTiles,
            tileWidthPx: overlay.tileWidthPx, tileHeightPx: overlay.tileHeightPx,
            blendWidthPx: overlay.blendWidthPx,
            meanResidualPx: overlay.meanResidualPx, maxResidualPx: overlay.maxResidualPx,
            irlsIterations: overlay.irlsIterations,
            channelSources: overlay.channelSources,
            mosaicWidthPx: overlay.mosaicWidthPx, mosaicHeightPx: overlay.mosaicHeightPx,
            schemaVersion: overlay.schemaVersion,
            rejectedSeams: overlay.rejectedSeams,
            originOffsetX: overlay.originOffsetX, originOffsetY: overlay.originOffsetY,
            pixelSizeUm: overlay.pixelSizeUm,
            projection: overlay.projection,
            offsetConvention: overlay.offsetConvention,
            metadataBaseDirectory: overlay.metadataBaseDirectory
        )
    }

    static func resolveSourceChannelURL(_ path: String, baseDirectory: URL?) -> URL {
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        guard let base = baseDirectory else {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        let direct = base.appendingPathComponent(path).standardizedFileURL
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        let parent = base.deletingLastPathComponent().appendingPathComponent(path).standardizedFileURL
        if FileManager.default.fileExists(atPath: parent.path) { return parent }
        let grandParent = base.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(path).standardizedFileURL
        if FileManager.default.fileExists(atPath: grandParent.path) { return grandParent }
        return direct
    }

    static func fovToken(in url: URL) -> String? {
        DIPSFiles.fovToken(url)
    }
}

public extension DIPSStitchOverlay {
    /// Deterministic pixel-to-source-tile lookup using authoritative `dips-coords/v2` coordinates.
    func reconstructPixelProvenance(x: Double, y: Double) -> DIPSPixelProvenance? {
        DIPSPipeline.reconstructPixelProvenance(overlay: self, x: x, y: y)
    }
}

// MARK: - Disk layout

enum DIPSFiles {
    struct View {
        let isIMS: Bool
        let isMask: Bool
        let isDenoisedTile: Bool
        let isStitchedImage: Bool
        let isProcessedTile: Bool

        init(url: URL) {
            let parts = url.pathComponents
            isIMS = url.pathExtension.lowercased() == "ims"
            isMask = DIPSInspector.isLabelMaskFilename(url.path)
            let inDenoise = parts.contains("_denoised")
            let inStitch = parts.contains { $0.hasPrefix("_stitched") }
            let processed: Set<String> = ["_corrected", "_uncorrected", "_raw", "_multichannel"]
            isDenoisedTile = inDenoise && !isMask && !inStitch && !isIMS
            isStitchedImage = inStitch && !isMask && !isIMS
            let insideProjection = parts.contains { $0.hasPrefix("_TIF_") }
            let isTIFF = ["tif", "tiff"].contains(url.pathExtension.lowercased())
            isProcessedTile = !isIMS && !isMask && !inDenoise && !inStitch
                && (parts.contains { processed.contains($0) } || (insideProjection && isTIFF))
        }
    }

    static func experimentRoot(containing url: URL) -> URL? {
        var dir = directory(of: url)
        var weak: URL?
        var guardrail = 0
        while dir.path != "/" && guardrail < 16 {
            guardrail += 1
            if shouldStop(dir) { return weak }
            if isStrongExperiment(dir) && !dir.lastPathComponent.hasPrefix("_TIF_") {
                return dir
            }
            if weak == nil && isWeakExperiment(dir) && !isPipelineFolder(dir) {
                weak = dir
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        return weak
    }

    static func projectionRoot(for url: URL, experiment: URL) -> URL? {
        var dir = directory(of: url)
        var guardrail = 0
        while dir.path != experiment.path && dir.path != "/" && guardrail < 16 {
            guardrail += 1
            if dir.lastPathComponent.hasPrefix("_TIF_") { return dir }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        let projections = directories(experiment).filter { $0.lastPathComponent.hasPrefix("_TIF_") }
        let preferred = [
            "_TIF_MaxProj", "_TIF_MeanProj", "_TIF_MedianProj",
            "_TIF_SumProj", "_TIF_MinProj", "_TIF_StdProj", "_TIF_VarProj",
            "_TIF_Stack", "_TIF_Series"
        ]
        for name in preferred {
            if let match = projections.first(where: { $0.lastPathComponent == name }) { return match }
        }
        let unnumbered = projections.filter { !$0.lastPathComponent.contains(" ") }
        return (unnumbered.isEmpty ? projections : unnumbered).first
    }

    static func fovToken(_ url: URL) -> String? {
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        let matches = name.matches(of: /_f([0-9]+)(?=_|$)/)
        guard let last = matches.last else { return nil }
        return "f\(last.1)"
    }

    static func pickFOV(_ files: [URL], fov: String?) -> [URL] {
        let groups = Dictionary(grouping: files.filter { fovToken($0) != nil }, by: { fovToken($0)! })
        if let fov, let hit = groups[fov], !hit.isEmpty { return hit }
        if let fov {
            let loose = files.filter { $0.lastPathComponent.lowercased().contains(fov) }
            if !loose.isEmpty { return loose }
        }
        let ordered = groups.keys.sorted { fovRank($0) < fovRank($1) }
        if let first = ordered.first, let hit = groups[first] { return hit }
        return files
    }

    static func directory(of url: URL) -> URL {
        if isDirectory(url) { return url }
        return url.deletingLastPathComponent()
    }

    static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    static func isFile(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    static func entries(_ folder: URL) -> [URL] {
        guard isDirectory(folder) else { return [] }
        let listed = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        )) ?? []
        return listed.filter { !$0.lastPathComponent.hasPrefix(".") }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    static func directories(_ folder: URL) -> [URL] {
        // Use prefetched URLResourceValues (.isDirectoryKey) instead of per-entry FileManager.fileExists
        // to eliminate hundreds of individual SMB/NFS stat() round-trips on remote shares!
        entries(folder).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    static func files(_ folder: URL) -> [URL] {
        entries(folder).filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true }
    }

    static func imageTIFFs(_ folder: URL) -> [URL] {
        files(folder).filter(isImageTIFF)
    }

    static func isImageTIFF(_ url: URL) -> Bool {
        ["tif", "tiff"].contains(url.pathExtension.lowercased())
            && !url.lastPathComponent.hasPrefix("._")
            && !DIPSInspector.isLabelMaskFilename(url.path)
    }

    static func isMaskTIFF(_ url: URL) -> Bool {
        ["tif", "tiff"].contains(url.pathExtension.lowercased())
            && !url.lastPathComponent.hasPrefix("._")
            && DIPSInspector.isLabelMaskFilename(url.path)
    }

    static func wavelengthNm(_ url: URL) -> Int? {
        ChannelLoader.folderWavelength(url.deletingLastPathComponent())
            ?? ChannelLoader.parseWavelengthNm(from: url.lastPathComponent)
    }

    static func onePerWavelength(_ urls: [URL]) -> [URL] {
        var best: [Int: URL] = [:]
        var plain: [URL] = []
        for url in urls {
            guard let nm = wavelengthNm(url) else { plain.append(url); continue }
            if let existing = best[nm] {
                best[nm] = preferChannel(url, existing)
            } else {
                best[nm] = url
            }
        }
        return best.keys.sorted().compactMap { best[$0] } + plain
    }

    private static func preferChannel(_ lhs: URL, _ rhs: URL) -> URL {
        func rank(_ url: URL) -> Int {
            let name = url.lastPathComponent.lowercased()
            if name.contains("uncorrect") { return 3 }
            if name.contains("nm_corr_") || name.contains("_corrected") { return 0 }
            if name.contains("corr") { return 1 }
            return 2
        }
        let left = rank(lhs)
        let right = rank(rhs)
        if left != right { return left < right ? lhs : rhs }
        return lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent) == .orderedAscending ? lhs : rhs
    }

    private static func fovRank(_ token: String) -> Int {
        Int(token.dropFirst()) ?? Int.max
    }

    private static func isStrongExperiment(_ dir: URL) -> Bool {
        if isFile(dir.appendingPathComponent("experiment.yaml")) { return true }
        if files(dir).contains(where: { $0.pathExtension.lowercased() == "ims" }) { return true }
        if directories(dir).contains(where: { $0.lastPathComponent.hasPrefix("_TIF_") }) { return true }
        return false
    }

    private static func isWeakExperiment(_ dir: URL) -> Bool {
        let children = directories(dir).map(\.lastPathComponent)
        return children.contains { $0.hasPrefix("_stitched") || $0 == "_masks" || $0 == "_statistics" }
    }

    private static func isPipelineFolder(_ dir: URL) -> Bool {
        let name = dir.lastPathComponent
        if name.hasPrefix("_TIF_") || name.hasPrefix("_stitched") { return true }
        let internalNames: Set<String> = [
            "_corrected", "_uncorrected", "_raw", "_denoised", "_registered", "_illumination",
            "_multichannel", "_masks", "_statistics", "_metadata", "_logs", "_qc", "_diagnostics",
            "_checkpoints", "_parameter_as_dict", "n2v_models", "_denoise_models", "report", "csv_logs"
        ]
        if internalNames.contains(name) { return true }
        let trimmed = name.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        return trimmed.wholeMatch(of: /[0-9]{3}/) != nil
    }

    private static func shouldStop(_ dir: URL) -> Bool {
        let path = dir.standardizedFileURL.resolvingSymlinksInPath().path
        if path == "/" || path == "/Users" || path == "/tmp" || path == "/private/tmp" || path == "/var" || path == "/private/var" {
            return true
        }
        let temp = FileManager.default.temporaryDirectory.standardizedFileURL.resolvingSymlinksInPath().path
        return path == temp
    }
}

// MARK: - Step discovery

private extension DIPSPipeline {
    static func processedFiles(in projection: URL, fov: String?) -> [URL] {
        for stage in ["_corrected", "_uncorrected", "_raw"] {
            let found = images(forStage: stage, projection: projection, fov: fov)
            if !found.isEmpty { return found }
        }
        return []
    }

    static func images(forStage stage: String, projection: URL, fov: String?) -> [URL] {
        var multis: [URL] = []
        var channels: [URL] = []
        let stageDir = projection.appendingPathComponent(stage, isDirectory: true)
        multis += DIPSFiles.imageTIFFs(stageDir.appendingPathComponent("_multichannel", isDirectory: true))
        for folder in DIPSFiles.directories(stageDir) where ChannelLoader.folderWavelength(folder) != nil {
            channels += DIPSFiles.imageTIFFs(folder)
        }
        for folder in DIPSFiles.directories(projection) where ChannelLoader.folderWavelength(folder) != nil {
            channels += DIPSFiles.imageTIFFs(folder.appendingPathComponent(stage, isDirectory: true))
        }
        let loose = DIPSFiles.imageTIFFs(projection.appendingPathComponent("_multichannel", isDirectory: true))
        if stage == "_corrected" {
            multis += loose.filter { nameLooksCorrected($0) && !nameLooksUncorrected($0) }
        } else if stage == "_uncorrected" {
            multis += loose.filter { nameLooksUncorrected($0) || !nameLooksCorrected($0) }
        }
        let matchedMulti = DIPSFiles.pickFOV(multis, fov: fov)
        if let multi = matchedMulti.first(where: { $0.lastPathComponent.lowercased().contains("multichannel") }) ?? matchedMulti.first {
            return [multi]
        }
        let matched = DIPSFiles.onePerWavelength(DIPSFiles.pickFOV(channels, fov: fov))
        return matched
    }

    static func nameLooksCorrected(_ url: URL) -> Bool {
        url.lastPathComponent.lowercased().contains("correct")
    }

    static func nameLooksUncorrected(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.contains("uncorrect") || name.contains("_raw")
    }

    static func denoisedFiles(in projection: URL, fov: String?) -> [URL] {
        var found: [URL] = []
        let denoised = projection.appendingPathComponent("_denoised", isDirectory: true)
        found += DIPSFiles.imageTIFFs(denoised)
        for folder in DIPSFiles.directories(denoised) where ChannelLoader.folderWavelength(folder) != nil {
            found += DIPSFiles.imageTIFFs(folder)
        }
        for folder in DIPSFiles.directories(projection) where ChannelLoader.folderWavelength(folder) != nil {
            let nested = folder.appendingPathComponent("_denoised", isDirectory: true)
            found += DIPSFiles.imageTIFFs(nested)
            for child in DIPSFiles.directories(nested) where ChannelLoader.folderWavelength(child) != nil {
                found += DIPSFiles.imageTIFFs(child)
            }
        }
        return DIPSFiles.onePerWavelength(DIPSFiles.pickFOV(found, fov: fov))
    }

    struct QCReport {
        let url: URL
        let warned: Bool
        let failed: Bool
    }

    static func denoiseQC(in projection: URL, fov: String?) -> QCReport? {
        var reports: [URL] = []
        func collect(_ folder: URL, depth: Int) {
            guard depth < 4, DIPSFiles.isDirectory(folder) else { return }
            reports += DIPSFiles.files(folder).filter { $0.lastPathComponent == "denoise_qc.csv" }
            for child in DIPSFiles.directories(folder) where child.lastPathComponent != "_checkpoints" {
                collect(child, depth: depth + 1)
            }
        }
        collect(projection.appendingPathComponent("_denoised"), depth: 0)
        for folder in DIPSFiles.directories(projection) where ChannelLoader.folderWavelength(folder) != nil {
            collect(folder.appendingPathComponent("_denoised"), depth: 0)
        }
        guard !reports.isEmpty else { return nil }
        var warned = false
        var failed = false
        var chosen = reports[0]
        for url in reports {
            let verdicts = qcVerdicts(url)
            let explicitFail = verdicts.contains { $0.contains("fail") || $0.contains("error") || $0.contains("severe") }
            let concerningCount = verdicts.filter { isQCConcerning($0) }.count
            // Match `dips denoise --qc` QC SEVERE threshold: >= 50% concerning verdicts triggers QC fail.
            let severeRatio = !verdicts.isEmpty && (concerningCount * 2 >= verdicts.count)
            let fileFailed = explicitFail || severeRatio
            let fileWarned = verdicts.contains { isQCWarning($0) }
            if fileFailed || fileWarned { chosen = url }
            failed = failed || fileFailed
            warned = warned || fileWarned
        }
        if let fov, let match = reports.first(where: { qcText($0).lowercased().contains(fov) && (failed || warned) }) {
            chosen = match
        }
        return QCReport(url: chosen, warned: warned, failed: failed)
    }

    static func isQCConcerning(_ verdict: String) -> Bool {
        ["background_noise_increased", "signal_amplified", "signal_suppressed", "minimal_effect"].contains(verdict)
    }

    static func isQCWarning(_ verdict: String) -> Bool {
        isQCConcerning(verdict) || ["warning", "warn"].contains(verdict) || verdict.contains("warn")
    }

    static func qcText(_ url: URL) -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    static func qcVerdicts(_ url: URL) -> [String] {
        let lines = qcText(url).split(whereSeparator: \.isNewline).map(String.init)
        guard let header = lines.first else { return [] }
        let columns = DIPSCSV.splitLine(header).map { $0.lowercased() }
        guard let index = columns.firstIndex(where: { ["verdict", "severity", "flag", "flags"].contains($0) }) else { return [] }
        return lines.dropFirst().compactMap { line in
            let fields = DIPSCSV.splitLine(line)
            guard index < fields.count else { return nil }
            let value = fields[index].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return value.isEmpty ? nil : value
        }
    }

    struct StitchSelection {
        var images: [URL]
        var metadata: URL?
        var directory: URL?
        var badge: String
    }

    static func stitchSelection(current: URL, experiment: URL, projection: URL?) -> StitchSelection {
        var roots: [URL] = []
        if DIPSFiles.View(url: current).isStitchedImage || current.pathComponents.contains(where: { $0.hasPrefix("_stitched") }) {
            var dir = DIPSFiles.directory(of: current)
            var guardrail = 0
            while dir.path != experiment.path && dir.path != "/" && guardrail < 8 {
                guardrail += 1
                if dir.lastPathComponent.hasPrefix("_stitched") { roots.append(dir); break }
                dir = dir.deletingLastPathComponent()
            }
        }
        if let projection { roots.append(projection.appendingPathComponent("_stitched", isDirectory: true)) }
        roots.append(experiment.appendingPathComponent("_stitched", isDirectory: true))
        roots.append(experiment.appendingPathComponent("_stitched_denoised", isDirectory: true))
        for child in DIPSFiles.directories(experiment) where child.lastPathComponent.hasPrefix("_stitched") {
            roots.append(child)
        }
        var seen = Set<String>()
        for root in roots where seen.insert(root.standardizedFileURL.path).inserted {
            let images = stitchImages(in: root)
            if images.isEmpty { continue }
            let metadata = stitchMetadata(near: images, root: root)
            let badge = metadata.flatMap { parseStitch($0, includePreStitchSources: false)?.badge } ?? "Stitched"
            return StitchSelection(images: images, metadata: metadata, directory: images.first?.deletingLastPathComponent() ?? root, badge: badge)
        }
        return StitchSelection(images: [], metadata: nil, directory: nil, badge: "Stitched")
    }

    static func stitchImages(in root: URL) -> [URL] {
        let top = chooseStitchImages(DIPSFiles.files(root))
        if !top.isEmpty { return top }
        for sub in DIPSFiles.directories(root) {
            let name = sub.lastPathComponent
            if name == "_masks" || name == "_statistics" || name == "_logs" || name.hasPrefix(".") { continue }
            let nested = chooseStitchImages(DIPSFiles.files(sub))
            if !nested.isEmpty { return nested }
        }
        return []
    }

    static func chooseStitchImages(_ files: [URL]) -> [URL] {
        let images = files.filter(DIPSFiles.isImageTIFF)
        let multi = images.filter { $0.lastPathComponent.lowercased().contains("multichannel") }
        if let first = multi.first { return [first] }
        let channels = images.filter {
            let name = $0.lastPathComponent.lowercased()
            return !name.contains("composite") && !name.contains("_rgb") && !name.contains("rgb.")
        }
        if !channels.isEmpty { return DIPSFiles.onePerWavelength(channels) }
        return []
    }

    static func stitchMetadata(for url: URL) -> URL? {
        let dir = DIPSFiles.directory(of: url)
        let inStitched = url.pathComponents.contains { $0.hasPrefix("_stitched") }
        if let found = metadataFile(in: dir) { return found }
        if inStitched { return metadataFile(in: dir.deletingLastPathComponent()) }
        return nil
    }

    static func stitchMetadata(near images: [URL], root: URL) -> URL? {
        var dirs: [URL] = []
        if let parent = images.first?.deletingLastPathComponent() { dirs.append(parent) }
        dirs.append(root)
        if let parent = images.first?.deletingLastPathComponent().deletingLastPathComponent() { dirs.append(parent) }
        var seen = Set<String>()
        for dir in dirs where seen.insert(dir.path).inserted {
            if let found = metadataFile(in: dir) { return found }
        }
        return nil
    }

    static func metadataFile(in dir: URL) -> URL? {
        DIPSFiles.files(dir).first { $0.lastPathComponent.lowercased().hasSuffix("stitching_metadata.json") }
    }

    static func maskFiles(current: URL, experiment: URL, projection: URL?, stitchDir: URL?) -> [URL] {
        var folders: [URL] = []
        var dir = DIPSFiles.directory(of: current)
        var guardrail = 0
        let stop = projection?.path ?? experiment.path
        while dir.path != stop && dir.path != experiment.path && dir.path != "/" && guardrail < 6 {
            guardrail += 1
            folders.append(dir.appendingPathComponent("_masks", isDirectory: true))
            if dir.lastPathComponent == "_masks" { folders.append(dir) }
            dir = dir.deletingLastPathComponent()
        }
        if let projection { folders.append(projection.appendingPathComponent("_masks", isDirectory: true)) }
        if let stitchDir { folders.append(stitchDir.appendingPathComponent("_masks", isDirectory: true)) }
        folders.append(experiment.appendingPathComponent("_masks", isDirectory: true))
        var seen = Set<String>()
        var masks: [URL] = []
        for folder in folders where seen.insert(folder.standardizedFileURL.path).inserted {
            masks += DIPSFiles.files(folder).filter(DIPSFiles.isMaskTIFF)
        }
        return masks
    }

    struct ParsedStitch {
        let badge: String
        let overlay: DIPSStitchOverlay
    }

    static func parseStitch(
        _ url: URL,
        imageWidth: Int = 0,
        imageHeight: Int = 0,
        includePreStitchSources: Bool = true
    ) -> ParsedStitch? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let schemaVersion = DIPSJSON.int(json["schema_version"]) ?? 1
        let coordinateFrame = json["coordinate_frame"] as? [String: Any] ?? [:]
        let canvasJSON = json["canvas"] as? [String: Any] ?? [:]
        let tilesJSON = json["tiles"] as? [String: Any] ?? [:]
        let config = json["config"] as? [String: Any] ?? [:]
        let registration = json["registration"] as? [String: Any] ?? [:]
        let outputJSON = json["output"] as? [String: Any] ?? [:]
        let metadataDir = url.deletingLastPathComponent()

        let rawCount = DIPSJSON.int(tilesJSON["count"]) ?? 0
        let grid = DIPSJSON.ints(tilesJSON["grid_dimensions"])
        var cols = grid?.first ?? 0
        var rows = (grid?.count ?? 0) > 1 ? grid![1] : 0
        let v2Positions = (schemaVersion >= 2) ? (tilesJSON["positions"] as? [[String: Any]]) : nil
        let effectiveRawCount = rawCount > 0 ? rawCount : (v2Positions?.count ?? 0)
        if rows <= 0 || cols <= 0 {
            let side = Int((Double(max(effectiveRawCount, 1)).squareRoot()).rounded(.up))
            rows = side
            cols = side
        }
        let tileCount = effectiveRawCount > 0 ? effectiveRawCount : rows * cols
        let overlap = DIPSJSON.double(config["overlap_effective"]) ?? DIPSJSON.double(config["overlap"]) ?? 10.0
        let blendWidth = DIPSJSON.int(config["blend_width"]) ?? 80
        let strategy = DIPSJSON.string(registration["strategy"]) ?? DIPSJSON.string(config["registration"]) ?? "unknown"
        let pattern = (DIPSJSON.string(config["scan_pattern"]) ?? DIPSJSON.string(registration["scan_pattern"]) ?? "snake").lowercased()
        let snake = pattern != "row" && pattern != "raster" && pattern != "rows"
        let confidenceStats = registration["confidence_stats"] as? [String: Any] ?? [:]
        let seamsJSON = registration["seams"] as? [[String: Any]] ?? []
        let rejectedJSON = registration["rejected_seams"] as? [[String: Any]] ?? []
        let offsetConvention = DIPSJSON.string(registration["offset_convention"])
        let projection = DIPSJSON.string(coordinateFrame["projection"])

        var pixelSizeUm: [Double?] = []
        if let rawPix = coordinateFrame["pixel_size_um"] as? [Any] {
            pixelSizeUm = rawPix.map { DIPSJSON.double($0) }
        } else if let resUm = registration["resolution_um"] as? [Any] {
            pixelSizeUm = resUm.map { DIPSJSON.double($0) }
        }

        let originOffsetArr = canvasJSON["origin_offset_px"] as? [Any]
        var originOffsetX = (originOffsetArr?.count ?? 0) >= 1 ? (DIPSJSON.double(originOffsetArr?[0]) ?? 0.0) : 0.0
        var originOffsetY = (originOffsetArr?.count ?? 0) >= 2 ? (DIPSJSON.double(originOffsetArr?[1]) ?? 0.0) : 0.0
        let canvasW = DIPSJSON.double(canvasJSON["width_px"])
        let canvasH = DIPSJSON.double(canvasJSON["height_px"])
        let borderCropJSON = (outputJSON["border_crop"] as? [String: Any]) ?? (canvasJSON["border_crop"] as? [String: Any])
        let cropBoxArr = (borderCropJSON?["crop_box_px"] as? [Any])
            ?? (outputJSON["crop_box_px"] as? [Any])
            ?? (canvasJSON["crop_box_px"] as? [Any])
        // `dips/src/dips/stitching/pipeline.py` writes `crop_box_px` in row-major NumPy slice corners `[y0, x0, y1, x1]`.
        let cropBoxParsed: (x0: Double, y0: Double, width: Double, height: Double)? = {
            guard let arr = cropBoxArr, arr.count >= 4,
                  let y0 = DIPSJSON.double(arr[0]),
                  let x0 = DIPSJSON.double(arr[1]),
                  let y1 = DIPSJSON.double(arr[2]),
                  let x1 = DIPSJSON.double(arr[3]) else { return nil }
            return (x0: x0, y0: y0, width: max(0.0, x1 - x0), height: max(0.0, y1 - y0))
        }()
        let borderCropX0 = DIPSJSON.double(borderCropJSON?["x0"])
            ?? DIPSJSON.double(borderCropJSON?["x"])
            ?? DIPSJSON.double(borderCropJSON?["left"])
            ?? cropBoxParsed?.x0
            ?? 0.0
        let borderCropY0 = DIPSJSON.double(borderCropJSON?["y0"])
            ?? DIPSJSON.double(borderCropJSON?["y"])
            ?? DIPSJSON.double(borderCropJSON?["top"])
            ?? cropBoxParsed?.y0
            ?? 0.0
        let borderCropW = DIPSJSON.double(borderCropJSON?["width"])
            ?? DIPSJSON.double(borderCropJSON?["w"])
            ?? cropBoxParsed?.width
        let borderCropH = DIPSJSON.double(borderCropJSON?["height"])
            ?? DIPSJSON.double(borderCropJSON?["h"])
            ?? cropBoxParsed?.height

        // Parse channel_sources (e.g. "405": {"_denoised": 9}) so we find the exact pre-stitch stage tiles.
        var channelSources: [Int: String] = [:]
        var preferredStages: [String] = []
        if let srcMap = outputJSON["channel_sources"] as? [String: Any] {
            for (nmKey, val) in srcMap {
                guard let nm = Int(nmKey), let stageCounts = val as? [String: Any] else { continue }
                if let bestStage = stageCounts.max(by: { (DIPSJSON.int($0.value) ?? 0) < (DIPSJSON.int($1.value) ?? 0) })?.key {
                    channelSources[nm] = bestStage
                    if !preferredStages.contains(bestStage) { preferredStages.append(bestStage) }
                }
            }
        }
        for fallback in ["_denoised", "_corrected", "_uncorrected", "_raw"] where !preferredStages.contains(fallback) {
            preferredStages.append(fallback)
        }

        // Parse rejected seams (present in dips-coords/v2).
        let rejectedSeams: [DIPSStitchRejectedSeam] = rejectedJSON.enumerated().compactMap { idx, item in
            guard let pair = DIPSJSON.ints(item["tiles"]), pair.count >= 2 else { return nil }
            let orient = (DIPSJSON.string(item["orientation"]) ?? "unknown").lowercased()
            let conf = DIPSJSON.double(item["confidence"]) ?? 0
            let reason = DIPSJSON.string(item["reason"]) ?? "rejected"
            var ox = 0.0, oy = 0.0
            if let arr = item["offset"] as? [Any], arr.count >= 2 {
                ox = DIPSJSON.double(arr[0]) ?? 0
                oy = DIPSJSON.double(arr[1]) ?? 0
            }
            return DIPSStitchRejectedSeam(
                id: idx, tileA: pair[0], tileB: pair[1],
                orientation: orient, offsetX: ox, offsetY: oy,
                confidence: conf, reason: reason
            )
        }

        // Discover real pre-stitch tile files per tile index (F0..F<n-1>) from the projection root
        // when requested (skipped for stepper badges and remote SMB initial opens to avoid slow scans).
        var tileSourceMap: [Int: [URL]] = [:]
        if includePreStitchSources,
           let expRoot = DIPSFiles.experimentRoot(containing: url),
           let projRoot = DIPSFiles.projectionRoot(for: url, experiment: expRoot) {
            tileSourceMap = discoverPreStitchTiles(in: projRoot, preferredStages: preferredStages, tileCount: tileCount)
        }

        // ---- Authoritative dips-coords/v2 fast path (zero IRLS re-solving) ----
        if let positions = v2Positions, !positions.isEmpty {
            struct V2Tile {
                let id: Int
                let fieldToken: String
                let gridCol: Int
                let gridRow: Int
                let nomX: Double
                let nomY: Double
                let solX: Double
                let solY: Double
                let w: Int
                let h: Int
                let physOrigin: [Double]?
                let sourceChannels: [String: String]
                let sourceURLs: [URL]
            }

            var parsedTiles: [V2Tile] = []
            parsedTiles.reserveCapacity(positions.count)
            for (idx, item) in positions.enumerated() {
                let tid = DIPSJSON.int(item["id"]) ?? idx
                let token = DIPSJSON.string(item["field_token"]) ?? "F\(tid)"
                let gCol = DIPSJSON.int(item["grid_col"]) ?? 0
                let gRow = DIPSJSON.int(item["grid_row"]) ?? 0
                let nomArr = item["nominal_px"] as? [Any]
                let solArr = item["solved_px"] as? [Any]
                let nx = (nomArr?.count ?? 0) >= 2 ? (DIPSJSON.double(nomArr?[0]) ?? 0) : 0
                let ny = (nomArr?.count ?? 0) >= 2 ? (DIPSJSON.double(nomArr?[1]) ?? 0) : 0
                let sx = (solArr?.count ?? 0) >= 2 ? (DIPSJSON.double(solArr?[0]) ?? nx) : nx
                let sy = (solArr?.count ?? 0) >= 2 ? (DIPSJSON.double(solArr?[1]) ?? ny) : ny
                let tw = DIPSJSON.int(item["width_px"]) ?? 1024
                let th = DIPSJSON.int(item["height_px"]) ?? 1024
                var physOrigin: [Double]?
                if let pArr = item["physical_origin_um"] as? [Any] {
                    let vals = pArr.compactMap { DIPSJSON.double($0) }
                    if vals.count >= 2 { physOrigin = vals }
                }
                var srcCh: [String: String] = [:]
                if let sc = item["source_channels"] as? [String: Any] {
                    for (k, v) in sc {
                        if let s = DIPSJSON.string(v), !s.isEmpty { srcCh[k] = s }
                    }
                }
                var urls = tileSourceMap[tid] ?? []
                if urls.isEmpty && !srcCh.isEmpty {
                    urls = srcCh.keys.sorted().map { resolveSourceChannelURL(srcCh[$0]!, baseDirectory: metadataDir) }
                }
                parsedTiles.append(V2Tile(
                    id: tid, fieldToken: token, gridCol: gCol, gridRow: gRow,
                    nomX: nx, nomY: ny, solX: sx, solY: sy, w: tw, h: th,
                    physOrigin: physOrigin, sourceChannels: srcCh, sourceURLs: urls
                ))
            }

            let tileW = parsedTiles.first?.w ?? 1024
            let tileH = parsedTiles.first?.h ?? 1024
            let hasBorderCrop = borderCropX0 != 0 || borderCropY0 != 0 || borderCropW != nil || borderCropH != nil
            let minSolX = parsedTiles.map(\.solX).min() ?? 0
            let minSolY = parsedTiles.map(\.solY).min() ?? 0
            let rawMaxExtentX = parsedTiles.map { $0.solX + Double($0.w) }.max() ?? Double(max(imageWidth, tileW))
            let rawMaxExtentY = parsedTiles.map { $0.solY + Double($0.h) }.max() ?? Double(max(imageHeight, tileH))

            // Handle border_crop consistently on dips-coords/v2:
            // Detect whether the opened mosaic is cropped and whether tiles.positions are already post-crop
            // (negative border origins or fitting tightly inside border_crop) before subtracting crop origin.
            let openedUncroppedImage: Bool = {
                guard hasBorderCrop, imageWidth > 0, imageHeight > 0,
                      let cw = borderCropW, let ch = borderCropH else { return false }
                let matchesCropped = abs(Double(imageWidth) - cw) <= 2.0 && abs(Double(imageHeight) - ch) <= 2.0
                let matchesUncropped = abs(Double(imageWidth) - (canvasW ?? rawMaxExtentX)) <= 2.0
                    && abs(Double(imageHeight) - (canvasH ?? rawMaxExtentY)) <= 2.0
                return !matchesCropped && matchesUncropped
            }()

            let applyCropToV2 = hasBorderCrop && !openedUncroppedImage
            if applyCropToV2 && (borderCropX0 != 0 || borderCropY0 != 0) {
                let alreadyShifted = (borderCropX0 > 0 && minSolX <= -0.5)
                    || (borderCropY0 > 0 && minSolY <= -0.5)
                let alreadyFitsCropped = (borderCropW.map { rawMaxExtentX <= $0 + 1.0 } ?? false)
                    && (borderCropH.map { rawMaxExtentY <= $0 + 1.0 } ?? false)
                if !alreadyShifted && !alreadyFitsCropped {
                    parsedTiles = parsedTiles.map { t in
                        V2Tile(
                            id: t.id, fieldToken: t.fieldToken, gridCol: t.gridCol, gridRow: t.gridRow,
                            nomX: t.nomX - borderCropX0, nomY: t.nomY - borderCropY0,
                            solX: t.solX - borderCropX0, solY: t.solY - borderCropY0,
                            w: t.w, h: t.h,
                            physOrigin: t.physOrigin, sourceChannels: t.sourceChannels, sourceURLs: t.sourceURLs
                        )
                    }
                    originOffsetX += borderCropX0
                    originOffsetY += borderCropY0
                }
            }

            let maxExtentX = parsedTiles.map { $0.solX + Double($0.w) }.max() ?? Double(max(imageWidth, tileW))
            let maxExtentY = parsedTiles.map { $0.solY + Double($0.h) }.max() ?? Double(max(imageHeight, tileH))
            let authoritativeW = applyCropToV2 ? (borderCropW ?? canvasW ?? maxExtentX) : (canvasW ?? maxExtentX)
            let authoritativeH = applyCropToV2 ? (borderCropH ?? canvasH ?? maxExtentY) : (canvasH ?? maxExtentY)
            let spanW: Double
            let spanH: Double
            if applyCropToV2 {
                spanW = max(1.0, imageWidth > 0 ? Double(imageWidth) : authoritativeW)
                spanH = max(1.0, imageHeight > 0 ? Double(imageHeight) : authoritativeH)
            } else {
                spanW = max(1.0, imageWidth > 0 ? max(Double(imageWidth), authoritativeW) : authoritativeW)
                spanH = max(1.0, imageHeight > 0 ? max(Double(imageHeight), authoritativeH) : authoritativeH)
            }

            let stitchTiles: [DIPSStitchTile] = parsedTiles.map { t in
                DIPSStitchTile(
                    id: t.id,
                    gridCol: t.gridCol,
                    gridRow: t.gridRow,
                    nominalX: t.nomX,
                    nominalY: t.nomY,
                    solvedX: t.solX,
                    solvedY: t.solY,
                    normX: t.solX / spanW,
                    normY: t.solY / spanH,
                    normW: Double(t.w) / spanW,
                    normH: Double(t.h) / spanH,
                    sourceURLs: t.sourceURLs,
                    fieldToken: t.fieldToken,
                    widthPx: t.w,
                    heightPx: t.h,
                    physicalOriginUm: t.physOrigin,
                    sourceChannelPaths: t.sourceChannels
                )
            }

            let tileByID = Dictionary(uniqueKeysWithValues: parsedTiles.map { ($0.id, $0) })
            let fullStepThreshold = Double(min(tileW, tileH)) * 0.40
            var residuals: [Double] = []
            let seams: [DIPSStitchSeam] = seamsJSON.enumerated().compactMap { idx, item in
                guard let pair = DIPSJSON.ints(item["tiles"]), pair.count >= 2,
                      let tA = tileByID[pair[0]], let tB = tileByID[pair[1]] else { return nil }
                let orient = (DIPSJSON.string(item["orientation"]) ?? "vertical").lowercased()
                let conf = DIPSJSON.double(item["confidence"]) ?? 0
                let shift = DIPSJSON.double(item["shift_magnitude"]) ?? 0
                var ox = 0.0, oy = 0.0
                if let arr = item["offset"] as? [Any], arr.count >= 2 {
                    ox = DIPSJSON.double(arr[0]) ?? 0
                    oy = DIPSJSON.double(arr[1]) ?? 0
                }
                let nomDX = tB.nomX - tA.nomX
                let nomDY = tB.nomY - tA.nomY
                let isFullStep = max(abs(ox), abs(oy)) > fullStepThreshold
                let measX = isFullStep ? ox : nomDX + ox
                let measY = isFullStep ? oy : nomDY + oy
                let solvedDX = tB.solX - tA.solX
                let solvedDY = tB.solY - tA.solY
                let computedRes = ((solvedDX - measX) * (solvedDX - measX) + (solvedDY - measY) * (solvedDY - measY)).squareRoot()
                let residual = DIPSJSON.double(item["solver_residual_px"]) ?? computedRes
                let robustW = DIPSJSON.double(item["robust_weight"]) ?? 1.0
                residuals.append(residual)

                let ix1 = max(tA.solX, tB.solX)
                let iy1 = max(tA.solY, tB.solY)
                let ix2 = min(tA.solX + Double(tA.w), tB.solX + Double(tB.w))
                let iy2 = min(tA.solY + Double(tA.h), tB.solY + Double(tB.h))
                let hasOverlap = ix2 > ix1 && iy2 > iy1
                let ovX = hasOverlap ? ix1 / spanW : 0
                let ovY = hasOverlap ? iy1 / spanH : 0
                let ovW = hasOverlap ? (ix2 - ix1) / spanW : 0
                let ovH = hasOverlap ? (iy2 - iy1) / spanH : 0

                let lineOrient: String
                let lx1, ly1, lx2, ly2: Double
                if hasOverlap {
                    if (iy2 - iy1) >= (ix2 - ix1) {
                        lineOrient = "vertical"
                        let midX = ((ix1 + ix2) * 0.5) / spanW
                        lx1 = midX; ly1 = iy1 / spanH; lx2 = midX; ly2 = iy2 / spanH
                    } else {
                        lineOrient = "horizontal"
                        let midY = ((iy1 + iy2) * 0.5) / spanH
                        lx1 = ix1 / spanW; ly1 = midY; lx2 = ix2 / spanW; ly2 = midY
                    }
                } else {
                    let fallback = seamLine(a: (tA.gridRow, tA.gridCol), b: (tB.gridRow, tB.gridCol),
                                            rows: rows, cols: cols, orientation: orient)
                    lineOrient = fallback.orientation
                    lx1 = fallback.x1; ly1 = fallback.y1; lx2 = fallback.x2; ly2 = fallback.y2
                }

                return DIPSStitchSeam(
                    id: idx, tileA: tA.id, tileB: tB.id,
                    orientation: lineOrient, confidence: conf, shiftMagnitude: shift,
                    x1: lx1, y1: ly1, x2: lx2, y2: ly2,
                    offsetX: ox, offsetY: oy,
                    measuredStepX: measX, measuredStepY: measY,
                    solvedStepX: solvedDX, solvedStepY: solvedDY,
                    residualPx: residual, robustWeight: robustW,
                    overlapX: ovX, overlapY: ovY, overlapW: ovW, overlapH: ovH
                )
            }

            let meanRes = residuals.isEmpty ? 0 : residuals.reduce(0, +) / Double(residuals.count)
            let maxRes = residuals.max() ?? 0
            let badge = makeStitchBadge(rows: rows, cols: cols, registration: registration)
            let overlay = DIPSStitchOverlay(
                gridRows: rows, gridCols: cols, tileCount: parsedTiles.count,
                overlapPercent: overlap, strategy: strategy,
                meanConfidence: DIPSJSON.double(confidenceStats["mean"]),
                minConfidence: DIPSJSON.double(confidenceStats["min"]),
                seams: seams, tiles: stitchTiles,
                tileWidthPx: tileW, tileHeightPx: tileH, blendWidthPx: blendWidth,
                meanResidualPx: meanRes, maxResidualPx: maxRes, irlsIterations: 0,
                channelSources: channelSources, mosaicWidthPx: spanW, mosaicHeightPx: spanH,
                schemaVersion: schemaVersion,
                rejectedSeams: rejectedSeams,
                originOffsetX: originOffsetX, originOffsetY: originOffsetY,
                pixelSizeUm: pixelSizeUm,
                projection: projection,
                offsetConvention: offsetConvention,
                metadataBaseDirectory: metadataDir
            )
            return ParsedStitch(badge: badge, overlay: overlay)
        }

        // ---- Legacy v1 fallback (Huber-weighted IRLS graph solver) ----
        // Determine single-tile pixel dimensions from a discovered source tile (else infer from mosaic + overlap).
        var tileW = 1024
        var tileH = 1024
        if let sampleTile = tileSourceMap.values.first?.first,
           let dims = try? TIFFReader.readFirstPageDimensions(url: sampleTile),
           dims.width > 0, dims.height > 0 {
            tileW = dims.width
            tileH = dims.height
        } else if imageWidth > 0, imageHeight > 0, cols > 0, rows > 0 {
            let denomX = Double(cols) - Double(max(0, cols - 1)) * (overlap / 100.0)
            let denomY = Double(rows) - Double(max(0, rows - 1)) * (overlap / 100.0)
            tileW = max(1, Int((Double(imageWidth) / max(1.0, denomX)).rounded()))
            tileH = max(1, Int((Double(imageHeight) / max(1.0, denomY)).rounded()))
        }

        // Nominal positions using DIPS column-snake geometry (dips/stitching/geometry.py).
        let stepNomX = Double(tileW) * (1.0 - overlap / 100.0)
        let stepNomY = Double(tileH) * (1.0 - overlap / 100.0)
        var gridCoords: [(row: Int, col: Int)] = []
        var nominal: [(x: Double, y: Double)] = []
        for t in 0..<tileCount {
            let gc = tilePosition(t, rows: rows, cols: cols, snake: snake) ?? (t / max(cols, 1), t % max(cols, 1))
            gridCoords.append(gc)
            nominal.append((Double(gc.col) * stepNomX, Double(gc.row) * stepNomY))
        }

        struct RawSeam {
            let id: Int
            let a: Int
            let b: Int
            let jsonOrientation: String
            let confidence: Double
            let shiftMag: Double
            let rawOffX: Double
            let rawOffY: Double
            let measX: Double
            let measY: Double
        }

        let fullStepThreshold = Double(min(tileW, tileH)) * 0.40
        let rawSeams: [RawSeam] = seamsJSON.enumerated().compactMap { idx, item in
            guard let pair = DIPSJSON.ints(item["tiles"]), pair.count >= 2 else { return nil }
            let a = pair[0], b = pair[1]
            guard a >= 0, b >= 0, a < tileCount, b < tileCount else { return nil }
            let orient = (DIPSJSON.string(item["orientation"]) ?? "vertical").lowercased()
            let conf = DIPSJSON.double(item["confidence"]) ?? 0
            let shift = DIPSJSON.double(item["shift_magnitude"]) ?? 0
            var ox = 0.0, oy = 0.0
            if let arr = item["offset"] as? [Any], arr.count >= 2 {
                ox = DIPSJSON.double(arr[0]) ?? 0
                oy = DIPSJSON.double(arr[1]) ?? 0
            }
            let nomDX = nominal[b].x - nominal[a].x
            let nomDY = nominal[b].y - nominal[a].y
            let isFullStep = max(abs(ox), abs(oy)) > fullStepThreshold
            let measX = isFullStep ? ox : nomDX + ox
            let measY = isFullStep ? oy : nomDY + oy
            return RawSeam(
                id: idx, a: a, b: b, jsonOrientation: orient, confidence: conf,
                shiftMag: shift, rawOffX: ox, rawOffY: oy, measX: measX, measY: measY
            )
        }

        // Huber-weighted IRLS global graph optimization matching dips/stitching/pipeline.py.
        var solved = nominal
        let irlsIterations = rawSeams.isEmpty ? 0 : 5
        let huberDelta = 5.0
        var robustWeights = [Double](repeating: 1.0, count: rawSeams.count)
        if !rawSeams.isEmpty && tileCount > 1 {
            // Anchor tile 0 at nominal[0] during relaxation, then normalize min to (0, 0).
            for _ in 0..<irlsIterations {
                for _ in 0..<40 {
                    for t in 1..<tileCount {
                        var sumW = 0.0
                        var sumX = 0.0
                        var sumY = 0.0
                        for (k, s) in rawSeams.enumerated() {
                            let w = max(0.01, s.confidence * s.confidence) * robustWeights[k]
                            if s.b == t {
                                sumW += w
                                sumX += w * (solved[s.a].x + s.measX)
                                sumY += w * (solved[s.a].y + s.measY)
                            } else if s.a == t {
                                sumW += w
                                sumX += w * (solved[s.b].x - s.measX)
                                sumY += w * (solved[s.b].y - s.measY)
                            }
                        }
                        if sumW > 0 {
                            solved[t] = (sumX / sumW, sumY / sumW)
                        }
                    }
                }
                for (k, s) in rawSeams.enumerated() {
                    let rx = (solved[s.b].x - solved[s.a].x) - s.measX
                    let ry = (solved[s.b].y - solved[s.a].y) - s.measY
                    let r = (rx * rx + ry * ry).squareRoot()
                    robustWeights[k] = r <= huberDelta ? 1.0 : (huberDelta / max(r, 1e-6))
                }
            }
            let minX = solved.map(\.x).min() ?? 0
            let minY = solved.map(\.y).min() ?? 0
            for t in 0..<tileCount {
                solved[t] = (solved[t].x - minX - borderCropX0, solved[t].y - minY - borderCropY0)
            }
        } else if borderCropX0 != 0 || borderCropY0 != 0 {
            for t in 0..<tileCount {
                solved[t] = (solved[t].x - borderCropX0, solved[t].y - borderCropY0)
            }
        }

        let solvedW = solved.map { $0.x + Double(tileW) }.max() ?? Double(max(imageWidth, tileW))
        let solvedH = solved.map { $0.y + Double(tileH) }.max() ?? Double(max(imageHeight, tileH))
        let spanW = max(1.0, borderCropW ?? (imageWidth > 0 ? max(Double(imageWidth), solvedW) : solvedW))
        let spanH = max(1.0, borderCropH ?? (imageHeight > 0 ? max(Double(imageHeight), solvedH) : solvedH))

        let stitchTiles: [DIPSStitchTile] = (0..<tileCount).map { t in
            DIPSStitchTile(
                id: t,
                gridCol: gridCoords[t].col,
                gridRow: gridCoords[t].row,
                nominalX: nominal[t].x,
                nominalY: nominal[t].y,
                solvedX: solved[t].x,
                solvedY: solved[t].y,
                normX: solved[t].x / spanW,
                normY: solved[t].y / spanH,
                normW: Double(tileW) / spanW,
                normH: Double(tileH) / spanH,
                sourceURLs: tileSourceMap[t] ?? [],
                fieldToken: "F\(t)",
                widthPx: tileW,
                heightPx: tileH
            )
        }

        var residuals: [Double] = []
        let seams: [DIPSStitchSeam] = rawSeams.enumerated().map { k, s in
            let pA = solved[s.a], pB = solved[s.b]
            let solvedDX = pB.x - pA.x
            let solvedDY = pB.y - pA.y
            let residual = ((solvedDX - s.measX) * (solvedDX - s.measX) + (solvedDY - s.measY) * (solvedDY - s.measY)).squareRoot()
            residuals.append(residual)

            // Exact overlap intersection rectangle tileA ∩ tileB in mosaic coordinates.
            let ix1 = max(pA.x, pB.x)
            let iy1 = max(pA.y, pB.y)
            let ix2 = min(pA.x + Double(tileW), pB.x + Double(tileW))
            let iy2 = min(pA.y + Double(tileH), pB.y + Double(tileH))
            let hasOverlap = ix2 > ix1 && iy2 > iy1
            let ovX = hasOverlap ? ix1 / spanW : 0
            let ovY = hasOverlap ? iy1 / spanH : 0
            let ovW = hasOverlap ? (ix2 - ix1) / spanW : 0
            let ovH = hasOverlap ? (iy2 - iy1) / spanH : 0

            let lineOrient: String
            let lx1, ly1, lx2, ly2: Double
            if hasOverlap {
                if (iy2 - iy1) >= (ix2 - ix1) {
                    // Tall narrow corridor → vertical blend line
                    lineOrient = "vertical"
                    let midX = ((ix1 + ix2) * 0.5) / spanW
                    lx1 = midX; ly1 = iy1 / spanH; lx2 = midX; ly2 = iy2 / spanH
                } else {
                    // Wide short corridor → horizontal blend line
                    lineOrient = "horizontal"
                    let midY = ((iy1 + iy2) * 0.5) / spanH
                    lx1 = ix1 / spanW; ly1 = midY; lx2 = ix2 / spanW; ly2 = midY
                }
            } else {
                let fallback = seamLine(a: gridCoords[s.a], b: gridCoords[s.b], rows: rows, cols: cols, orientation: s.jsonOrientation)
                lineOrient = fallback.orientation
                lx1 = fallback.x1; ly1 = fallback.y1; lx2 = fallback.x2; ly2 = fallback.y2
            }

            return DIPSStitchSeam(
                id: s.id,
                tileA: s.a,
                tileB: s.b,
                orientation: lineOrient,
                confidence: s.confidence,
                shiftMagnitude: s.shiftMag,
                x1: lx1, y1: ly1, x2: lx2, y2: ly2,
                offsetX: s.rawOffX,
                offsetY: s.rawOffY,
                measuredStepX: s.measX,
                measuredStepY: s.measY,
                solvedStepX: solvedDX,
                solvedStepY: solvedDY,
                residualPx: residual,
                robustWeight: robustWeights[k],
                overlapX: ovX, overlapY: ovY, overlapW: ovW, overlapH: ovH
            )
        }

        let meanRes = residuals.isEmpty ? 0 : residuals.reduce(0, +) / Double(residuals.count)
        let maxRes = residuals.max() ?? 0
        let badge = makeStitchBadge(rows: rows, cols: cols, registration: registration)
        let overlay = DIPSStitchOverlay(
            gridRows: rows,
            gridCols: cols,
            tileCount: tileCount,
            overlapPercent: overlap,
            strategy: strategy,
            meanConfidence: DIPSJSON.double(confidenceStats["mean"]),
            minConfidence: DIPSJSON.double(confidenceStats["min"]),
            seams: seams,
            tiles: stitchTiles,
            tileWidthPx: tileW,
            tileHeightPx: tileH,
            blendWidthPx: blendWidth,
            meanResidualPx: meanRes,
            maxResidualPx: maxRes,
            irlsIterations: irlsIterations,
            channelSources: channelSources,
            mosaicWidthPx: spanW,
            mosaicHeightPx: spanH,
            schemaVersion: schemaVersion,
            rejectedSeams: rejectedSeams,
            originOffsetX: originOffsetX,
            originOffsetY: originOffsetY,
            pixelSizeUm: pixelSizeUm,
            projection: projection,
            offsetConvention: offsetConvention,
            metadataBaseDirectory: metadataDir
        )
        return ParsedStitch(badge: badge, overlay: overlay)
    }

    private static func makeStitchBadge(rows: Int, cols: Int, registration: [String: Any]) -> String {
        let attempted = DIPSJSON.int(registration["pairs_attempted"])
        let successful = DIPSJSON.int(registration["pairs_successful"])
        let fraction: String?
        if let attempted, let successful, attempted > 0 {
            fraction = "\(successful)/\(attempted)"
        } else if let summary = registration["quality_summary"] as? [String: Any] {
            let total = summary.values.compactMap(DIPSJSON.int).reduce(0, +)
            let excellent = DIPSJSON.int(summary["excellent"]) ?? 0
            fraction = total > 0 ? "\(excellent)/\(total)" : nil
        } else {
            fraction = nil
        }
        if rows > 0, cols > 0, let fraction {
            return "\(rows)×\(cols) · \(fraction)"
        } else if rows > 0, cols > 0 {
            return "\(rows)×\(cols)"
        }
        return "Stitched"
    }

    private static func discoverPreStitchTiles(in projection: URL, preferredStages: [String], tileCount: Int) -> [Int: [URL]] {
        var result: [Int: [URL]] = [:]
        for stage in preferredStages {
            var stageFiles: [URL] = []
            let stageDir = projection.appendingPathComponent(stage, isDirectory: true)
            for chDir in DIPSFiles.directories(stageDir) where ChannelLoader.folderWavelength(chDir) != nil {
                stageFiles += DIPSFiles.imageTIFFs(chDir)
            }
            for chDir in DIPSFiles.directories(projection) where ChannelLoader.folderWavelength(chDir) != nil {
                stageFiles += DIPSFiles.imageTIFFs(chDir.appendingPathComponent(stage, isDirectory: true))
            }
            guard !stageFiles.isEmpty else { continue }
            for t in 0..<tileCount where result[t] == nil {
                let token = "f\(t)"
                let matched = DIPSFiles.onePerWavelength(stageFiles.filter { DIPSFiles.fovToken($0) == token })
                if !matched.isEmpty { result[t] = matched }
            }
            if result.count == tileCount { break }
        }
        return result
    }

    /// DIPS column-snake geometry (`dips/stitching/geometry.py`):
    /// Even columns run bottom → top (`y = rows-1 … 0`); odd columns run top → bottom (`y = 0 … rows-1`).
    /// For 3×3: Row 0 (top) = [F2, F3, F8], Row 1 = [F1, F4, F7], Row 2 (bottom) = [F0, F5, F6].
    static func tilePosition(_ index: Int, rows: Int, cols: Int, snake: Bool) -> (row: Int, col: Int)? {
        guard index >= 0, rows > 0, cols > 0, index < rows * cols else { return nil }
        if !snake {
            return (row: index / cols, col: index % cols)
        }
        let col = index / rows
        let offset = index % rows
        let row = (col % 2 == 0) ? (rows - 1 - offset) : offset
        return (row: row, col: col)
    }

    static func seamLine(
        a: (row: Int, col: Int)?,
        b: (row: Int, col: Int)?,
        rows: Int,
        cols: Int,
        orientation: String
    ) -> (orientation: String, x1: Double, y1: Double, x2: Double, y2: Double) {
        if let a, let b, a.row == b.row, abs(a.col - b.col) == 1 {
            let boundary = Double(min(a.col, b.col) + 1) / Double(cols)
            let top = Double(a.row) / Double(rows)
            let bottom = Double(a.row + 1) / Double(rows)
            return ("vertical", boundary, top, boundary, bottom)
        }
        if let a, let b, a.col == b.col, abs(a.row - b.row) == 1 {
            let boundary = Double(min(a.row, b.row) + 1) / Double(rows)
            let left = Double(a.col) / Double(cols)
            let right = Double(a.col + 1) / Double(cols)
            return ("horizontal", left, boundary, right, boundary)
        }
        let anchor = a ?? b ?? (0, 0)
        if orientation == "horizontal" {
            let y = Double(min(rows - 1, anchor.row + 1)) / Double(rows)
            let left = Double(anchor.col) / Double(cols)
            let right = Double(anchor.col + 1) / Double(cols)
            return ("horizontal", left, y, right, y)
        }
        let x = Double(min(cols - 1, anchor.col + 1)) / Double(cols)
        let top = Double(anchor.row) / Double(rows)
        let bottom = Double(min(rows, anchor.row + 1)) / Double(rows)
        return ("vertical", x, top, x, bottom)
    }
}

// MARK: - Small parsers

enum DIPSJSON {
    static func object(_ value: Any?) -> [String: Any]? { value as? [String: Any] }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func double(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        if let number = value as? NSNumber { return number.doubleValue }
        return nil
    }

    static func int(_ value: Any?) -> Int? {
        if let number = value as? Int { return number }
        if let number = value as? NSNumber { return number.intValue }
        if let number = value as? Double { return Int(number) }
        return nil
    }

    static func ints(_ value: Any?) -> [Int]? {
        if let values = value as? [Int] { return values }
        if let values = value as? [NSNumber] { return values.map(\.intValue) }
        if let values = value as? [Any] {
            let numbers = values.compactMap { int($0) }
            return numbers.count == values.count ? numbers : nil
        }
        return nil
    }
}

struct DIPSYAML {
    var experimentName: String?
    var channelTargets: [Int: String]

    static func parse(_ url: URL) -> DIPSYAML? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var name: String?
        var targets: [Int: String] = [:]
        var stack: [(indent: Int, key: String)] = []
        var channel: [String: String]?
        func finishChannel() {
            guard let channel, let nm = Int(channel["wavelength"] ?? "") else { return }
            let target = channel["target"] ?? ""
            let label = channel["name"] ?? ""
            if !target.isEmpty {
                targets[nm] = target
            } else if !label.isEmpty && !isGenericWavelength(label, nm: nm) {
                targets[nm] = label
            }
        }
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            var indent = 0
            for character in line {
                if character == " " { indent += 1 }
                else if character == "\t" { indent += 2 }
                else { break }
            }
            // A `-` item stays inside the parent key even when the dash is not indented.
            while let last = stack.last, indent < last.indent || (indent == last.indent && !trimmed.hasPrefix("- ")) {
                let popped = stack.removeLast()
                if popped.key == "channels" {
                    finishChannel()
                    channel = nil
                }
            }
            let inChannels = stack.contains { $0.key == "channels" }
            if trimmed.hasPrefix("- ") {
                let body = String(trimmed.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if inChannels {
                    finishChannel()
                    channel = [:]
                    if let (key, value) = keyValue(body), let value { channel?[key] = value }
                }
                continue
            }
            guard let (key, value) = keyValue(trimmed) else { continue }
            if let value {
                if inChannels, channel != nil {
                    channel?[key] = value
                } else if stack.contains(where: { $0.key == "experiment" }) && key == "name" {
                    name = value
                } else if key == "name", stack.isEmpty {
                    name = value
                }
            } else if inChannels, channel != nil {
                channel?[key] = ""
            } else {
                stack.append((indent, key))
            }
        }
        finishChannel()
        return DIPSYAML(experimentName: name, channelTargets: targets)
    }

    /// `nil` means a nested block (`key:`). A quoted empty string is `""`, not a nested block.
    private static func keyValue(_ text: String) -> (String, String?)? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let key = text[..<colon].trimmingCharacters(in: .whitespaces)
        guard !key.isEmpty, !key.hasPrefix("-") else { return nil }
        let raw = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        if raw.isEmpty { return (key, nil) }
        return (key, scalar(raw))
    }

    private static func scalar(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.isEmpty || text == "~" || text == "null" || text == "Null" { return "" }
        let quoted = (text.hasPrefix("'") && text.hasSuffix("'") && text.count >= 2)
            || (text.hasPrefix("\"") && text.hasSuffix("\"") && text.count >= 2)
        if quoted {
            text = String(text.dropFirst().dropLast())
            return text
        }
        if let hash = text.firstIndex(of: "#") {
            text = text[..<hash].trimmingCharacters(in: .whitespaces)
        }
        return text
    }

    private static func isGenericWavelength(_ name: String, nm: Int) -> Bool {
        let folded = name.lowercased().filter { !$0.isWhitespace }
        return folded == "\(nm)nm" || folded == "\(nm)"
    }
}
