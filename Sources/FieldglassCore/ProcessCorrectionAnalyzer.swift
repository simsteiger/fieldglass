import CoreGraphics
import Foundation
import simd

// MARK: - DIPS Process Correction Investigator (FFC & Chromatic Aberration)

public enum ProcessViewMode: String, CaseIterable, Sendable, Identifiable {
    case curtain = "Curtain"
    case blend = "Morph"
    case anaglyph = "Move"
    case ffcGain = "FFC Gain"

    public var id: String { rawValue }

    public var subtitle: String {
        switch self {
        case .curtain:  return "Corrected (Left) ◀┃▶ Raw (Right) · 0% Raw → 100% Corr"
        case .blend:    return "0% Raw → 100% Corrected smooth morph"
        case .anaglyph: return "Raw = Cyan · Corrected = Magenta (fringes = shift)"
        case .ffcGain:  return "Spatial illumination gain (Corrected ÷ Raw)"
        }
    }
}

public struct LocalShiftVector: Sendable, Equatable, Identifiable {
    public let id: Int
    public let gx: Int
    public let gy: Int
    public let normX: Double
    public let normY: Double
    public let dx: Double
    public let dy: Double
    public let confidence: Double

    public var magnitudePx: Double { hypot(dx, dy) }
}

/// Pure Huber IRLS tile-placement / stage-drift vector (`solved − nominal`) for each tile on a Final Stitch,
/// kept strictly separate from per-channel Chromatic Aberration (CA) vectors.
public struct StitchTileShiftVector: Sendable, Equatable, Identifiable {
    public let id: Int
    public let normX: Double
    public let normY: Double
    public let dxPx: Double
    public let dyPx: Double

    public var magnitudePx: Double { hypot(dxPx, dyPx) }
}

public struct ProcessChannelMetrics: Sendable, Equatable, Identifiable {
    public var id: Int { wavelengthNm }
    public let wavelengthNm: Int
    public let label: String
    public let tint: ChannelTint
    /// Measured center translation bringing Raw onto Corrected (in full-resolution image pixels).
    public let shiftX: Double
    public let shiftY: Double
    public let shiftMagnitudePx: Double
    public let shiftMagnitudeNm: Double?
    /// Peak chromatic displacement across the 3×3 field (captures radial magnification/rotation at corners).
    public let maxCornerShiftPx: Double
    public let maxCornerShiftNm: Double?
    /// Estimated radial scale change in percent (e.g. -0.40% lateral chromatic shrink).
    public let scaleChangePercent: Double
    public let znccBefore: Double
    public let znccAfter: Double
    /// Estimated camera dark offset subtracted prior to flat-field division (in uint16 counts).
    public let estimatedDarkOffset: Double
    /// R² goodness-of-fit of the 2D quadratic physical FFC model `I_corr = g(x,y) * (I_raw - B_dark)`.
    public let ffcFitR2: Double
    /// True physical FFC gain at optical center vs outer corners (dark-offset subtracted, signal-independent).
    public let centerGain: Double
    public let cornerGain: Double
    /// `cornerGain / centerGain` (> 1.0 means flat-field correction lifted vignetted corners).
    public let cornerToCenterRatio: Double
    public let meanRaw: Double
    public let meanCorrected: Double
    public let meanIntensityRatio: Double
    public let localVectors: [LocalShiftVector]
}

public struct ProcessTileEntry: Sendable, Equatable, Identifiable {
    /// Field index `0, 1, …, 8` for individual tiles; `-1` for the Full Final Stitch mosaic.
    public let id: Int
    public let label: String
    public let gridCol: Int
    public let gridRow: Int
    public let isFinalStitch: Bool
    public let rawIMSURL: URL?
    public let rawChannelURLs: [Int: URL]
    public let correctedChannelURLs: [Int: URL]
    public let rawSourceLabel: String
    public let correctedSourceLabel: String

    public var hasPair: Bool {
        if isFinalStitch { return true }
        let hasRaw = rawIMSURL != nil || !rawChannelURLs.isEmpty
        return hasRaw && !correctedChannelURLs.isEmpty
    }
}

public struct ProcessTileAnalysis: Sendable {
    public let tile: ProcessTileEntry
    public let width: Int
    public let height: Int
    /// Scale factor from analyzed plane pixels to full-resolution pixels (`1.0` for single tiles, `> 1.0` for downsampled full-stitch).
    public let pixelScaleToFullRes: Double
    public let physicalSizeXUm: Double?
    public let wavelengths: [Int]
    public let rawPlanes: [Int: TIFFPlane]
    public let correctedPlanes: [Int: TIFFPlane]
    public let rawWindows: [Int: (black: UInt16, white: UInt16)]
    public let correctedWindows: [Int: (black: UInt16, white: UInt16)]
    public let metrics: [ProcessChannelMetrics]
    /// Pure per-tile Huber IRLS stitching displacement vectors (non-empty on Final Stitch, kept separate from CA).
    public let stitchVectors: [StitchTileShiftVector]
    /// 16×16 relative FFC gain grid (normalized to median = 1.0) per wavelength.
    public let ffcGainGrids: [Int: [[Float]]]
    public let runInfoSummary: String?
}

public struct ProcessExperimentContext: Sendable {
    public let experimentName: String
    public let experimentRoot: URL
    public let tiles: [ProcessTileEntry]
    public let stitchTile: ProcessTileEntry?
    public let gridCols: Int
    public let gridRows: Int
    public let initialTileID: Int
    public let physicalSizeXUm: Double?
    public let runInfoSummary: String?
    public let gainPath: String?
    public let transformPath: String?
    public let projectionMethod: String?
    public let stitchOverlay: DIPSStitchOverlay?
    public let fusedURL: URL?

    public var hasAnythingToInspect: Bool {
        !tiles.isEmpty || stitchTile != nil
    }
}

public enum ProcessCorrectionAnalyzer {
    private static let fieldRegex = try! NSRegularExpression(pattern: #"(?:^|[_\-\s])F(\d{1,3})(?:[_\.\-\s]|$)"#, options: [.caseInsensitive])

    public static func extractFieldID(from name: String) -> Int? {
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        guard let m = fieldRegex.firstMatch(in: name, range: range),
              m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: name) else { return nil }
        return Int(name[r])
    }

    // MARK: - Discovery (single tile, raw .ims, OR final stitched mosaic)

    public static func discoverContext(for bundle: ChannelBundle) -> ProcessExperimentContext? {
        let fm = FileManager.default
        let overview = bundle.dipsOverview
        let firstURL = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url
        let root: URL = overview?.experimentRoot ?? inferExperimentRoot(from: firstURL) ?? bundle.sourceDirectory

        // Locate projection directory (`_TIF_MaxProj`, `_TIF_Stack`, `_TIF_MaxProj 2`, etc.)
        var projRoots: [URL] = []
        if let pr = overview?.projectionRoot { projRoots.append(pr) }
        if let kids = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) {
            for k in kids where k.lastPathComponent.hasPrefix("_TIF_") {
                if !projRoots.contains(where: { $0.standardizedFileURL == k.standardizedFileURL }) {
                    projRoots.append(k)
                }
            }
        }
        // Prefer the projection root that contains `_corrected/`
        let projRoot = projRoots.first { hasSubdir($0, "_corrected") }
            ?? projRoots.first { hasSubdir($0, "_denoised") }
            ?? projRoots.first

        // Read `_run_info.json` provenance if present
        let runInfo = readRunInfo(in: projRoot ?? root)

