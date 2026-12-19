import Foundation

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

    private static func tiffs(in folder: URL) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles
            ).filter {
                ["tif", "tiff", "ims"].contains($0.pathExtension.lowercased())
                    && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }.map {
                // Preserve the caller’s path when FileManager resolves an alias such as /var to /private/var.
                folder.appendingPathComponent($0.lastPathComponent, isDirectory: false)
            }
        } catch {
            throw FieldglassError.fileUnreadable(folder, error.localizedDescription)
        }
    }

    public static func listTIFFsInDirectory(of fileURL: URL) -> [URL] {
        let files = (try? tiffs(in: fileURL.deletingLastPathComponent())) ?? []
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
        let listed = try tiffs(in: url)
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

    public static func load(urls: [URL], zIndex: Int? = nil, tIndex: Int = 0, mip: Bool = false) throws -> ChannelBundle {
        let expanded = try urls.flatMap { url -> [URL] in
            guard !url.lastPathComponent.hasPrefix("._") else { return [] }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               let selection = DIPSInspector.resolveDIPSFolder(url) { return selection }
            let files = try expand(url)
            guard urls.count == 1, files.count > 1 else { return files }
            let wavelengths = Set(files.compactMap(wavelengthForFile))
            if wavelengths.count == files.count && Set(files.map(fieldOfView)).count == 1 { return files }
            return Array(files.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }.prefix(1))
        }
        return try build(urls: sortedChannels(expanded).map(\.url), zIndex: zIndex, tIndex: tIndex, mip: mip, previous: nil)
    }

    public static func loadSlice(of bundle: ChannelBundle, zIndex: Int, tIndex: Int, mip: Bool = false) throws -> ChannelBundle {
        guard bundle.stackDimensions != nil else { return bundle }
        return try build(urls: bundle.sourceURLs, zIndex: zIndex, tIndex: tIndex, mip: mip, previous: bundle)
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

        func read(_ channels: Range<Int>, dims: StackDimensions) throws -> [TIFFPlane] {
            switch self {
            case .ims(let index):
                try channels.map {
                    try IMSReader.readPlane(index: index, channel: $0, zIndex: dims.currentZ,
                                            tIndex: dims.currentT, mip: dims.isMIP)
                }
            case .tiff(let index):
                try TIFFReader.withReader(index: index, dims: dims) { read in try channels.map(read) }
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

    private static func selectedPlanes(_ indices: [Source], _ dims: StackDimensions) throws -> [TIFFPlane] {
        try parallel(count: dims.sizeC) { channels in
            if indices.count == 1 { return try indices[0].read(channels, dims: dims) }
            return try channels.flatMap { try indices[$0].read(0..<1, dims: dims) }
        }
    }

    private static func build(urls: [URL], zIndex: Int?, tIndex: Int, mip: Bool, previous: ChannelBundle?) throws -> ChannelBundle {
        guard let first = urls.first else { throw FieldglassError.emptyInput }
        let directory = first.deletingLastPathComponent()
        let files = sortedChannels(urls)
        var standardRGB = false
        var dimensions: StackDimensions?
        var sidecar = previous?.dipsInfo
        let planes: [TIFFPlane]
        do {
            let indices = try urls.map(Source.init)
            let index = indices[0].shape
            if case .ims(let ims) = indices[0] { sidecar = ims.summary }
            else if previous == nil { sidecar = DIPSInspector.readMetadataSummary(for: urls) }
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
            let selection = try selectedPlanes(indices, dims)
            // A thumbnail or pyramid IFD is not a second channel.
            if urls.count == 1 && selection.contains(where: { $0.width != index.width || $0.height != index.height }) {
                planes = [selection[0]]
            } else {
                planes = selection
            }
        } catch FieldglassError.unsupportedTIFFFormat where urls.count == 1 {
            planes = try TIFFReader.readStandardRGB(url: first)
            standardRGB = true
        }
        let reference = planes[0]
        let stack = files.count == 1 && planes.count > 1
        let allStats = try parallel(count: planes.count) { batch in
            batch.map { HistogramMath.computeStats(pixels: planes[$0].pixels) }
        }
        let fallbackNames: [String]
        if stack && !standardRGB && reference.metadata.fileFormat != "IMS" &&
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
        if let previous {
            mask = previous.maskPlane
        } else if !labelMask, !standardRGB,
                  let match = DIPSInspector.findMaskURL(for: first, width: reference.width, height: reference.height) {
            mask = try? TIFFReader.read(url: match)
        } else {
            mask = nil
        }
        let cells = labelMask ? DIPSInspector.countUniqueLabels(in: reference.pixels)
            : previous?.maskCellCount ?? mask.map { DIPSInspector.countUniqueLabels(in: $0.pixels) } ?? 0
        let maskURL = labelMask ? first : mask?.url
        let dipsOverview = previous?.dipsOverview ?? DIPSPipeline.inspectOverview(
            for: urls, currentMaskURL: maskURL, currentMaskCellCount: cells)
        let stitchOverlay = previous?.stitchOverlay ?? DIPSPipeline.readStitchOverlay(
            for: urls, imageWidth: reference.width, imageHeight: reference.height)
        let cellTable = previous?.cellTable ?? DIPSStatsReader.findAndLoadCellTable(for: first, maskURL: maskURL)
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
            let raw = stack || dimensions != nil ? nil : matchingRaw(for: plane)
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
        let stages = previous?.dipsStages ?? DIPSInspector.discoverStages(for: urls, width: reference.width, height: reference.height)
        let spotiflow = previous?.spotiflow ?? SpotiflowReader.discover(
            for: urls, channels: channels, maskPlane: mask, width: reference.width, height: reference.height
        )
        return ChannelBundle(
            title: urls.count == 1 ? first.lastPathComponent : directory.lastPathComponent,
            sourceDirectory: directory, width: reference.width, height: reference.height, channels: channels,
            isStandardRGB: standardRGB, physicalSizeXUm: reference.metadata.physicalSizeXUm ?? sidecar?.resolutionXUm,
            physicalSizeYUm: reference.metadata.physicalSizeYUm ?? sidecar?.resolutionYUm ?? sidecar?.resolutionXUm,
            fileFormat: reference.metadata.fileFormat,
            isLabelMask: labelMask, maskURL: maskURL, maskPlane: mask, maskCellCount: cells,
            stackDimensions: dimensions, sourceURLs: urls, dipsStages: stages, dipsInfo: sidecar,
            dipsOverview: dipsOverview, stitchOverlay: stitchOverlay, cellTable: cellTable,
            spotiflow: spotiflow
        )
    }
}
