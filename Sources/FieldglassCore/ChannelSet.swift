import Foundation

public struct LoadProgressUpdate: Sendable, Equatable {
    public let stage: String
    public let detail: String?
    public let fraction: Double

    public init(stage: String, detail: String? = nil, fraction: Double) {
        self.stage = stage
        self.detail = detail
        self.fraction = min(max(fraction, 0), 1)
    }
}

public struct LoadTimingReport: Sendable, Equatable {
    public let indexMs: Double
    public let decodeMs: Double
    public let histogramMs: Double
    public let dipsMs: Double
    public let totalMs: Double
    public let fileBytes: Int64
    public let isRemoteVolume: Bool
    public let volumeName: String?

    public init(indexMs: Double, decodeMs: Double, histogramMs: Double, dipsMs: Double,
                totalMs: Double, fileBytes: Int64, isRemoteVolume: Bool, volumeName: String?) {
        self.indexMs = indexMs
        self.decodeMs = decodeMs
        self.histogramMs = histogramMs
        self.dipsMs = dipsMs
        self.totalMs = totalMs
        self.fileBytes = fileBytes
        self.isRemoteVolume = isRemoteVolume
        self.volumeName = volumeName
    }

    public var dominantBottleneck: String {
        if isRemoteVolume && (indexMs + decodeMs + dipsMs) > 250 {
            let vol = volumeName ?? "Network Share"
            if dipsMs > decodeMs { return "Network directory scan (\(vol))" }
            return "Network drive I/O (\(vol))"
        }
        let maxPhase = max(indexMs, max(decodeMs, max(histogramMs, dipsMs)))
        if maxPhase == decodeMs { return "Pixel decode / decompression" }
        if maxPhase == dipsMs { return "DIPS metadata & sibling scan" }
        if maxPhase == histogramMs { return "16-bit histogram calculation" }
        return "File header indexing"
    }

    public var compactSummary: String {
        let sec = totalMs >= 1000 ? String(format: "%.2f s", totalMs / 1000) : String(format: "%.0f ms", totalMs)
        let loc = isRemoteVolume ? "Network (\(volumeName ?? "SMB"))" : (volumeName ?? "Local")
        var parts = [sec, loc]
        if fileBytes > 0 && decodeMs > 5 {
            let mb = Double(fileBytes) / (1024 * 1024)
            let mbps = mb / (totalMs / 1000.0)
            if mb >= 1 {
                parts.append(String(format: "%.0f MB · %.0f MB/s", mb, mbps))
            }
        }
        parts.append("decode \(Int(decodeMs.rounded())) ms · DIPS \(Int(dipsMs.rounded())) ms")
        return parts.joined(separator: " · ")
    }
}

public struct DIPSFastContext: Sendable {
    public let dipsInfo: DIPSMetadataSummary?
    public let dipsOverview: DIPSDatasetOverview?
    public let stitchOverlay: DIPSStitchOverlay?
    public let stitchableIMSTiles: [URL]
    public let channelLabelsByIndex: [Int: String]
    public let channelWavelengthsByIndex: [Int: Int]
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let isRemoteVolume: Bool
}

public struct DIPSStagesAndMasks: Sendable {
    public let dipsStages: [DIPSStageEntry]
    public let maskURL: URL?
    public let maskPlane: TIFFPlane?
    public let maskCellCount: Int
    public let deferredRemoteMaskBytes: Int64?
    public let processContext: ProcessExperimentContext?
}

public struct DIPSStatsAndSpots: Sendable {
    public let cellTable: DIPSCellTable?
    public let spotiflowRuns: [SpotiflowRun]
    public let rawSiblingsByIndex: [Int: (url: URL, plane: TIFFPlane)]
}

public struct DIPSEnrichment: Sendable {
    public let dipsInfo: DIPSMetadataSummary?
    public let maskURL: URL?
    public let maskPlane: TIFFPlane?
    public let maskCellCount: Int
    public let dipsOverview: DIPSDatasetOverview?
    public let stitchOverlay: DIPSStitchOverlay?
    public let cellTable: DIPSCellTable?
    public let dipsStages: [DIPSStageEntry]
    public let spotiflowRuns: [SpotiflowRun]
    public let rawSiblingsByIndex: [Int: (url: URL, plane: TIFFPlane)]
    public let channelLabelsByIndex: [Int: String]
    public let channelWavelengthsByIndex: [Int: Int]
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let processContext: ProcessExperimentContext?
    public let stitchableIMSTiles: [URL]
    public let elapsedMs: Double
}

public typealias LoadProgressHandler = @Sendable (LoadProgressUpdate) -> Void

public enum ChannelLoader {
    public static func parseWavelengthNm(from fileName: String) -> Int? {
        let name = (fileName as NSString).lastPathComponent.lowercased()
        return wavelength(in: name)?.nm
    }

    private static func wavelength(in name: String) -> (nm: Int, range: Range<String.Index>)? {
        if let range = name.range(of: "dapi") { return (405, range) }
        // Prefer an explicit unit over other three-digit acquisition or sample numbers.
        var fallback: (Int, Range<String.Index>)?
        for match in name.matches(of: /([0-9]+)(?:\s*nm)?/) {
            guard match.1.count == 3, let nm = Int(match.1), (350...850).contains(nm) else { continue }
            if match.0.hasSuffix("nm") { return (nm, match.range) }
            if fallback == nil { fallback = (nm, match.range) }
        }
        return fallback
    }

    static func folderWavelength(_ folder: URL) -> Int? {
        let name = folder.lastPathComponent.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
        guard let token = wavelength(in: name), token.range == name.startIndex..<name.endIndex else { return nil }
        return token.nm
    }

    private static func fieldOfView(_ url: URL) -> String {
        var stem = DIPSInspector.tiffStem(of: url).lowercased()
        if let token = wavelength(in: stem) { stem.removeSubrange(token.range) }
        return stem.replacing(/[ _-]+/, with: "_").trimmingCharacters(in: CharacterSet(charactersIn: "_"))
    }

    static func metadataTint(_ color: UInt32) -> ChannelTint {
        ChannelTint(name: "OME", r: Float(color >> 24) / 255, g: Float((color >> 16) & 255) / 255,
                    b: Float((color >> 8) & 255) / 255)
    }

    public static func defaultTint(forWavelengthNm nm: Int?, fallbackIndex: Int) -> ChannelTint {
        switch nm {
        case 405, 440: return .blue
        case 488: return .green
        case 561: return .magenta
        case 637, 640, 647: return .cyan
        case 594: return .orange
        case 445, 514, 521, 532: return .yellow
        case 698: return ChannelTint(name: "Far red", r: 1, g: 0.17, b: 0.12)
        default:
            let presets = ChannelTint.presets
            return presets[max(0, fallbackIndex) % presets.count]
        }
    }

    private static func rawName(for name: String) -> String? {
        guard let range = name.range(of: "corrected", options: [.caseInsensitive, .backwards]) else { return nil }
        return name.replacingCharacters(in: range, with: "raw")
    }

