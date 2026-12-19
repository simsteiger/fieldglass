import CoreGraphics
import Foundation
import simd

/// Auto-discovers, parses, enriches, and renders Spotiflow spot detection results produced by
/// `dips spots` (`_spots/*_ch<nm>_spots.csv`, `*_spots_heatmap.tif`, `summary_spots.json`) or
/// standalone `spotiflow-predict` (`y,x[,prob]` CSVs).
public enum SpotiflowReader {

    /// Searches standard DIPS `_spots/` directories and sibling files next to `imageURLs`.
    public static func discover(
        for imageURLs: [URL],
        channels: [LoadedChannel],
        maskPlane: TIFFPlane?,
        width: Int,
        height: Int
    ) -> SpotiflowDataset? {
        guard let first = imageURLs.first, width > 0, height > 0 else { return nil }
        let fm = FileManager.default
        let dir = first.deletingLastPathComponent()
        let parent = dir.deletingLastPathComponent()
        let grandParent = parent.deletingLastPathComponent()

        let stem = DIPSInspector.tiffStem(of: first)
        let fov = fieldToken(in: stem)
        let baseStem = cleanStem(stem)

        var candidateDirs: [URL] = [
            dir.appendingPathComponent("_spots", isDirectory: true),
            dir.appendingPathComponent("spots", isDirectory: true),
            parent.appendingPathComponent("_spots", isDirectory: true),
            grandParent.appendingPathComponent("_spots", isDirectory: true),
            dir
        ]
        // Deduplicate paths preserving priority order
        var seenDirs = Set<String>()
        candidateDirs = candidateDirs.filter { seenDirs.insert($0.standardizedFileURL.path).inserted }

        var matchedCSVs: [URL] = []
        var foundDir: URL?

        for searchDir in candidateDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: searchDir.path, isDirectory: &isDir), isDir.boolValue,
                  let entries = try? fm.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            let csvs = entries.filter { url in
                let name = url.lastPathComponent.lowercased()
                guard name.hasSuffix(".csv"), !name.hasPrefix("._") else { return false }
                guard !name.hasPrefix("summary_"), !name.contains("mask_stats"), !name.contains("combined_stats") else { return false }
                let isSpotFile = name.contains("_spots") || name.contains("spotiflow") || searchDir.lastPathComponent.lowercased() == "_spots"
                guard isSpotFile else { return false }
                return matchesImage(csvName: name, stem: baseStem, fov: fov, inDedicatedSpotsDir: searchDir.lastPathComponent.lowercased() == "_spots")
            }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

