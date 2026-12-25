import Foundation
import ImageIO

/// Universal segmentation label mask reader supporting:
/// - Raw packed little-endian `uint32` arrays (`.u32bin`, `width * height * 4` bytes, >65,535 cells)
/// - 16-bit / 8-bit grayscale PNG (`*_cp_masks.png`, lossless exact integer labels)
/// - 8-bit / 16-bit / 32-bit unsigned integer TIFF / OME-TIFF label masks
public enum MaskReader {
    public static func countUniqueLabels(in labels: [UInt32]) -> (count: Int, maxID: UInt32) {
        var maxID: UInt32 = 0
        for value in labels where value > maxID { maxID = value }
        guard maxID > 0 else { return (0, 0) }
        if maxID <= 1_048_576 {
            var seen = [Bool](repeating: false, count: Int(maxID) + 1)
            seen[0] = true
            var count = 0
            for value in labels {
                let idx = Int(value)
                if !seen[idx] {
                    seen[idx] = true
                    count += 1
                }
            }
            return (count, maxID)
        }
        var seen = Set<UInt32>()
        seen.reserveCapacity(min(labels.count, 131_072))
        for value in labels where value > 0 {
            seen.insert(value)
        }
        return (seen.count, maxID)
    }

    public static func read(
        url: URL,
        expectedWidth: Int? = nil,
        expectedHeight: Int? = nil
    ) throws -> MaskPlane {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "u32bin":
            guard let w = expectedWidth, let h = expectedHeight, w > 0, h > 0 else {
                throw FieldglassError.fileUnreadable(url, "Raw .u32bin mask requires explicit width and height.")
            }
            return try readRawUInt32Bin(url: url, width: w, height: h)
        case "png":
            let plane = try readPNGMask(url: url)
            if let w = expectedWidth, let h = expectedHeight, (plane.width != w || plane.height != h) {
                throw FieldglassError.dimensionMismatch(
                    expectedWidth: w, expectedHeight: h,
                    actualWidth: plane.width, actualHeight: plane.height,
                    fileName: url.lastPathComponent
                )
            }
            return plane
        case "tif", "tiff":
            let plane = try TIFFReader.readMaskUInt32(url: url)
            if let w = expectedWidth, let h = expectedHeight, (plane.width != w || plane.height != h) {
                throw FieldglassError.dimensionMismatch(
                    expectedWidth: w, expectedHeight: h,
                    actualWidth: plane.width, actualHeight: plane.height,
                    fileName: url.lastPathComponent
                )
            }
            return plane
        default:
            throw FieldglassError.unsupportedTIFFFormat(url, "Unsupported label mask format '.\(ext)'.")
        }
    }

    /// Reads raw packed little-endian `uint32` array (`width * height * 4` bytes, row-major, 0 = background).
    public static func readRawUInt32Bin(url: URL, width: Int, height: Int) throws -> MaskPlane {
        guard width > 0, height > 0, width <= Int.max / 4 / height else {
            throw FieldglassError.fileUnreadable(url, "Invalid mask dimensions \(width)×\(height).")
        }
        let expectedBytes = width * height * 4
        let data: Data
        do {
            data = try Data(contentsOf: url, options: .mappedIfSafe)
        } catch {
            throw FieldglassError.fileUnreadable(url, error.localizedDescription)
        }
        guard data.count == expectedBytes else {
            throw FieldglassError.truncatedTIFFData(
                url,
                "Expected \(expectedBytes) bytes (\(width)×\(height)×4) in .u32bin mask, found \(data.count)."
            )
        }
        let count = width * height
        let labels = [UInt32](unsafeUninitializedCapacity: count) { out, initialized in
            data.withUnsafeBytes { raw in
                let base = raw.baseAddress!
                if UInt32(littleEndian: 1) == 1 {
                    memcpy(out.baseAddress!, base, expectedBytes)
                } else {
                    for i in 0..<count {
                        let word = base.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self)
                        out[i] = UInt32(littleEndian: word)
                    }
                }
            }
            initialized = count
        }
        return MaskPlane(url: url, width: width, height: height, labels: labels, sourceFormat: "u32bin")
    }

    /// Losslessly decodes an 8-bit or 16-bit grayscale PNG label mask (e.g. Cellpose `*_cp_masks.png`)
    /// directly from decoded pixel bytes without color-space gamma conversion.
    public static func readPNGMask(url: URL) throws -> MaskPlane {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
              ) else {
            throw FieldglassError.fileUnreadable(url, "ImageIO could not decode PNG mask.")
        }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0, width <= Int.max / 4 / height else {
            throw FieldglassError.fileUnreadable(url, "Invalid PNG mask dimensions.")
        }
        let bpc = image.bitsPerComponent
        let bpp = image.bitsPerPixel
        let bpr = image.bytesPerRow
        if let provider = image.dataProvider, let cfData = provider.data {
            let raw = cfData as Data
            if raw.count >= height * bpr {
                if bpc == 16 && (bpp == 16 || bpp == 32) {
                    let pixelStride = bpp / 8
                    let isBig = image.bitmapInfo.contains(.byteOrder16Big)
                    let isLittle = image.bitmapInfo.contains(.byteOrder16Little)
                    let needSwap: Bool
                    if isBig {
                        needSwap = (UInt16(bigEndian: 1) != 1)
                    } else if isLittle {
                        needSwap = (UInt16(littleEndian: 1) != 1)
                    } else {
                        // PNG 16-bit samples are big-endian when ImageIO leaves byteOrderDefault.
                        needSwap = (UInt16(bigEndian: 1) != 1)
                    }
                    let labels = raw.withUnsafeBytes { buf in
                        let base = buf.baseAddress!
                        return [UInt32](unsafeUninitializedCapacity: width * height) { out, initialized in
                            for y in 0..<height {
                                let rowPtr = base + y * bpr
                                for x in 0..<width {
                                    let v = rowPtr.loadUnaligned(fromByteOffset: x * pixelStride, as: UInt16.self)
                                    let native = needSwap ? v.byteSwapped : v
                                    out[y * width + x] = UInt32(native)
                                }
                            }
                            initialized = width * height
                        }
                    }
                    return MaskPlane(url: url, width: width, height: height, labels: labels, sourceFormat: "png16")
                } else if bpc == 8 && (bpp == 8 || bpp == 16 || bpp == 24 || bpp == 32) {
                    let pixelStride = bpp / 8
                    let labels = raw.withUnsafeBytes { buf in
                        let base = buf.baseAddress!
                        return [UInt32](unsafeUninitializedCapacity: width * height) { out, initialized in
                            for y in 0..<height {
                                let rowPtr = base + y * bpr
                                for x in 0..<width {
                                    out[y * width + x] = UInt32(rowPtr.load(fromByteOffset: x * pixelStride, as: UInt8.self))
                                }
                            }
                            initialized = width * height
                        }
                    }
                    return MaskPlane(url: url, width: width, height: height, labels: labels, sourceFormat: "png8")
                }
            }
        }
        throw FieldglassError.unsupportedTIFFFormat(
            url,
            "Unsupported PNG mask pixel layout (\(bpc) bpc, \(bpp) bpp)."
        )
    }
}

