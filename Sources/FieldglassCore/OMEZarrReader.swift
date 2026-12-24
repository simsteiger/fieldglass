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
        struct Compressor: Decodable {
            let id: String?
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
        let axisNames: [String]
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
            let axesList = (firstMS["axes"] as? [[String: Any]])?.compactMap { ($0["name"] as? String)?.lowercased() } ?? []
            let datasets = (firstMS["datasets"] as? [[String: Any]]) ?? []
            for ds in datasets {
                guard let relPath = ds["path"] as? String else { continue }
                let arrURL = url.appendingPathComponent(relPath).appendingPathComponent(".zarray")
                guard let metaData = try? Data(contentsOf: arrURL),
                      let zarr = try? JSONDecoder().decode(ZArrayMeta.self, from: metaData) else { continue }
                let axes = axesList.count == zarr.shape.count ? axesList : inferAxes(rank: zarr.shape.count)
                var scaleVec: [Double]? = nil
                if let transforms = ds["coordinateTransformations"] as? [[String: Any]] {
                    for tf in transforms where (tf["type"] as? String) == "scale" {
                        if let sc = tf["scale"] as? [NSNumber] {
                            scaleVec = sc.map(\.doubleValue)
                        }
                    }
                }
                let lvl = makeLevel(path: relPath, meta: zarr, axes: axes, scaleVec: scaleVec)
                levels.append(lvl)
            }
        }
        // Fallback: root is itself a `.zarray` or has `0/.zarray`
        if levels.isEmpty {
            for candidate in ["", "0"] {
                let arrURL = (candidate.isEmpty ? url : url.appendingPathComponent(candidate)).appendingPathComponent(".zarray")
                if let metaData = try? Data(contentsOf: arrURL),
                   let zarr = try? JSONDecoder().decode(ZArrayMeta.self, from: metaData) {
                    let axes = inferAxes(rank: zarr.shape.count)
                    levels.append(makeLevel(path: candidate, meta: zarr, axes: axes, scaleVec: nil))
                    break
                }
            }
        }

        guard let topLevel = levels.first else {
            throw FieldglassError.fileUnreadable(url, "No valid OME-Zarr `.zarray` datasets found in \(url.lastPathComponent).")
        }
        let chosen = levels.first { max($0.width, $0.height) <= maxEdge } ?? levels.last!
        let levelDir = chosen.path.isEmpty ? url : url.appendingPathComponent(chosen.path)
        let targetZ = min(max(0, zIndex ?? (chosen.slicesZ / 2)), max(0, chosen.slicesZ - 1))
        let targetT = min(max(0, tIndex), max(0, chosen.framesT - 1))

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
            let pixels = try readPlane(
                levelDir: levelDir, level: chosen, c: ci, z: targetZ, t: targetT, sep: sep, compressorID: compressorID
            )
            let meta = TIFFMetadata(
                width: chosen.width, height: chosen.height, bitsPerSample: 16, samplesPerPixel: 1,
                compression: 1, photometricInterpretation: 1, isBigEndian: false, ifdOffset: 0,
                imageDescription: nil, pageIndex: ci, totalPages: numCh,
                physicalSizeXUm: chosen.scaleXUm, physicalSizeYUm: chosen.scaleYUm ?? chosen.scaleXUm,
                fileFormat: "OME-Zarr"
            )
            let plane = TIFFPlane(url: url, metadata: meta, pixels: pixels)
            let stats = HistogramMath.computeStats(pixels: pixels)
            let omero = ci < omeroChannels.count ? omeroChannels[ci] : nil
            let label = (omero?.label.isEmpty == false) ? omero!.label : "Channel \(ci + 1)"
            let tint = omero?.colorHex.flatMap(parseHexTint) ?? (numCh == 1 ? .gray : presets[ci % presets.count])
            let win: (black: UInt16, white: UInt16)
            if let s = omero?.windowStart, let e = omero?.windowEnd, e > s {
                win = (UInt16(clamping: Int(s.rounded())), UInt16(clamping: Int(e.rounded())))
            } else {
                win = HistogramMath.defaultWindow(for: stats)
            }
            channels.append(LoadedChannel(
                index: ci, label: label, wavelengthNm: nil, plane: plane, stats: stats,
                rawSiblingURL: nil, rawPlane: nil,
                display: ChannelDisplaySettings(blackPoint: win.black, whitePoint: win.white, tint: tint, lut: numCh == 1 ? .grayscale : .tint)
            ))
        }

        let factor = max(1, Int((Double(topLevel.width) / Double(max(1, chosen.width))).rounded()))
        let dims: StackDimensions? = (chosen.slicesZ > 1 || chosen.framesT > 1)
            ? StackDimensions(sizeC: numCh, sizeZ: chosen.slicesZ, sizeT: chosen.framesT, currentZ: targetZ, currentT: targetT)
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

    private static func inferAxes(rank: Int) -> [String] {
        switch rank {
        case 2: return ["y", "x"]
        case 3: return ["c", "y", "x"]
        case 4: return ["c", "z", "y", "x"]
        case 5: return ["t", "c", "z", "y", "x"]
        default: return (0..<rank).map { $0 == rank - 1 ? "x" : ($0 == rank - 2 ? "y" : "a\($0)") }
        }
    }

    private static func makeLevel(path: String, meta: ZArrayMeta, axes: [String], scaleVec: [Double]?) -> MultiscaleLevel {
        func dim(_ name: String) -> Int {
            guard let i = axes.firstIndex(of: name), i < meta.shape.count else { return 1 }
            return max(1, meta.shape[i])
        }
        func scale(_ name: String) -> Double? {
            guard let scaleVec, let i = axes.firstIndex(of: name), i < scaleVec.count else { return nil }
            let v = scaleVec[i]
            return (v.isFinite && v > 0) ? v : nil
        }
        return MultiscaleLevel(
            path: path, meta: meta,
            width: dim("x"), height: dim("y"),
            channels: dim("c"), slicesZ: dim("z"), framesT: dim("t"),
            scaleXUm: scale("x"), scaleYUm: scale("y"),
            axisNames: axes
        )
    }

    private static func readPlane(
        levelDir: URL, level: MultiscaleLevel,
        c: Int, z: Int, t: Int, sep: String, compressorID: String
    ) throws -> [UInt16] {
        let axes = level.axisNames
        let chunks = level.meta.chunks
        let yAxis = axes.firstIndex(of: "y") ?? max(0, axes.count - 2)
        let xAxis = axes.firstIndex(of: "x") ?? max(0, axes.count - 1)
        let chunkH = chunks[yAxis]
        let chunkW = chunks[xAxis]
        let nChunksY = (level.height + chunkH - 1) / chunkH
        let nChunksX = (level.width + chunkW - 1) / chunkW

        var plane = [UInt16](repeating: 0, count: level.width * level.height)

        // Compute strides inside a single chunk buffer (C-contiguous row-major across all chunk axes)
        var chunkStrides = [Int](repeating: 1, count: chunks.count)
        for i in stride(from: chunks.count - 2, through: 0, by: -1) {
            chunkStrides[i] = chunkStrides[i + 1] * chunks[i + 1]
        }
        let chunkElems = chunks.reduce(1, *)

        for cy in 0..<nChunksY {
            for cx in 0..<nChunksX {
                var coordParts: [String] = []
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
                guard FileManager.default.fileExists(atPath: chunkURL.path),
                      let raw = try? Data(contentsOf: chunkURL) else { continue }
                let decodedBytes = (compressorID == "zlib" || compressorID == "gzip")
                    ? try NRRDReader.inflateZlibOrGzip(raw, url: chunkURL)
                    : raw
                let u16 = try NumPyReader.decodeNumericElementsToUInt16(
                    payload: decodedBytes, descr: level.meta.dtype, count: chunkElems, url: chunkURL
                )

                let dstY0 = cy * chunkH
                let dstX0 = cx * chunkW
                let copyH = min(chunkH, level.height - dstY0)
                let copyW = min(chunkW, level.width - dstX0)
                let strideY = chunkStrides[yAxis]
                let strideX = chunkStrides[xAxis]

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
        }
        return plane
    }

    private static func parseHexTint(_ hex: String) -> ChannelTint? {
        let clean = hex.trimmingCharacters(in: CharacterSet(charactersIn: "# "))
        guard clean.count == 6, let val = UInt32(clean, radix: 16) else { return nil }
        let r = Float((val >> 16) & 0xFF) / 255.0
        let g = Float((val >> 8) & 0xFF) / 255.0
        let b = Float(val & 0xFF) / 255.0
        return ChannelTint(name: "#\(clean.uppercased())", r: r, g: g, b: b)
    }
}