    private static func rawCandidates(for url: URL) -> [URL] {
        let folder = url.deletingLastPathComponent()
        let rawFolder = folder.appendingPathComponent("raw", isDirectory: true)
        let name = url.lastPathComponent
        var candidates: [URL] = []
        if let raw = rawName(for: name) {
            candidates += [folder.appendingPathComponent(raw), rawFolder.appendingPathComponent(raw)]
            let original = name.replacingOccurrences(of: "_corrected", with: "", options: .caseInsensitive)
            if original != name { candidates.append(rawFolder.appendingPathComponent(original)) }
        }
        candidates.append(rawFolder.appendingPathComponent(name))
        return candidates.filter { candidate in
            var directory: ObjCBool = false
            return FileManager.default.fileExists(atPath: candidate.path, isDirectory: &directory)
                && !directory.boolValue && candidate.resolvingSymlinksInPath() != url.resolvingSymlinksInPath()
        }
    }

    public static func findRawSiblingURL(for correctedURL: URL) -> URL? {
        rawCandidates(for: correctedURL).first
    }

    /// All image formats supported for directory scrubbing (`←`/`→` and folder scrubber).
    public static let browsableImageExtensions: Set<String> = [
        "tif", "tiff", "btf", "tf8", "qptiff", "svs", "ims",
        "png", "jpg", "jpeg", "webp", "heic", "heif", "bmp", "jp2",
        "npy", "nrrd", "czi", "nd2", "lif", "lsm", "oib", "oif", "vsi"
    ]

    private static let tiffAndIMSExtensions: Set<String> = [
        "tif", "tiff", "btf", "tf8", "qptiff", "svs", "ims"
    ]

    private static let stackableTIFFExtensions: Set<String> = [
        "tif", "tiff", "btf", "tf8"
    ]

    /// Returns `true` ONLY when `urls` represent single-channel local TIFF siblings of the same FOV
    /// (same width, height, sizeZ, sizeT, each `sizeC == 1`, and distinct wavelengths).
    /// Returns `false` for multichannel TIFFs (`sizeC > 1`), `.ims`, `.png`, `.npy`, or unrelated FOVs/dimensions.
    public static func shouldStackAsMultiChannelSiblings(_ urls: [URL]) -> Bool {
        guard urls.count > 1 else { return false }
        let fm = FileManager.default
        for url in urls {
            guard url.isFileURL else { return false }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                return false
            }
            guard !url.lastPathComponent.hasPrefix("._"),
                  stackableTIFFExtensions.contains(url.pathExtension.lowercased()),
                  !DIPSInspector.isLabelMaskFilename(url.path) else {
                return false
            }
        }
        let wavelengths = Set(urls.compactMap(wavelengthForFile))
        guard wavelengths.count == urls.count else { return false }
        guard Set(urls.map(fieldOfView)).count == 1 else { return false }

