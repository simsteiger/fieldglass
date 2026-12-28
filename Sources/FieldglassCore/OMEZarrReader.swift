import Foundation

// MARK: - Native Pure-Swift OME-Zarr / NGFF v0.4 Multiscale Reader

public enum OMEZarrReader {

    public static func isOMEZarrDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return false }
        if url.pathExtension.lowercased() == "zarr" { return true }
        return fm.fileExists(atPath: url.appendingPathComponent(".zattrs").path)
            && fm.fileExists(atPath: url.appendingPathComponent(".zgroup").path)
    }

    private struct ZArrayMeta: Decodable {
        let shape: [Int]
        let chunks: [Int]
        let dtype: String
        let dimension_separator: String?
        let compressor: Compressor?
        let order: String?
        let filters: [FilterConfig]?
        let fill_value: FillValue?

        struct Compressor: Decodable {
            let id: String?
        }

        struct FilterConfig: Decodable {
            let id: String?
        }

        struct FillValue: Decodable {
            let value: Double?

            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if container.decodeNil() {
                    self.value = nil
                } else if let d = try? container.decode(Double.self) {
                    self.value = d
                } else if let s = try? container.decode(String.self) {
                    switch s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    case "nan": self.value = .nan
                    case "infinity", "+infinity", "inf", "+inf": self.value = .infinity
                    case "-infinity", "-inf": self.value = -.infinity
                    default: self.value = Double(s)
                    }
                } else if let b = try? container.decode(Bool.self) {
                    self.value = b ? 1.0 : 0.0
                } else {
                    self.value = nil
                }
            }
        }
    }

    private struct MultiscaleLevel {
        let path: String
        let meta: ZArrayMeta
        let width: Int
        let height: Int
        let channels: Int
        let slicesZ: Int
        let framesT: Int
        let scaleXUm: Double?
        let scaleYUm: Double?
        let scaleZUm: Double?
        let axisNames: [String]
    }

    private struct DecodedPlane {
        let pixels: [UInt16]
        let bitsPerSample: Int
        let isFloat32Source: Bool
        let floatMin: Float?
        let floatMax: Float?
        let isSignedInt16Source: Bool
        let intensityCalibration: IntensityCalibration
    }

    private struct OmeroChannelInfo {
        let label: String
        let colorHex: String?
        let windowStart: Double?
        let windowEnd: Double?
    }

    /// Reads an OME-Zarr / NGFF v0.4 multiscale store directly into a Metal-ready `ChannelBundle`,
    /// auto-selecting the highest-resolution pyramid level fitting within `maxEdge` (default 16,384 px)
    /// and preserving physical `µm/px` calibration + OMERO channel labels/colors.
    public static func load(url: URL, zIndex: Int? = nil, tIndex: Int = 0, maxEdge: Int = 16384) throws -> ChannelBundle {
        let zattrsURL = url.appendingPathComponent(".zattrs")
        let rootAttrs: [String: Any]
        if let d = try? Data(contentsOf: zattrsURL),
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            rootAttrs = obj
        } else {
            rootAttrs = [:]
        }

        // Parse OMERO channel metadata if present
        var omeroChannels: [OmeroChannelInfo] = []
        if let omero = rootAttrs["omero"] as? [String: Any],
           let chList = omero["channels"] as? [[String: Any]] {
            for ch in chList {
                let label = (ch["label"] as? String) ?? ""
                let color = ch["color"] as? String
                let win = ch["window"] as? [String: Any]
                let start = (win?["start"] as? NSNumber)?.doubleValue
                let end = (win?["end"] as? NSNumber)?.doubleValue
                omeroChannels.append(OmeroChannelInfo(label: label, colorHex: color, windowStart: start, windowEnd: end))
            }
        }

        // Discover multiscale levels (NGFF v0.4 `multiscales` or direct `.zarray` at root / "0")
        var levels: [MultiscaleLevel] = []
        if let multiscales = rootAttrs["multiscales"] as? [[String: Any]], let firstMS = multiscales.first {
            let axisDicts = (firstMS["axes"] as? [[String: Any]]) ?? []
            let axesList = axisDicts.compactMap { ($0["name"] as? String)?.lowercased() }
            var axisUnits: [String: String] = [:]
            for ax in axisDicts {
                if let name = (ax["name"] as? String)?.lowercased(),
                   let unit = ax["unit"] as? String {
                    axisUnits[name] = unit
                }
            }
            let rootTransforms = firstMS["coordinateTransformations"] as? [[String: Any]]
            let datasets = (firstMS["datasets"] as? [[String: Any]]) ?? []
            for ds in datasets {
                guard let relPath = ds["path"] as? String else { continue }
                let arrURL = url.appendingPathComponent(relPath).appendingPathComponent(".zarray")
                guard let metaData = try readSparseChunkData(at: arrURL) else { continue }
                guard let zarr = try? JSONDecoder().decode(ZArrayMeta.self, from: metaData) else { continue }
                try validateZArrayMeta(zarr, url: arrURL)
                let axes = axesList.count == zarr.shape.count ? axesList : inferAxes(rank: zarr.shape.count)
                var scaleVec: [Double]? = nil
                scaleVec = composeScaleTransforms(ds["coordinateTransformations"] as? [[String: Any]], into: scaleVec, expectedCount: axes.count)
                scaleVec = composeScaleTransforms(rootTransforms, into: scaleVec, expectedCount: axes.count)
                let lvl = makeLevel(path: relPath, meta: zarr, axes: axes, axisUnits: axisUnits, scaleVec: scaleVec)
                levels.append(lvl)
            }
        }
        // Fallback: root is itself a `.zarray` or has `0/.zarray`
        if levels.isEmpty {
            for candidate in ["", "0"] {
                let arrURL = (candidate.isEmpty ? url : url.appendingPathComponent(candidate)).appendingPathComponent(".zarray")
                guard let metaData = try readSparseChunkData(at: arrURL) else { continue }
                if let zarr = try? JSONDecoder().decode(ZArrayMeta.self, from: metaData) {
                    try validateZArrayMeta(zarr, url: arrURL)
                    let axes = inferAxes(rank: zarr.shape.count)
                    levels.append(makeLevel(path: candidate, meta: zarr, axes: axes, axisUnits: [:], scaleVec: nil))
                    break
                }
            }
        }

        // Sort pyramid levels descending by pixel area (`width * height`) using overflow-safe 128-bit products.
        levels.sort { lhs, rhs in
            let a = lhs.width.multipliedFullWidth(by: lhs.height)
            let b = rhs.width.multipliedFullWidth(by: rhs.height)
            if a.high != b.high { return a.high > b.high }
            return a.low > b.low
        }

        guard let topLevel = levels.first else {
            throw FieldglassError.fileUnreadable(url, "No valid OME-Zarr `.zarray` datasets found in \(url.lastPathComponent).")
        }
        let chosen = levels.first { max($0.width, $0.height) <= maxEdge } ?? levels.last!
        let levelDir = chosen.path.isEmpty ? url : url.appendingPathComponent(chosen.path)
        let targetZ = min(max(0, zIndex ?? (chosen.slicesZ / 2)), max(0, chosen.slicesZ - 1))
        let targetT = min(max(0, tIndex), max(0, chosen.framesT - 1))

        let arrayOrder = (chosen.meta.order ?? "C").uppercased()
        guard arrayOrder == "C" else {
            let reason = arrayOrder == "F"
                ? "OME-Zarr Fortran-order ('F') arrays are not natively supported yet (only C-order row-major arrays are supported)."
                : "OME-Zarr array order '\(arrayOrder)' is not supported (only C-order row-major arrays are supported)."
            throw FieldglassError.fileUnreadable(url, reason)
        }
        if let filters = chosen.meta.filters, !filters.isEmpty {
            let filterNames = filters.compactMap(\.id).filter { !$0.isEmpty }
            let desc = filterNames.isEmpty ? "\(filters.count) filter(s)" : filterNames.joined(separator: ", ")
            throw FieldglassError.fileUnreadable(
                url,
                "OME-Zarr array filters (\(desc)) are not natively supported yet."
            )
        }

        let compressorID = (chosen.meta.compressor?.id ?? "").lowercased()
        guard compressorID.isEmpty || compressorID == "zlib" || compressorID == "gzip" else {
            throw FieldglassError.fileUnreadable(
                url,
                "OME-Zarr compressor '\(compressorID)' is not natively supported yet (supported: uncompressed, zlib, gzip)."
            )
        }

        let sep = chosen.meta.dimension_separator ?? "."
        let numCh = min(12, max(1, chosen.channels))
        var channels: [LoadedChannel] = []
        let presets = ChannelTint.presets

        for ci in 0..<numCh {
            let decoded = try readPlane(
                levelDir: levelDir, level: chosen, c: ci, z: targetZ, t: targetT, sep: sep, compressorID: compressorID
            )
            let pixels = decoded.pixels
            let meta = TIFFMetadata(
                width: chosen.width, height: chosen.height, bitsPerSample: decoded.bitsPerSample, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0,
                imageDescription: nil, pageIndex: ci, totalPages: numCh,
                physicalSizeXUm: chosen.scaleXUm, physicalSizeYUm: chosen.scaleYUm ?? chosen.scaleXUm,
                fileFormat: "OME-Zarr",
                isFloat32Source: decoded.isFloat32Source,
                floatMin: decoded.floatMin,
                floatMax: decoded.floatMax,
                isSignedInt16Source: decoded.isSignedInt16Source,
                intensityCalibration: decoded.intensityCalibration
            )
            let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
            let stats = HistogramMath.computeStats(pixels: pixels)
            let omero = ci < omeroChannels.count ? omeroChannels[ci] : nil
            let label = (omero?.label.isEmpty == false) ? omero!.label : "Channel \(ci + 1)"
            let tint = omero?.colorHex.flatMap(parseHexTint) ?? (numCh == 1 ? .gray : presets[ci % presets.count])
            let win: (black: UInt16, white: UInt16)
            if let s = omero?.windowStart, let e = omero?.windowEnd, s.isFinite, e.isFinite, e > s {
                let cal = decoded.intensityCalibration
                if cal.isIdentity {
                    let b = min(65535.0, max(0.0, s.rounded()))
                    let w = min(65535.0, max(0.0, e.rounded()))
                    let bU16 = UInt16(clamping: Int(b))
                    let wU16 = UInt16(clamping: Int(w))
                    win = wU16 > bU16 ? (bU16, wU16) : HistogramMath.defaultWindow(for: stats)
                } else if cal.scale.isFinite, cal.scale > 0, cal.offset.isFinite {
                    let bRaw = ((s - cal.offset) / cal.scale).rounded()
                    let wRaw = ((e - cal.offset) / cal.scale).rounded()
                    if bRaw.isFinite && wRaw.isFinite {
                        let bU16 = UInt16(clamping: Int(min(65535.0, max(0.0, bRaw))))
                        let wU16 = UInt16(clamping: Int(min(65535.0, max(0.0, wRaw))))
                        win = wU16 > bU16 ? (bU16, wU16) : HistogramMath.defaultWindow(for: stats)
                    } else {
                        win = HistogramMath.defaultWindow(for: stats)
                    }
                } else {
                    win = HistogramMath.defaultWindow(for: stats)
                }
            } else {
                win = HistogramMath.defaultWindow(for: stats)
            }
            channels.append(LoadedChannel(
                index: ci, label: label, wavelengthNm: nil, plane: plane, stats: stats,
                rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: tint, lut: numCh == 1 ? .grayscale : .tint)
            ))
        }

        let rawFactor = (Double(topLevel.width) / Double(max(1, chosen.width))).rounded()
        let factor = rawFactor.isFinite ? max(1, Int(min(Double(Int.max / 2), max(1.0, rawFactor)))) : 1
        let dims: StackDimensions? = (chosen.slicesZ > 1 || chosen.framesT > 1)
            ? StackDimensions(sizeC: numCh, sizeZ: chosen.slicesZ, sizeT: chosen.framesT, currentZ: targetZ, currentT: targetT, spacingZUm: chosen.scaleZUm)
            : nil
        return ChannelBundle(
            title: url.lastPathComponent,
            sourceDirectory: url.deletingLastPathComponent(),
            width: chosen.width, height: chosen.height,
            channels: channels, isStandardRGB: false,
            physicalSizeXUm: chosen.scaleXUm, physicalSizeYUm: chosen.scaleYUm ?? chosen.scaleXUm,
            fileFormat: "OME-Zarr", isLabelMask: false,
            maskURL: nil, maskPlane: nil, maskCellCount: 0,
            stackDimensions: dims, sourceURLs: [url],
            overviewDownsampleFactor: factor,
            originalWidth: factor > 1 ? topLevel.width : nil,
            originalHeight: factor > 1 ? topLevel.height : nil
        )
    }

    private static func validateZArrayMeta(_ meta: ZArrayMeta, url: URL) throws {
        guard meta.shape.count >= 2 else {
            throw FieldglassError.fileUnreadable(url, "OME-Zarr array must have at least 2 dimensions (got \(meta.shape.count)).")
        }
        guard meta.chunks.count == meta.shape.count else {
            throw FieldglassError.fileUnreadable(url, "OME-Zarr chunks rank (\(meta.chunks.count)) does not match shape rank (\(meta.shape.count)).")
        }
        guard meta.shape.allSatisfy({ $0 > 0 }) else {
            throw FieldglassError.fileUnreadable(url, "OME-Zarr shape contains non-positive dimensions.")
        }
        guard meta.chunks.allSatisfy({ $0 > 0 }) else {
            throw FieldglassError.fileUnreadable(url, "OME-Zarr chunks contain non-positive dimensions.")
        }
    }

    private static func composeScaleTransforms(
        _ transforms: [[String: Any]]?,
        into current: [Double]?,
        expectedCount: Int
    ) -> [Double]? {
        guard let transforms else { return current }
        var result = current
        for tf in transforms where (tf["type"] as? String) == "scale" {
            guard let sc = tf["scale"] as? [NSNumber], sc.count == expectedCount else { continue }
            let vec = sc.map(\.doubleValue)
            if let existing = result, existing.count == vec.count {
                result = zip(existing, vec).map(*)
            } else {
                result = vec
            }
        }
        return result
    }

    private static func isMissingFileError(_ error: NSError) -> Bool {
        if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            return true
        }
        if error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue) {
            return true
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isMissingFileError(underlying)
        }
        return false
    }

    private static func readSparseChunkData(at chunkURL: URL) throws -> Data? {
        do {
            return try Data(contentsOf: chunkURL)
        } catch let error as NSError {
            if isMissingFileError(error) {
                return nil
            }
            throw FieldglassError.fileUnreadable(
                chunkURL,
                "Failed to read OME-Zarr file '\(chunkURL.lastPathComponent)': \(error.localizedDescription)"
            )
        }
    }

    private static func inferAxes(rank: Int) -> [String] {
        switch rank {
        case 2: return ["y", "x"]
        case 3: return ["c", "y", "x"]
        case 4: return ["c", "z", "y", "x"]
        case 5: return ["t", "c", "z", "y", "x"]
        default: return (0..<rank).map { $0 == rank - 1 ? "x" : ($0 == rank - 2 ? "y" : "a\($0)") }
        }
    }

    private static func unitScaleToMicrons(_ unit: String?) -> Double? {
        guard let unit else { return nil }
        switch unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "nanometer", "nanometers", "nanometre", "nanometres", "nm":
            return 0.001
        case "micrometer", "micrometers", "micrometre", "micrometres", "micron", "microns", "µm", "μm", "um":
            return 1.0
        case "millimeter", "millimeters", "millimetre", "millimetres", "mm":
            return 1000.0
        case "centimeter", "centimeters", "centimetre", "centimetres", "cm":
            return 10000.0
        case "meter", "meters", "metre", "metres", "m":
            return 1_000_000.0
        case "angstrom", "angstroms", "å", "\u{212b}":
            return 0.0001
        default:
            return nil
        }
    }

    private static func makeLevel(path: String, meta: ZArrayMeta, axes: [String], axisUnits: [String: String], scaleVec: [Double]?) -> MultiscaleLevel {
        let yAxis = axes.firstIndex(of: "y") ?? max(0, axes.count - 2)
        let xAxis = axes.firstIndex(of: "x") ?? max(0, axes.count - 1)
        func dim(_ name: String, fallbackAxis: Int? = nil) -> Int {
            if let i = axes.firstIndex(of: name), i < meta.shape.count {
                return max(1, meta.shape[i])
            }
            if let fallbackAxis, fallbackAxis < meta.shape.count {
                return max(1, meta.shape[fallbackAxis])
            }
            return 1
        }
        func scale(_ name: String) -> Double? {
            guard let scaleVec, let i = axes.firstIndex(of: name), i < scaleVec.count else { return nil }
            let v = scaleVec[i]
            guard v.isFinite && v > 0 else { return nil }
            guard let unitFactor = unitScaleToMicrons(axisUnits[name]) else { return nil }
            return v * unitFactor
        }
        return MultiscaleLevel(
            path: path, meta: meta,
            width: dim("x", fallbackAxis: xAxis), height: dim("y", fallbackAxis: yAxis),
            channels: dim("c"), slicesZ: dim("z"), framesT: dim("t"),
            scaleXUm: scale("x"), scaleYUm: scale("y"), scaleZUm: scale("z"),
            axisNames: axes
        )
    }

    private static func readPlane(
        levelDir: URL, level: MultiscaleLevel,
        c: Int, z: Int, t: Int, sep: String, compressorID: String
    ) throws -> DecodedPlane {
        try validateZArrayMeta(level.meta, url: levelDir)
        let axes = level.axisNames
        let chunks = level.meta.chunks
        guard axes.count == chunks.count, chunks.count >= 2 else {
            throw FieldglassError.fileUnreadable(levelDir, "OME-Zarr axis count does not match chunk rank.")
        }
        let yAxis = axes.firstIndex(of: "y") ?? (axes.count - 2)
        let xAxis = axes.firstIndex(of: "x") ?? (axes.count - 1)
        guard yAxis != xAxis, chunks.indices.contains(yAxis), chunks.indices.contains(xAxis) else {
            throw FieldglassError.fileUnreadable(levelDir, "OME-Zarr missing distinct Y and X axes.")
        }
        let chunkH = chunks[yAxis]
        let chunkW = chunks[xAxis]
        let nChunksY = ((level.height - 1) / chunkH) + 1
        let nChunksX = ((level.width - 1) / chunkW) + 1

        // Overflow-safe strides and element counts inside a single C-contiguous chunk buffer.
        var chunkStrides = [Int](repeating: 1, count: chunks.count)
        for i in stride(from: chunks.count - 2, through: 0, by: -1) {
            let (prod, overflow) = chunkStrides[i + 1].multipliedReportingOverflow(by: chunks[i + 1])
            guard !overflow, prod > 0 else {
                throw FieldglassError.fileUnreadable(levelDir, "OME-Zarr chunk stride overflow.")
            }
            chunkStrides[i] = prod
        }
        let (chunkElems, chunkElemsOverflow) = chunkStrides[0].multipliedReportingOverflow(by: chunks[0])
        guard !chunkElemsOverflow, chunkElems > 0 else {
            throw FieldglassError.fileUnreadable(levelDir, "OME-Zarr chunk element count overflow.")
        }
        let strideY = chunkStrides[yAxis]
        let strideX = chunkStrides[xAxis]
        let (planeCount, planeOverflow) = level.width.multipliedReportingOverflow(by: level.height)
        guard !planeOverflow, planeCount > 0 else {
            throw FieldglassError.fileUnreadable(levelDir, "OME-Zarr plane dimensions (\(level.width)×\(level.height)) overflow.")
        }
        let elemSize = try NumPyReader.elementByteSize(for: level.meta.dtype, url: levelDir)
        let (expectedChunkBytes, chunkBytesOverflow) = chunkElems.multipliedReportingOverflow(by: elemSize)
        guard !chunkBytesOverflow, expectedChunkBytes > 0 else {
            throw FieldglassError.fileUnreadable(levelDir, "OME-Zarr chunk byte size overflow.")
        }
        let typeCode = level.meta.dtype.trimmingCharacters(in: CharacterSet(charactersIn: "<>=|"))
        let fillRaw = level.meta.fill_value?.value

        func forEachPresentChunk(
            _ body: (_ decodedBytes: Data, _ chunkURL: URL, _ inChunkBaseOffset: Int, _ dstY0: Int, _ dstX0: Int, _ copyH: Int, _ copyW: Int) throws -> Void
        ) throws {
            for cy in 0..<nChunksY {
                for cx in 0..<nChunksX {
                    var coordParts: [String] = []
                    coordParts.reserveCapacity(axes.count)
                    var inChunkBaseOffset = 0
                    for aIdx in 0..<axes.count {
                        let axis = axes[aIdx]
                        let fullCoord: Int
                        switch axis {
                        case "x": coordParts.append(String(cx)); continue
                        case "y": coordParts.append(String(cy)); continue
                        case "c": fullCoord = c
                        case "z": fullCoord = z
                        case "t": fullCoord = t
                        default: fullCoord = 0
                        }
                        let cIdx = fullCoord / chunks[aIdx]
                        let localIdx = fullCoord % chunks[aIdx]
                        coordParts.append(String(cIdx))
                        inChunkBaseOffset += localIdx * chunkStrides[aIdx]
                    }

                    let relKey = coordParts.joined(separator: sep)
                    let chunkURL = levelDir.appendingPathComponent(relKey)
                    guard let raw = try readSparseChunkData(at: chunkURL) else { continue }
                    let decodedBytes = (compressorID == "zlib" || compressorID == "gzip")
                        ? try NRRDReader.inflateZlibOrGzip(raw, url: chunkURL, maxOutputBytes: expectedChunkBytes)
                        : raw

                    let dstY0 = cy * chunkH
                    let dstX0 = cx * chunkW
                    let copyH = min(chunkH, level.height - dstY0)
                    let copyW = min(chunkW, level.width - dstX0)
                    try body(decodedBytes, chunkURL, inChunkBaseOffset, dstY0, dstX0, copyH, copyW)
                }
            }
        }

        // Assemble float32/float64 planes across ALL chunks in native Double precision FIRST,
        // then normalize ONCE with ONE global finite (min, max) so zero chunk-boundary discontinuities occur!
        if typeCode == "f4" || typeCode == "f8" {
            let isF8 = typeCode == "f8"
            let srcName = isF8 ? "float64" : "float32"
            let bits = isF8 ? 64 : 32
            let fillDouble = fillRaw ?? 0.0
            var floatPlane = [Double](repeating: fillDouble, count: planeCount)

            try forEachPresentChunk { decodedBytes, chunkURL, inChunkBaseOffset, dstY0, dstX0, copyH, copyW in
                let chunkFloats = try NumPyReader.decodeFloatElementsToDouble(
                    payload: decodedBytes, descr: level.meta.dtype, count: chunkElems, url: chunkURL
                )
                for ly in 0..<copyH {
                    let dstRow = (dstY0 + ly) * level.width + dstX0
                    let srcRow = inChunkBaseOffset + ly * strideY
                    if strideX == 1 {
                        for lx in 0..<copyW { floatPlane[dstRow + lx] = chunkFloats[srcRow + lx] }
                    } else {
                        for lx in 0..<copyW { floatPlane[dstRow + lx] = chunkFloats[srcRow + lx * strideX] }
                    }
                }
            }

            var lo = Double.infinity
            var hi = -Double.infinity
            for v in floatPlane where v.isFinite {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            var plane = [UInt16](repeating: 0, count: planeCount)
            guard lo.isFinite && hi.isFinite else {
                return DecodedPlane(
                    pixels: plane, bitsPerSample: bits, isFloat32Source: true,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 0.0, offset: 0.0, sourceType: srcName)
                )
            }
            let span = hi - lo
            if span > 0 {
                let invSpan = 65535.0 / span
                for i in 0..<planeCount {
                    let v = floatPlane[i]
                    guard v.isFinite else {
                        plane[i] = 0
                        continue
                    }
                    let scaled = ((v - lo) * invSpan).rounded()
                    plane[i] = UInt16(clamping: Int(min(65535.0, max(0.0, scaled))))
                }
            }
            let cal = IntensityCalibration(
                scale: span > 0 ? span / 65535.0 : 0.0,
                offset: lo,
                sourceType: srcName
            )
            let fLo = Float(lo), fHi = Float(hi)
            return DecodedPlane(
                pixels: plane, bitsPerSample: bits, isFloat32Source: true,
                floatMin: fLo.isFinite ? fLo : nil,
                floatMax: fHi.isFinite ? fHi : nil,
                isSignedInt16Source: false,
                intensityCalibration: cal
            )
        }

        // Assemble signed int32 planes across all chunks first so negative/wide values normalize globally.
        if typeCode == "i4" {
            let fillI32: Int32
            if let fv = fillRaw, fv.isFinite {
                let clamped = min(Double(Int32.max), max(Double(Int32.min), fv.rounded()))
                fillI32 = Int32(clamped)
            } else {
                fillI32 = 0
            }
            var intPlane = [Int32](repeating: fillI32, count: planeCount)
            try forEachPresentChunk { decodedBytes, chunkURL, inChunkBaseOffset, dstY0, dstX0, copyH, copyW in
                let chunkInts = try NumPyReader.decodeInt32Elements(
                    payload: decodedBytes, descr: level.meta.dtype, count: chunkElems, url: chunkURL
                )
                for ly in 0..<copyH {
                    let dstRow = (dstY0 + ly) * level.width + dstX0
                    let srcRow = inChunkBaseOffset + ly * strideY
                    if strideX == 1 {
                        for lx in 0..<copyW { intPlane[dstRow + lx] = chunkInts[srcRow + lx] }
                    } else {
                        for lx in 0..<copyW { intPlane[dstRow + lx] = chunkInts[srcRow + lx * strideX] }
                    }
                }
            }
            var plane = [UInt16](repeating: 0, count: planeCount)
            var lo = intPlane[0], hi = intPlane[0]
            for v in intPlane {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            if lo >= 0 && hi <= 65535 {
                for i in 0..<planeCount { plane[i] = UInt16(intPlane[i]) }
                return DecodedPlane(
                    pixels: plane, bitsPerSample: 32, isFloat32Source: false,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 1.0, offset: 0.0, sourceType: "int32")
                )
            }
            let dLo = Double(lo), dHi = Double(hi), span = dHi - dLo
            if span > 0 {
                let invSpan = 65535.0 / span
                for i in 0..<planeCount {
                    let scaled = ((Double(intPlane[i]) - dLo) * invSpan).rounded()
                    plane[i] = UInt16(clamping: Int(min(65535.0, max(0.0, scaled))))
                }
            }
            return DecodedPlane(
                pixels: plane, bitsPerSample: 32, isFloat32Source: false,
                floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                intensityCalibration: IntensityCalibration(scale: span > 0 ? span / 65535.0 : 0.0, offset: dLo, sourceType: "int32")
            )
        }

        // Assemble unsigned int32 planes across all chunks so >65535 values rescale globally without chunk seams.
        if typeCode == "u4" {
            let fillU32: UInt32
            if let fv = fillRaw, fv.isFinite {
                let clamped = min(Double(UInt32.max), max(0.0, fv.rounded()))
                fillU32 = UInt32(clamped)
            } else {
                fillU32 = 0
            }
            var uintPlane = [UInt32](repeating: fillU32, count: planeCount)
            try forEachPresentChunk { decodedBytes, chunkURL, inChunkBaseOffset, dstY0, dstX0, copyH, copyW in
                let chunkUints = try NumPyReader.decodeUInt32Elements(
                    payload: decodedBytes, descr: level.meta.dtype, count: chunkElems, url: chunkURL
                )
                for ly in 0..<copyH {
                    let dstRow = (dstY0 + ly) * level.width + dstX0
                    let srcRow = inChunkBaseOffset + ly * strideY
                    if strideX == 1 {
                        for lx in 0..<copyW { uintPlane[dstRow + lx] = chunkUints[srcRow + lx] }
                    } else {
                        for lx in 0..<copyW { uintPlane[dstRow + lx] = chunkUints[srcRow + lx * strideX] }
                    }
                }
            }
            var plane = [UInt16](repeating: 0, count: planeCount)
            var lo = uintPlane[0], hi = uintPlane[0]
            for v in uintPlane {
                if v < lo { lo = v }
                if v > hi { hi = v }
            }
            if hi <= 65535 {
                for i in 0..<planeCount { plane[i] = UInt16(uintPlane[i]) }
                return DecodedPlane(
                    pixels: plane, bitsPerSample: 32, isFloat32Source: false,
                    floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                    intensityCalibration: IntensityCalibration(scale: 1.0, offset: 0.0, sourceType: "uint32")
                )
            }
            let dLo = Double(lo), dHi = Double(hi), span = dHi - dLo
            if span > 0 {
                let invSpan = 65535.0 / span
                for i in 0..<planeCount {
                    let scaled = ((Double(uintPlane[i]) - dLo) * invSpan).rounded()
                    plane[i] = UInt16(clamping: Int(min(65535.0, max(0.0, scaled))))
                }
            }
            return DecodedPlane(
                pixels: plane, bitsPerSample: 32, isFloat32Source: false,
                floatMin: nil, floatMax: nil, isSignedInt16Source: false,
                intensityCalibration: IntensityCalibration(scale: span > 0 ? span / 65535.0 : 0.0, offset: dLo, sourceType: "uint32")
            )
        }

        // Fixed element-wise integer dtypes (u1, u2, i2).
        let isSignedI2 = typeCode == "i2"
        let defaultPixel: UInt16
        switch typeCode {
        case "u1":
            if let fv = fillRaw, fv.isFinite {
                let u8 = UInt8(clamping: Int(min(255.0, max(0.0, fv.rounded()))))
                defaultPixel = UInt16(u8) &* 257
            } else {
                defaultPixel = 0
            }
        case "i2":
            if let fv = fillRaw, fv.isFinite {
                let i16 = Int16(clamping: Int(min(Double(Int16.max), max(Double(Int16.min), fv.rounded()))))
                defaultPixel = UInt16(bitPattern: i16) ^ 0x8000
            } else {
                defaultPixel = 0x8000
            }
        default: // u2
            if let fv = fillRaw, fv.isFinite {
                defaultPixel = UInt16(clamping: Int(min(65535.0, max(0.0, fv.rounded()))))
            } else {
                defaultPixel = 0
            }
        }
        var plane = [UInt16](repeating: defaultPixel, count: planeCount)
        let bitsPerSample: Int = typeCode == "u1" ? 8 : 16
        let calibration: IntensityCalibration = switch typeCode {
        case "u1": IntensityCalibration(scale: 1.0 / 257.0, offset: 0.0, sourceType: "uint8")
        case "i2": IntensityCalibration(scale: 1.0, offset: -32768.0, sourceType: "int16")
        default: .identity
        }

        try forEachPresentChunk { decodedBytes, chunkURL, inChunkBaseOffset, dstY0, dstX0, copyH, copyW in
            let u16 = try NumPyReader.decodeNumericElementsToUInt16(
                payload: decodedBytes, descr: level.meta.dtype, count: chunkElems, url: chunkURL
            )
            for ly in 0..<copyH {
                let dstRow = (dstY0 + ly) * level.width + dstX0
                let srcRow = inChunkBaseOffset + ly * strideY
                if strideX == 1 {
                    for lx in 0..<copyW { plane[dstRow + lx] = u16[srcRow + lx] }
                } else {
                    for lx in 0..<copyW { plane[dstRow + lx] = u16[srcRow + lx * strideX] }
                }
            }
        }
        return DecodedPlane(
            pixels: plane, bitsPerSample: bitsPerSample, isFloat32Source: false,
            floatMin: nil, floatMax: nil, isSignedInt16Source: isSignedI2,
            intensityCalibration: calibration
        )
    }

    private static func parseHexTint(_ hex: String) -> ChannelTint? {
        guard let argb = ColorHexParser.parseARGB(hex) else { return nil }
        let r = Float((argb >> 16) & 0xFF) / 255.0
        let g = Float((argb >> 8) & 0xFF) / 255.0
        let b = Float(argb & 0xFF) / 255.0
        return ChannelTint(name: ColorHexParser.formatRGBHex(argb), r: r, g: g, b: b)
    }
}
