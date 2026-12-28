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
    public let maskPlane32: MaskPlane?
    public let maskCellCount: Int
    public let deferredRemoteMaskBytes: Int64?
    public let processContext: ProcessExperimentContext?

    public init(
        dipsStages: [DIPSStageEntry],
        maskURL: URL?,
        maskPlane: TIFFPlane?,
        maskPlane32: MaskPlane? = nil,
        maskCellCount: Int,
        deferredRemoteMaskBytes: Int64?,
        processContext: ProcessExperimentContext?
    ) {
        self.dipsStages = dipsStages
        self.maskURL = maskURL
        self.maskPlane = maskPlane
        self.maskPlane32 = maskPlane32
        self.maskCellCount = maskCellCount
        self.deferredRemoteMaskBytes = deferredRemoteMaskBytes
        self.processContext = processContext
    }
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
    public let maskPlane32: MaskPlane?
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

    public init(
        dipsInfo: DIPSMetadataSummary?,
        maskURL: URL?,
        maskPlane: TIFFPlane?,
        maskPlane32: MaskPlane? = nil,
        maskCellCount: Int,
        dipsOverview: DIPSDatasetOverview?,
        stitchOverlay: DIPSStitchOverlay?,
        cellTable: DIPSCellTable?,
        dipsStages: [DIPSStageEntry],
        spotiflowRuns: [SpotiflowRun],
        rawSiblingsByIndex: [Int: (url: URL, plane: TIFFPlane)],
        channelLabelsByIndex: [Int: String],
        channelWavelengthsByIndex: [Int: Int],
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        processContext: ProcessExperimentContext?,
        stitchableIMSTiles: [URL],
        elapsedMs: Double
    ) {
        self.dipsInfo = dipsInfo
        self.maskURL = maskURL
        self.maskPlane = maskPlane
        self.maskPlane32 = maskPlane32
        self.maskCellCount = maskCellCount
        self.dipsOverview = dipsOverview
        self.stitchOverlay = stitchOverlay
        self.cellTable = cellTable
        self.dipsStages = dipsStages
        self.spotiflowRuns = spotiflowRuns
        self.rawSiblingsByIndex = rawSiblingsByIndex
        self.channelLabelsByIndex = channelLabelsByIndex
        self.channelWavelengthsByIndex = channelWavelengthsByIndex
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.processContext = processContext
        self.stitchableIMSTiles = stitchableIMSTiles
        self.elapsedMs = elapsedMs
    }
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
        projectionKind: ZProjectionKind = .max,
        zRange: ClosedRange<Int>? = nil
    ) throws -> ChannelBundle {
        let base = try OMEZarrReader.load(url: url, zIndex: zIndex, tIndex: tIndex)
        guard mip, let dims = base.stackDimensions, dims.sizeZ > 1 else {
            return base
        }

        let activeRange = ZProjectionEngine.clampedRange(zRange, sliceCount: dims.sizeZ)
        let numCh = base.channels.count
        var slicesByChannel = Array(repeating: [TIFFPlane](), count: numCh)
        for ci in 0..<numCh {
            slicesByChannel[ci].reserveCapacity(activeRange.count)
        }

        for z in activeRange {
            if Task.isCancelled { throw CancellationError() }
            let sliceBundle: ChannelBundle = (z == dims.currentZ)
                ? base
                : try OMEZarrReader.load(url: url, zIndex: z, tIndex: dims.currentT)
            for ci in 0..<min(numCh, sliceBundle.channels.count) {
                slicesByChannel[ci].append(sliceBundle.channels[ci].plane)
            }
        }

        let projectedChannels: [LoadedChannel] = base.channels.enumerated().map { ci, ch in
            let plane = ZProjectionEngine.project(
                planes: slicesByChannel[ci],
                kind: projectionKind
            ) ?? ch.plane
            let stats = HistogramMath.computeStats(pixels: plane.pixels)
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
            isMIP: true,
            zProjectionRange: activeRange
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
            maskPlane32: base.maskPlane32,
            maskCellCount: base.maskCellCount,
            stackDimensions: mipDims,
            sourceURLs: base.sourceURLs,
            dipsStages: base.dipsStages,
            dipsInfo: base.dipsInfo,
            dipsOverview: base.dipsOverview,
            stitchOverlay: base.stitchOverlay,
            cellTable: base.cellTable,
            spotiflow: base.spotiflow,
            spotiflowRuns: base.spotiflowRuns,
            overviewDownsampleFactor: base.overviewDownsampleFactor,
            originalWidth: base.originalWidth,
            originalHeight: base.originalHeight
        )
    }

    private static func ensuringOffMainMaskCellCount(_ bundle: ChannelBundle) -> ChannelBundle {
        guard bundle.maskCellCount == 0 else { return bundle }
        let count: Int
        if let mask32 = bundle.maskPlane32 {
            count = mask32.uniqueCellCount
        } else {
            let maskPixels: [UInt16]?
            if bundle.isLabelMask {
                maskPixels = bundle.channels.first?.plane.pixels
            } else {
                maskPixels = bundle.maskPlane?.pixels
            }
            guard let pixels = maskPixels, !pixels.isEmpty else { return bundle }
            count = DIPSInspector.countUniqueLabels(in: pixels)
        }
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
            maskPlane32: bundle.maskPlane32,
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
            return ensuringOffMainMaskCellCount(try NRRDReader.load(url: single, zIndex: zIndex, mip: mip))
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

    private static func inheritingContext(from previous: ChannelBundle, onto next: ChannelBundle) -> ChannelBundle {
        let sameDims = next.width == previous.width && next.height == previous.height
        let updatedChannels: [LoadedChannel] = next.channels.enumerated().map { idx, ch in
            guard idx < previous.channels.count else { return ch }
            let old = previous.channels[idx]
            return LoadedChannel(
                id: old.id,
                index: ch.index,
                label: ch.label,
                wavelengthNm: ch.wavelengthNm,
                plane: ch.plane,
                stats: ch.stats,
                rawSiblingURL: ch.rawSiblingURL ?? old.rawSiblingURL,
                rawPlane: ch.rawPlane ?? old.rawPlane,
                display: old.display
            )
        }
        let preservedMaskURL = sameDims ? (next.maskURL ?? previous.maskURL) : next.maskURL
        let preservedMaskPlane = sameDims ? (next.maskPlane ?? previous.maskPlane) : next.maskPlane
        let preservedMaskPlane32 = sameDims ? (next.maskPlane32 ?? previous.maskPlane32) : next.maskPlane32
        let preservedMaskCellCount = sameDims
            ? (next.maskCellCount > 0 ? next.maskCellCount : previous.maskCellCount)
            : next.maskCellCount
        return ChannelBundle(
            title: next.title,
            sourceDirectory: next.sourceDirectory,
            width: next.width,
            height: next.height,
            channels: updatedChannels,
            isStandardRGB: next.isStandardRGB,
            physicalSizeXUm: next.physicalSizeXUm ?? (sameDims ? previous.physicalSizeXUm : nil),
            physicalSizeYUm: next.physicalSizeYUm ?? (sameDims ? previous.physicalSizeYUm : nil),
            fileFormat: next.fileFormat,
            isLabelMask: next.isLabelMask,
            maskURL: preservedMaskURL,
            maskPlane: preservedMaskPlane,
            maskPlane32: preservedMaskPlane32,
            maskCellCount: preservedMaskCellCount,
            stackDimensions: next.stackDimensions,
            sourceURLs: next.sourceURLs.isEmpty ? previous.sourceURLs : next.sourceURLs,
            dipsStages: next.dipsStages.isEmpty ? previous.dipsStages : next.dipsStages,
            dipsInfo: next.dipsInfo ?? previous.dipsInfo,
            dipsOverview: next.dipsOverview ?? previous.dipsOverview,
            stitchOverlay: sameDims ? (next.stitchOverlay ?? previous.stitchOverlay) : next.stitchOverlay,
            cellTable: next.cellTable ?? previous.cellTable,
            spotiflow: next.spotiflow ?? previous.spotiflow,
            spotiflowRuns: next.spotiflowRuns.isEmpty ? previous.spotiflowRuns : next.spotiflowRuns,
            overviewDownsampleFactor: next.overviewDownsampleFactor > 1
                ? next.overviewDownsampleFactor
                : (sameDims ? previous.overviewDownsampleFactor : next.overviewDownsampleFactor),
            originalWidth: next.originalWidth ?? (sameDims ? previous.originalWidth : nil),
            originalHeight: next.originalHeight ?? (sameDims ? previous.originalHeight : nil)
        )
    }

    public static func loadSlice(of bundle: ChannelBundle, zIndex: Int, tIndex: Int, mip: Bool = false,
                                 projectionKind: ZProjectionKind = .max,
                                 zRange: ClosedRange<Int>? = nil,
                                 progress: LoadProgressHandler? = nil) throws -> ChannelBundle {
        guard bundle.stackDimensions != nil else { return bundle }
        if bundle.fileFormat == "OME-Zarr", let root = bundle.sourceURLs.first {
            let next = try loadOMEZarr(url: root, zIndex: zIndex, tIndex: tIndex, mip: mip, projectionKind: projectionKind, zRange: zRange)
            return inheritingContext(from: bundle, onto: next)
        }
        if bundle.fileFormat == "NumPy .npy", let root = bundle.sourceURLs.first {
            let next = try NumPyReader.load(url: root, zIndex: zIndex, mip: mip, projectionKind: projectionKind, zRange: zRange)
            return inheritingContext(from: bundle, onto: next)
        }
        if bundle.fileFormat == "NRRD", let root = bundle.sourceURLs.first {
            let next = try NRRDReader.load(url: root, zIndex: zIndex, mip: mip, projectionKind: projectionKind, zRange: zRange)
            return inheritingContext(from: bundle, onto: next)
        }
        return try build(urls: bundle.sourceURLs, zIndex: zIndex, tIndex: tIndex, mip: mip,
                         projectionKind: projectionKind,
                         zRange: zRange,
                         previous: bundle, includeDIPSContext: false, progress: progress, onTiming: nil)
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

        let exactScaleX: Double = {
            if let origW = bundle.originalWidth, origW > 0, bundle.width > 0 {
                return Double(origW) / Double(bundle.width)
            }
            return Double(max(1, bundle.overviewDownsampleFactor))
        }()
        let exactScaleY: Double = {
            if let origH = bundle.originalHeight, origH > 0, bundle.height > 0 {
                return Double(origH) / Double(bundle.height)
            }
            return exactScaleX
        }()
        let scaledSidecarX = sidecar?.resolutionXUm.map { $0 * exactScaleX }
        let scaledSidecarY = (sidecar?.resolutionYUm ?? sidecar?.resolutionXUm).map { $0 * exactScaleY }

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
                maskPlane: bundle.maskPlane, maskPlane32: bundle.maskPlane32,
                maskCellCount: bundle.maskCellCount,
                deferredRemoteMaskBytes: nil, processContext: nil
            )
        }
        let width = bundle.width, height = bundle.height
        let stages = DIPSInspector.discoverStages(for: urls, width: width, height: height)

        var maskURL: URL? = bundle.maskURL
        var maskPlane: TIFFPlane? = bundle.maskPlane
        var maskPlane32: MaskPlane? = bundle.maskPlane32
        var cells = bundle.maskCellCount
        var deferredBytes: Int64? = nil
        if maskPlane == nil, let match = DIPSInspector.findMaskURL(for: first, width: width, height: height) {
            maskURL = match
            let size = VolumeProbe.fileSize(match) ?? 0
            if isRemoteVolume && size > 32 * 1024 * 1024 {
                deferredBytes = size
            } else if let loaded = try? MaskReader.read(url: match, expectedWidth: width, expectedHeight: height) {
                maskPlane = loaded.toUInt16TIFFPlane()
                maskPlane32 = loaded
                cells = loaded.uniqueCellCount
            }
        } else if let existingMask32 = maskPlane32, cells == 0 {
            cells = existingMask32.uniqueCellCount
        } else if let existingMask = maskPlane, cells == 0 {
            cells = DIPSInspector.countUniqueLabels(in: existingMask.pixels)
        }

        let processContext = ProcessCorrectionAnalyzer.discoverContext(for: bundle)
        return DIPSStagesAndMasks(
            dipsStages: stages,
            maskURL: maskURL,
            maskPlane: maskPlane,
            maskPlane32: maskPlane32,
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
        let overviewScaleX = Double(bundle.originalWidth ?? width) / Double(max(1, width))
        let overviewScaleY = Double(bundle.originalHeight ?? height) / Double(max(1, height))
        let cellTable = DIPSStatsReader.findAndLoadCellTable(for: first, maskURL: bundle.maskURL)
        let spotiflowRuns = SpotiflowReader.discoverRuns(
            for: urls,
            channels: bundle.channels,
            maskPlane: bundle.maskPlane,
            maskPlane32: bundle.maskPlane32,
            width: width,
            height: height,
            overviewScaleX: overviewScaleX,
            overviewScaleY: overviewScaleY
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
                maskPlane32: bundle.maskPlane32,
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
            maskURL: bundle.maskURL, maskPlane: bundle.maskPlane, maskPlane32: bundle.maskPlane32,
            maskCellCount: bundle.maskCellCount,
            stackDimensions: bundle.stackDimensions, sourceURLs: bundle.sourceURLs,
            dipsStages: bundle.dipsStages, dipsInfo: fast.dipsInfo ?? bundle.dipsInfo,
            dipsOverview: fast.dipsOverview ?? bundle.dipsOverview,
            stitchOverlay: fast.stitchOverlay ?? bundle.stitchOverlay,
            cellTable: bundle.cellTable, spotiflow: bundle.spotiflow, spotiflowRuns: bundle.spotiflowRuns,
            overviewDownsampleFactor: bundle.overviewDownsampleFactor,
            originalWidth: bundle.originalWidth,
            originalHeight: bundle.originalHeight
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
            maskPlane32: heavy.maskPlane32 ?? midBundle.maskPlane32,
            maskCellCount: heavy.maskPlane != nil ? heavy.maskCellCount : midBundle.maskCellCount,
            stackDimensions: midBundle.stackDimensions, sourceURLs: midBundle.sourceURLs,
            dipsStages: heavy.dipsStages.isEmpty ? midBundle.dipsStages : heavy.dipsStages,
            dipsInfo: midBundle.dipsInfo, dipsOverview: midBundle.dipsOverview,
            stitchOverlay: midBundle.stitchOverlay, cellTable: midBundle.cellTable,
            spotiflow: midBundle.spotiflow, spotiflowRuns: midBundle.spotiflowRuns,
            overviewDownsampleFactor: midBundle.overviewDownsampleFactor,
            originalWidth: midBundle.originalWidth,
            originalHeight: midBundle.originalHeight
        )
        stageProgress?("Loading cell stats & Spotiflow…")
        let extra = loadDIPSStatsAndSpots(for: withMask, isRemoteVolume: fast.isRemoteVolume)
        let elapsedMs = max(0, (CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return DIPSEnrichment(
            dipsInfo: fast.dipsInfo, maskURL: heavy.maskURL, maskPlane: heavy.maskPlane,
            maskPlane32: heavy.maskPlane32,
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

        func read(_ channels: Range<Int>, dims: StackDimensions, projectionKind: ZProjectionKind = .max, zRange: ClosedRange<Int>? = nil) throws -> [TIFFPlane] {
            if Task.isCancelled { throw CancellationError() }
            let effectiveRange = dims.isMIP ? ZProjectionEngine.clampedRange(zRange ?? dims.zProjectionRange, sliceCount: dims.sizeZ) : nil
            if dims.isMIP && projectionKind != .max && dims.sizeZ > 1, let activeRange = effectiveRange {
                switch self {
                case .ims(let index):
                    return try channels.map { ch in
                        var slicePlanes: [TIFFPlane] = []
                        slicePlanes.reserveCapacity(activeRange.count)
                        for z in activeRange {
                            if Task.isCancelled { throw CancellationError() }
                            let pl = try IMSReader.readPlane(index: index, channel: ch, zIndex: z, tIndex: dims.currentT, mip: false)
                            slicePlanes.append(pl)
                        }
                        return ZProjectionEngine.project(planes: slicePlanes, kind: projectionKind) ?? slicePlanes[0]
                    }
                case .tiff(let index):
                    return try channels.map { ch in
                        var slicePlanes: [TIFFPlane] = []
                        slicePlanes.reserveCapacity(activeRange.count)
                        for z in activeRange {
                            if Task.isCancelled { throw CancellationError() }
                            let sliceDims = StackDimensions(
                                sizeC: dims.sizeC, sizeZ: dims.sizeZ, sizeT: dims.sizeT,
                                currentZ: z, currentT: dims.currentT, spacingZUm: dims.spacingZUm, isMIP: false
                            )
                            let pl = try TIFFReader.withReader(index: index, dims: sliceDims) { read in try read(ch) }
                            slicePlanes.append(pl)
                        }
                        return ZProjectionEngine.project(planes: slicePlanes, kind: projectionKind) ?? slicePlanes[0]
                    }
                }
            }
            switch self {
            case .ims(let index):
                return try channels.map {
                    if Task.isCancelled { throw CancellationError() }
                    return try IMSReader.readPlane(index: index, channel: $0, zIndex: dims.currentZ,
                                                   tIndex: dims.currentT, mip: dims.isMIP, zRange: effectiveRange)
                }
            case .tiff(let index):
                return try TIFFReader.withReader(index: index, dims: dims, zRange: effectiveRange) { read in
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

    private static func selectedPlanes(_ indices: [Source], _ dims: StackDimensions, projectionKind: ZProjectionKind = .max, zRange: ClosedRange<Int>? = nil) throws -> [TIFFPlane] {
        try parallel(count: dims.sizeC) { channels in
            if indices.count == 1 { return try indices[0].read(channels, dims: dims, projectionKind: projectionKind, zRange: zRange) }
            return try channels.flatMap { try indices[$0].read(0..<1, dims: dims, projectionKind: projectionKind, zRange: zRange) }
        }
    }

    private static func build(urls: [URL], zIndex: Int?, tIndex: Int, mip: Bool,
                              projectionKind: ZProjectionKind = .max,
                              zRange: ClosedRange<Int>? = nil,
                              previous: ChannelBundle?,
                              includeDIPSContext: Bool = true,
                              progress: LoadProgressHandler? = nil,
                              onTiming: (@Sendable (LoadTimingReport) -> Void)? = nil) throws -> ChannelBundle {
        guard let first = urls.first else { throw FieldglassError.emptyInput }
        if Task.isCancelled { throw CancellationError() }
        let tStart = CFAbsoluteTimeGetCurrent()
        let scanDIPS = includeDIPSContext && previous == nil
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
            else if scanDIPS { sidecar = DIPSInspector.readMetadataSummary(for: urls) }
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
                                       spacingZUm: index.spacing ?? sidecar?.resolutionZUm, isMIP: mip && index.z > 1,
                                       zProjectionRange: mip && index.z > 1 ? zRange : nil)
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
                let zSlabDesc: String = {
                    if let r = dims.zProjectionRange {
                        return "Z \(r.lowerBound + 1)–\(r.upperBound + 1) of \(dims.sizeZ)"
                    }
                    return "\(dims.sizeZ) Z"
                }()
                let decodeStage = dims.isMIP
                    ? "Computing \(projectionKind.rawValue) Z-Projection (\(dims.sizeC) ch × \(zSlabDesc))…"
                    : "Decoding \(dims.sizeC) channel\(dims.sizeC == 1 ? "" : "s") (\(index.width)×\(index.height))…"
                progress?(LoadProgressUpdate(stage: decodeStage, detail: isRemote ? "Streaming over network share" : nil, fraction: 0.32))
                let selection = try selectedPlanes(indices, dims, projectionKind: projectionKind, zRange: dims.zProjectionRange)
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
            // Only fall back to ImageIO sRGB for true color photometrics: RGB (2), Palette (3), or CMYK (5).
            // Never silently alpha-premultiply multi-sample interleaved fluorescence TIFFs (Photometric = 1)
            // or mangle single-sample grayscale data (e.g. uint32 / float64) into 3-channel sRGB.
            let allowColorFallback: Bool = {
                guard let info = TIFFReader.readFirstPageColorInfo(url: first) else { return false }
                return info.photometric == 2 || info.photometric == 3 || info.photometric == 5
            }()
            guard allowColorFallback else { throw error }
            progress?(LoadProgressUpdate(stage: "Decoding RGB TIFF via ImageIO…", detail: first.lastPathComponent, fraction: 0.45))
            planes = try TIFFReader.readStandardRGB(url: first)
            tAfterIndex = CFAbsoluteTimeGetCurrent()
            tAfterDecode = tAfterIndex
            standardRGB = true
        }
        // Gracefully handle giant >16,384 px flat stitches (e.g. 20K×20K BigTIFFs) via anti-aliased parallel
        // block-mean downsampling (or nearest/mode downsampling for segmentation label masks so label IDs
        // are never block-averaged into nonexistent IDs) while preserving physical µm/px calibration.
        var overviewFactor = nativePyramidFactor
        var nativeOrigW: Int? = nativePyramidOrigW
        var nativeOrigH: Int? = nativePyramidOrigH
        let labelMaskByName = urls.count == 1 && isLabelMaskPath(first)
        if let firstPlane = planes.first, max(firstPlane.width, firstPlane.height) > 16384 {
            let maxEdge = max(firstPlane.width, firstPlane.height)
            var factor = 2
            while (maxEdge + factor - 1) / factor > 16384 { factor *= 2 }
            overviewFactor = factor
            nativeOrigW = firstPlane.width
            nativeOrigH = firstPlane.height
            let useNearest = labelMaskByName || (planes.count == 1 && !standardRGB && looksLikeIntegerLabelMask(firstPlane))
            progress?(LoadProgressUpdate(
                stage: "Building \(factor)× GPU overview (\(firstPlane.width)×\(firstPlane.height))…",
                detail: useNearest ? "Preserving discrete label IDs" : "Preserving calibrated µm/px",
                fraction: 0.60
            ))
            let dsPlanes = planes
            let dsFactor = factor
            planes = try parallel(count: dsPlanes.count) { batch in
                batch.map { dsPlanes[$0].downsampledBlockMean(factor: dsFactor, nearestNeighbor: useNearest) }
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
        if scanDIPS {
            progress?(LoadProgressUpdate(stage: "Scanning DIPS stages, masks & seams…",
                                         detail: isRemote ? "Checking sibling folders on network share" : nil, fraction: 0.86))
        }
        let fallbackNames: [String]
        if stack && !standardRGB && reference.metadata.fileFormat != "IMS" &&
            planes.contains(where: { ($0.metadata.channelName ?? "").isEmpty }) {
            if let previous {
                fallbackNames = previous.channels.map(\.label)
            } else if scanDIPS {
                fallbackNames = DIPSInspector.channelNames(for: first, count: planes.count)
            } else {
                fallbackNames = []
            }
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
        let labelMask = labelMaskByName
        let mask: TIFFPlane?
        let mask32: MaskPlane?
        let precountedMaskCells: Int?
        if let previous {
            mask = previous.maskPlane
            mask32 = previous.maskPlane32
            precountedMaskCells = previous.maskCellCount > 0 ? previous.maskCellCount : nil
        } else if scanDIPS, !labelMask, !standardRGB,
                  let match = DIPSInspector.findMaskURL(for: first, width: reference.width, height: reference.height),
                  let loadedMask = try? MaskReader.read(url: match, expectedWidth: reference.width, expectedHeight: reference.height) {
            mask = loadedMask.toUInt16TIFFPlane()
            mask32 = loadedMask
            precountedMaskCells = loadedMask.uniqueCellCount
        } else {
            mask = nil
            mask32 = nil
            precountedMaskCells = nil
        }
        let cells = labelMask
            ? DIPSInspector.countUniqueLabels(in: reference.pixels)
            : (precountedMaskCells ?? mask32?.uniqueCellCount ?? mask.map { DIPSInspector.countUniqueLabels(in: $0.pixels) } ?? 0)
        let maskURL = labelMask ? first : (previous?.maskURL ?? mask?.url ?? mask32?.url)
        let dipsOverview = previous?.dipsOverview ?? (scanDIPS ? DIPSPipeline.inspectOverview(
            for: urls, currentMaskURL: maskURL, currentMaskCellCount: cells) : nil)
        let stitchOverlay = previous?.stitchOverlay ?? (scanDIPS ? DIPSPipeline.readStitchOverlay(
            for: urls, imageWidth: reference.width, imageHeight: reference.height) : nil)
        let cellTable = previous?.cellTable ?? (scanDIPS ? DIPSStatsReader.findAndLoadCellTable(for: first, maskURL: maskURL) : nil)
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
            let raw = (!scanDIPS || stack || dimensions != nil) ? nil : matchingRaw(for: plane)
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
        let stages = previous?.dipsStages ?? (scanDIPS ? DIPSInspector.discoverStages(for: urls, width: reference.width, height: reference.height) : [])
        let spotOverviewScaleX = Double(nativeOrigW ?? reference.width) / Double(max(1, reference.width))
        let spotOverviewScaleY = Double(nativeOrigH ?? reference.height) / Double(max(1, reference.height))
        let spotiflowRuns = previous?.spotiflowRuns ?? (scanDIPS ? SpotiflowReader.discoverRuns(
            for: urls,
            channels: channels,
            maskPlane: mask,
            maskPlane32: mask32,
            width: reference.width,
            height: reference.height,
            overviewScaleX: spotOverviewScaleX,
            overviewScaleY: spotOverviewScaleY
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
        let exactScaleX: Double = {
            if let origW = nativeOrigW, origW > 0, reference.width > 0 {
                return Double(origW) / Double(reference.width)
            }
            return Double(max(1, overviewFactor))
        }()
        let exactScaleY: Double = {
            if let origH = nativeOrigH, origH > 0, reference.height > 0 {
                return Double(origH) / Double(reference.height)
            }
            return exactScaleX
        }()
        let scaledSidecarX = sidecar?.resolutionXUm.map { $0 * exactScaleX }
        let scaledSidecarY = (sidecar?.resolutionYUm ?? sidecar?.resolutionXUm).map { $0 * exactScaleY }
        return ChannelBundle(
            title: urls.count == 1 ? first.lastPathComponent : directory.lastPathComponent,
            sourceDirectory: directory, width: reference.width, height: reference.height, channels: channels,
            isStandardRGB: standardRGB, physicalSizeXUm: reference.metadata.physicalSizeXUm ?? scaledSidecarX ?? previous?.physicalSizeXUm,
            physicalSizeYUm: reference.metadata.physicalSizeYUm ?? scaledSidecarY ?? previous?.physicalSizeYUm,
            fileFormat: reference.metadata.fileFormat,
            isLabelMask: labelMask, maskURL: maskURL, maskPlane: mask, maskPlane32: mask32, maskCellCount: cells,
            stackDimensions: dimensions, sourceURLs: urls, dipsStages: stages, dipsInfo: sidecar,
            dipsOverview: dipsOverview, stitchOverlay: stitchOverlay, cellTable: cellTable,
            spotiflow: spotiflowRuns.first?.dataset,
            spotiflowRuns: spotiflowRuns,
            overviewDownsampleFactor: overviewFactor,
            originalWidth: nativeOrigW,
            originalHeight: nativeOrigH
        )
    }

    private static func isLabelMaskPath(_ url: URL) -> Bool {
        if DIPSInspector.isLabelMaskFilename(url.path) { return true }
        let name = url.lastPathComponent
        guard !name.hasPrefix(".") else { return false }
        let stem = DIPSInspector.tiffStem(of: url).lowercased()
        return ["_cp_masks", "_mask", "_masks", "_seg", "_label", "_labels"].contains(where: { stem.hasSuffix($0) })
    }

    /// Probes the first strip and evenly sampled rows of a single-channel unsigned integer plane
    /// before downsampling to detect discrete piecewise-constant label masks even without a `_mask` suffix.
    private static func looksLikeIntegerLabelMask(_ plane: TIFFPlane) -> Bool {
        guard !plane.metadata.isFloat32Source,
              !plane.metadata.isSignedInt16Source,
              plane.metadata.photometricInterpretation != 0,
              plane.width >= 4, plane.height >= 4,
              plane.pixels.count == plane.width * plane.height else {
            return false
        }
        let w = plane.width
        let h = plane.height
        var sampleRows: [Int] = []
        let firstStripRows = min(8, h)
        for r in 0..<firstStripRows { sampleRows.append(r) }
        if h > firstStripRows {
            let step = max(1, (h - firstStripRows) / 32)
            var r = firstStripRows
            while r < h && sampleRows.count < 40 {
                sampleRows.append(r)
                r += step
            }
        }
        var totalSamples = 0
        var zeroCount = 0
        var nonZeroPairs = 0
        var equalNonZeroPairs = 0
        let colStep = max(1, w / min(w, 4096))

        plane.pixels.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            for y in sampleRows {
                let rowStart = y * w
                var x = 0
                while x + 1 < w {
                    let a = base[rowStart + x]
                    let b = base[rowStart + x + 1]
                    totalSamples += 1
                    if a == 0 {
                        zeroCount += 1
                    } else if b != 0 {
                        nonZeroPairs += 1
                        if a == b { equalNonZeroPairs += 1 }
                    }
                    x += colStep
                }
            }
        }
        guard totalSamples > 0, nonZeroPairs >= 32 else { return false }
        let zeroFrac = Double(zeroCount) / Double(totalSamples)
        let plateauFrac = Double(equalNonZeroPairs) / Double(nonZeroPairs)
        return zeroFrac >= 0.05 && plateauFrac >= 0.75
    }
}