            if !csvs.isEmpty {
                matchedCSVs = csvs
                foundDir = searchDir
                break
            }
        }

        guard !matchedCSVs.isEmpty, let sourceDir = foundDir else { return nil }
        return load(csvURLs: matchedCSVs, sourceDirectory: sourceDir, channels: channels, maskPlane: maskPlane, width: width, height: height)
    }

    /// Loads one or more explicit Spotiflow CSV files and enriches spots with mask Cell IDs and raw 16-bit peaks.
    public static func load(
        csvURLs: [URL],
        sourceDirectory: URL? = nil,
        channels: [LoadedChannel],
        maskPlane: TIFFPlane?,
        width: Int,
        height: Int
    ) -> SpotiflowDataset? {
        guard !csvURLs.isEmpty else { return nil }
        let fm = FileManager.default
        let baseDir = sourceDirectory ?? csvURLs[0].deletingLastPathComponent()

        var allSpots: [SpotiflowSpot] = []
        var summaries: [SpotiflowChannelSummary] = []
        var nextID = 1

        for csvURL in csvURLs {
            guard let parsed = parseCSV(url: csvURL, width: width, height: height) else { continue }
            guard !parsed.rows.isEmpty else { continue }

            let inferredNm = parsed.wavelengthNm
                ?? parseChannelFromFilename(csvURL.lastPathComponent)
                ?? (channels.count == 1 ? channels[0].wavelengthNm : nil)
            let channelObj = channels.first { inferredNm != nil && $0.wavelengthNm == inferredNm }
                ?? (channels.count == 1 ? channels[0] : nil)
            let label = channelObj?.label ?? inferredNm.map { "\($0) nm" } ?? csvURL.deletingPathExtension().lastPathComponent
            let heatmapURL = findHeatmapURL(for: csvURL, fileManager: fm)

            var probs: [Double] = []
            probs.reserveCapacity(parsed.rows.count)
            var inCells = 0
            var outCells = 0

            for row in parsed.rows {
                let ix = min(max(Int(row.x.rounded()), 0), max(0, width - 1))
                let iy = min(max(Int(row.y.rounded()), 0), max(0, height - 1))
                let rawCell = maskPlane?.sample(x: ix, y: iy)
                let cellID: UInt16? = (rawCell ?? 0) > 0 ? rawCell : nil
                if cellID != nil { inCells += 1 } else if maskPlane != nil { outCells += 1 }
                let peak = channelObj.map { sampleLocalPeak(plane: $0.plane, cx: ix, cy: iy) }

                let spot = SpotiflowSpot(
                    id: nextID,
                    xPx: row.x,
                    yPx: row.y,
                    zPx: row.z,
                    probability: row.prob,
                    wavelengthNm: inferredNm,
                    channelLabel: label,
                    cellID: cellID,
                    peakIntensity: peak
                )
                nextID += 1
                allSpots.append(spot)
                probs.append(row.prob)
            }

            probs.sort()
            let medianP = probs.isEmpty ? 0 : probs[probs.count / 2]
            let meanP = probs.isEmpty ? 0 : probs.reduce(0, +) / Double(probs.count)

            summaries.append(SpotiflowChannelSummary(
                id: "\(inferredNm ?? 0)-\(csvURL.lastPathComponent)",
                wavelengthNm: inferredNm,
                label: label,
                csvURL: csvURL,
                heatmapURL: heatmapURL,
                totalSpots: parsed.rows.count,
                medianProbability: medianP,
                meanProbability: meanP,
                spotsInCells: inCells,
                spotsOutsideCells: outCells
            ))
        }

        guard !allSpots.isEmpty else { return nil }

        // Per-cell counts + dense cluster finder (64×64 px bins)
        var perCell: [UInt16: [Int: Int]] = [:]
        var totalPerCell: [UInt16: Int] = [:]
        let binSize = 64.0
        var bins: [Int64: (count: Int, sumX: Double, sumY: Double)] = [:]

        for spot in allSpots {
            if let cid = spot.cellID, cid > 0 {
                let key = spot.wavelengthNm ?? 0
                perCell[cid, default: [:]][key, default: 0] += 1
                totalPerCell[cid, default: 0] += 1
            }
            let bx = Int64(floor(spot.xPx / binSize))
            let by = Int64(floor(spot.yPx / binSize))
            let bKey = (bx << 32) ^ (by & 0xFFFF_FFFF)
            var entry = bins[bKey] ?? (0, 0, 0)
            entry.count += 1
            entry.sumX += spot.xPx
            entry.sumY += spot.yPx
            bins[bKey] = entry
        }

        let denseCluster: SpotiflowCluster? = bins.values.max { $0.count < $1.count }.map { best in
            SpotiflowCluster(
                xPx: best.sumX / Double(max(1, best.count)),
                yPx: best.sumY / Double(max(1, best.count)),
                count: best.count
            )
        }

        // Optional model name from summary_spots.json
        var modelName: String?
        let summaryJSON = baseDir.appendingPathComponent("summary_spots.json")
        if let data = try? Data(contentsOf: summaryJSON),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            modelName = (obj["model"] as? String) ?? (obj["model_name"] as? String)
        }

        return SpotiflowDataset(
            sourceDirectory: baseDir,
            channels: summaries.sorted { ($0.wavelengthNm ?? 9999) < ($1.wavelengthNm ?? 9999) },
            spots: allSpots,
            defaultThreshold: 0.5,
            spotsPerCell: perCell,
            totalSpotsPerCell: totalPerCell,
            denseCluster: denseCluster,
            modelName: modelName
        )
    }

    // MARK: - Subpixel PSF Loupe Renderer

    /// Renders a pixel-exact magnified crop centered on `spot`, showing raw 16-bit fluorescence,
    /// optional Spotiflow probability heatmap blend, subpixel center crosshair, and neighboring spots.
    public static func renderSpotLoupe(
        plane: TIFFPlane,
        black: Float,
        white: Float,
        tint: ChannelTint,
        spot: SpotiflowSpot,
        nearbySpots: [SpotiflowSpot] = [],
        heatmapPlane: TIFFPlane? = nil,
        heatmapAlpha: Float = 0.0,
        halfSizePx: Int = 18,
        pixelScale: Int = 8
    ) -> CGImage? {
        let sidePx = halfSizePx * 2 + 1
        let outSize = sidePx * pixelScale
        let cx = Int(spot.xPx.rounded(.down))
        let cy = Int(spot.yPx.rounded(.down))
        let x0 = cx - halfSizePx
        let y0 = cy - halfSizePx
        let inv = 1.0 / max(1, white - black)
        let colorVec = SIMD3<Float>(tint.r, tint.g, tint.b)
        let bg = SIMD3<Float>(0.0431, 0.0549, 0.0745)

        var data = Data(count: outSize * outSize * 4)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            for ly in 0..<sidePx {
                let sy = y0 + ly
                for lx in 0..<sidePx {
                    let sx = x0 + lx
                    var rgb = bg
                    if let sample = plane.sample(x: sx, y: sy) {
                        let t = min(1, max(0, (Float(sample) - black) * inv))
                        rgb = colorVec * t
                        if heatmapAlpha > 0.01, let hm = heatmapPlane, let hs = hm.sample(x: sx, y: sy) {
                            let ht = Float(hs) / 65535.0
                            let fire = ChannelLUT.evaluateFire(ht)
                            rgb = rgb * (1 - heatmapAlpha * ht) + fire * (heatmapAlpha * ht)
                        }
                    }
                    let clamped = simd_clamp(rgb, .zero, SIMD3(repeating: 1))
                    let pxColor = SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
                    for dy in 0..<pixelScale {
                        let rowOff = (ly * pixelScale + dy) * outSize + lx * pixelScale
                        for dx in 0..<pixelScale {
                            // Crisp 1-px dark gridline at pixel boundaries
                            if dy == 0 || dx == 0 {
                                let dim = SIMD3<UInt8>(SIMD3<Float>(clamped * 215 + 0.5))
                                out[rowOff + dx] = SIMD4(dim, 255)
                            } else {
                                out[rowOff + dx] = pxColor
                            }
                        }
                    }
                }
            }

            // Draw subpixel markers via CoreGraphics over the pixel-exact buffer
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: raw.baseAddress, width: outSize, height: outSize,
                                   bitsPerComponent: 8, bytesPerRow: outSize * 4, space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                func toCG(_ ix: Double, _ iy: Double) -> CGPoint {
                    let px = (ix - Double(x0) + 0.5) * Double(pixelScale)
                    let py = Double(outSize) - (iy - Double(y0) + 0.5) * Double(pixelScale)
                    return CGPoint(x: px, y: py)
                }

                // Nearby spots in subtle cyan circles
                for nb in nearbySpots where nb.id != spot.id {
                    let p = toCG(nb.xPx, nb.yPx)
                    let r: CGFloat = CGFloat(pixelScale) * 1.15
                    ctx.setStrokeColor(red: 0.25, green: 0.90, blue: 0.95, alpha: 0.65)
                    ctx.setLineWidth(1.3)
                    ctx.strokeEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                }

                // Target spot subpixel crosshair + gold ring
                let center = toCG(spot.xPx, spot.yPx)
                let ringR: CGFloat = CGFloat(pixelScale) * 1.6
                ctx.setStrokeColor(red: 1.0, green: 0.80, blue: 0.22, alpha: 0.96)
                ctx.setLineWidth(1.8)
                ctx.strokeEllipse(in: CGRect(x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2))

                let gap: CGFloat = ringR + 2
                let arm: CGFloat = gap + 8
                ctx.setLineWidth(1.4)
                ctx.move(to: CGPoint(x: center.x - arm, y: center.y)); ctx.addLine(to: CGPoint(x: center.x - gap, y: center.y))
                ctx.move(to: CGPoint(x: center.x + gap, y: center.y)); ctx.addLine(to: CGPoint(x: center.x + arm, y: center.y))
                ctx.move(to: CGPoint(x: center.x, y: center.y - arm)); ctx.addLine(to: CGPoint(x: center.x, y: center.y - gap))
                ctx.move(to: CGPoint(x: center.x, y: center.y + gap)); ctx.addLine(to: CGPoint(x: center.x, y: center.y + arm))
                ctx.strokePath()
            }
        }

        guard let provider = CGDataProvider(data: data as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: outSize, height: outSize, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: outSize * 4,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    /// Exports filtered spots (including Cell ID and peak 16-bit intensity) to CSV.
    public static func exportFilteredCSV(spots: [SpotiflowSpot], to url: URL) throws {
        var lines = ["spot_id,channel,wavelength_nm,x_px,y_px,z_px,probability,cell_id,peak_uint16"]
        lines.reserveCapacity(spots.count + 1)
        for s in spots {
            let nm = s.wavelengthNm.map(String.init) ?? ""
            let z = s.zPx.map { String(format: "%.3f", $0) } ?? ""
            let cid = s.cellID.map(String.init) ?? "0"
            let peak = s.peakIntensity.map(String.init) ?? ""
            let ch = s.channelLabel.replacingOccurrences(of: ",", with: " ")
            lines.append(String(format: "%d,%@,%@,%.3f,%.3f,%@,%.5f,%@,%@", s.id, ch, nm, s.xPx, s.yPx, z, s.probability, cid, peak))
        }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - CSV Parsing & Helpers

    private struct ParsedRow {
        let x: Double
        let y: Double
        let z: Double?
        let prob: Double
    }

    private struct ParsedCSV {
        let wavelengthNm: Int?
        let rows: [ParsedRow]
    }

    private static func parseCSV(url: URL, width: Int, height: Int) -> ParsedCSV? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count >= 2 else { return nil }

        let header = lines[0].split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
        }

        let xIdx = header.firstIndex { ["x_px", "x", "x_coord", "col", "pos_x"].contains($0) }
        let yIdx = header.firstIndex { ["y_px", "y", "y_coord", "row", "pos_y"].contains($0) }
        guard let xCol = xIdx, let yCol = yIdx else { return nil }

        let zCol = header.firstIndex { ["z_px", "z", "z_coord", "slice"].contains($0) }
        let pCol = header.firstIndex { ["confidence", "prob", "probability", "score", "p"].contains($0) }
        let chCol = header.firstIndex { ["channel", "wavelength", "wavelength_nm"].contains($0) }

        var rows: [ParsedRow] = []
        rows.reserveCapacity(lines.count - 1)
        var csvWavelength: Int?

        let maxX = Double(width) + 2.0
        let maxY = Double(height) + 2.0

        for line in lines.dropFirst() {
            let fields = line.split(separator: ",", omittingEmptySubsequences: false)
            guard fields.count > max(xCol, yCol) else { continue }
            guard let x = Double(fields[xCol].trimmingCharacters(in: .whitespaces)),
                  let y = Double(fields[yCol].trimmingCharacters(in: .whitespaces)),
                  x.isFinite, y.isFinite,
                  x >= -1, y >= -1, x <= maxX, y <= maxY else { continue }
            let z = zCol.flatMap { $0 < fields.count ? Double(fields[$0].trimmingCharacters(in: .whitespaces)) : nil }
            let rawP = pCol.flatMap { $0 < fields.count ? Double(fields[$0].trimmingCharacters(in: .whitespaces)) : nil }
            let prob = min(1.0, max(0.0, rawP ?? 1.0))
            if csvWavelength == nil, let c = chCol, c < fields.count {
                csvWavelength = ChannelLoader.parseWavelengthNm(from: String(fields[c]))
            }
            rows.append(ParsedRow(x: x, y: y, z: z, prob: prob))
        }
        return ParsedCSV(wavelengthNm: csvWavelength, rows: rows)
    }

    private static func sampleLocalPeak(plane: TIFFPlane, cx: Int, cy: Int) -> UInt16 {
        var best: UInt16 = 0
        for dy in -1...1 {
            for dx in -1...1 {
                if let v = plane.sample(x: cx + dx, y: cy + dy), v > best { best = v }
            }
        }
        return best
    }

    private static func parseChannelFromFilename(_ name: String) -> Int? {
        if let m = name.lowercased().firstMatch(of: /(?:^|[_\-\s])ch(\d{3})(?:$|[_\-\s.])/) {
            return Int(m.output.1)
        }
        return ChannelLoader.parseWavelengthNm(from: name)
    }

    private static func findHeatmapURL(for csvURL: URL, fileManager: FileManager) -> URL? {
        let dir = csvURL.deletingLastPathComponent()
        let stem = csvURL.deletingPathExtension().lastPathComponent
        let candidates = [
            stem + "_heatmap.tif",
            stem + "_heatmap.tiff",
            stem.replacingOccurrences(of: "_spots", with: "_spots_heatmap") + ".tif",
            stem.replacingOccurrences(of: "_spots", with: "_heatmap") + ".tif",
        ]
        for c in candidates {
            let u = dir.appendingPathComponent(c)
            if fileManager.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    private static func cleanStem(_ raw: String) -> String {
        var s = raw.lowercased()
        for tok in ["_fused_multichannel", "_multichannel", "_denoised", "_corrected", "_uncorrected", "_stitched", "_max_corr", "_corr_max", "_max"] {
            s = s.replacingOccurrences(of: tok, with: "")
        }
        s = s.replacingOccurrences(of: #"^(?:405|445|488|514|561|594|637|640|647)nm[_-]?"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
    }

    private static func fieldToken(in text: String) -> String? {
        if let m = text.firstMatch(of: /(?:^|[_\-\s])([fF]\d+)(?:$|[_\-\s.])/) {
            return String(m.output.1).uppercased()
        }
        return nil
    }

    private static func matchesImage(csvName: String, stem: String, fov: String?, inDedicatedSpotsDir: Bool) -> Bool {
        if let fov {
            if let csvFov = fieldToken(in: csvName) {
                return csvFov.lowercased() == fov.lowercased()
            }
            if !inDedicatedSpotsDir { return false }
        }
        if !stem.isEmpty && csvName.contains(stem) { return true }
        // Inside a dedicated `_spots/` folder next to a stitched mosaic, accept `*_ch<nm>_spots.csv` belonging to the mosaic
        if inDedicatedSpotsDir && fov == nil {
            return fieldToken(in: csvName) == nil
        }
        return false
    }
}