/// Read-only discovery for DIPS correction-first layouts. Missing sidecars never prevent viewing a TIFF.
public enum DIPSInspector {
    private static func isProjection(_ name: String) -> Bool { name.hasPrefix("_TIF_") }
    private static let stages = ["_uncorrected", "_raw", "_corrected", "_registered", "_illumination", "_denoised"]

    public static func tiffStem(of url: URL) -> String {
        let name = url.lastPathComponent
        for suffix in [".ome.tiff", ".ome.tif", ".tiff", ".tif", ".png", ".u32bin"] where name.lowercased().hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return url.deletingPathExtension().lastPathComponent
    }

    public static func isLabelMaskFilename(_ fileName: String) -> Bool {
        let url = URL(fileURLWithPath: fileName)
        let ext = url.pathExtension.lowercased()
        guard !url.lastPathComponent.hasPrefix(".") else { return false }
        if ext == "u32bin" { return true }
        let stem = tiffStem(of: url).lowercased()
        let isMaskStem = ["_cp_masks", "_mask", "_masks", "_seg"].contains(where: stem.hasSuffix)
        if ext == "png" { return isMaskStem }
        guard ["tif", "tiff"].contains(ext) else { return false }
        return isMaskStem || url.pathComponents.contains("_masks")
    }

    public static func countUniqueLabels(in pixels: [UInt16]) -> Int {
        var seen = [Bool](repeating: false, count: 65536)
        seen[0] = true
        var count = 0
        for value in pixels where !seen[Int(value)] {
            seen[Int(value)] = true
            count += 1
        }
        return count
    }