        // 1. Discover raw `.ims` tiles in `root` (skip macOS AppleDouble `._*`)
        var imsByField: [Int: URL] = [:]
        if let items = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: .skipsHiddenFiles) {
            for u in items where !u.lastPathComponent.hasPrefix("._") && u.pathExtension.lowercased() == "ims" {
                if let fid = extractFieldID(from: u.lastPathComponent) {
                    imsByField[fid] = u
                } else if imsByField[0] == nil {
                    imsByField[0] = u
                }
            }
        }

        // 2. Discover `_uncorrected` and `_corrected` / `_denoised` per-channel TIFFs
        var rawTiffsByField: [Int: [Int: URL]] = [:]
        var corrTiffsByField: [Int: [Int: URL]] = [:]
        var corrStageLabel = "_corrected"
        if let pr = projRoot {
            rawTiffsByField = scanStageChannelTIFFs(projRoot: pr, stageName: "_uncorrected")
            corrTiffsByField = scanStageChannelTIFFs(projRoot: pr, stageName: "_corrected")
            if corrTiffsByField.isEmpty {
                corrTiffsByField = scanStageChannelTIFFs(projRoot: pr, stageName: "_denoised")
                corrStageLabel = "_denoised"
            }
        }

        // 3. Collect all field IDs that have BOTH raw (IMS or _uncorrected) AND processed (_corrected/_denoised)
        let candidateIDs = Set(corrTiffsByField.keys).filter { fid in
            imsByField[fid] != nil || !(rawTiffsByField[fid]?.isEmpty ?? true)
        }.sorted()

        guard !candidateIDs.isEmpty else { return nil }

        // Resolve grid layout from stitchOverlay if present, else DIPS snake grid for N tiles
        let stitchOverlay = bundle.stitchOverlay ?? discoverStitchOverlay(in: projRoot)
        let (cols, rows, posMap) = tileGridLayout(fieldIDs: candidateIDs, overlay: stitchOverlay)

        let tiles: [ProcessTileEntry] = candidateIDs.map { fid in
            let pos = posMap[fid] ?? (col: fid % max(1, cols), row: fid / max(1, cols))
            let rawMap = rawTiffsByField[fid] ?? [:]
            let hasUncorr = !rawMap.isEmpty
            return ProcessTileEntry(
                id: fid,
                label: "F\(fid)",
                gridCol: pos.col,
                gridRow: pos.row,
                isFinalStitch: false,
                rawIMSURL: imsByField[fid],
                rawChannelURLs: rawMap,
                correctedChannelURLs: corrTiffsByField[fid] ?? [:],
                rawSourceLabel: hasUncorr ? "_uncorrected" : "Raw .ims MIP",
                correctedSourceLabel: corrStageLabel
            )
        }

        // Check if we also have a Final Stitch mosaic context (either currently open OR present in `_stitched/`)
        let fusedURL: URL? = {
            if bundle.stitchOverlay != nil, let u = bundle.sourceURLs.first { return u }
            if let st = overview?.steps.first(where: { $0.step == .stitch && $0.isPresent })?.openURLs.first {
                return st
            }
            return nil
        }()

        let stitchTile: ProcessTileEntry?
        if stitchOverlay != nil && tiles.count >= 2 && fusedURL != nil {
            stitchTile = ProcessTileEntry(
                id: -1,
                label: "Final Stitch (\(cols)×\(rows))",
                gridCol: -1,
                gridRow: -1,
                isFinalStitch: true,
                rawIMSURL: nil,
                rawChannelURLs: [:],
                correctedChannelURLs: [:],
                rawSourceLabel: "Unprocessed Tiles Mosaic",
                correctedSourceLabel: "Final Stitched Mosaic"
            )
        } else {
            stitchTile = nil
        }

        // Auto-select the most relevant starting view:
        // - If user is currently viewing the stitched mosaic, start on Final Stitch (`-1`)!
        // - Else if current file matches a tile `F<n>`, start on that exact tile!
        // - Else start on the middle tile (e.g. F4) or first tile.
        let initialID: Int
        if bundle.stitchOverlay != nil, stitchTile != nil {
            initialID = -1
        } else if let name = firstURL?.lastPathComponent,
                  let fid = extractFieldID(from: name),
                  tiles.contains(where: { $0.id == fid }) {
            initialID = fid
        } else {
            initialID = tiles[tiles.count / 2].id
        }

        return ProcessExperimentContext(
            experimentName: overview?.experimentName ?? root.lastPathComponent,
            experimentRoot: root,
            tiles: tiles,
            stitchTile: stitchTile,
            gridCols: cols,
            gridRows: rows,
            initialTileID: initialID,
            physicalSizeXUm: bundle.physicalSizeXUm,
            runInfoSummary: runInfo.summary,
            gainPath: runInfo.gainPath,
            transformPath: runInfo.transformPath,
            projectionMethod: runInfo.projection,
            stitchOverlay: stitchOverlay,
            fusedURL: fusedURL
        )
    }

    // MARK: - Single Tile & Final Stitch Analysis

    public static func analyzeTile(
        _ tile: ProcessTileEntry,
        context: ProcessExperimentContext
    ) throws -> ProcessTileAnalysis {
        if tile.isFinalStitch {
            return try analyzeFinalStitch(stitchTile: tile, context: context)
        }

        // 1. Load processed (AFTER) channels
        let corrWls = tile.correctedChannelURLs.keys.sorted()
        var corrPlanes: [Int: TIFFPlane] = [:]
        for nm in corrWls {
            if let url = tile.correctedChannelURLs[nm], let p = try? TIFFReader.read(url: url) {
                corrPlanes[nm] = p
            }
        }
        guard let refCorr = corrPlanes.values.first else {
            throw FieldglassError.emptyInput
        }
        let width = refCorr.width, height = refCorr.height

        // 2. Load raw (BEFORE) channels — prefer `_uncorrected/` TIFFs, else native `.ims` MIP!
        var rawPlanes: [Int: TIFFPlane] = [:]
        for nm in corrWls {
            if let rawURL = tile.rawChannelURLs[nm], let p = try? TIFFReader.read(url: rawURL),
               p.width == width, p.height == height {
                rawPlanes[nm] = p
            }
        }
        if rawPlanes.count < corrPlanes.count, let imsURL = tile.rawIMSURL {
            if let index = try? IMSReader.inspectStack(url: imsURL),
               index.width == width, index.height == height {
                for c in 0..<index.sizeC {
                    let chName = index.channelNames[c]
                    guard let nm = chName.flatMap({ ChannelLoader.parseWavelengthNm(from: $0) }),
                          corrPlanes[nm] != nil, rawPlanes[nm] == nil else { continue }
                    if let p = try? IMSReader.readPlane(index: index, channel: c, zIndex: 0, tIndex: 0, mip: true) {
                        rawPlanes[nm] = p
                    }
                }
            }
        }

        let commonWls = corrWls.filter { rawPlanes[$0] != nil && corrPlanes[$0] != nil }
        guard !commonWls.isEmpty else {
            throw FieldglassError.fileUnreadable(tile.rawIMSURL ?? refCorr.url,
                                                 "No matching raw and corrected wavelengths found for \(tile.label).")
        }

        let cal = context.physicalSizeXUm ?? refCorr.metadata.physicalSizeXUm
        return buildAnalysis(
            tile: tile, width: width, height: height, pixelScaleToFullRes: 1.0,
            physicalSizeXUm: cal, wavelengths: commonWls,
            rawPlanes: rawPlanes, correctedPlanes: corrPlanes,
            runInfoSummary: context.runInfoSummary
        )
    }

    /// Assembles a fast preview-resolution (`~900 px`) BEFORE (uncorrected raw tiles placed in exact stitched
    /// mosaic coordinates) vs AFTER (final stitched mosaic) pair so the user can slide Before↔After
    /// across the **entire stitched 3×3 mosaic**!
    private static func analyzeFinalStitch(
        stitchTile: ProcessTileEntry,
        context: ProcessExperimentContext
    ) throws -> ProcessTileAnalysis {
        guard let overlay = context.stitchOverlay, let fusedURL = context.fusedURL else {
            throw FieldglassError.emptyInput
        }
        let fusedBundle = try ChannelLoader.load(urls: [fusedURL])
        let fullW = fusedBundle.width
        let fullH = fusedBundle.height
        let maxPreviewEdge = 920
        let scale = min(1.0, Double(maxPreviewEdge) / Double(max(fullW, fullH)))
        let pw = max(64, Int((Double(fullW) * scale).rounded()))
        let ph = max(64, Int((Double(fullH) * scale).rounded()))
        let scaleToFull = Double(fullW) / Double(pw)

        // Downsample fused AFTER planes keyed by wavelength
        var corrPlanes: [Int: TIFFPlane] = [:]
        for ch in fusedBundle.channels {
            guard let nm = ch.wavelengthNm else { continue }
            corrPlanes[nm] = downsamplePlane(ch.plane, toWidth: pw, toHeight: ph)
        }
        let wavelengths = corrPlanes.keys.sorted()
        guard !wavelengths.isEmpty else { throw FieldglassError.emptyInput }

        // Accumulate stitched Raw BEFORE mosaic from every tile in `overlay.tiles`
        var rawSums: [Int: [Float]] = [:]
        var rawWeights: [Int: [Float]] = [:]
        for nm in wavelengths {
            rawSums[nm] = [Float](repeating: 0, count: pw * ph)
            rawWeights[nm] = [Float](repeating: 0, count: pw * ph)
        }

        let tileMap = Dictionary(uniqueKeysWithValues: context.tiles.map { ($0.id, $0) })

        for placed in overlay.tiles {
            guard let entry = tileMap[placed.id] else { continue }
            var tileRawByNm: [Int: TIFFPlane] = [:]
            for nm in wavelengths {
                if let u = entry.rawChannelURLs[nm], let p = try? TIFFReader.read(url: u) {
                    tileRawByNm[nm] = p
                }
            }
            if tileRawByNm.count < wavelengths.count, let imsURL = entry.rawIMSURL {
                // Use fast ResolutionLevel 1 (512×512) MIP or full-res MIP if small — super fast across 9 tiles!
                if let idx = try? IMSReader.inspectStack(url: imsURL) {
                    for c in 0..<idx.sizeC {
                        guard let nm = idx.channelNames[c].flatMap({ ChannelLoader.parseWavelengthNm(from: $0) }),
                              wavelengths.contains(nm), tileRawByNm[nm] == nil else { continue }
                        if let p = try? readFastIMSMIP(url: imsURL, index: idx, channel: c) {
                            tileRawByNm[nm] = p
                        }
                    }
                }
            }

            // Compute exact destination rectangle in preview mosaic coordinates using normalized mosaic footprint
            let x0 = Int((placed.normX * Double(pw)).rounded())
            let y0 = Int((placed.normY * Double(ph)).rounded())
            let dstW = max(1, Int((placed.normW * Double(pw)).rounded()))
            let dstH = max(1, Int((placed.normH * Double(ph)).rounded()))

            for (nm, srcPlane) in tileRawByNm {
                let sw = srcPlane.width, sh = srcPlane.height
                guard var sumBuf = rawSums[nm], var wBuf = rawWeights[nm] else { continue }
                for dy in 0..<dstH {
                    let my = y0 + dy
                    guard my >= 0, my < ph else { continue }
                    let fy = Double(dy) / Double(max(1, dstH - 1))
                    let wy = Float(min(1.0, min(fy, 1.0 - fy) * 8.0 + 0.05))
                    let sy = min(sh - 1, max(0, Int((Double(dy) + 0.5) * Double(sh) / Double(dstH))))
                    let sRow = sy * sw
                    let mRow = my * pw
                    for dx in 0..<dstW {
                        let mx = x0 + dx
                        guard mx >= 0, mx < pw else { continue }
                        let fx = Double(dx) / Double(max(1, dstW - 1))
                        let w = wy * Float(min(1.0, min(fx, 1.0 - fx) * 8.0 + 0.05))
                        let sx = min(sw - 1, max(0, Int((Double(dx) + 0.5) * Double(sw) / Double(dstW))))
                        sumBuf[mRow + mx] += Float(srcPlane.pixels[sRow + sx]) * w
                        wBuf[mRow + mx] += w
                    }
                }
                rawSums[nm] = sumBuf
                rawWeights[nm] = wBuf
            }
        }

        var rawPlanes: [Int: TIFFPlane] = [:]
        for nm in wavelengths {
            guard let sumBuf = rawSums[nm], let wBuf = rawWeights[nm], let cPlane = corrPlanes[nm] else { continue }
            var pixels = [UInt16](repeating: 0, count: pw * ph)
            for i in 0..<(pw * ph) {
                if wBuf[i] > 0 {
                    pixels[i] = UInt16(clamping: Int((sumBuf[i] / wBuf[i]).rounded()))
                }
            }
            rawPlanes[nm] = TIFFPlane(url: fusedURL, metadata: cPlane.metadata, pixels: pixels)
        }

        // Compute pure per-tile Huber IRLS stitching shift vectors (`solved - nominal`), strictly separate from CA!
        let stitchVecs: [StitchTileShiftVector] = overlay.tiles.map { t in
            StitchTileShiftVector(
                id: t.id,
                normX: t.normX + t.normW * 0.5,
                normY: t.normY + t.normH * 0.5,
                dxPx: t.solvedX - t.nominalX,
                dyPx: t.solvedY - t.nominalY
            )
        }.sorted { $0.id < $1.id }

        return buildAnalysis(
            tile: stitchTile, width: pw, height: ph, pixelScaleToFullRes: scaleToFull,
            physicalSizeXUm: context.physicalSizeXUm ?? fusedBundle.physicalSizeXUm,
            wavelengths: wavelengths, rawPlanes: rawPlanes, correctedPlanes: corrPlanes,
            runInfoSummary: context.runInfoSummary,
            stitchVectors: stitchVecs
        )
    }

    private static func buildAnalysis(
        tile: ProcessTileEntry,
        width: Int,
        height: Int,
        pixelScaleToFullRes: Double,
        physicalSizeXUm: Double?,
        wavelengths: [Int],
        rawPlanes: [Int: TIFFPlane],
        correctedPlanes: [Int: TIFFPlane],
        runInfoSummary: String?,
        stitchVectors: [StitchTileShiftVector] = []
    ) -> ProcessTileAnalysis {
        let nmSet = Set(wavelengths)
        let farRedMagenta = nmSet.contains(405) && nmSet.contains(488) && !nmSet.contains(561) && !nmSet.contains(594)
        var usedTints = Set<ChannelTint>()
        var tints: [Int: ChannelTint] = [:]
        for (i, nm) in wavelengths.enumerated() {
            var tint: ChannelTint
            if farRedMagenta && [637, 640, 647].contains(nm) && !usedTints.contains(.magenta) {
                tint = .magenta
            } else {
                tint = ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: i)
                if usedTints.contains(tint) { tint = ChannelTint.presets.first { !usedTints.contains($0) } ?? tint }
            }
            usedTints.insert(tint)
            tints[nm] = tint
        }

        var rawWindows: [Int: (black: UInt16, white: UInt16)] = [:]
        var corrWindows: [Int: (black: UInt16, white: UInt16)] = [:]
        var metrics: [ProcessChannelMetrics] = []
        var ffcGrids: [Int: [[Float]]] = [:]

        for nm in wavelengths {
            guard let raw = rawPlanes[nm], let corr = correctedPlanes[nm] else { continue }
            let rawStats = HistogramMath.computeStats(pixels: raw.pixels)
            let corrStats = HistogramMath.computeStats(pixels: corr.pixels)
            rawWindows[nm] = HistogramMath.defaultWindow(for: rawStats)
            corrWindows[nm] = HistogramMath.defaultWindow(for: corrStats)

            let reg = measureShiftAndGain(
                raw: raw.pixels, corr: corr.pixels, width: width, height: height,
                pixelScaleToFullRes: pixelScaleToFullRes
            )
            ffcGrids[nm] = reg.gainGrid
            let magPx = hypot(reg.dxFull, reg.dyFull)
            let magNm = physicalSizeXUm.map { magPx * $0 * 1000.0 }
            let cornerMagPx = reg.maxCornerShiftPx
            let cornerMagNm = physicalSizeXUm.map { cornerMagPx * $0 * 1000.0 }
            metrics.append(ProcessChannelMetrics(
                wavelengthNm: nm,
                label: "\(nm) nm",
                tint: tints[nm] ?? .green,
                shiftX: reg.dxFull,
                shiftY: reg.dyFull,
                shiftMagnitudePx: magPx,
                shiftMagnitudeNm: magNm,
                maxCornerShiftPx: cornerMagPx,
                maxCornerShiftNm: cornerMagNm,
                scaleChangePercent: reg.scaleChangePercent,
                znccBefore: reg.znccBefore,
                znccAfter: reg.znccAfter,
                estimatedDarkOffset: reg.darkOffset,
                ffcFitR2: reg.ffcFitR2,
                centerGain: reg.centerGain,
                cornerGain: reg.cornerGain,
                cornerToCenterRatio: reg.cornerToCenterRatio,
                meanRaw: reg.meanRaw,
                meanCorrected: reg.meanCorrected,
                meanIntensityRatio: reg.meanRaw > 1e-6 ? reg.meanCorrected / reg.meanRaw : 1.0,
                localVectors: reg.localVectors
            ))
        }

        // On Final Stitch, decouple any shared mosaic/stitch residual from pure per-channel Chromatic Aberration (CA)
        // by subtracting the reference channel (488 nm, else median across channels) at each 3×3 sample point!
        if tile.isFinalStitch && metrics.count >= 2 {
            let refMetric = metrics.first { $0.wavelengthNm == 488 } ?? metrics[metrics.count / 2]
            let refByID = Dictionary(uniqueKeysWithValues: refMetric.localVectors.map { ($0.id, $0) })
            metrics = metrics.map { m in
                let pureVecs: [LocalShiftVector] = m.localVectors.map { v in
                    let rv = refByID[v.id]
                    let dx = v.dx - (rv?.dx ?? 0)
                    let dy = v.dy - (rv?.dy ?? 0)
                    return LocalShiftVector(id: v.id, gx: v.gx, gy: v.gy, normX: v.normX, normY: v.normY,
                                            dx: dx, dy: dy, confidence: v.confidence)
                }
                let pureDX = m.shiftX - refMetric.shiftX
                let pureDY = m.shiftY - refMetric.shiftY
                let magPx = hypot(pureDX, pureDY)
                let cornerPx = pureVecs.map(\.magnitudePx).max() ?? magPx
                return ProcessChannelMetrics(
                    wavelengthNm: m.wavelengthNm, label: m.label, tint: m.tint,
                    shiftX: pureDX, shiftY: pureDY,
                    shiftMagnitudePx: magPx,
                    shiftMagnitudeNm: physicalSizeXUm.map { magPx * $0 * 1000.0 },
                    maxCornerShiftPx: cornerPx,
                    maxCornerShiftNm: physicalSizeXUm.map { cornerPx * $0 * 1000.0 },
                    scaleChangePercent: m.scaleChangePercent - refMetric.scaleChangePercent,
                    znccBefore: m.znccBefore, znccAfter: m.znccAfter,
                    estimatedDarkOffset: m.estimatedDarkOffset, ffcFitR2: m.ffcFitR2,
                    centerGain: m.centerGain, cornerGain: m.cornerGain,
                    cornerToCenterRatio: m.cornerToCenterRatio,
                    meanRaw: m.meanRaw, meanCorrected: m.meanCorrected,
                    meanIntensityRatio: m.meanIntensityRatio,
                    localVectors: pureVecs
                )
            }
        }

        return ProcessTileAnalysis(
            tile: tile, width: width, height: height, pixelScaleToFullRes: pixelScaleToFullRes,
            physicalSizeXUm: physicalSizeXUm, wavelengths: wavelengths,
            rawPlanes: rawPlanes, correctedPlanes: correctedPlanes,
            rawWindows: rawWindows, correctedWindows: corrWindows,
            metrics: metrics, stitchVectors: stitchVectors, ffcGainGrids: ffcGrids, runInfoSummary: runInfoSummary
        )
    }

    // MARK: - Gradient-ZNCC Subpixel Affine CA + Dark-Offset-Subtracted 2D Quadratic FFC

    private struct ShiftAndGainResult {
        let dxFull: Double
        let dyFull: Double
        let maxCornerShiftPx: Double
        let scaleChangePercent: Double
        let znccBefore: Double
        let znccAfter: Double
        let darkOffset: Double
        let ffcFitR2: Double
        let centerGain: Double
        let cornerGain: Double
        let cornerToCenterRatio: Double
        let meanRaw: Double
        let meanCorrected: Double
        let gainGrid: [[Float]]
        let localVectors: [LocalShiftVector]
    }

    /// Computes a fast L1 gradient-magnitude image `|∂I/∂x| + |∂I/∂y|` — invariant to both
    /// camera dark offset and smooth flat-field vignetting so CA registration measures pure geometry.
    private static func gradientMagnitude(_ pixels: [UInt16], w: Int, h: Int) -> [Float] {
        var grad = [Float](repeating: 0, count: w * h)
        pixels.withUnsafeBufferPointer { src in
            grad.withUnsafeMutableBufferPointer { dst in
                for y in 1..<(h - 1) {
                    let row = y * w
                    let prevRow = (y - 1) * w
                    for x in 1..<(w - 1) {
                        let c = Int(src[row + x])
                        let gx = abs(c - Int(src[row + x - 1]))
                        let gy = abs(c - Int(src[prevRow + x]))
                        dst[row + x] = Float(gx + gy)
                    }
                }
            }
        }
        return grad
    }

    private static func measureShiftAndGain(
        raw: [UInt16], corr: [UInt16], width: Int, height: Int, pixelScaleToFullRes: Double
    ) -> ShiftAndGainResult {
        var sumR = 0.0, sumC = 0.0, valid = 0.0
        for i in stride(from: 0, to: raw.count, by: 4) {
            if raw[i] > 0 && corr[i] > 0 {
                sumR += Double(raw[i])
                sumC += Double(corr[i])
                valid += 1
            }
        }
        let meanRaw = valid > 0 ? sumR / valid : 0
        let meanCorr = valid > 0 ? sumC / valid : 0

        // 1. Gradient-magnitude images: 100% invariant to FFC illumination shading & dark offset!
        let gradRaw = gradientMagnitude(raw, w: width, h: height)
        let gradCorr = gradientMagnitude(corr, w: width, h: height)

        // Coarse search on 256-px downsampled gradient images
        let dsStep = max(1, min(width, height) / 256)
        let dw = width / dsStep
        let dh = height / dsStep
        var dsRaw = [Float](repeating: 0, count: dw * dh)
        var dsCorr = [Float](repeating: 0, count: dw * dh)
        for y in 0..<dh {
            let sy = y * dsStep * width
            let dy = y * dw
            for x in 0..<dw {
                dsRaw[dy + x] = gradRaw[sy + x * dsStep]
                dsCorr[dy + x] = gradCorr[sy + x * dsStep]
            }
        }

        let zncc0 = zncc(a: dsRaw, b: dsCorr, w: dw, h: dh, dx: 0, dy: 0)
        let maxShiftDS = max(2, Int(ceil(12.0 / Double(dsStep))))
        var bestDX = 0, bestDY = 0, bestScore = zncc0
        for sy in -maxShiftDS...maxShiftDS {
            for sx in -maxShiftDS...maxShiftDS {
                let s = zncc(a: dsRaw, b: dsCorr, w: dw, h: dh, dx: sx, dy: sy)
                if s > bestScore { bestScore = s; bestDX = sx; bestDY = sy }
            }
        }

        // Full-res gradient refinement around coarse shift
        let baseX = bestDX * dsStep
        let baseY = bestDY * dsStep
        let refineR = min(dsStep + 2, 5)
        var refX = baseX, refY = baseY
        var refScore = znccFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, dx: refX, dy: refY, stride: 2)
        for sy in (baseY - refineR)...(baseY + refineR) {
            for sx in (baseX - refineR)...(baseX + refineR) {
                let s = znccFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, dx: sx, dy: sy, stride: 2)
                if s > refScore { refScore = s; refX = sx; refY = sy }
            }
        }
        let xm = znccFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, dx: refX - 1, dy: refY, stride: 2)
        let xp = znccFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, dx: refX + 1, dy: refY, stride: 2)
        let ym = znccFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, dx: refX, dy: refY - 1, stride: 2)
        let yp = znccFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, dx: refX, dy: refY + 1, stride: 2)
        let globalDX = Double(refX) + parabolicOffset(left: xm, center: refScore, right: xp)
        let globalDY = Double(refY) + parabolicOffset(left: ym, center: refScore, right: yp)

        // 2. 3×3 local gradient-ZNCC shifts (directly measures radial lateral chromatic magnification & rotation!)
        var localVecs: [LocalShiftVector] = []
        let patchW = width / 3
        let patchH = height / 3
        for gy in 0..<3 {
            for gx in 0..<3 {
                let x0 = gx * patchW
                let y0 = gy * patchH
                var lx = refX, ly = refY
                var ls = -2.0
                for dy in (refY - 5)...(refY + 5) {
                    for dx in (refX - 5)...(refX + 5) {
                        let s = znccPatchFloat(raw: gradRaw, corr: gradCorr, w: width, h: height,
                                               x0: x0, y0: y0, pw: patchW, ph: patchH, dx: dx, dy: dy, stride: 3)
                        if s > ls { ls = s; lx = dx; ly = dy }
                    }
                }
                let lxm = znccPatchFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, x0: x0, y0: y0, pw: patchW, ph: patchH, dx: lx - 1, dy: ly, stride: 3)
                let lxp = znccPatchFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, x0: x0, y0: y0, pw: patchW, ph: patchH, dx: lx + 1, dy: ly, stride: 3)
                let lym = znccPatchFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, x0: x0, y0: y0, pw: patchW, ph: patchH, dx: lx, dy: ly - 1, stride: 3)
                let lyp = znccPatchFloat(raw: gradRaw, corr: gradCorr, w: width, h: height, x0: x0, y0: y0, pw: patchW, ph: patchH, dx: lx, dy: ly + 1, stride: 3)
                let pdx = Double(lx) + parabolicOffset(left: lxm, center: ls, right: lxp)
                let pdy = Double(ly) + parabolicOffset(left: lym, center: ls, right: lyp)
                localVecs.append(LocalShiftVector(
                    id: gy * 3 + gx, gx: gx, gy: gy,
                    normX: (Double(gx) + 0.5) / 3.0,
                    normY: (Double(gy) + 0.5) / 3.0,
                    dx: pdx * pixelScaleToFullRes,
                    dy: pdy * pixelScaleToFullRes,
                    confidence: max(0, ls)
                ))
            }
        }

        // Fit weighted 2D affine model `dx(xn, yn) = tx + a*xn + b*yn`, `dy(xn, yn) = ty + c*xn + d*yn`
        // where xn, yn in [-1, 1], giving accurate per-pixel warp for FFC & true radial scale %!
        let (ax, ay) = fitAffineShifts(vectors: localVecs, fallbackDX: globalDX * pixelScaleToFullRes, fallbackDY: globalDY * pixelScaleToFullRes)
        // Average isotropic radial scale change across width & height (in percent)
        let fullW = Double(width) * pixelScaleToFullRes
        let fullH = Double(height) * pixelScaleToFullRes
        let scalePct = 0.5 * ((2.0 * ax[1] / max(1, fullW)) + (2.0 * ay[2] / max(1, fullH))) * 100.0
        let affineCorners: [(Double, Double)] = [(-1.0, -1.0), (1.0, -1.0), (-1.0, 1.0), (1.0, 1.0)]
        var maxCornerShift = hypot(globalDX * pixelScaleToFullRes, globalDY * pixelScaleToFullRes)
        for (cx, cy) in affineCorners {
            let dx = ax[0] + ax[1] * cx + ax[2] * cy
            let dy = ay[0] + ay[1] * cx + ay[2] * cy
            maxCornerShift = max(maxCornerShift, hypot(dx, dy))
        }

        // 3. True physical Flat-Field Correction (FFC) fit:
        //    `I_corr(x, y) = g(x, y) * (I_raw_aligned(x, y) - B_dark)`
        //    where `g(x, y) = c0 + c1*xn + c2*yn + c3*xn^2 + c4*xn*yn + c5*yn^2` is a smooth 2D optical surface.
        //    Subtracting `B_dark` eliminates cell/signal bleed-through completely!
        let sampleStep = max(2, min(width, height) / 160)
        var sR: [Double] = []
        var sC: [Double] = []
        var sX: [Double] = []
        var sY: [Double] = []
        let margin = max(8, Int(ceil(maxCornerShift / max(1e-6, pixelScaleToFullRes))) + 2)
        let invScale = 1.0 / max(1e-6, pixelScaleToFullRes)

        if height > margin * 2 && width > margin * 2 {
            sR.reserveCapacity(((height - 2 * margin) / sampleStep + 1) * ((width - 2 * margin) / sampleStep + 1))
            for y in Swift.stride(from: margin, to: height - margin, by: sampleStep) {
                let yn = (Double(y) - Double(height) * 0.5) / max(1.0, Double(height) * 0.5)
                let cRow = y * width
                for x in Swift.stride(from: margin, to: width - margin, by: sampleStep) {
                    let xn = (Double(x) - Double(width) * 0.5) / max(1.0, Double(width) * 0.5)
                    let shiftXLocal = (ax[0] + ax[1] * xn + ax[2] * yn) * invScale
                    let shiftYLocal = (ay[0] + ay[1] * xn + ay[2] * yn) * invScale
                    let rx = Double(x) - shiftXLocal
                    let ry = Double(y) - shiftYLocal
                    guard rx >= 1, ry >= 1, rx < Double(width - 2), ry < Double(height - 2) else { continue }
                    let cv = Double(corr[cRow + x])
                    // Bilinear sample of aligned raw image
                    let ix = Int(floor(rx)), iy = Int(floor(ry))
                    let fx = rx - Double(ix), fy = ry - Double(iy)
                    let r00 = Double(raw[iy * width + ix])
                    let r10 = Double(raw[iy * width + ix + 1])
                    let r01 = Double(raw[(iy + 1) * width + ix])
                    let r11 = Double(raw[(iy + 1) * width + ix + 1])
                    let rv = (r00 * (1 - fx) + r10 * fx) * (1 - fy) + (r01 * (1 - fx) + r11 * fx) * fy
                    guard rv > 1 && cv > 0 && rv < 65500 && cv < 65500 else { continue }
                    sR.append(rv); sC.append(cv); sX.append(xn); sY.append(yn)
                }
            }
        }

        // Initial global linear regression `C = a * R + b` -> `B_dark = -b / a`
        var bDark = 0.0
        if sR.count >= 64 {
            let n = Double(sR.count)
            var mr = 0.0, mc = 0.0
            for i in sR.indices { mr += sR[i]; mc += sC[i] }
            mr /= n; mc /= n
            var num = 0.0, den = 0.0
            for i in sR.indices {
                let dr = sR[i] - mr
                num += dr * (sC[i] - mc)
                den += dr * dr
            }
            if den > 1e-6 {
                let slope = max(0.05, num / den)
                let intercept = mc - slope * mr
                bDark = max(0, min(mr * 0.98, -intercept / slope))
            }
        }

        // Alternating least squares (4 iterations): solve 6×6 quadratic surface `g(xn, yn)` & refine `B_dark`
        var coef = [1.0, 0.0, 0.0, 0.0, 0.0, 0.0]
        var r2 = 0.0
        if sR.count >= 64 {
            for _ in 0..<4 {
                var ata = [Double](repeating: 0, count: 36)
                var atb = [Double](repeating: 0, count: 6)
                for i in sR.indices {
                    let rn = sR[i] - bDark
                    let x = sX[i], y = sY[i]
                    let phi: [Double] = [rn, rn * x, rn * y, rn * x * x, rn * x * y, rn * y * y]
                    let target = sC[i]
                    for rIdx in 0..<6 {
                        atb[rIdx] += phi[rIdx] * target
                        for cIdx in rIdx..<6 {
                            ata[rIdx * 6 + cIdx] += phi[rIdx] * phi[cIdx]
                        }
                    }
                }
                for rIdx in 0..<6 {
                    for cIdx in 0..<rIdx { ata[rIdx * 6 + cIdx] = ata[cIdx * 6 + rIdx] }
                    ata[rIdx * 6 + rIdx] += 1e-6 // tiny Tikhonov ridge for numerical stability
                }
                if let solved = solveLinearSystem(matrix: ata, rhs: atb, n: 6), solved[0] > 0.02, solved[0] < 50 {
                    coef = solved
                }
                // Re-estimate B_dark holding g(x,y) fixed: C = g*(R - B_dark) -> B_dark = sum(g*(g*R - C)) / sum(g^2)
                var bNum = 0.0, bDen = 0.0
                for i in sR.indices {
                    let x = sX[i], y = sY[i]
                    let g = coef[0] + coef[1]*x + coef[2]*y + coef[3]*x*x + coef[4]*x*y + coef[5]*y*y
                    guard g > 0.02 && g < 50 else { continue }
                    bNum += g * (g * sR[i] - sC[i])
                    bDen += g * g
                }
                if bDen > 1e-6 {
                    let nextB = bNum / bDen
                    if nextB.isFinite { bDark = max(0, min(20000, nextB)) }
                }
            }

            // Compute exact R² goodness-of-fit of the physical FFC surface
            let meanC = sC.reduce(0, +) / Double(sC.count)
            var ssRes = 0.0, ssTot = 0.0
            for i in sR.indices {
                let x = sX[i], y = sY[i]
                let g = coef[0] + coef[1]*x + coef[2]*y + coef[3]*x*x + coef[4]*x*y + coef[5]*y*y
                let pred = g * (sR[i] - bDark)
                let err = sC[i] - pred
                ssRes += err * err
                let dc = sC[i] - meanC
                ssTot += dc * dc
            }
            r2 = ssTot > 1e-9 ? max(0, min(1, 1.0 - ssRes / ssTot)) : 0
        }

        // Evaluate the smooth 16×16 physical FFC surface (pure optics — ZERO cell/signal artifacts!)
        let gSize = 16
        func evalFFC(_ xn: Double, _ yn: Double) -> Double {
            let v = coef[0] + coef[1]*xn + coef[2]*yn + coef[3]*xn*xn + coef[4]*xn*yn + coef[5]*yn*yn
            return max(0.05, min(20.0, v))
        }
        var rawGrid = [[Float]](repeating: [Float](repeating: 1.0, count: gSize), count: gSize)
        for gy in 0..<gSize {
            let yn = (Double(gy) + 0.5) / Double(gSize) * 2.0 - 1.0
            for gx in 0..<gSize {
                let xn = (Double(gx) + 0.5) / Double(gSize) * 2.0 - 1.0
                rawGrid[gy][gx] = Float(evalFFC(xn, yn))
            }
        }

        let centerGain = evalFFC(0, 0)
        let corners = [(-1.0, -1.0), (1.0, -1.0), (-1.0, 1.0), (1.0, 1.0)].map { evalFFC($0.0, $0.1) }
        let cornerGain = corners.reduce(0, +) / Double(corners.count)
        let cornerToCenter = centerGain > 1e-6 ? cornerGain / centerGain : 1.0

        // Normalize heatmap relative to center optical gain (`1.0` at center -> corners glow amber/gold by true FFC boost!)
        let refGain = Float(max(0.05, centerGain))
        let normGrid = rawGrid.map { row in row.map { $0 / refGain } }

        return ShiftAndGainResult(
            dxFull: ax[0],
            dyFull: ay[0],
            maxCornerShiftPx: maxCornerShift,
            scaleChangePercent: scalePct,
            znccBefore: zncc0,
            znccAfter: refScore,
            darkOffset: bDark,
            ffcFitR2: r2,
            centerGain: centerGain,
            cornerGain: cornerGain,
            cornerToCenterRatio: cornerToCenter,
            meanRaw: meanRaw,
            meanCorrected: meanCorr,
            gainGrid: normGrid,
            localVectors: localVecs
        )
    }

    /// Weighted least squares 3×3 fit for `dx(xn, yn) = c0 + c1*xn + c2*yn` and `dy(xn, yn) = d0 + d1*xn + d2*yn`.
    private static func fitAffineShifts(
        vectors: [LocalShiftVector], fallbackDX: Double, fallbackDY: Double
    ) -> ([Double], [Double]) {
        var ata = [Double](repeating: 0, count: 9)
        var bx = [Double](repeating: 0, count: 3)
        var by = [Double](repeating: 0, count: 3)
        var totalW = 0.0
        for v in vectors {
            let w = max(0.02, v.confidence * v.confidence)
            let xn = v.normX * 2.0 - 1.0
            let yn = v.normY * 2.0 - 1.0
            let p = [1.0, xn, yn]
            totalW += w
            for r in 0..<3 {
                bx[r] += w * p[r] * v.dx
                by[r] += w * p[r] * v.dy
                for c in 0..<3 { ata[r * 3 + c] += w * p[r] * p[c] }
            }
        }
        for i in 0..<3 { ata[i * 3 + i] += 1e-5 }
        guard totalW > 0.1,
              let sx = solveLinearSystem(matrix: ata, rhs: bx, n: 3),
              let sy = solveLinearSystem(matrix: ata, rhs: by, n: 3) else {
            return ([fallbackDX, 0, 0], [fallbackDY, 0, 0])
        }
        return (sx, sy)
    }

    /// Small dense Gaussian elimination with partial pivoting (for 3×3 affine & 6×6 quadratic FFC fits).
    private static func solveLinearSystem(matrix: [Double], rhs: [Double], n: Int) -> [Double]? {
        var a = matrix
        var b = rhs
        for col in 0..<n {
            var pivot = col
            var best = abs(a[col * n + col])
            for row in (col + 1)..<n {
                let v = abs(a[row * n + col])
                if v > best { best = v; pivot = row }
            }
            guard best > 1e-12 else { return nil }
            if pivot != col {
                for j in col..<n { a.swapAt(col * n + j, pivot * n + j) }
                b.swapAt(col, pivot)
            }
            let diag = a[col * n + col]
            for row in (col + 1)..<n {
                let factor = a[row * n + col] / diag
                if factor == 0 { continue }
                for j in col..<n { a[row * n + j] -= factor * a[col * n + j] }
                b[row] -= factor * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for j in (row + 1)..<n { sum -= a[row * n + j] * x[j] }
            x[row] = sum / a[row * n + row]
        }
        return x
    }

    private static func znccFloat(raw: [Float], corr: [Float], w: Int, h: Int, dx: Int, dy: Int, stride step: Int) -> Double {
        let x0 = max(2, dx + 2), x1 = min(w - 2, w + dx - 2)
        let y0 = max(2, dy + 2), y1 = min(h - 2, h + dy - 2)
        guard x1 > x0 + 16, y1 > y0 + 16 else { return -1 }
        var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, n = 0.0
        for y in Swift.stride(from: y0, to: y1, by: step) {
            let cRow = y * w
            let rRow = (y - dy) * w
            for x in Swift.stride(from: x0, to: x1, by: step) {
                let va = Double(raw[rRow + (x - dx)])
                let vb = Double(corr[cRow + x])
                if va == 0 && vb == 0 { continue }
                sa += va; sb += vb
                saa += va * va; sbb += vb * vb; sab += va * vb
                n += 1
            }
        }
        guard n > 16 else { return -1 }
        let cov = sab - (sa * sb) / n
        let va = saa - (sa * sa) / n
        let vb = sbb - (sb * sb) / n
        return cov / sqrt(max(va * vb, 1e-12))
    }

    private static func znccPatchFloat(
        raw: [Float], corr: [Float], w: Int, h: Int,
        x0: Int, y0: Int, pw: Int, ph: Int, dx: Int, dy: Int, stride step: Int
    ) -> Double {
        let ax0 = max(max(2, x0), dx + 2), ax1 = min(min(w - 2, x0 + pw), w + dx - 2)
        let ay0 = max(max(2, y0), dy + 2), ay1 = min(min(h - 2, y0 + ph), h + dy - 2)
        guard ax1 > ax0 + 8, ay1 > ay0 + 8 else { return -1 }
        var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, n = 0.0
        for y in Swift.stride(from: ay0, to: ay1, by: step) {
            let cRow = y * w
            let rRow = (y - dy) * w
            for x in Swift.stride(from: ax0, to: ax1, by: step) {
                let va = Double(raw[rRow + (x - dx)])
                let vb = Double(corr[cRow + x])
                if va == 0 && vb == 0 { continue }
                sa += va; sb += vb
                saa += va * va; sbb += vb * vb; sab += va * vb
                n += 1
            }
        }
        guard n > 16 else { return -1 }
        let cov = sab - (sa * sb) / n
        let va = saa - (sa * sa) / n
        let vb = sbb - (sb * sb) / n
        return cov / sqrt(max(va * vb, 1e-12))
    }

    private static func parabolicOffset(left: Double, center: Double, right: Double) -> Double {
        let denom = left - 2 * center + right
        guard abs(denom) > 1e-9 else { return 0 }
        return min(max(0.5 * (left - right) / denom, -0.5), 0.5)
    }

    private static func zncc(a: [Float], b: [Float], w: Int, h: Int, dx: Int, dy: Int) -> Double {
        let x0 = max(0, dx), x1 = min(w, w + dx)
        let y0 = max(0, dy), y1 = min(h, h + dy)
        guard x1 > x0 + 8, y1 > y0 + 8 else { return -1 }
        var sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0, n = 0.0
        for y in y0..<y1 {
            let bRow = y * w
            let aRow = (y - dy) * w
            for x in x0..<x1 {
                let va = Double(a[aRow + (x - dx)])
                let vb = Double(b[bRow + x])
                if va == 0 && vb == 0 { continue }
                sa += va; sb += vb
                saa += va * va; sbb += vb * vb; sab += va * vb
                n += 1
            }
        }
        guard n > 16 else { return -1 }
        let cov = sab - (sa * sb) / n
        let va = saa - (sa * sa) / n
        let vb = sbb - (sb * sb) / n
        let denom = sqrt(max(va * vb, 1e-12))
        return cov / denom
    }

    // MARK: - Interactive Preview Rendering (Curtain / Morph / Anaglyph / FFC Gain + Vectors)

    public static func renderPreview(
        analysis: ProcessTileAnalysis,
        mode: ProcessViewMode,
        slider: Double,
        selectedWavelength: Int?,
        maxEdge: Int = 780
    ) -> CGImage? {
        let srcW = analysis.width
        let srcH = analysis.height
        guard srcW > 0, srcH > 0 else { return nil }
        let ratio = min(1.0, Double(maxEdge) / Double(max(srcW, srcH)))
        let w = max(1, Int((Double(srcW) * ratio).rounded()))
        let h = max(1, Int((Double(srcH) * ratio).rounded()))
        let t = Float(min(max(slider, 0), 1))

        let activeWls: [Int]
        if let sel = selectedWavelength, analysis.wavelengths.contains(sel) {
            activeWls = [sel]
        } else {
            activeWls = analysis.wavelengths
        }
        guard !activeWls.isEmpty else { return nil }

        let tintMap = Dictionary(uniqueKeysWithValues: analysis.metrics.map { ($0.wavelengthNm, $0.tint) })
        let singleChannel = activeWls.count == 1

        // Precompute source column lookup
        let cols = (0..<w).map { min(srcW - 1, (2 * $0 + 1) * srcW / (2 * w)) }
        let curtainX = Int((Double(w) * Double(t)).rounded())

        // Precompute active channel buffers
        struct LayerInfo {
            let nm: Int
            let raw: [UInt16]
            let corr: [UInt16]
            let rLo: Float
            let rInv: Float
            let cLo: Float
            let cInv: Float
            let tint: SIMD3<Float>
            let gainGrid: [[Float]]?
        }

        let layers: [LayerInfo] = activeWls.compactMap { nm in
            guard let rp = analysis.rawPlanes[nm], let cp = analysis.correctedPlanes[nm] else { return nil }
            let rw = analysis.rawWindows[nm] ?? (0, 65535)
            let cw = analysis.correctedWindows[nm] ?? (0, 65535)
            let tintObj = tintMap[nm] ?? .green
            // In single-channel mode, use crisp channel tint (or neutral white for Anaglyph)
            let rgb = SIMD3<Float>(tintObj.r, tintObj.g, tintObj.b)
            return LayerInfo(
                nm: nm, raw: rp.pixels, corr: cp.pixels,
                rLo: Float(rw.black), rInv: 1.0 / Float(max(1, Int(rw.white) - Int(rw.black))),
                cLo: Float(cw.black), cInv: 1.0 / Float(max(1, Int(cw.white) - Int(cw.black))),
                tint: rgb,
                gainGrid: analysis.ffcGainGrids[nm]
            )
        }
        guard !layers.isEmpty else { return nil }

        var rgba = Data(count: w * h * 4)
        rgba.withUnsafeMutableBytes { buf in
            let out = buf.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            for y in 0..<h {
                let sy = min(srcH - 1, (2 * y + 1) * srcH / (2 * h))
                let sRow = sy * srcW
                let dRow = y * w
                let normY = Float(y) / Float(max(1, h - 1))
                for x in 0..<w {
                    let sIdx = sRow + cols[x]
                    var rgb = SIMD3<Float>.zero

                    switch mode {
                    case .curtain:
                        // Left of curtain = Corrected, Right = Raw so 0% = 100% Raw, 50% = Half/Half, 100% = 100% Corrected!
                        let useAfter = x < curtainX
                        for l in layers {
                            let v = useAfter
                                ? min(1, max(0, (Float(l.corr[sIdx]) - l.cLo) * l.cInv))
                                : min(1, max(0, (Float(l.raw[sIdx]) - l.rLo) * l.rInv))
                            rgb += l.tint * v
                        }
                        if abs(x - curtainX) <= 1 {
                            rgb = abs(x - curtainX) == 0 ? SIMD3(1, 1, 1) : rgb * 0.45
                        }

                    case .blend:
                        for l in layers {
                            let vr = min(1, max(0, (Float(l.raw[sIdx]) - l.rLo) * l.rInv))
                            let vc = min(1, max(0, (Float(l.corr[sIdx]) - l.cLo) * l.cInv))
                            let v = vr * (1 - t) + vc * t
                            rgb += l.tint * v
                        }

                    case .anaglyph:
                        // Cyan = Raw BEFORE, Magenta = Corrected AFTER. Overlap is clean white; shift pops in cyan/magenta!
                        var rawLum: Float = 0
                        var corrLum: Float = 0
                        for l in layers {
                            let vr = min(1, max(0, (Float(l.raw[sIdx]) - l.rLo) * l.rInv))
                            let vc = min(1, max(0, (Float(l.corr[sIdx]) - l.cLo) * l.cInv))
                            rawLum = max(rawLum, vr)
                            corrLum = max(corrLum, vc)
                        }
                        // Slider biases balance between Raw (0%) and Corrected (100%); at 50% both are 1.0!
                        let rawW = min(1.0, (1.0 - t) * 2.0)
                        let corrW = min(1.0, t * 2.0)
                        let cyan = SIMD3<Float>(0.10, 0.92, 1.0) * (rawLum * rawW)
                        let mag  = SIMD3<Float>(1.0, 0.16, 0.82) * (corrLum * corrW)
                        rgb = cyan + mag

                    case .ffcGain:
                        // Fluorescence base + smooth bilinear 16×16 FFC gain heatmap overlaid by slider opacity `t`
                        for l in layers {
                            let vc = min(1, max(0, (Float(l.corr[sIdx]) - l.cLo) * l.cInv))
                            rgb += (singleChannel ? SIMD3<Float>(repeating: vc) : l.tint * vc)
                        }
                        let normX = Float(x) / Float(max(1, w - 1))
                        var avgGain: Float = 0
                        var gCount: Float = 0
                        for l in layers {
                            if let g = l.gainGrid {
                                avgGain += sampleGainGrid(g, normX: normX, normY: normY)
                                gCount += 1
                            }
                        }
                        let gain = gCount > 0 ? avgGain / gCount : 1.0
                        let heat = ffcGainColor(gain)
                        rgb = rgb * (1.0 - t * 0.78) + heat * (t * 0.78)
                    }

                    let clamped = simd_clamp(rgb, .zero, SIMD3(repeating: 1))
                    out[dRow + x] = SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
                }
            }
        }

        guard let provider = CGDataProvider(data: rgba as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(
            width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private static func sampleGainGrid(_ grid: [[Float]], normX: Float, normY: Float) -> Float {
        let gh = grid.count
        guard gh > 0, let gw = grid.first?.count, gw > 0 else { return 1.0 }
        let fx = min(max(normX * Float(gw - 1), 0), Float(gw - 1))
        let fy = min(max(normY * Float(gh - 1), 0), Float(gh - 1))
        let x0 = Int(floor(fx)), y0 = Int(floor(fy))
        let x1 = min(gw - 1, x0 + 1), y1 = min(gh - 1, y0 + 1)
        let tx = fx - Float(x0), ty = fy - Float(y0)
        let a = grid[y0][x0], b = grid[y0][x1]
        let c = grid[y1][x0], d = grid[y1][x1]
        return (a * (1 - tx) + b * tx) * (1 - ty) + (c * (1 - tx) + d * tx) * ty
    }

    /// Diverging FFC gain palette: cool blue (< 0.6×), deep obsidian (1.0×), amber/gold (1.6×), hot white-orange (≥ 2.4×).
    private static func ffcGainColor(_ gain: Float) -> SIMD3<Float> {
        // Map log2(gain) in [-1.0, +1.2] -> [0, 1]
        let lv = log2(max(gain, 0.25))
        if lv < 0 {
            let k = min(1, max(0, -lv / 1.0))
            return SIMD3<Float>(0.06, 0.08, 0.12) * (1 - k) + SIMD3<Float>(0.10, 0.48, 1.0) * k
        } else {
            let k = min(1, max(0, lv / 1.25))
            if k < 0.55 {
                let s = k / 0.55
                return SIMD3<Float>(0.06, 0.08, 0.12) * (1 - s) + SIMD3<Float>(0.98, 0.62, 0.12) * s
            } else {
                let s = (k - 0.55) / 0.45
                return SIMD3<Float>(0.98, 0.62, 0.12) * (1 - s) + SIMD3<Float>(1.0, 0.96, 0.68) * s
            }
        }
    }

    // MARK: - Helpers

    private static func readFastIMSMIP(url: URL, index: IMSIndex, channel: Int) throws -> TIFFPlane {
        // Read full MIP directly (on M1 Max, 1024×1024×31 uint16 IMS MIP takes ~25 ms!)
        return try IMSReader.readPlane(index: index, channel: channel, zIndex: 0, tIndex: 0, mip: true)
    }

    private static func downsamplePlane(_ plane: TIFFPlane, toWidth w: Int, toHeight h: Int) -> TIFFPlane {
        let sw = plane.width, sh = plane.height
        var out = [UInt16](repeating: 0, count: w * h)
        let cols = (0..<w).map { min(sw - 1, (2 * $0 + 1) * sw / (2 * w)) }
        for y in 0..<h {
            let sRow = min(sh - 1, (2 * y + 1) * sh / (2 * h)) * sw
            let dRow = y * w
            for x in 0..<w { out[dRow + x] = plane.pixels[sRow + cols[x]] }
        }
        return TIFFPlane(url: plane.url, metadata: plane.metadata, pixels: out)
    }

    private static func hasSubdir(_ dir: URL, _ name: String) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func inferExperimentRoot(from url: URL?) -> URL? {
        guard var cur = url?.deletingLastPathComponent() else { return nil }
        for _ in 0..<5 {
            if cur.lastPathComponent.hasPrefix("_TIF_") { return cur.deletingLastPathComponent() }
            let next = cur.deletingLastPathComponent()
            if next.path == cur.path { break }
            cur = next
        }
        return nil
    }

    private static func scanStageChannelTIFFs(projRoot: URL, stageName: String) -> [Int: [Int: URL]] {
        let fm = FileManager.default
        var result: [Int: [Int: URL]] = [:]

        func ingest(file: URL, defaultNm: Int?) {
            let name = file.lastPathComponent
            guard !name.hasPrefix("._"), ["tif", "tiff"].contains(file.pathExtension.lowercased()),
                  !DIPSInspector.isLabelMaskFilename(file.path) else { return }
            let nm = defaultNm ?? ChannelLoader.parseWavelengthNm(from: name)
            guard let nm else { return }
            let fid = extractFieldID(from: name) ?? 0
            // Prefer `corr_MAX` or `MAX_corr` deterministically (first alphabetical if multiple)
            if result[fid] == nil { result[fid] = [:] }
            if let existing = result[fid]?[nm] {
                if name.localizedStandardCompare(existing.lastPathComponent) == .orderedAscending {
                    result[fid]?[nm] = file
                }
            } else {
                result[fid]?[nm] = file
            }
        }

        // Layout A: `<projRoot>/_corrected/_405/*.tif`
        let stageDir = projRoot.appendingPathComponent(stageName, isDirectory: true)
        if let kids = try? fm.contentsOfDirectory(at: stageDir, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) {
            for k in kids {
                let isDir = (try? k.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if isDir, let nm = ChannelLoader.folderWavelength(k) {
                    if let files = try? fm.contentsOfDirectory(at: k, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                        for f in files { ingest(file: f, defaultNm: nm) }
                    }
                } else if !isDir {
                    ingest(file: k, defaultNm: nil)
                }
            }
        }

        // Layout B: `<projRoot>/_405/_corrected/*.tif`
        if result.isEmpty, let kids = try? fm.contentsOfDirectory(at: projRoot, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles) {
            for k in kids {
                guard let nm = ChannelLoader.folderWavelength(k) else { continue }
                let sub = k.appendingPathComponent(stageName, isDirectory: true)
                if let files = try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                    for f in files { ingest(file: f, defaultNm: nm) }
                }
            }
        }
        return result
    }

    private static func tileGridLayout(
        fieldIDs: [Int], overlay: DIPSStitchOverlay?
    ) -> (cols: Int, rows: Int, positions: [Int: (col: Int, row: Int)]) {
        if let ov = overlay, !ov.tiles.isEmpty {
            var pos: [Int: (col: Int, row: Int)] = [:]
            for t in ov.tiles { pos[t.id] = (t.gridCol, t.gridRow) }
            return (ov.gridCols, ov.gridRows, pos)
        }
        // Standard DIPS column-snake layout for square/rectangular N-tile grids
        let n = max(1, fieldIDs.count)
        let side = Int(ceil(sqrt(Double(n))))
        let cols = side
        let rows = Int(ceil(Double(n) / Double(cols)))
        var pos: [Int: (col: Int, row: Int)] = [:]
        for (idx, fid) in fieldIDs.enumerated() {
            let col = idx / rows
            let rInCol = idx % rows
            let row = (col % 2 == 0) ? (rows - 1 - rInCol) : rInCol
            pos[fid] = (col, row)
        }
        return (cols, rows, pos)
    }

    private static func discoverStitchOverlay(in projRoot: URL?) -> DIPSStitchOverlay? {
        guard let pr = projRoot else { return nil }
        let stitchedDir = pr.appendingPathComponent("_stitched", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(at: stitchedDir, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) else {
            return nil
        }
        for item in items {
            if let fused = findFusedTIFF(in: item),
               let dims = try? TIFFReader.readFirstPageDimensions(url: fused),
               let ov = DIPSPipeline.readStitchOverlay(
                   for: [fused],
                   imageWidth: dims.width,
                   imageHeight: dims.height,
                   includePreStitchSources: false
               ) {
                return ov
            }
        }
        return nil
    }

    private static func findFusedTIFF(in url: URL) -> URL? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return nil }
        if !isDir.boolValue {
            return url.lastPathComponent.lowercased().contains("fused") ? url : nil
        }
        if let kids = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
            return kids.first { !$0.lastPathComponent.hasPrefix("._") && $0.lastPathComponent.lowercased().contains("fused") && ["tif", "tiff"].contains($0.pathExtension.lowercased()) }
        }
        return nil
    }

    private static func readRunInfo(in dir: URL) -> (summary: String?, gainPath: String?, transformPath: String?, projection: String?) {
        let url = dir.appendingPathComponent("_run_info.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil, nil, nil)
        }
        let cfg = obj["configuration"] as? [String: Any]
        let corr = obj["correction_files"] as? [String: Any]
        let proj = cfg?["projection_method"] as? String
        let gain = corr?["gain_path"] as? String
        let xform = corr?["transform_path"] as? String
        var parts: [String] = []
        if let proj { parts.append("proj: \(proj)") }
        if let g = gain, !g.isEmpty { parts.append("FFC: \(URL(fileURLWithPath: g).lastPathComponent)") }
        if let x = xform, !x.isEmpty { parts.append("CA: \(URL(fileURLWithPath: x).lastPathComponent)") }
        return (parts.isEmpty ? nil : parts.joined(separator: " · "), gain, xform, proj)
    }
}