        guard let first = try? TIFFReader.inspectStack(url: urls[0]), first.sizeC == 1 else {
            return false
        }
        for url in urls.dropFirst() {
            guard let info = try? TIFFReader.inspectStack(url: url),
                  info.sizeC == 1,
                  info.width == first.width,
                  info.height == first.height,
                  info.sizeZ == first.sizeZ,
                  info.sizeT == first.sizeT else {
                return false
            }
        }
        return true
    }

    private static func tiffs(in folder: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
            ).filter {
                !$0.lastPathComponent.hasPrefix("._")
                    && tiffAndIMSExtensions.contains($0.pathExtension.lowercased())
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.map {
                // Preserve the caller’s path when FileManager resolves an alias such as /var to /private/var.
                folder.appendingPathComponent($0.lastPathComponent, isDirectory: false)
            }
        } catch {
            throw FieldglassError.fileUnreadable(folder, error.localizedDescription)
        }
    }

    private static func browsableImages(in folder: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
            ).filter {
                !$0.lastPathComponent.hasPrefix("._")
                    && browsableImageExtensions.contains($0.pathExtension.lowercased())
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.map {
                folder.appendingPathComponent($0.lastPathComponent, isDirectory: false)
            }
        } catch {
            throw FieldglassError.fileUnreadable(folder, error.localizedDescription)
        }
    }

    public static func listTIFFsInDirectory(of fileURL: URL) -> [URL] {
        let includeMasks = DIPSInspector.isLabelMaskFilename(fileURL.path)
        let files = ((try? browsableImages(in: fileURL.deletingLastPathComponent())) ?? []).filter {
            includeMasks || !DIPSInspector.isLabelMaskFilename($0.path)
        }
        return files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    public static func findSiblingChannelURLs(for fileURL: URL) -> [URL] {
        guard fileURL.pathExtension.lowercased() != "ims", !DIPSInspector.isLabelMaskFilename(fileURL.path),
              let reference = try? TIFFReader.inspectStack(url: fileURL), reference.sizeC == 1 else {
            return [fileURL]
        }
        let folder = fileURL.deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent()
        let nested = folderWavelength(folder) == nil && folderWavelength(parent) != nil
        let channelFolder = nested ? parent : folder
        let folderNm = folderWavelength(channelFolder)
        let matchStem = folderNm != nil || parseWavelengthNm(from: fileURL.lastPathComponent) != nil
        let stem = fieldOfView(fileURL)
        var folders = [folder]
        if folderNm != nil, let adjacent = try? FileManager.default.contentsOfDirectory(
            at: channelFolder.deletingLastPathComponent(), includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ) {
            folders += adjacent.filter {
                folderWavelength($0) != nil && $0.standardizedFileURL != channelFolder.standardizedFileURL
                    && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }.map { nested ? $0.appendingPathComponent(folder.lastPathComponent, isDirectory: true) : $0 }
        }
        var siblings = [fileURL]
        for directory in folders {
            guard let candidates = try? expand(directory) else { continue }
            for url in candidates {
                guard url.pathExtension.lowercased() != "ims", url.standardizedFileURL != fileURL.standardizedFileURL,
                      !matchStem || fieldOfView(url) == stem,
                      !matchStem || folderNm != nil || parseWavelengthNm(from: url.lastPathComponent) != nil,
                      !DIPSInspector.isLabelMaskFilename(url.path),
                      let info = try? TIFFReader.inspectStack(url: url), info.sizeC == 1,
                      info.sizeZ == reference.sizeZ, info.sizeT == reference.sizeT,
                      info.width == reference.width, info.height == reference.height else { continue }
                siblings.append(url)
            }
        }
        return sortedChannels(siblings).map(\.url)
    }

    private static func expand(_ url: URL) throws -> [URL] {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue else {
            return [url]
        }
        let primary = try tiffs(in: url)
        let listed = primary.isEmpty ? try browsableImages(in: url) : primary
        let images = listed.filter { !DIPSInspector.isLabelMaskFilename($0.path) }
        let files = images.isEmpty ? listed : images
        // The folder listing already tells us which same-directory raw files exist.
        let paired = Set(files.compactMap { rawName(for: $0.lastPathComponent)?.lowercased() })
        return files.filter { !paired.contains($0.lastPathComponent.lowercased()) }
    }

    private static func matchingRaw(for plane: TIFFPlane) -> TIFFPlane? {
        for url in rawCandidates(for: plane.url) {
            guard let metadata = try? TIFFReader.readMetadata(url: url),
                  metadata.width == plane.width, metadata.height == plane.height,
                  let raw = try? TIFFReader.read(url: url),
                  raw.width == plane.width, raw.height == plane.height else { continue }
            return raw
        }
        return nil
    }

    private static func wavelengthForFile(_ url: URL) -> Int? {
        guard url.pathExtension.lowercased() != "ims" else { return nil }
        let folder = url.deletingLastPathComponent()
        return folderWavelength(folder) ?? folderWavelength(folder.deletingLastPathComponent())
            ?? parseWavelengthNm(from: url.lastPathComponent)
    }

    private static func sortedChannels(_ urls: [URL]) -> [(url: URL, nm: Int?)] {
        urls.map { url in
            (url: url, nm: wavelengthForFile(url))
        }.sorted { a, b in
            (a.nm ?? Int.max, a.url.lastPathComponent, a.url.path)
                < (b.nm ?? Int.max, b.url.lastPathComponent, b.url.path)
        }
    }

    public static func load(urls: [URL]) throws -> ChannelBundle {
        try load(urls: urls, zIndex: nil, tIndex: 0, mip: false)
    }

    /// Flushes any cached TIFF/IMS stack indices so explicit reloads always re-read disk metadata.
    public static func invalidateCaches() {
        TIFFReader.invalidateCache()
        IMSReader.invalidateCache()
    }

    private static func loadOMEZarr(
        url: URL,
        zIndex: Int?,
        tIndex: Int,
        mip: Bool,
        projectionKind: ZProjectionKind = .max
    ) throws -> ChannelBundle {
        let base = try OMEZarrReader.load(url: url, zIndex: zIndex, tIndex: tIndex)
        guard mip, let dims = base.stackDimensions, dims.sizeZ > 1 else {
            return base
        }

        let numCh = base.channels.count
        var slicesByChannel = Array(repeating: [[UInt16]](), count: numCh)
        for ci in 0..<numCh {
            slicesByChannel[ci].reserveCapacity(dims.sizeZ)
        }

        for z in 0..<dims.sizeZ {
            if Task.isCancelled { throw CancellationError() }
            let sliceBundle: ChannelBundle = (z == dims.currentZ)
                ? base
                : try OMEZarrReader.load(url: url, zIndex: z, tIndex: dims.currentT)
            for ci in 0..<min(numCh, sliceBundle.channels.count) {
                slicesByChannel[ci].append(sliceBundle.channels[ci].plane.pixels)
            }
        }

        let projectedChannels: [LoadedChannel] = base.channels.enumerated().map { ci, ch in
            let projectedPixels = ZProjectionEngine.project(
                slices: slicesByChannel[ci],
                width: base.width,
                height: base.height,
                kind: projectionKind
            )
            let plane = TIFFPlane(url: ch.plane.url, metadata: ch.plane.metadata, pixels: projectedPixels)
            let stats = HistogramMath.computeStats(pixels: projectedPixels)
            let win = HistogramMath.defaultWindow(for: stats)
            var display = ch.display
            display.blackPoint = win.black
            display.whitePoint = win.white
            return LoadedChannel(
                id: ch.id,
                index: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                plane: plane,
                stats: stats,
                rawSiblingURL: ch.rawSiblingURL,
                rawPlane: ch.rawPlane,
                display: display
            )
        }

        let mipDims = StackDimensions(
            sizeC: dims.sizeC,
            sizeZ: dims.sizeZ,
            sizeT: dims.sizeT,
            currentZ: dims.currentZ,
            currentT: dims.currentT,
            spacingZUm: dims.spacingZUm,
            isMIP: true
        )
        return ChannelBundle(
            title: base.title,
            sourceDirectory: base.sourceDirectory,
            width: base.width,
            height: base.height,
            channels: projectedChannels,
            isStandardRGB: base.isStandardRGB,
            physicalSizeXUm: base.physicalSizeXUm,
            physicalSizeYUm: base.physicalSizeYUm,
            fileFormat: base.fileFormat,
            isLabelMask: base.isLabelMask,
            maskURL: base.maskURL,
            maskPlane: base.maskPlane,
            maskCellCount: base.maskCellCount,
            stackDimensions: mipDims,
            sourceURLs: base.sourceURLs,
            overviewDownsampleFactor: base.overviewDownsampleFactor,
            originalWidth: base.originalWidth,
            originalHeight: base.originalHeight
        )
    }

    private static func ensuringOffMainMaskCellCount(_ bundle: ChannelBundle) -> ChannelBundle {
        guard bundle.maskCellCount == 0 else { return bundle }
        let maskPixels: [UInt16]?
        if bundle.isLabelMask {
            maskPixels = bundle.channels.first?.plane.pixels
        } else {
            maskPixels = bundle.maskPlane?.pixels
        }
        guard let pixels = maskPixels, !pixels.isEmpty else { return bundle }
        let count = DIPSInspector.countUniqueLabels(in: pixels)
        guard count > 0 else { return bundle }
        return ChannelBundle(
            title: bundle.title,
            sourceDirectory: bundle.sourceDirectory,
            width: bundle.width,
            height: bundle.height,
            channels: bundle.channels,
            isStandardRGB: bundle.isStandardRGB,
            physicalSizeXUm: bundle.physicalSizeXUm,
            physicalSizeYUm: bundle.physicalSizeYUm,
            fileFormat: bundle.fileFormat,
            isLabelMask: bundle.isLabelMask,
            maskURL: bundle.maskURL,
            maskPlane: bundle.maskPlane,
            maskCellCount: count,
            stackDimensions: bundle.stackDimensions,
            sourceURLs: bundle.sourceURLs,
            dipsStages: bundle.dipsStages,
            dipsInfo: bundle.dipsInfo,
            dipsOverview: bundle.dipsOverview,
            stitchOverlay: bundle.stitchOverlay,
            cellTable: bundle.cellTable,
            spotiflow: bundle.spotiflow,
            spotiflowRuns: bundle.spotiflowRuns,
            overviewDownsampleFactor: bundle.overviewDownsampleFactor,
            originalWidth: bundle.originalWidth,
            originalHeight: bundle.originalHeight
        )
    }

    private static func loadUniversalFormatIfApplicable(
        _ single: URL,
        zIndex: Int?,
        tIndex: Int,
        mip: Bool,
        progress: LoadProgressHandler?,
        onTiming: (@Sendable (LoadTimingReport) -> Void)?
    ) throws -> ChannelBundle? {
        switch UniversalFormatKind.detect(single) {
        case .standardImage:
            progress?(LoadProgressUpdate(stage: "Decoding \(single.pathExtension.uppercased()) via ImageIO…", detail: single.lastPathComponent, fraction: 0.45))
            return ensuringOffMainMaskCellCount(try StandardImageReader.load(url: single))
        case .numpy:
            progress?(LoadProgressUpdate(stage: "Decoding NumPy .npy array…", detail: single.lastPathComponent, fraction: 0.45))
            return ensuringOffMainMaskCellCount(try NumPyReader.load(url: single, zIndex: zIndex, mip: mip))
        case .nrrd:
            progress?(LoadProgressUpdate(stage: "Decoding NRRD scientific volume…", detail: single.lastPathComponent, fraction: 0.45))
            return ensuringOffMainMaskCellCount(try NRRDReader.load(url: single))
        case .omeZarr:
            progress?(LoadProgressUpdate(stage: mip ? "Computing OME-Zarr Z-projection…" : "Reading OME-Zarr / NGFF multiscale store…", detail: single.lastPathComponent, fraction: 0.45))
            return ensuringOffMainMaskCellCount(try loadOMEZarr(url: single, zIndex: zIndex, tIndex: tIndex, mip: mip))
        case .bioFormats:
            progress?(LoadProgressUpdate(stage: "Converting \(single.pathExtension.uppercased()) via Bio-Formats cache…", detail: single.lastPathComponent, fraction: 0.20))
            let converted = try BioFormatsImportCache.resolveConvertedOMETIFF(for: single)
            return try build(urls: [converted], zIndex: zIndex, tIndex: tIndex, mip: mip,
                             previous: nil, includeDIPSContext: false, progress: progress, onTiming: onTiming)
        case .tiffOrIMS:
            return nil
        }
    }

    public static func load(urls: [URL], zIndex: Int? = nil, tIndex: Int = 0, mip: Bool = false,
                            includeDIPSContext: Bool = true,
                            progress: LoadProgressHandler? = nil,
                            onTiming: (@Sendable (LoadTimingReport) -> Void)? = nil) throws -> ChannelBundle {
        progress?(LoadProgressUpdate(stage: "Resolving inputs…", detail: urls.first?.lastPathComponent, fraction: 0.05))
        if urls.count == 1,
           let universal = try loadUniversalFormatIfApplicable(
               urls[0], zIndex: zIndex, tIndex: tIndex, mip: mip, progress: progress, onTiming: onTiming
           ) {
            return universal
        }
        let expanded = try urls.flatMap { url -> [URL] in
            guard !url.lastPathComponent.hasPrefix("._") else { return [] }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               let selection = DIPSInspector.resolveDIPSFolder(url) { return selection }
            let files = try expand(url)
            guard urls.count == 1, files.count > 1 else { return files }
            if shouldStackAsMultiChannelSiblings(files) { return files }
            return Array(files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.prefix(1))
        }
        if expanded.count == 1,
           let universal = try loadUniversalFormatIfApplicable(
               expanded[0], zIndex: zIndex, tIndex: tIndex, mip: mip, progress: progress, onTiming: onTiming
           ) {
            return universal
        }
        return try build(urls: sortedChannels(expanded).map(\.url), zIndex: zIndex, tIndex: tIndex, mip: mip,
                         previous: nil, includeDIPSContext: includeDIPSContext, progress: progress, onTiming: onTiming)
    }

    public static func loadSlice(of bundle: ChannelBundle, zIndex: Int, tIndex: Int, mip: Bool = false,
                                 projectionKind: ZProjectionKind = .max,
                                 progress: LoadProgressHandler? = nil) throws -> ChannelBundle {
        guard bundle.stackDimensions != nil else { return bundle }
        if bundle.fileFormat == "OME-Zarr", let root = bundle.sourceURLs.first {
            var next = try loadOMEZarr(url: root, zIndex: zIndex, tIndex: tIndex, mip: mip, projectionKind: projectionKind)
            for i in next.channels.indices where i < bundle.channels.count {
                next.channels[i].display = bundle.channels[i].display
            }
            return next
        }
        if bundle.fileFormat == "NumPy .npy", let root = bundle.sourceURLs.first {
            var next = try NumPyReader.load(url: root, zIndex: zIndex, mip: mip, projectionKind: projectionKind)
            for i in next.channels.indices where i < bundle.channels.count {
                next.channels[i].display = bundle.channels[i].display
            }
            return next
        }
        return try build(urls: bundle.sourceURLs, zIndex: zIndex, tIndex: tIndex, mip: mip,
                         projectionKind: projectionKind,
                         previous: bundle, includeDIPSContext: true, progress: progress, onTiming: nil)
    }

    /// Phase 2 — Wave 1 (fast): sidecar calibration, fallback channel names, DIPS stepper overview,
    /// stitch overlay JSON (lazy pre-stitch tile resolution on remote SMB), and stitchable `.ims` tiles.
    public static func loadDIPSFastContext(for bundle: ChannelBundle) -> DIPSFastContext {
        let urls = bundle.sourceURLs
        guard let first = urls.first, !bundle.isLabelMask, !bundle.isStandardRGB else {
            return DIPSFastContext(
                dipsInfo: bundle.dipsInfo, dipsOverview: bundle.dipsOverview,
                stitchOverlay: bundle.stitchOverlay, stitchableIMSTiles: [],
                channelLabelsByIndex: [:], channelWavelengthsByIndex: [:],
                physicalSizeXUm: bundle.physicalSizeXUm, physicalSizeYUm: bundle.physicalSizeYUm,
                isRemoteVolume: false
            )
        }
        let isRemote = VolumeProbe.isRemoteVolume(first)
        let width = bundle.width, height = bundle.height
        let sidecar: DIPSMetadataSummary? = bundle.dipsInfo ?? DIPSInspector.readMetadataSummary(for: urls)

        var channelLabelsByIndex: [Int: String] = [:]
        var channelWavelengthsByIndex: [Int: Int] = [:]
        let stack = urls.count == 1 && bundle.channels.count > 1
        if stack && bundle.fileFormat != "IMS" &&
            bundle.channels.contains(where: { ($0.plane.metadata.channelName ?? "").isEmpty }) {
            let names = DIPSInspector.channelNames(for: first, count: bundle.channels.count)
            for (i, n) in names.enumerated() where i < bundle.channels.count && !n.isEmpty {
                channelLabelsByIndex[i] = n
                if let nm = parseWavelengthNm(from: n) { channelWavelengthsByIndex[i] = nm }
            }
        }

        let overview = DIPSPipeline.inspectOverview(
            for: urls, currentMaskURL: bundle.maskURL, currentMaskCellCount: bundle.maskCellCount
        )
        // On remote SMB shares, skip eager pre-stitch folder crawling until the user opens Pre-Stitch.
        let stitchOverlay = DIPSPipeline.readStitchOverlay(
            for: urls, imageWidth: width, imageHeight: height, includePreStitchSources: !isRemote
        )

        if let targets = overview?.experimentChannelTargets, !targets.isEmpty {
            for ch in bundle.channels {
                let nm = channelWavelengthsByIndex[ch.index] ?? ch.wavelengthNm
                let base = channelLabelsByIndex[ch.index] ?? ch.label
                if let nm, base == "\(nm) nm",
                   let target = targets[nm]?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !target.isEmpty {
                    channelLabelsByIndex[ch.index] = "\(nm) nm · \(target)"
                }
            }
        }

        var imsTiles: [URL] = []
        if let rawStep = overview?.steps.first(where: { $0.step == .rawIMS }), rawStep.openURLs.count >= 2 {
            imsTiles = rawStep.openURLs
        } else if first.pathExtension.lowercased() == "ims",
                  let entries = try? FileManager.default.contentsOfDirectory(
                      at: bundle.sourceDirectory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                  ) {
            imsTiles = IMSTileGridLoader.discoverStitchableTiles(from: entries)
        }

        let overviewScale = Double(max(1, bundle.overviewDownsampleFactor))
        let scaledSidecarX = sidecar?.resolutionXUm.map { $0 * overviewScale }
        let scaledSidecarY = (sidecar?.resolutionYUm ?? sidecar?.resolutionXUm).map { $0 * overviewScale }

        return DIPSFastContext(
            dipsInfo: sidecar,
            dipsOverview: overview,
            stitchOverlay: stitchOverlay,
            stitchableIMSTiles: imsTiles,
            channelLabelsByIndex: channelLabelsByIndex,
            channelWavelengthsByIndex: channelWavelengthsByIndex,
            physicalSizeXUm: bundle.physicalSizeXUm ?? scaledSidecarX,
            physicalSizeYUm: bundle.physicalSizeYUm ?? scaledSidecarY,
            isRemoteVolume: isRemote
        )
    }

    /// Phase 2 — Wave 2 (stages, masks, Process QC): discovers sibling DIPS stages, Process QC context,
    /// and Cellpose mask. Huge masks (> 32 MB) on remote SMB shares are recorded by URL and loaded
    /// on demand when the user toggles Masks (`M`) instead of saturating the network on initial open.
    public static func loadDIPSStagesAndMasks(for bundle: ChannelBundle, isRemoteVolume: Bool) -> DIPSStagesAndMasks {
        let urls = bundle.sourceURLs
        guard let first = urls.first, !bundle.isLabelMask, !bundle.isStandardRGB else {
            return DIPSStagesAndMasks(
                dipsStages: bundle.dipsStages, maskURL: bundle.maskURL,
                maskPlane: bundle.maskPlane, maskCellCount: bundle.maskCellCount,
                deferredRemoteMaskBytes: nil, processContext: nil
            )
        }
        let width = bundle.width, height = bundle.height
        let stages = DIPSInspector.discoverStages(for: urls, width: width, height: height)

        var maskURL: URL? = bundle.maskURL
        var maskPlane: TIFFPlane? = bundle.maskPlane
        var cells = bundle.maskCellCount
        var deferredBytes: Int64? = nil
        if maskPlane == nil, let match = DIPSInspector.findMaskURL(for: first, width: width, height: height) {
            maskURL = match
            let size = VolumeProbe.fileSize(match) ?? 0
            if isRemoteVolume && size > 32 * 1024 * 1024 {
                deferredBytes = size
            } else if let loaded = try? MaskReader.read(url: match, expectedWidth: width, expectedHeight: height) {
                maskPlane = loaded.toUInt16TIFFPlane()
                cells = loaded.uniqueCellCount
            }
        } else if let existingMask = maskPlane, cells == 0 {
            cells = DIPSInspector.countUniqueLabels(in: existingMask.pixels)
        }

        let processContext = ProcessCorrectionAnalyzer.discoverContext(for: bundle)
        return DIPSStagesAndMasks(
            dipsStages: stages,
            maskURL: maskURL,
            maskPlane: maskPlane,
            maskCellCount: cells,
            deferredRemoteMaskBytes: deferredBytes,
            processContext: processContext
        )
    }

    /// Phase 2 — Wave 3 (cell stats CSV, Spotiflow runs, and local raw siblings).
    public static func loadDIPSStatsAndSpots(for bundle: ChannelBundle, isRemoteVolume: Bool) -> DIPSStatsAndSpots {
        let urls = bundle.sourceURLs
        guard let first = urls.first, !bundle.isLabelMask, !bundle.isStandardRGB else {
            return DIPSStatsAndSpots(cellTable: bundle.cellTable, spotiflowRuns: bundle.spotiflowRuns, rawSiblingsByIndex: [:])
        }
        let width = bundle.width, height = bundle.height
        let cellTable = DIPSStatsReader.findAndLoadCellTable(for: first, maskURL: bundle.maskURL)
        let spotiflowRuns = SpotiflowReader.discoverRuns(
            for: urls, channels: bundle.channels, maskPlane: bundle.maskPlane, width: width, height: height
        )
        var rawSiblings: [Int: (url: URL, plane: TIFFPlane)] = [:]
        let stack = urls.count == 1 && bundle.channels.count > 1
        // Skip eager full-plane raw sibling reads over remote SMB shares (available via stage blink).
        if !isRemoteVolume && !stack && bundle.stackDimensions == nil {
            for ch in bundle.channels {
                if let raw = matchingRaw(for: ch.plane) {
                    rawSiblings[ch.index] = (raw.url, raw)
                }
            }
        }
        return DIPSStatsAndSpots(cellTable: cellTable, spotiflowRuns: spotiflowRuns, rawSiblingsByIndex: rawSiblings)
    }

    /// Combined Phase 2 background enrichment convenience wrapper (runs all 3 waves sequentially).
    public static func loadDIPSEnrichment(
        for bundle: ChannelBundle,
        stageProgress: (@Sendable (String) -> Void)? = nil
    ) -> DIPSEnrichment {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard bundle.sourceURLs.first != nil, !bundle.isLabelMask, !bundle.isStandardRGB else {
            return DIPSEnrichment(
                dipsInfo: bundle.dipsInfo, maskURL: bundle.maskURL, maskPlane: bundle.maskPlane,
                maskCellCount: bundle.maskCellCount, dipsOverview: bundle.dipsOverview,
                stitchOverlay: bundle.stitchOverlay, cellTable: bundle.cellTable,
                dipsStages: bundle.dipsStages, spotiflowRuns: bundle.spotiflowRuns,
                rawSiblingsByIndex: [:], channelLabelsByIndex: [:], channelWavelengthsByIndex: [:],
                physicalSizeXUm: bundle.physicalSizeXUm, physicalSizeYUm: bundle.physicalSizeYUm,
                processContext: nil, stitchableIMSTiles: [], elapsedMs: 0
            )
        }
        stageProgress?("Scanning DIPS pipeline & seams…")
        let fast = loadDIPSFastContext(for: bundle)
        let midBundle = ChannelBundle(
            title: bundle.title, sourceDirectory: bundle.sourceDirectory,
            width: bundle.width, height: bundle.height, channels: bundle.channels,
            isStandardRGB: bundle.isStandardRGB,
            physicalSizeXUm: fast.physicalSizeXUm ?? bundle.physicalSizeXUm,
            physicalSizeYUm: fast.physicalSizeYUm ?? bundle.physicalSizeYUm,
            fileFormat: bundle.fileFormat, isLabelMask: bundle.isLabelMask,
            maskURL: bundle.maskURL, maskPlane: bundle.maskPlane, maskCellCount: bundle.maskCellCount,
            stackDimensions: bundle.stackDimensions, sourceURLs: bundle.sourceURLs,
            dipsStages: bundle.dipsStages, dipsInfo: fast.dipsInfo ?? bundle.dipsInfo,
            dipsOverview: fast.dipsOverview ?? bundle.dipsOverview,
            stitchOverlay: fast.stitchOverlay ?? bundle.stitchOverlay,
            cellTable: bundle.cellTable, spotiflow: bundle.spotiflow, spotiflowRuns: bundle.spotiflowRuns
        )
        stageProgress?("Loading stages, masks & Process QC…")
        let heavy = loadDIPSStagesAndMasks(for: midBundle, isRemoteVolume: fast.isRemoteVolume)
        let withMask = ChannelBundle(
            title: midBundle.title, sourceDirectory: midBundle.sourceDirectory,
            width: midBundle.width, height: midBundle.height, channels: midBundle.channels,
            isStandardRGB: midBundle.isStandardRGB,
            physicalSizeXUm: midBundle.physicalSizeXUm, physicalSizeYUm: midBundle.physicalSizeYUm,
            fileFormat: midBundle.fileFormat, isLabelMask: midBundle.isLabelMask,
            maskURL: heavy.maskURL ?? midBundle.maskURL,
            maskPlane: heavy.maskPlane ?? midBundle.maskPlane,
            maskCellCount: heavy.maskPlane != nil ? heavy.maskCellCount : midBundle.maskCellCount,
            stackDimensions: midBundle.stackDimensions, sourceURLs: midBundle.sourceURLs,
            dipsStages: heavy.dipsStages.isEmpty ? midBundle.dipsStages : heavy.dipsStages,
            dipsInfo: midBundle.dipsInfo, dipsOverview: midBundle.dipsOverview,
            stitchOverlay: midBundle.stitchOverlay, cellTable: midBundle.cellTable,
            spotiflow: midBundle.spotiflow, spotiflowRuns: midBundle.spotiflowRuns
        )
        stageProgress?("Loading cell stats & Spotiflow…")
        let extra = loadDIPSStatsAndSpots(for: withMask, isRemoteVolume: fast.isRemoteVolume)
        let elapsedMs = max(0, (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return DIPSEnrichment(
            dipsInfo: fast.dipsInfo, maskURL: heavy.maskURL, maskPlane: heavy.maskPlane,
            maskCellCount: heavy.maskCellCount, dipsOverview: fast.dipsOverview,
            stitchOverlay: fast.stitchOverlay, cellTable: extra.cellTable,
            dipsStages: heavy.dipsStages, spotiflowRuns: extra.spotiflowRuns,
            rawSiblingsByIndex: extra.rawSiblingsByIndex,
            channelLabelsByIndex: fast.channelLabelsByIndex,
            channelWavelengthsByIndex: fast.channelWavelengthsByIndex,
            physicalSizeXUm: fast.physicalSizeXUm, physicalSizeYUm: fast.physicalSizeYUm,
            processContext: heavy.processContext,
            stitchableIMSTiles: fast.stitchableIMSTiles,
            elapsedMs: elapsedMs
        )
    }

    private enum Source: Sendable {
        case tiff(TIFFStackIndex)
        case ims(IMSIndex)

        init(_ url: URL) throws {
            if url.pathExtension.lowercased() == "ims" { self = .ims(try IMSReader.inspectStack(url: url)) }
            else { self = .tiff(try TIFFReader.inspectStack(url: url)) }
        }

        var shape: (width: Int, height: Int, c: Int, z: Int, t: Int, spacing: Double?) {
            switch self {
            case .ims(let i): (i.width, i.height, i.sizeC, i.sizeZ, i.sizeT, i.spacingZUm)
            case .tiff(let i): (i.width, i.height, i.sizeC, i.sizeZ, i.sizeT, i.spacingZUm)
            }
        }

        func read(_ channels: Range<Int>, dims: StackDimensions, projectionKind: ZProjectionKind = .max) throws -> [TIFFPlane] {
            if Task.isCancelled { throw CancellationError() }
            if dims.isMIP && projectionKind != .max && dims.sizeZ > 1 {
                switch self {
                case .ims(let index):
                    return try channels.map { ch in
                        var slices: [[UInt16]] = []
                        slices.reserveCapacity(dims.sizeZ)
                        var template: TIFFPlane?
                        for z in 0..<dims.sizeZ {
                            if Task.isCancelled { throw CancellationError() }
                            let pl = try IMSReader.readPlane(index: index, channel: ch, zIndex: z, tIndex: dims.currentT, mip: false)
                            if template == nil { template = pl }
                            slices.append(pl.pixels)
                        }
                        let base = template!
                        let proj = ZProjectionEngine.project(slices: slices, width: base.width, height: base.height, kind: projectionKind)
                        return TIFFPlane(url: base.url, metadata: base.metadata, pixels: proj)
                    }
                case .tiff(let index):
                    return try channels.map { ch in
                        var slices: [[UInt16]] = []
                        slices.reserveCapacity(dims.sizeZ)
                        var template: TIFFPlane?
                        for z in 0..<dims.sizeZ {
                            if Task.isCancelled { throw CancellationError() }
                            let sliceDims = StackDimensions(
                                sizeC: dims.sizeC, sizeZ: dims.sizeZ, sizeT: dims.sizeT,
                                currentZ: z, currentT: dims.currentT, spacingZUm: dims.spacingZUm, isMIP: false
                            )
                            let pl = try TIFFReader.withReader(index: index, dims: sliceDims) { read in try read(ch) }
                            if template == nil { template = pl }
                            slices.append(pl.pixels)
                        }
                        let base = template!
                        let proj = ZProjectionEngine.project(slices: slices, width: base.width, height: base.height, kind: projectionKind)
                        return TIFFPlane(url: base.url, metadata: base.metadata, pixels: proj)
                    }
                }
            }
            switch self {
            case .ims(let index):
                return try channels.map {
                    if Task.isCancelled { throw CancellationError() }
                    return try IMSReader.readPlane(index: index, channel: $0, zIndex: dims.currentZ,
                                                   tIndex: dims.currentT, mip: dims.isMIP)
                }
            case .tiff(let index):
                return try TIFFReader.withReader(index: index, dims: dims) { read in
                    try channels.map { ch in
                        if Task.isCancelled { throw CancellationError() }
                        return try read(ch)
                    }
                }
            }
        }
    }

    /// Synchronous, ordered batches. Each worker writes to a distinct initialized slot.
    private static func parallel<T: Sendable>(count: Int, _ work: @Sendable (Range<Int>) throws -> [T]) throws -> [T] {
        let workers = min(4, count)
        guard workers > 1 else { return try work(0..<count) }
        var results = [Result<[T], Error>?](repeating: nil, count: workers)
        results.withUnsafeMutableBufferPointer { buffer in
            nonisolated(unsafe) let slots = buffer.baseAddress!
            DispatchQueue.concurrentPerform(iterations: workers) { i in
                slots[i] = Result { try work((i * count / workers)..<((i + 1) * count / workers)) }
            }
        }
        return try results.flatMap { try $0!.get() }
    }

    private static func selectedPlanes(_ indices: [Source], _ dims: StackDimensions, projectionKind: ZProjectionKind = .max) throws -> [TIFFPlane] {
        try parallel(count: dims.sizeC) { channels in
            if indices.count == 1 { return try indices[0].read(channels, dims: dims, projectionKind: projectionKind) }
            return try channels.flatMap { try indices[$0].read(0..<1, dims: dims, projectionKind: projectionKind) }
        }
    }

    private static func build(urls: [URL], zIndex: Int?, tIndex: Int, mip: Bool,
                              projectionKind: ZProjectionKind = .max,
                              previous: ChannelBundle?,
                              includeDIPSContext: Bool = true,
                              progress: LoadProgressHandler? = nil,
                              onTiming: (@Sendable (LoadTimingReport) -> Void)? = nil) throws -> ChannelBundle {
        guard let first = urls.first else { throw FieldglassError.emptyInput }
        if Task.isCancelled { throw CancellationError() }
        let tStart = CFAbsoluteTimeGetCurrent()
        let isRemote = VolumeProbe.isRemoteVolume(first)
        let volName = VolumeProbe.volumeName(first)
        let totalBytes: Int64 = urls.reduce(0) { $0 + (VolumeProbe.fileSize($1) ?? 0) }
        let directory = first.deletingLastPathComponent()
        let files = sortedChannels(urls)
        var standardRGB = false
        var dimensions: StackDimensions?
        var sidecar = previous?.dipsInfo
        var planes: [TIFFPlane]
        var nativePyramidFactor = 1
        var nativePyramidOrigW: Int? = nil
        var nativePyramidOrigH: Int? = nil
        var tAfterIndex = tStart
        var tAfterDecode = tStart
        do {
            progress?(LoadProgressUpdate(
                stage: first.pathExtension.lowercased() == "ims" ? "Reading Imaris HDF5 headers…" : "Indexing TIFF / OME-TIFF headers…",
                detail: first.lastPathComponent, fraction: 0.14
            ))
            let indices = try urls.map { url -> Source in
                if Task.isCancelled { throw CancellationError() }
                return try Source(url)
            }
            let index = indices[0].shape
            if case .ims(let ims) = indices[0] { sidecar = ims.summary }
            else if previous == nil && includeDIPSContext { sidecar = DIPSInspector.readMetadataSummary(for: urls) }
            tAfterIndex = CFAbsoluteTimeGetCurrent()
            if indices.count > 1 {
                for (url, source) in zip(urls, indices) {
                    let other = source.shape
                    guard other.c == 1 else {
                        throw FieldglassError.fileUnreadable(url, "Open a multichannel image by itself.")
                    }
                    guard other.width == index.width && other.height == index.height else {
                        throw FieldglassError.dimensionMismatch(expectedWidth: index.width, expectedHeight: index.height,
                            actualWidth: other.width, actualHeight: other.height, fileName: url.lastPathComponent)
                    }
                    guard other.z == index.z && other.t == index.t else {
                        throw FieldglassError.fileUnreadable(url, "Channels must have the same Z and T dimensions.")
                    }
                }
            }
            let dims = StackDimensions(sizeC: urls.count == 1 ? index.c : urls.count, sizeZ: index.z, sizeT: index.t,
                                       currentZ: zIndex ?? index.z / 2, currentT: tIndex,
                                       spacingZUm: index.spacing ?? sidecar?.resolutionZUm, isMIP: mip && index.z > 1)
            if dims.hasZ || dims.hasT { dimensions = dims }

            // Fast native pyramid selection for single-channel >16,384 px pyramidal OME-TIFFs (e.g. Xenium whole slides)
            // so we never decode a 350 MP level 0 just to fit Metal's 16,384 px texture cap.
            if urls.count == 1, index.c == 1, max(index.width, index.height) > 16384,
               first.pathExtension.lowercased() != "ims",
               let levels = try? TIFFReader.inspectPyramidLevels(url: first),
               levels.count > 1,
               let chosen = levels.first(where: { max($0.width, $0.height) <= 16384 }),
               chosen.levelIndex > 0,
               let pyrPlane = try? TIFFReader.readPyramidLevel(url: first, levelIndex: chosen.levelIndex) {
                tAfterDecode = CFAbsoluteTimeGetCurrent()
                planes = [pyrPlane]
                nativePyramidFactor = max(1, Int((Double(index.width) / Double(max(1, pyrPlane.width))).rounded()))
                nativePyramidOrigW = index.width
                nativePyramidOrigH = index.height
            } else {
                let decodeStage = dims.isMIP
                    ? "Computing \(projectionKind.rawValue) Z-Projection (\(dims.sizeC) ch × \(dims.sizeZ) Z)…"
                    : "Decoding \(dims.sizeC) channel\(dims.sizeC == 1 ? "" : "s") (\(index.width)×\(index.height))…"
                progress?(LoadProgressUpdate(stage: decodeStage, detail: isRemote ? "Streaming over network share" : nil, fraction: 0.32))
                let selection = try selectedPlanes(indices, dims, projectionKind: projectionKind)
                tAfterDecode = CFAbsoluteTimeGetCurrent()
                // A thumbnail or pyramid IFD is not a second channel.
                if urls.count == 1 && selection.contains(where: { $0.width != index.width || $0.height != index.height }) {
                    planes = [selection[0]]
                } else {
                    planes = selection
                }
            }
        } catch let error as FieldglassError where urls.count == 1 {
            guard case .unsupportedTIFFFormat = error else { throw error }
            // Only fall back to ImageIO sRGB for RGB (2), Palette (3), or interleaved unsigned multi-sample color TIFFs;
            // never silently mangle single-sample grayscale data (e.g. uint32 / float64) into 3-channel sRGB.
            let allowColorFallback: Bool = {
                guard let info = TIFFReader.readFirstPageColorInfo(url: first) else { return false }
                if info.photometric == 2 || info.photometric == 3 { return true }
                return info.samplesPerPixel >= 3 && info.planarConfiguration == 1
                    && info.sampleFormat == 1 && (info.bitsPerSample == 8 || info.bitsPerSample == 16)
            }()
            guard allowColorFallback else { throw error }
            progress?(LoadProgressUpdate(stage: "Decoding RGB TIFF via ImageIO…", detail: first.lastPathComponent, fraction: 0.45))
            planes = try TIFFReader.readStandardRGB(url: first)
            tAfterIndex = CFAbsoluteTimeGetCurrent()
            tAfterDecode = tAfterIndex
            standardRGB = true
        }
        // Gracefully handle giant >16,384 px flat stitches (e.g. 20K×20K BigTIFFs) via anti-aliased parallel
        // block-mean downsampling so they open at 60+ fps on Metal with preserved physical µm/px calibration.
        var overviewFactor = nativePyramidFactor
        var nativeOrigW: Int? = nativePyramidOrigW
        var nativeOrigH: Int? = nativePyramidOrigH
        if let firstPlane = planes.first, max(firstPlane.width, firstPlane.height) > 16384 {
            let maxEdge = max(firstPlane.width, firstPlane.height)
            var factor = 2
            while (maxEdge + factor - 1) / factor > 16384 { factor *= 2 }
            overviewFactor = factor
            nativeOrigW = firstPlane.width
            nativeOrigH = firstPlane.height
            progress?(LoadProgressUpdate(
                stage: "Building \(factor)× GPU overview (\(firstPlane.width)×\(firstPlane.height))…",
                detail: "Preserving calibrated µm/px", fraction: 0.60
            ))
            let dsPlanes = planes
            let dsFactor = factor
            planes = try parallel(count: dsPlanes.count) { batch in
                batch.map { dsPlanes[$0].downsampledBlockMean(factor: dsFactor) }
            }
        }
        let finalPlanes = planes
        if Task.isCancelled { throw CancellationError() }
        let reference = finalPlanes[0]
        let stack = files.count == 1 && finalPlanes.count > 1
        progress?(LoadProgressUpdate(stage: "Computing exact 16-bit histograms…",
                                     detail: "\(finalPlanes.count) ch · \(reference.width)×\(reference.height)", fraction: 0.72))
        let useInnerParallel = finalPlanes.count == 1
        let allStats = try parallel(count: finalPlanes.count) { batch in
            batch.map { HistogramMath.computeStats(pixels: finalPlanes[$0].pixels, parallel: useInnerParallel) }
        }
        let tAfterHist = CFAbsoluteTimeGetCurrent()
        if includeDIPSContext {
            progress?(LoadProgressUpdate(stage: "Scanning DIPS stages, masks & seams…",
                                         detail: isRemote ? "Checking sibling folders on network share" : nil, fraction: 0.86))
        }
        let fallbackNames: [String]
        if includeDIPSContext && stack && !standardRGB && reference.metadata.fileFormat != "IMS" &&
            planes.contains(where: { ($0.metadata.channelName ?? "").isEmpty }) {
            fallbackNames = previous?.channels.map(\.label) ?? DIPSInspector.channelNames(for: first, count: planes.count)
        } else { fallbackNames = [] }
        // Precompute wavelengths so 3-channel 405 + 488 + 637 (without 561) assigns Magenta to far-red
        // instead of Cyan, preventing Blue + Green + Cyan from collapsing into cyan-white.
        let resolvedWavelengths: [Int?] = planes.enumerated().map { index, plane in
            let embedded = plane.metadata.channelName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (embedded ?? "").isEmpty && fallbackNames.indices.contains(index) ? fallbackNames[index] : embedded
            return name.flatMap { parseWavelengthNm(from: $0) } ?? (stack ? nil : files[index].nm)
        }
        let presentNm = Set(resolvedWavelengths.compactMap { $0 })
        let farRedPrefersMagenta = presentNm.contains(405) && presentNm.contains(488)
            && !presentNm.contains(561) && !presentNm.contains(594)
        let labelMask = urls.count == 1 && DIPSInspector.isLabelMaskFilename(first.path)
        let mask: TIFFPlane?
        let precountedMaskCells: Int?
        if let previous {
            mask = previous.maskPlane
            precountedMaskCells = previous.maskCellCount > 0 ? previous.maskCellCount : nil
        } else if includeDIPSContext, !labelMask, !standardRGB,
                  let match = DIPSInspector.findMaskURL(for: first, width: reference.width, height: reference.height),
                  let loadedMask = try? MaskReader.read(url: match, expectedWidth: reference.width, expectedHeight: reference.height) {
            mask = loadedMask.toUInt16TIFFPlane()
            precountedMaskCells = loadedMask.uniqueCellCount
        } else {
            mask = nil
            precountedMaskCells = nil
        }
        let cells = labelMask
            ? DIPSInspector.countUniqueLabels(in: reference.pixels)
            : (precountedMaskCells ?? mask.map { DIPSInspector.countUniqueLabels(in: $0.pixels) } ?? 0)
        let maskURL = labelMask ? first : mask?.url
        let dipsOverview = previous?.dipsOverview ?? (includeDIPSContext ? DIPSPipeline.inspectOverview(
            for: urls, currentMaskURL: maskURL, currentMaskCellCount: cells) : nil)
        let stitchOverlay = previous?.stitchOverlay ?? (includeDIPSContext ? DIPSPipeline.readStitchOverlay(
            for: urls, imageWidth: reference.width, imageHeight: reference.height) : nil)
        let cellTable = previous?.cellTable ?? (includeDIPSContext ? DIPSStatsReader.findAndLoadCellTable(for: first, maskURL: maskURL) : nil)
        var channels: [LoadedChannel] = []
        var used = Set<ChannelTint>()
        for (index, plane) in planes.enumerated() {
            if plane.width != reference.width || plane.height != reference.height {
                throw FieldglassError.dimensionMismatch(
                    expectedWidth: reference.width, expectedHeight: reference.height,
                    actualWidth: plane.width, actualHeight: plane.height, fileName: plane.url.lastPathComponent
                )
            }
            let old = previous.flatMap { $0.channels.indices.contains(index) ? $0.channels[index] : nil }
            let raw = (!includeDIPSContext || stack || dimensions != nil) ? nil : matchingRaw(for: plane)
            let stats = allStats[index]
            let window: (black: UInt16, white: UInt16) = standardRGB ? (0, 65535) : HistogramMath.defaultWindow(for: stats)
            let embedded = plane.metadata.channelName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (embedded ?? "").isEmpty && fallbackNames.indices.contains(index) ? fallbackNames[index] : embedded
            let nm = resolvedWavelengths[index]
            var label: String
            if let name, !name.isEmpty, nm == nil || name.lowercased().wholeMatch(of: /[0-9]+\s*(?:nm)?/) == nil {
                label = name
            } else if let nm {
                label = "\(nm) nm"
            } else {
                label = stack ? "Channel \(index + 1)" : DIPSInspector.tiffStem(of: plane.url)
            }
            if let nm, label == "\(nm) nm",
               let target = dipsOverview?.experimentChannelTargets[nm]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !target.isEmpty {
                label = "\(nm) nm · \(target)"
            }
            var tint: ChannelTint
            if standardRGB {
                tint = ChannelTint(name: label, r: index == 0 ? 1 : 0, g: index == 1 ? 1 : 0, b: index == 2 ? 1 : 0)
            } else if nm == nil, let color = plane.metadata.omeColorRGBA {
                tint = metadataTint(color)
            } else if farRedPrefersMagenta, let nm, [637, 640, 647].contains(nm), !used.contains(.magenta) {
                tint = .magenta
            } else {
                tint = defaultTint(forWavelengthNm: nm, fallbackIndex: index)
                if used.contains(tint) { tint = ChannelTint.presets.first { !used.contains($0) } ?? tint }
            }
            used.insert(tint)
            let settings = ChannelDisplaySettings(blackPoint: window.black, whitePoint: window.white, tint: tint)
            channels.append(LoadedChannel(
                id: old?.id ?? UUID(), index: index, label: label, wavelengthNm: nm, plane: plane, stats: stats,
                rawSiblingURL: raw?.url, rawPlane: raw, display: old?.display ?? settings
            ))
        }
        let stages = previous?.dipsStages ?? (includeDIPSContext ? DIPSInspector.discoverStages(for: urls, width: reference.width, height: reference.height) : [])
        let spotiflowRuns = previous?.spotiflowRuns ?? (includeDIPSContext ? SpotiflowReader.discoverRuns(
            for: urls, channels: channels, maskPlane: mask, width: reference.width, height: reference.height
        ) : [])
        let tEnd = CFAbsoluteTimeGetCurrent()
        progress?(LoadProgressUpdate(stage: "Uploading GPU textures…", detail: nil, fraction: 0.96))
        if let onTiming {
            onTiming(LoadTimingReport(
                indexMs: max(0, (tAfterIndex - tStart) * 1000),
                decodeMs: max(0, (tAfterDecode - tAfterIndex) * 1000),
                histogramMs: max(0, (tAfterHist - tAfterDecode) * 1000),
                dipsMs: max(0, (tEnd - tAfterHist) * 1000),
                totalMs: max(0, (tEnd - tStart) * 1000),
                fileBytes: totalBytes,
                isRemoteVolume: isRemote,
                volumeName: volName
            ))
        }
        let overviewScale = Double(max(1, overviewFactor))
        let scaledSidecarX = sidecar?.resolutionXUm.map { $0 * overviewScale }
        let scaledSidecarY = (sidecar?.resolutionYUm ?? sidecar?.resolutionXUm).map { $0 * overviewScale }
        return ChannelBundle(
            title: urls.count == 1 ? first.lastPathComponent : directory.lastPathComponent,
            sourceDirectory: directory, width: reference.width, height: reference.height, channels: channels,
            isStandardRGB: standardRGB, physicalSizeXUm: reference.metadata.physicalSizeXUm ?? scaledSidecarX,
            physicalSizeYUm: reference.metadata.physicalSizeYUm ?? scaledSidecarY,
            fileFormat: reference.metadata.fileFormat,
            isLabelMask: labelMask, maskURL: maskURL, maskPlane: mask, maskCellCount: cells,
            stackDimensions: dimensions, sourceURLs: urls, dipsStages: stages, dipsInfo: sidecar,
            dipsOverview: dipsOverview, stitchOverlay: stitchOverlay, cellTable: cellTable,
            spotiflow: spotiflowRuns.first?.dataset,
            spotiflowRuns: spotiflowRuns,
            overviewDownsampleFactor: overviewFactor,
            originalWidth: nativeOrigW,
            originalHeight: nativeOrigH
        )
    }
}