    public static func countUniqueLabels(in pixels: [UInt32]) -> Int {
        MaskReader.countUniqueLabels(in: pixels).count
    }

    private static func contents(_ folder: URL) -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey],
                                                                 options: .skipsHiddenFiles)) ?? []
        return urls.filter { !$0.lastPathComponent.hasPrefix(".") }.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    private static func images(_ folder: URL) -> [URL] {
        contents(folder).filter {
            ["tif", "tiff"].contains($0.pathExtension.lowercased()) && !isLabelMaskFilename($0.path)
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false
        }
    }

    private static func matches(_ url: URL, _ width: Int, _ height: Int) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "u32bin" {
            guard width > 0, height > 0, let size = VolumeProbe.fileSize(url) else { return false }
            return size == Int64(width) * Int64(height) * 4
        }
        if ext == "png" {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let pw = props[kCGImagePropertyPixelWidth] as? Int,
                  let ph = props[kCGImagePropertyPixelHeight] as? Int else { return false }
            return pw == width && ph == height
        }
        guard let dims = try? TIFFReader.readFirstPageDimensions(url: url) else { return false }
        return dims.width == width && dims.height == height
    }

    public static func findMaskURL(for imageURL: URL, width: Int, height: Int) -> URL? {
        guard !isLabelMaskFilename(imageURL.path) else { return nil }
        let dir = imageURL.deletingLastPathComponent()
        let masks = dir.appendingPathComponent("_masks", isDirectory: true)
        let stem = tiffStem(of: imageURL).lowercased()
        let candidates = contents(masks).filter { isLabelMaskFilename($0.path) }
        // Per-tile Cellpose output can live at stage/_masks beside stage/_405.
        var locations = [candidates, contents(dir).filter { isLabelMaskFilename($0.path) }]
        if ChannelLoader.folderWavelength(dir) != nil {
            locations.append(contents(dir.deletingLastPathComponent().appendingPathComponent("_masks"))
                .filter { isLabelMaskFilename($0.path) })
        }
        for files in locations {
            for url in files where ["_cp_masks", "_mask", "_masks", "_seg"].contains(where: { stem + $0 == tiffStem(of: url).lowercased() }) {
                if matches(url, width, height) { return url }
            }
        }
        if let root = projection(for: imageURL) {
            let key = fovKey(imageURL)
            let rootMasks = contents(root.appendingPathComponent("_masks"))
            if let mask = rootMasks.first(where: { isLabelMaskFilename($0.path) && fovKey($0) == key && matches($0, width, height) }) {
                return mask
            }
        }
        if dir.pathComponents.contains("_stitched") {
            return candidates.first { isLabelMaskFilename($0.lastPathComponent) && matches($0, width, height) }
        }
        return nil
    }

    private static func projection(for file: URL) -> URL? {
        var folder = file.deletingLastPathComponent()
        while !folder.lastPathComponent.isEmpty && folder.path != "/" {
            if isProjection(folder.lastPathComponent) { return folder }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    private static func normalized(_ file: URL) -> String {
        let tokens = tiffStem(of: file).lowercased().split(separator: "_")
        return tokens.filter { !["corr", "reg", "illum"].contains($0) && !stages.contains("_" + $0) }.joined(separator: "_")
    }

    private static func fovKey(_ file: URL) -> String {
        var key = normalized(file)
        for suffix in ["_cp_masks", "_mask", "_masks", "_seg"] where key.hasSuffix(suffix) { key.removeLast(suffix.count) }
        return key.replacing(/^(?:[0-9]{3}(?:nm)?|dapi)_/, with: "")
    }

    public static func discoverStages(for urls: [URL], width: Int, height: Int) -> [DIPSStageEntry] {
        guard let first = urls.first, let root = projection(for: first) else { return [] }
        let depth = root.pathComponents.count
        let parts = first.pathComponents.dropFirst(depth).dropLast()
        let current = parts.first(where: stages.contains) ?? (parts.first == "_multichannel" ?
            (tiffStem(of: first).lowercased().contains("_corrected_") ? "_corrected" : "_uncorrected") : nil)
        guard let current else { return [] }
        return stages.compactMap { token in
            var found = [URL]()
            for url in urls {
                let relative = url.pathComponents.dropFirst(depth).dropLast()
                guard let component = relative.first(where: { $0 == "_multichannel" ||
                    ChannelLoader.folderWavelength(URL(fileURLWithPath: $0)) != nil }) else { return nil }
                let key = normalized(url)
                var folders = [root.appendingPathComponent(token).appendingPathComponent(component),
                               root.appendingPathComponent(component).appendingPathComponent(token)]
                if relative.first == component { folders.reverse() }
                var match: URL?
                for folder in folders {
                    match = images(folder).first { normalized($0) == key && matches($0, width, height) }
                    if match != nil { break }
                }
                if match == nil, component == "_multichannel" {
                    match = images(root.appendingPathComponent(component)).first {
                        let name = tiffStem(of: $0).lowercased()
                        let stage = stages.first { name.contains($0 + "_") } ?? "_uncorrected"
                        return stage == token && normalized($0) == key && matches($0, width, height)
                    }
                }
                guard let match else { return nil }
                found.append(match)
            }
            return DIPSStageEntry(token: token, displayName: String(token.dropFirst()).capitalized,
                                  urls: found, isCurrent: current == token)
        }
    }

    public static func resolveDIPSFolder(_ folderURL: URL) -> [URL]? {
        let name = folderURL.lastPathComponent
        if isProjection(name) || name == "_stitched" {
            let stitched = name == "_stitched" ? folderURL : folderURL.appendingPathComponent("_stitched")
            for dir in [stitched] + contents(stitched).filter({ $0.hasDirectoryPath }) {
                if let file = images(dir).first(where: { tiffStem(of: $0).lowercased().contains("multichannel") }) {
                    return [file]
                }
            }
            let multi = images(folderURL.appendingPathComponent("_multichannel"))
            if let first = multi.first(where: { $0.lastPathComponent.lowercased().contains("_corrected_") }) ?? multi.first {
                return [first]
            }
            let wavelengths = contents(folderURL).filter { ChannelLoader.folderWavelength($0) != nil }
            for token in stages.reversed() {
                if let result = resolveDIPSFolder(folderURL.appendingPathComponent(token)) { return result }
                for dir in wavelengths {
                    if let first = images(dir.appendingPathComponent(token)).first {
                        return ChannelLoader.findSiblingChannelURLs(for: first)
                    }
                }
            }
        } else if stages.contains(name) || name == "_multichannel" {
            let multi = name == "_multichannel" ? folderURL : folderURL.appendingPathComponent("_multichannel")
            if let file = images(multi).first { return [file] }
            for dir in contents(folderURL) where ChannelLoader.folderWavelength(dir) != nil {
                if let first = images(dir).first { return ChannelLoader.findSiblingChannelURLs(for: first) }
            }
        } else {
            for dir in contents(folderURL) where isProjection(dir.lastPathComponent) && dir.hasDirectoryPath {
                if let files = resolveDIPSFolder(dir) { return files }
            }
        }
        return nil
    }

    private typealias JSON = [String: Any]
    private static func json(_ url: URL?) -> JSON {
        guard let url, let data = try? Data(contentsOf: url), let result = try? JSONSerialization.jsonObject(with: data) as? JSON else { return [:] }
        return result
    }

    // A duplicated projection folder may share the original run's _metadata.
    // Only borrow a sidecar from another run if the full acquisition stem agrees.
    private static func acquisition(_ file: URL) -> JSON {
        let local = projection(for: file)
        let dir = file.deletingLastPathComponent()
        let root = local ?? (dir.lastPathComponent == "_masks" ? dir.deletingLastPathComponent() : dir)
        let stem = normalized(file)
        var roots = [root]
        if local != nil || file.pathExtension.lowercased() == "ims" {
            let parent = local?.deletingLastPathComponent() ?? dir
            roots += contents(parent).filter { isProjection($0.lastPathComponent) && $0 != root && $0.hasDirectoryPath }
        }
        for folder in roots {
            let files = contents(folder.appendingPathComponent("_metadata")).filter { $0.lastPathComponent.hasSuffix("_metadata.json") }
            if let match = files.first(where: {
                let key = String($0.lastPathComponent.dropLast("_metadata.json".count)).lowercased()
                return stem == key || stem.hasSuffix("_" + key)
            }) { return json(match) }
            if folder == root, local != nil, let token = stem.firstMatch(of: /_f[0-9]+(?=_|$)/)?.0 {
                let matches = files.filter { $0.lastPathComponent.lowercased().hasSuffix(token + "_metadata.json") }
                if matches.count == 1 { return json(matches[0]) }
            }
        }
        return [:]
    }

    static func channelNames(for file: URL, count: Int) -> [String] {
        let metadata = acquisition(file)
        func label(_ item: Any) -> String? {
            if let pair = item as? [Any], pair.count == 2 { return label(pair[1]) }
            if let dict = item as? JSON {
                for key in ["wavelength", "display_name", "name"] {
                    if let value = dict[key], let result = label(value) { return result }
                }
                return nil
            }
            let text = String(describing: item)
            return ChannelLoader.parseWavelengthNm(from: text).map { "\($0) nm" } ?? (text.isEmpty ? nil : text)
        }
        for key in ["channel_display_names", "channel_order", "channels"] {
            let items: [Any]
            if let array = metadata[key] as? [Any] { items = array }
            else if let dict = metadata[key] as? JSON {
                // A JSON object has no inherent channel order. Use explicit channel
                // IDs where available, otherwise the DIPS descending laser order.
                let ids = (0..<count).map { "ch_\($0)" }
                if ids.allSatisfy({ dict[$0] != nil }) { items = ids.compactMap { dict[$0] } }
                else { items = dict.keys.sorted(by: >).compactMap { dict[$0] } }
            } else { continue }
            let labels = items.compactMap(label)
            if labels.count == count { return labels }
        }
        return []
    }

    private static func qc(for urls: [URL], root: URL) -> (severity: String?, detail: String?) {
        for url in urls {
            let folder = url.deletingLastPathComponent()
            let denoised = root.appendingPathComponent("_denoised")
            let channel = denoised.appendingPathComponent(folder.lastPathComponent)
            let key = normalized(url)
            for dir in [channel.appendingPathComponent("_qc"), channel, denoised, root] {
                guard let text = try? String(contentsOf: dir.appendingPathComponent("denoise_qc.csv"), encoding: .utf8) else { continue }
                let lines = text.split(whereSeparator: \.isNewline)
                guard let header = lines.first else { continue }
                let columns = header.split(separator: ",").map { $0.lowercased() }
                for line in lines.dropFirst() {
                    let values = line.split(separator: ",", omittingEmptySubsequences: false)
                    func field(_ names: String...) -> String? {
                        guard let i = columns.firstIndex(where: { names.contains($0) }), i < values.count else { return nil }
                        return values[i].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
                    }
                    if let file = field("file", "filename", "input_file"), !file.isEmpty {
                        guard normalized(URL(fileURLWithPath: file)) == key else { continue }
                    } else {
                        guard let name = field("channel", "wavelength"),
                              let nm = ChannelLoader.parseWavelengthNm(from: name),
                              nm == ChannelLoader.folderWavelength(folder) else { continue }
                    }
                    let detail = field("detail", "flags", "flag", "verdict")
                    if let severity = field("severity") { return (severity, detail) }
                    // DIPS denoise.qc.VERDICT_IS_CONCERNING flags these outcomes for review.
                    switch detail {
                    case "background_noise_increased", "signal_amplified", "signal_suppressed", "minimal_effect": return ("warning", detail)
                    case "denoising_as_expected": return ("pass", detail)
                    default: return (nil, detail)
                    }
                }
            }
        }
        return (nil, nil)
    }

    public static func readMetadataSummary(for urls: [URL]) -> DIPSMetadataSummary? {
        guard let file = urls.first else { return nil }
        var dir = file.deletingLastPathComponent()
        if dir.lastPathComponent == "_masks" { dir.deleteLastPathComponent() }
        let projection = projection(for: file)
        let root = projection ?? dir
        let config = json(root.appendingPathComponent("_run_info.json"))["configuration"] as? JSON ?? [:]
        let stem = normalized(file)
        let metadata = acquisition(file)
        let stitchFiles = contents(dir).filter { $0.lastPathComponent.lowercased().hasSuffix("stitching_metadata.json") }
        let stitch = json(stitchFiles.first { file in
            let lower = file.lastPathComponent.lowercased()
            if lower == "stitching_metadata.json" { return false }
            let suffix = lower.hasSuffix("_stitching_metadata.json") ? "_stitching_metadata.json" : "stitching_metadata.json"
            let prefix = String(lower.dropLast(suffix.count))
            return !prefix.isEmpty && stem.hasPrefix(prefix)
        } ?? stitchFiles.first { $0.lastPathComponent.lowercased() == "stitching_metadata.json" }
          ?? (stitchFiles.count == 1 ? stitchFiles[0] : nil))
        guard projection != nil || !metadata.isEmpty || !stitch.isEmpty || !config.isEmpty else { return nil }
        let registration = stitch["registration"] as? JSON ?? [:]
        let sizes = registration["resolution_um"] as? [Double] ?? []
        func resolution(_ axis: String, _ i: Int) -> Double? {
            // Registration resolution_um uses XYZ. Acquisition resolution uses ZYX.
            let zyx = metadata["resolution"] as? [Double] ?? []
            let named = metadata["resolution" + axis] as? Double
            let values = [named, zyx.count == 3 ? zyx[2 - i] : nil, sizes.indices.contains(i) ? sizes[i] : nil]
            return values.compactMap { $0 }.first { $0.isFinite && $0 > 0 }
        }
        var grid: String?, quality: String?, binning: String?
        if let dims = (stitch["tiles"] as? JSON)?["grid_dimensions"] as? [Int], dims.count >= 2,
           dims[0] > 0, dims[1] > 0, dims[0] <= Int.max / dims[1] {
            grid = "\(dims[0])×\(dims[1]) (\(dims[0] * dims[1]) tiles)"
        }
        if let summary = registration["quality_summary"] as? [String: Int] {
            let total = summary.values.reduce(0, +)
            if total > 0 { quality = "\(summary["excellent", default: 0])/\(total) excellent" }
        }
        if let x = metadata["BinningX"], let y = metadata["BinningY"] { binning = "\(x)×\(y)" }
        let objective = metadata["objective"].map { String(describing: $0) }
        let stage = file.pathComponents.last { stages.contains($0) || $0 == "_stitched" }
        let report = qc(for: urls, root: root)
        return DIPSMetadataSummary(
            projectionMethod: config["projection_method"] as? String,
            stageName: stage.map { String($0.dropFirst()).capitalized },
            objective: objective.flatMap { Double($0) != nil ? $0 + "×" : $0 },
            camera: (metadata["cameras"] as? [String])?.first, binning: binning,
            resolutionXUm: resolution("X", 0), resolutionYUm: resolution("Y", 1), resolutionZUm: resolution("Z", 2),
            stitchGrid: grid, stitchStrategy: registration["strategy"] as? String, stitchQuality: quality,
            denoiseQCSeverity: report.severity, denoiseQCDetail: report.detail, tiffFormat: config["tiff_format"] as? String
        )
    }
}
