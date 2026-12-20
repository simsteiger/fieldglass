import CoreGraphics
import Foundation
import simd

/// Auto-discovers, parses, enriches, and renders Spotiflow spot detection results produced by
/// `dips spots` (`_spots/*_ch<nm>_spots.csv`, `*_spots_heatmap.tif`, `summary_spots.json`) or
/// standalone `spotiflow-predict` (`y,x[,prob]` CSVs).
public enum SpotiflowReader {

    /// Canonical channel matcher shared by Canvas Overlay, Split-Channel Grid, Investigator,
    /// 3D Z-Ortho viewer, and Export Studio so per-channel Spotiflow logic stays 100% consistent.
    public static func spotMatchesChannel(_ spot: SpotiflowSpot, channel: LoadedChannel) -> Bool {
        if let cNm = channel.wavelengthNm {
            if let sNm = spot.wavelengthNm { return sNm == cNm }
            if let parsed = ChannelLoader.parseWavelengthNm(from: spot.channelLabel) {
                return parsed == cNm
            }
            return false
        }
        return spot.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == channel.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func summaryMatchesChannel(_ summary: SpotiflowChannelSummary, channel: LoadedChannel) -> Bool {
        if let cNm = channel.wavelengthNm {
            if let sNm = summary.wavelengthNm { return sNm == cNm }
            if let parsed = ChannelLoader.parseWavelengthNm(from: summary.label) {
                return parsed == cNm
            }
            return false
        }
        return summary.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == channel.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Auto-discovers ALL Spotiflow runs under `_spots/` (both direct CSVs and named run subfolders like
    /// `_spots/general/`, `_spots/hybiss/`, `_spots/synth_complex/`), enabling instant multi-run comparison.
    public static func discoverRuns(
        for imageURLs: [URL],
        channels: [LoadedChannel],
        maskPlane: TIFFPlane?,
        width: Int,
        height: Int
    ) -> [SpotiflowRun] {
        guard let first = imageURLs.first, width > 0, height > 0 else { return [] }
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
        var seenDirs = Set<String>()
        candidateDirs = candidateDirs.filter { seenDirs.insert($0.standardizedFileURL.path).inserted }

        func matchingCSVs(in searchDir: URL, dedicated: Bool) -> [URL] {
            guard let entries = try? fm.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                return []
            }
            return entries.filter { url in
                let name = url.lastPathComponent.lowercased()
                guard name.hasSuffix(".csv"), !name.hasPrefix("._") else { return false }
                guard !name.hasPrefix("summary_"), !name.contains("mask_stats"), !name.contains("combined_stats") else { return false }
                let isSpotFile = name.contains("_spots") || name.contains("spotiflow") || dedicated
                guard isSpotFile else { return false }
                return matchesImage(csvName: name, stem: baseStem, fov: fov, inDedicatedSpotsDir: dedicated)
            }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }

        for searchDir in candidateDirs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: searchDir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let isDedicated = searchDir.lastPathComponent.lowercased() == "_spots" || searchDir.lastPathComponent.lowercased() == "spots"

            var runs: [SpotiflowRun] = []

            // 1. Direct CSVs in searchDir
            let directCSVs = matchingCSVs(in: searchDir, dedicated: isDedicated)
            if !directCSVs.isEmpty,
               let ds = load(csvURLs: directCSVs, sourceDirectory: searchDir, channels: channels, maskPlane: maskPlane, width: width, height: height) {
                let runName = ds.modelName ?? "default"
                runs.append(SpotiflowRun(id: "root:\(searchDir.path)", name: runName, modelName: ds.modelName, directory: searchDir, dataset: ds))
            }

            // 2. Named multi-run subdirectories inside `_spots/` (e.g. `_spots/general/`, `_spots/hybiss/`)
            if isDedicated,
               let children = try? fm.contentsOfDirectory(at: searchDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                let subdirs = children.filter {
                    (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                }.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }

                for sub in subdirs {
                    let subCSVs = matchingCSVs(in: sub, dedicated: true)
                    guard !subCSVs.isEmpty,
                          let ds = load(csvURLs: subCSVs, sourceDirectory: sub, channels: channels, maskPlane: maskPlane, width: width, height: height) else {
                        continue
                    }
                    let label = readRunLabel(in: sub) ?? sub.lastPathComponent
                    runs.append(SpotiflowRun(id: sub.path, name: label, modelName: ds.modelName ?? sub.lastPathComponent, directory: sub, dataset: ds))
                }
            }

            if !runs.isEmpty {
                return runs
            }
        }
        return []
    }

    /// Searches standard DIPS `_spots/` directories and sibling files next to `imageURLs` (returns primary run).
    public static func discover(
        for imageURLs: [URL],
        channels: [LoadedChannel],
        maskPlane: TIFFPlane?,
        width: Int,
        height: Int
    ) -> SpotiflowDataset? {
        discoverRuns(for: imageURLs, channels: channels, maskPlane: maskPlane, width: width, height: height).first?.dataset
    }

    private static func readRunLabel(in dir: URL) -> String? {
        let summary = dir.appendingPathComponent("summary_spots.json")
        guard let data = try? Data(contentsOf: summary),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (obj["run_label"] as? String) ?? (obj["label"] as? String) ?? (obj["model"] as? String)
    }

    /// O(N) spatial nearest-neighbor consensus matching between two Spotiflow runs (same wavelength when tagged).
    public static func compare(
        runAName: String,
        spotsA: [SpotiflowSpot],
        runBName: String,
        spotsB: [SpotiflowSpot],
        matchRadiusPx: Double = 2.0
    ) -> SpotiflowComparison {
        let r = max(0.5, matchRadiusPx)
        let r2 = r * r
        let cellSize = r

        struct CellKey: Hashable { let x: Int; let y: Int; let nm: Int }
        var gridB: [CellKey: [Int]] = [:]
        gridB.reserveCapacity(spotsB.count)
        for (idx, s) in spotsB.enumerated() {
            let key = CellKey(x: Int(floor(s.xPx / cellSize)), y: Int(floor(s.yPx / cellSize)), nm: s.wavelengthNm ?? 0)
            gridB[key, default: []].append(idx)
        }

        // Collect all candidate pairs within r, then greedily match closest pairs first for symmetric stability.
        struct Candidate { let ia: Int; let ib: Int; let d2: Double }
        var candidates: [Candidate] = []
        for (ia, a) in spotsA.enumerated() {
            let cx = Int(floor(a.xPx / cellSize))
            let cy = Int(floor(a.yPx / cellSize))
            let nm = a.wavelengthNm ?? 0
            for dy in -1...1 {
                for dx in -1...1 {
                    guard let bucket = gridB[CellKey(x: cx + dx, y: cy + dy, nm: nm)] else { continue }
                    for ib in bucket {
                        let b = spotsB[ib]
                        let ddx = a.xPx - b.xPx
                        let ddy = a.yPx - b.yPx
                        let d2 = ddx * ddx + ddy * ddy
                        if d2 <= r2 {
                            candidates.append(Candidate(ia: ia, ib: ib, d2: d2))
                        }
                    }
                }
            }
        }
        candidates.sort { $0.d2 < $1.d2 }

        var matchedA = [Bool](repeating: false, count: spotsA.count)
        var matchedB = [Bool](repeating: false, count: spotsB.count)
        var sharedIDsA = Set<Int>()
        var sharedIDsB = Set<Int>()
        var distSum = 0.0
        var matches = 0

        for c in candidates {
            guard !matchedA[c.ia], !matchedB[c.ib] else { continue }
            matchedA[c.ia] = true
            matchedB[c.ib] = true
            sharedIDsA.insert(spotsA[c.ia].id)
            sharedIDsB.insert(spotsB[c.ib].id)
            distSum += c.d2.squareRoot()
            matches += 1
        }

        let onlyA = spotsA.enumerated().compactMap { matchedA[$0.offset] ? nil : $0.element }
        let onlyB = spotsB.enumerated().compactMap { matchedB[$0.offset] ? nil : $0.element }
        return SpotiflowComparison(
            runAName: runAName,
            runBName: runBName,
            matchRadiusPx: r,
            sharedIDsA: sharedIDsA,
            sharedIDsB: sharedIDsB,
            onlyInA: onlyA,
            onlyInB: onlyB,
            sharedCount: matches,
            meanDistancePx: matches > 0 ? distSum / Double(matches) : 0
        )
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

        struct GroupKey: Hashable {
            let nm: Int?
            let label: String
        }
        struct GroupAccum {
            let nm: Int?
            let label: String
            let csvURL: URL
            let heatmapURL: URL?
            var probs: [Double]
            var inCells: Int
            var outCells: Int
        }
        var groupedSummaries: [GroupKey: GroupAccum] = [:]
        var groupOrder: [GroupKey] = []

        for csvURL in csvURLs {
            guard let parsed = parseCSV(url: csvURL, width: width, height: height) else { continue }
            guard !parsed.rows.isEmpty else { continue }

            let fileNm = parseChannelFromFilename(csvURL.lastPathComponent)
                ?? (channels.count == 1 ? channels[0].wavelengthNm : nil)
            let heatmapURL = findHeatmapURL(for: csvURL, fileManager: fm)

            for row in parsed.rows {
                // Honor per-row channel/wavelength columns FIRST (supports multi-channel combined CSVs!),
                // then filename wavelength, then single-channel image fallback.
                let inferredNm = row.wavelengthNm
                    ?? row.channelRaw.flatMap { ChannelLoader.parseWavelengthNm(from: $0) }
                    ?? fileNm
                let channelObj: LoadedChannel? = {
                    if let nm = inferredNm, let byNm = channels.first(where: { $0.wavelengthNm == nm }) {
                        return byNm
                    }
                    if let raw = row.channelRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                        if let byLabel = channels.first(where: { $0.label.lowercased() == raw.lowercased() }) {
                            return byLabel
                        }
                    }
                    return channels.count == 1 ? channels[0] : nil
                }()
                let label: String = {
                    if let ch = channelObj { return ch.label }
                    if let nm = inferredNm { return "\(nm) nm" }
                    if let raw = row.channelRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty { return raw }
                    return csvURL.deletingPathExtension().lastPathComponent
                }()

                let ix = min(max(Int(row.x.rounded()), 0), max(0, width - 1))
                let iy = min(max(Int(row.y.rounded()), 0), max(0, height - 1))
                let rawCell = maskPlane?.sample(x: ix, y: iy)
                let cellID: UInt16? = (rawCell ?? 0) > 0 ? rawCell : nil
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

                let gKey = GroupKey(nm: inferredNm, label: label)
                if groupedSummaries[gKey] == nil {
                    groupOrder.append(gKey)
                    groupedSummaries[gKey] = GroupAccum(
                        nm: inferredNm, label: label, csvURL: csvURL, heatmapURL: heatmapURL,
                        probs: [], inCells: 0, outCells: 0
                    )
                }
                groupedSummaries[gKey]!.probs.append(row.prob)
                if cellID != nil {
                    groupedSummaries[gKey]!.inCells += 1
                } else if maskPlane != nil {
                    groupedSummaries[gKey]!.outCells += 1
                }
            }
        }

        for gKey in groupOrder {
            guard var acc = groupedSummaries[gKey] else { continue }
            acc.probs.sort()
            let medianP = acc.probs.isEmpty ? 0 : acc.probs[acc.probs.count / 2]
            let meanP = acc.probs.isEmpty ? 0 : acc.probs.reduce(0, +) / Double(acc.probs.count)
            summaries.append(SpotiflowChannelSummary(
                id: acc.nm.map { "nm-\($0)" } ?? "lbl-\(acc.label)",
                wavelengthNm: acc.nm,
                label: acc.label,
                csvURL: acc.csvURL,
                heatmapURL: acc.heatmapURL,
                totalSpots: acc.probs.count,
                medianProbability: medianP,
                meanProbability: meanP,
                spotsInCells: acc.inCells,
                spotsOutsideCells: acc.outCells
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

    // MARK: - Single-Pass O(N) Investigator Analytics (110k+ spots in < 12 ms)

    public enum SpotSortMode: Sendable {
        case probabilityDesc
        case peakIntensityDesc
    }

    /// Computes probability histogram, per-channel counts, per-cell ranking, and bounded top-K
    /// spots in a SINGLE O(N) pass — avoids sorting 110,000+ spots on `@MainActor`.
    /// When `focusChannelLabel` is set, per-channel badge counts stay accurate across ALL active
    /// channels while the table (`topSpots`) & histogram focus strictly on `focusChannelLabel`.
    public static func analyze(
        spots: [SpotiflowSpot],
        scope: SpotInvestigationScope,
        threshold: Double,
        perChannelThresholds: [String: Double] = [:],
        hiddenChannelLabels: Set<String>,
        cellFilterMode: Int, // 0 = all, 1 = inCell, 2 = outsideCell
        allowedIDs: Set<Int>? = nil,
        focusChannelLabel: String? = nil,
        sortMode: SpotSortMode = .probabilityDesc,
        topK: Int = 300
    ) -> SpotiflowAnalyticsSummary {
        let binCount = 32
        var bins = [Int](repeating: 0, count: binCount)
        var perChTotal: [String: Int] = [:]
        var perChPassing: [String: Int] = [:]
        var perCell: [UInt16: Int] = [:]
        var totalInScope = 0
        var passingCount = 0

        // Maintain a bounded min-heap of size `topK` so we never sort 110k elements!
        let limit = max(1, topK)
        var heap: [SpotiflowSpot] = []
        heap.reserveCapacity(limit + 1)

        @inline(__always)
        func comesBefore(_ a: SpotiflowSpot, _ b: SpotiflowSpot) -> Bool {
            switch sortMode {
            case .probabilityDesc:
                return a.probability != b.probability ? a.probability > b.probability : a.id < b.id
            case .peakIntensityDesc:
                let pa = a.peakIntensity ?? 0
                let pb = b.peakIntensity ?? 0
                return pa != pb ? pa > pb : (a.probability != b.probability ? a.probability > b.probability : a.id < b.id)
            }
        }

        // Min-heap ordered by WORST element at index 0 (`!comesBefore(a, b)` means `a` is worse).
        func siftUp(_ startIdx: Int) {
            var i = startIdx
            while i > 0 {
                let p = (i - 1) >> 1
                if comesBefore(heap[p], heap[i]) {
                    heap.swapAt(i, p)
                    i = p
                } else { break }
            }
        }
        func siftDown(_ startIdx: Int) {
            var i = startIdx
            let n = heap.count
            while true {
                let l = (i << 1) + 1
                if l >= n { break }
                let r = l + 1
                var worst = l
                if r < n && comesBefore(heap[l], heap[r]) { worst = r }
                if comesBefore(heap[i], heap[worst]) {
                    heap.swapAt(i, worst)
                    i = worst
                } else { break }
            }
        }

        for s in spots {
            guard scope.contains(s) else { continue }
            if let allowedIDs, !allowedIDs.contains(s.id) { continue }
            if cellFilterMode == 1 && !s.isInsideCell { continue }
            if cellFilterMode == 2 && s.isInsideCell { continue }

            // Channel total inside spatial/cell scope (before channel hide & prob threshold)
            perChTotal[s.channelLabel, default: 0] += 1
            if hiddenChannelLabels.contains(s.channelLabel) { continue }

            // Track passing count per channel across ALL non-hidden channels so channel tabs never zero out!
            let spotThresh = perChannelThresholds[s.channelLabel] ?? threshold
            if s.probability >= spotThresh {
                perChPassing[s.channelLabel, default: 0] += 1
            }

            // Focus tab filters histogram, passing total, cell ranking, and top-K table cleanly
            if let focus = focusChannelLabel, s.channelLabel != focus { continue }

            totalInScope += 1
            let bi = min(binCount - 1, max(0, Int(s.probability * Double(binCount))))
            bins[bi] += 1

            guard s.probability >= spotThresh else { continue }
            passingCount += 1
            if let cid = s.cellID, cid > 0 {
                perCell[cid, default: 0] += 1
            }

            if heap.count < limit {
                heap.append(s)
                siftUp(heap.count - 1)
            } else if comesBefore(s, heap[0]) {
                heap[0] = s
                siftDown(0)
            }
        }

        let topSpots = heap.sorted(by: comesBefore)
        let sortedCells = perCell.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        let totalCells = sortedCells.count
        let totalInCells = sortedCells.reduce(0) { $0 + $1.value }
        let meanPerCell = totalCells > 0 ? Double(totalInCells) / Double(totalCells) : 0
        let topCells = sortedCells.prefix(80).map { (cellID: $0.key, count: $0.value) }

        return SpotiflowAnalyticsSummary(
            totalInScope: totalInScope,
            passingCount: passingCount,
            probabilityBins: bins,
            perChannelTotal: perChTotal,
            perChannelPassing: perChPassing,
            topCells: topCells,
            totalCellsWithSpots: totalCells,
            meanSpotsPerCell: meanPerCell,
            topSpots: topSpots
        )
    }

    // MARK: - Cross-Channel Spot Colocalization / Overlap (O(N) Spatial Hash, 110k-Ready)

    /// Finds greedy closest 1-to-1 overlapping spot pairs between two fluorescence channels within `radiusPx`.
    public static func colocalize(
        spots: [SpotiflowSpot],
        channelALabel: String,
        channelANm: Int?,
        channelBLabel: String,
        channelBNm: Int?,
        scope: SpotInvestigationScope,
        threshold: Double,
        perChannelThresholds: [String: Double] = [:],
        cellFilterMode: Int = 0,
        radiusPx: Double = 2.5,
        physicalSizeXUm: Double? = nil,
        topK: Int = 300
    ) -> SpotiflowColocalizationSummary {
        let r = max(0.5, radiusPx)
        let r2 = r * r
        let cellSize = r

        let threshA = perChannelThresholds[channelALabel] ?? threshold
        let threshB = perChannelThresholds[channelBLabel] ?? threshold
        var spotsA: [SpotiflowSpot] = []
        var spotsB: [SpotiflowSpot] = []
        for s in spots {
            guard scope.contains(s) else { continue }
            if cellFilterMode == 1 && !s.isInsideCell { continue }
            if cellFilterMode == 2 && s.isInsideCell { continue }
            if s.channelLabel == channelALabel, s.probability >= threshA {
                spotsA.append(s)
            } else if s.channelLabel == channelBLabel, s.probability >= threshB {
                spotsB.append(s)
            }
        }

        struct BucketKey: Hashable { let cx: Int; let cy: Int }
        var gridB: [BucketKey: [Int]] = [:]
        gridB.reserveCapacity(spotsB.count)
        for (ib, b) in spotsB.enumerated() {
            let key = BucketKey(cx: Int(floor(b.xPx / cellSize)), cy: Int(floor(b.yPx / cellSize)))
            gridB[key, default: []].append(ib)
        }

        struct Candidate { let ia: Int; let ib: Int; let d2: Double }
        var candidates: [Candidate] = []
        for (ia, a) in spotsA.enumerated() {
            let cx = Int(floor(a.xPx / cellSize))
            let cy = Int(floor(a.yPx / cellSize))
            for dy in -1...1 {
                for dx in -1...1 {
                    guard let bucket = gridB[BucketKey(cx: cx + dx, cy: cy + dy)] else { continue }
                    for ib in bucket {
                        let b = spotsB[ib]
                        let ddx = a.xPx - b.xPx
                        let ddy = a.yPx - b.yPx
                        let d2 = ddx * ddx + ddy * ddy
                        if d2 <= r2 {
                            candidates.append(Candidate(ia: ia, ib: ib, d2: d2))
                        }
                    }
                }
            }
        }
        candidates.sort { $0.d2 < $1.d2 }

        var usedA = [Bool](repeating: false, count: spotsA.count)
        var usedB = [Bool](repeating: false, count: spotsB.count)
        var colocalizedIDs = Set<Int>()
        var perCell: [UInt16: Int] = [:]
        var distances: [Double] = []
        var pairs: [SpotiflowColocalizedPair] = []
        let limit = max(1, topK)

        for c in candidates {
            guard !usedA[c.ia], !usedB[c.ib] else { continue }
            usedA[c.ia] = true
            usedB[c.ib] = true
            let a = spotsA[c.ia]
            let b = spotsB[c.ib]
            let d = c.d2.squareRoot()
            distances.append(d)
            colocalizedIDs.insert(a.id)
            colocalizedIDs.insert(b.id)
            let cid = a.cellID ?? b.cellID
            if let cid, cid > 0 { perCell[cid, default: 0] += 1 }
            if pairs.count < limit {
                pairs.append(SpotiflowColocalizedPair(
                    id: pairs.count + 1,
                    spotA: a,
                    spotB: b,
                    distancePx: d,
                    distanceNm: physicalSizeXUm.map { d * $0 * 1000.0 },
                    cellID: cid
                ))
            }
        }

        let meanD = distances.isEmpty ? 0 : distances.reduce(0, +) / Double(distances.count)
        let medianD = distances.isEmpty ? 0 : distances[distances.count / 2]

        return SpotiflowColocalizationSummary(
            channelALabel: channelALabel,
            channelANm: channelANm,
            channelBLabel: channelBLabel,
            channelBNm: channelBNm,
            radiusPx: r,
            totalA: spotsA.count,
            totalB: spotsB.count,
            colocalizedCount: distances.count,
            meanDistancePx: meanD,
            medianDistancePx: medianD,
            colocalizedSpotIDs: colocalizedIDs,
            perCellColocalized: perCell,
            topPairs: pairs
        )
    }

    /// Dual-channel subpixel PSF loupe for inspecting an overlapping pair (Channel A + Channel B merged).
    public static func renderDualChannelSpotLoupe(
        planeA: TIFFPlane, blackA: Float, whiteA: Float, tintA: ChannelTint,
        planeB: TIFFPlane, blackB: Float, whiteB: Float, tintB: ChannelTint,
        pair: SpotiflowColocalizedPair,
        halfSizePx: Int = 18,
        pixelScale: Int = 8
    ) -> CGImage? {
        let sidePx = halfSizePx * 2 + 1
        let outSize = sidePx * pixelScale
        let midX = (pair.spotA.xPx + pair.spotB.xPx) * 0.5
        let midY = (pair.spotA.yPx + pair.spotB.yPx) * 0.5
        let cx = Int(midX.rounded(.down))
        let cy = Int(midY.rounded(.down))
        let x0 = cx - halfSizePx
        let y0 = cy - halfSizePx
        let invA = 1.0 / max(1, whiteA - blackA)
        let invB = 1.0 / max(1, whiteB - blackB)
        let colA = SIMD3<Float>(tintA.r, tintA.g, tintA.b)
        let colB = SIMD3<Float>(tintB.r, tintB.g, tintB.b)
        let bg = SIMD3<Float>(0.0431, 0.0549, 0.0745)

        var data = Data(count: outSize * outSize * 4)
        data.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: SIMD4<UInt8>.self).baseAddress!
            for ly in 0..<sidePx {
                let sy = y0 + ly
                for lx in 0..<sidePx {
                    let sx = x0 + lx
                    var rgb = SIMD3<Float>.zero
                    var valid = false
                    if let sA = planeA.sample(x: sx, y: sy) {
                        rgb += colA * min(1, max(0, (Float(sA) - blackA) * invA))
                        valid = true
                    }
                    if let sB = planeB.sample(x: sx, y: sy) {
                        rgb += colB * min(1, max(0, (Float(sB) - blackB) * invB))
                        valid = true
                    }
                    let clamped = valid ? simd_clamp(rgb, .zero, SIMD3(repeating: 1)) : bg
                    let pxColor = SIMD4(SIMD3<UInt8>(clamped * 255 + 0.5), 255)
                    for dy in 0..<pixelScale {
                        let rowOff = (ly * pixelScale + dy) * outSize + lx * pixelScale
                        for dx in 0..<pixelScale {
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
            if let space = CGColorSpace(name: CGColorSpace.sRGB),
               let ctx = CGContext(data: raw.baseAddress, width: outSize, height: outSize,
                                   bitsPerComponent: 8, bytesPerRow: outSize * 4, space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) {
                func toCG(_ ix: Double, _ iy: Double) -> CGPoint {
                    CGPoint(x: (ix - Double(x0) + 0.5) * Double(pixelScale),
                            y: Double(outSize) - (iy - Double(y0) + 0.5) * Double(pixelScale))
                }
                let pA = toCG(pair.spotA.xPx, pair.spotA.yPx)
                let pB = toCG(pair.spotB.xPx, pair.spotB.yPx)
                // Connecting line between subpixel centers
                ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.75)
                ctx.setLineWidth(1.2)
                ctx.move(to: pA); ctx.addLine(to: pB); ctx.strokePath()
                // Ring A (tint A) & Ring B (tint B)
                let r: CGFloat = CGFloat(pixelScale) * 1.45
                ctx.setStrokeColor(red: CGFloat(tintA.r), green: CGFloat(tintA.g), blue: CGFloat(tintA.b), alpha: 0.96)
                ctx.setLineWidth(1.8)
                ctx.strokeEllipse(in: CGRect(x: pA.x - r, y: pA.y - r, width: r * 2, height: r * 2))
                ctx.setStrokeColor(red: CGFloat(tintB.r), green: CGFloat(tintB.g), blue: CGFloat(tintB.b), alpha: 0.96)
                ctx.strokeEllipse(in: CGRect(x: pB.x - r, y: pB.y - r, width: r * 2, height: r * 2))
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
        let wavelengthNm: Int?
        let channelRaw: String?
    }

    private struct ParsedCSV {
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
        let nmCol = header.firstIndex { ["wavelength_nm", "wavelength", "nm"].contains($0) }
        let chCol = header.firstIndex { ["channel", "channel_label", "ch"].contains($0) }

        var rows: [ParsedRow] = []
        rows.reserveCapacity(lines.count - 1)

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
            let rawChStr: String? = chCol.flatMap { c in
                guard c < fields.count else { return nil }
                let s = String(fields[c]).trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                return s.isEmpty ? nil : s
            }
            let rowNm: Int? = {
                if let c = nmCol, c < fields.count {
                    let s = String(fields[c]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let n = Int(s), n >= 300, n <= 900 { return n }
                    if let parsed = ChannelLoader.parseWavelengthNm(from: s) { return parsed }
                }
                if let rawChStr {
                    if let n = Int(rawChStr), n >= 300, n <= 900 { return n }
                    return ChannelLoader.parseWavelengthNm(from: rawChStr)
                }
                return nil
            }()
            rows.append(ParsedRow(x: x, y: y, z: z, prob: prob, wavelengthNm: rowNm, channelRaw: rawChStr))
        }
        return ParsedCSV(rows: rows)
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
