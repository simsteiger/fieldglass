import Foundation

// MARK: - Multi-Color 2-Color / 3-Color / N-Color Spot Overlap Finder

public struct SpotOverlapCluster: Identifiable, Sendable, Equatable {
    public let id: Int
    public let channelsPresent: [String]
    public let signature: String
    public let shortSignature: String
    public let colorCount: Int
    public let spots: [SpotiflowSpot]
    public let centroidX: Double
    public let centroidY: Double
    public let cellID: UInt16?
    public let maxPairwiseDistancePx: Double
    public let meanPairwiseDistancePx: Double
    public let maxPairwiseDistanceNm: Double?
    public let meanPairwiseDistanceNm: Double?

    public init(
        id: Int,
        channelsPresent: [String],
        signature: String,
        shortSignature: String,
        colorCount: Int,
        spots: [SpotiflowSpot],
        centroidX: Double,
        centroidY: Double,
        cellID: UInt16?,
        maxPairwiseDistancePx: Double,
        meanPairwiseDistancePx: Double,
        maxPairwiseDistanceNm: Double?,
        meanPairwiseDistanceNm: Double?
    ) {
        self.id = id
        self.channelsPresent = channelsPresent
        self.signature = signature
        self.shortSignature = shortSignature
        self.colorCount = colorCount
        self.spots = spots
        self.centroidX = centroidX
        self.centroidY = centroidY
        self.cellID = cellID
        self.maxPairwiseDistancePx = maxPairwiseDistancePx
        self.meanPairwiseDistancePx = meanPairwiseDistancePx
        self.maxPairwiseDistanceNm = maxPairwiseDistanceNm
        self.meanPairwiseDistanceNm = meanPairwiseDistanceNm
    }
}

public struct SpotCombinationSummary: Identifiable, Sendable, Equatable {
    public var id: String { signature }
    public let signature: String
    public let shortSignature: String
    public let colorCount: Int
    public let channels: [String]
    public let clusterCount: Int
    public let fractionOfMultiColor: Double
    public let expectedRandomCount: Double?
    public let enrichmentRatio: Double?
    public let medianDistancePx: Double
    public let medianDistanceNm: Double?

    public init(
        signature: String,
        shortSignature: String,
        colorCount: Int,
        channels: [String],
        clusterCount: Int,
        fractionOfMultiColor: Double,
        expectedRandomCount: Double?,
        enrichmentRatio: Double?,
        medianDistancePx: Double,
        medianDistanceNm: Double?
    ) {
        self.signature = signature
        self.shortSignature = shortSignature
        self.colorCount = colorCount
        self.channels = channels
        self.clusterCount = clusterCount
        self.fractionOfMultiColor = fractionOfMultiColor
        self.expectedRandomCount = expectedRandomCount
        self.enrichmentRatio = enrichmentRatio
        self.medianDistancePx = medianDistancePx
        self.medianDistanceNm = medianDistanceNm
    }
}

public struct SpotOverlapAnalysisResult: Sendable, Equatable {
    public let radiusPx: Double
    public let radiusNm: Double?
    public let channelLabels: [String]
    public let totalSpotsConsidered: Int
    public let clusters: [SpotOverlapCluster]
    public let combinations: [SpotCombinationSummary]
    public let singleSpotCountsByChannel: [String: Int]
    public let clusterBySpotID: [Int: SpotOverlapCluster]

    public init(
        radiusPx: Double,
        radiusNm: Double?,
        channelLabels: [String],
        totalSpotsConsidered: Int,
        clusters: [SpotOverlapCluster],
        combinations: [SpotCombinationSummary],
        singleSpotCountsByChannel: [String: Int],
        clusterBySpotID: [Int: SpotOverlapCluster]
    ) {
        self.radiusPx = radiusPx
        self.radiusNm = radiusNm
        self.channelLabels = channelLabels
        self.totalSpotsConsidered = totalSpotsConsidered
        self.clusters = clusters
        self.combinations = combinations
        self.singleSpotCountsByChannel = singleSpotCountsByChannel
        self.clusterBySpotID = clusterBySpotID
    }

    public func clusters(matchingColorCount k: Int) -> [SpotOverlapCluster] {
        clusters.filter { $0.colorCount == k }
    }

    public func clusters(matchingSignature sig: String) -> [SpotOverlapCluster] {
        clusters.filter { $0.signature == sig || $0.shortSignature == sig }
    }

    public func formatTable(delimiter: String = ",") -> String {
        func escape(_ value: String) -> String {
            if delimiter == "," {
                if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                    return "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
                }
                return value
            }
            return value
                .replacingOccurrences(of: "\t", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
        }

        let header = [
            "Cluster_ID", "Color_Count", "Signature", "Short_Signature",
            "Centroid_X_px", "Centroid_Y_px", "Cell_ID",
            "Mean_Dist_px", "Max_Dist_px", "Mean_Dist_nm", "Max_Dist_nm", "Spot_IDs",
        ]
        var lines = [header.map(escape).joined(separator: delimiter)]
        lines.reserveCapacity(clusters.count + 1)

        for cluster in clusters {
            let spotIDs = cluster.spots.map { String($0.id) }.joined(separator: ";")
            let cols: [String] = [
                String(cluster.id),
                String(cluster.colorCount),
                cluster.signature,
                cluster.shortSignature,
                String(format: "%.3f", cluster.centroidX),
                String(format: "%.3f", cluster.centroidY),
                cluster.cellID.map(String.init) ?? "",
                String(format: "%.3f", cluster.meanPairwiseDistancePx),
                String(format: "%.3f", cluster.maxPairwiseDistancePx),
                cluster.meanPairwiseDistanceNm.map { String(format: "%.1f", $0) } ?? "",
                cluster.maxPairwiseDistanceNm.map { String(format: "%.1f", $0) } ?? "",
                spotIDs,
            ]
            lines.append(cols.map(escape).joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

public enum SpotOverlapClusterEngine {

    /// Strips trailing/inline `" nm"` / `"nm"` wavelength unit suffixes for compact UI badges (e.g. `"488 nm"` -> `"488"`).
    public static func shortChannelName(_ label: String) -> String {
        var s = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "Unassigned" }
        let lower = s.lowercased()
        if lower.hasSuffix(" nm") {
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if lower.hasSuffix("nm"), s.count > 2 {
            let before = s[s.index(s.endIndex, offsetBy: -3)]
            if before.isNumber || before.isWhitespace {
                s = String(s.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s.isEmpty ? label.trimmingCharacters(in: .whitespacesAndNewlines) : s
    }

    /// Finds greedy 2-color, 3-color, ..., N-color spot overlap clusters within `maxDistancePx`
    /// using an O(N) spatial hash grid, strictly enforcing at most 1 spot per channel per cluster
    /// and a `1.5 * maxDistancePx` centroid radius bound to prevent chain telescoping.
    public static func analyze(
        spots: [SpotiflowSpot],
        maxDistancePx: Double,
        physicalSizeXUm: Double? = nil,
        scopeAreaPx2: Double? = nil,
        channelOrder: [String] = []
    ) -> SpotOverlapAnalysisResult {
        let radius = max(0.0, maxDistancePx.isFinite ? maxDistancePx : 0.0)
        let nmPerPx: Double? = (physicalSizeXUm != nil && physicalSizeXUm!.isFinite && physicalSizeXUm! > 0)
            ? physicalSizeXUm! * 1000.0
            : nil
        let radiusNm = nmPerPx.map { radius * $0 }
        let validAreaPx2: Double? = (scopeAreaPx2 != nil && scopeAreaPx2!.isFinite && scopeAreaPx2! > 0)
            ? scopeAreaPx2
            : nil

        guard !spots.isEmpty else {
            return SpotOverlapAnalysisResult(
                radiusPx: radius,
                radiusNm: radiusNm,
                channelLabels: [],
                totalSpotsConsidered: 0,
                clusters: [],
                combinations: [],
                singleSpotCountsByChannel: [:],
                clusterBySpotID: [:]
            )
        }

        // 1. Canonicalize spot channel labels and assign deterministic channel ordering.
        var spotChannelLabels: [String] = []
        spotChannelLabels.reserveCapacity(spots.count)
        var uniqueChannelSet = Set<String>()
        var wavelengthHintByChannel: [String: Int] = [:]
        var totalSpotsByChannel: [String: Int] = [:]

        for s in spots {
            let trimmed = s.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = !trimmed.isEmpty
                ? trimmed
                : (s.wavelengthNm.flatMap { $0 > 0 ? "\($0) nm" : nil } ?? "Unassigned")
            spotChannelLabels.append(label)
            uniqueChannelSet.insert(label)
            totalSpotsByChannel[label, default: 0] += 1
            if wavelengthHintByChannel[label] == nil {
                if let nm = s.wavelengthNm, nm > 0 {
                    wavelengthHintByChannel[label] = nm
                } else if let parsed = SpotiflowSpot.parseWavelengthNm(in: label) {
                    wavelengthHintByChannel[label] = parsed
                }
            }
        }

        let orderedChannels = sortChannelLabels(
            Array(uniqueChannelSet),
            preferredOrder: channelOrder,
            wavelengthHints: wavelengthHintByChannel
        )
        var channelRank: [String: Int] = [:]
        channelRank.reserveCapacity(orderedChannels.count)
        for (rank, lbl) in orderedChannels.enumerated() {
            channelRank[lbl] = rank
        }
        let spotChannelRank: [Int] = spotChannelLabels.map { channelRank[$0] ?? 0 }

        guard orderedChannels.count >= 2 else {
            var singles: [String: Int] = [:]
            for lbl in orderedChannels {
                singles[lbl] = totalSpotsByChannel[lbl] ?? 0
            }
            return SpotOverlapAnalysisResult(
                radiusPx: radius,
                radiusNm: radiusNm,
                channelLabels: orderedChannels,
                totalSpotsConsidered: spots.count,
                clusters: [],
                combinations: [],
                singleSpotCountsByChannel: singles,
                clusterBySpotID: [:]
            )
        }

        // 2. Build 2D spatial hash grid (`cellSize = max(1.0, maxDistancePx)`).
        struct GridKey: Hashable {
            let cx: Int
            let cy: Int
        }
        let cellSize = max(1.0, radius)
        var grid: [GridKey: [Int]] = [:]
        grid.reserveCapacity(spots.count)
        for i in 0..<spots.count {
            let cx = Int(floor(spots[i].xPx / cellSize))
            let cy = Int(floor(spots[i].yPx / cellSize))
            grid[GridKey(cx: cx, cy: cy), default: []].append(i)
        }

        // 3. Collect all cross-channel edges within `maxDistancePx`, sorted by ascending distance.
        struct CrossEdge {
            let i: Int
            let j: Int
            let d2: Double
        }
        let r2 = radius * radius
        var edges: [CrossEdge] = []
        edges.reserveCapacity(spots.count)

        for i in 0..<spots.count {
            let si = spots[i]
            let chI = spotChannelRank[i]
            let cx = Int(floor(si.xPx / cellSize))
            let cy = Int(floor(si.yPx / cellSize))
            for dy in -1...1 {
                for dx in -1...1 {
                    guard let bucket = grid[GridKey(cx: cx + dx, cy: cy + dy)] else { continue }
                    for j in bucket where j > i {
                        guard spotChannelRank[j] != chI else { continue }
                        let sj = spots[j]
                        let ddx = si.xPx - sj.xPx
                        let ddy = si.yPx - sj.yPx
                        let d2 = ddx * ddx + ddy * ddy
                        if d2 <= r2 {
                            edges.append(CrossEdge(i: i, j: j, d2: d2))
                        }
                    }
                }
            }
        }

        edges.sort { a, b in
            if a.d2 != b.d2 { return a.d2 < b.d2 }
            let idA0 = min(spots[a.i].id, spots[a.j].id)
            let idB0 = min(spots[b.i].id, spots[b.j].id)
            if idA0 != idB0 { return idA0 < idB0 }
            let idA1 = max(spots[a.i].id, spots[a.j].id)
            let idB1 = max(spots[b.i].id, spots[b.j].id)
            if idA1 != idB1 { return idA1 < idB1 }
            return a.i != b.i ? a.i < b.i : a.j < b.j
        }

        // 4. Greedy multi-color cluster formation (strict 1 spot/channel + 1.5*radius centroid guard).
        struct WorkingCluster {
            var members: [Int]
            var channels: Set<Int>
            var sumX: Double
            var sumY: Double
            var active: Bool
        }

        let centroidLimit = 1.5 * radius
        let centroidLimit2 = centroidLimit * centroidLimit + 1e-12
        var clusterOfSpot = [Int](repeating: -1, count: spots.count)
        var working: [WorkingCluster] = []
        working.reserveCapacity(edges.count / 2 + 1)

        func canAddSpot(_ spotIdx: Int, to clusterIdx: Int) -> Bool {
            let wc = working[clusterIdx]
            let ch = spotChannelRank[spotIdx]
            guard !wc.channels.contains(ch) else { return false }

            let n = Double(wc.members.count)
            let curCX = wc.sumX / n
            let curCY = wc.sumY / n
            let s = spots[spotIdx]
            let dxCur = s.xPx - curCX
            let dyCur = s.yPx - curCY
            guard dxCur * dxCur + dyCur * dyCur <= centroidLimit2 else { return false }

            let newN = n + 1.0
            let newCX = (wc.sumX + s.xPx) / newN
            let newCY = (wc.sumY + s.yPx) / newN
            let dxNew = s.xPx - newCX
            let dyNew = s.yPx - newCY
            guard dxNew * dxNew + dyNew * dyNew <= centroidLimit2 else { return false }
            for mIdx in wc.members {
                let m = spots[mIdx]
                let dmx = m.xPx - newCX
                let dmy = m.yPx - newCY
                if dmx * dmx + dmy * dmy > centroidLimit2 { return false }
            }
            return true
        }

        func canMerge(_ idxA: Int, _ idxB: Int) -> Bool {
            let a = working[idxA]
            let b = working[idxB]
            guard a.channels.isDisjoint(with: b.channels) else { return false }
            let totalN = Double(a.members.count + b.members.count)
            let mergedCX = (a.sumX + b.sumX) / totalN
            let mergedCY = (a.sumY + b.sumY) / totalN
            for mIdx in a.members {
                let m = spots[mIdx]
                let dmx = m.xPx - mergedCX
                let dmy = m.yPx - mergedCY
                if dmx * dmx + dmy * dmy > centroidLimit2 { return false }
            }
            for mIdx in b.members {
                let m = spots[mIdx]
                let dmx = m.xPx - mergedCX
                let dmy = m.yPx - mergedCY
                if dmx * dmx + dmy * dmy > centroidLimit2 { return false }
            }
            return true
        }

        for edge in edges {
            let ci = clusterOfSpot[edge.i]
            let cj = clusterOfSpot[edge.j]
            if ci == -1 && cj == -1 {
                let newID = working.count
                let si = spots[edge.i]
                let sj = spots[edge.j]
                working.append(WorkingCluster(
                    members: [edge.i, edge.j],
                    channels: [spotChannelRank[edge.i], spotChannelRank[edge.j]],
                    sumX: si.xPx + sj.xPx,
                    sumY: si.yPx + sj.yPx,
                    active: true
                ))
                clusterOfSpot[edge.i] = newID
                clusterOfSpot[edge.j] = newID
            } else if ci >= 0 && cj == -1 {
                if canAddSpot(edge.j, to: ci) {
                    let sj = spots[edge.j]
                    working[ci].members.append(edge.j)
                    working[ci].channels.insert(spotChannelRank[edge.j])
                    working[ci].sumX += sj.xPx
                    working[ci].sumY += sj.yPx
                    clusterOfSpot[edge.j] = ci
                }
            } else if ci == -1 && cj >= 0 {
                if canAddSpot(edge.i, to: cj) {
                    let si = spots[edge.i]
                    working[cj].members.append(edge.i)
                    working[cj].channels.insert(spotChannelRank[edge.i])
                    working[cj].sumX += si.xPx
                    working[cj].sumY += si.yPx
                    clusterOfSpot[edge.i] = cj
                }
            } else if ci >= 0 && cj >= 0 && ci != cj {
                if canMerge(ci, cj) {
                    let bMembers = working[cj].members
                    working[ci].members.append(contentsOf: bMembers)
                    working[ci].channels.formUnion(working[cj].channels)
                    working[ci].sumX += working[cj].sumX
                    working[ci].sumY += working[cj].sumY
                    working[cj].active = false
                    for mIdx in bMembers {
                        clusterOfSpot[mIdx] = ci
                    }
                }
            }
        }

        // 5. Finalize multi-color clusters, compute exact pairwise distances, and sort deterministically.
        struct DraftCluster {
            let channelsPresent: [String]
            let signature: String
            let shortSignature: String
            let spots: [SpotiflowSpot]
            let centroidX: Double
            let centroidY: Double
            let cellID: UInt16?
            let maxPairwiseDistancePx: Double
            let meanPairwiseDistancePx: Double
        }

        var drafts: [DraftCluster] = []
        drafts.reserveCapacity(working.count)

        for wc in working where wc.active && wc.members.count >= 2 {
            let orderedMembers = wc.members.sorted { a, b in
                let ra = spotChannelRank[a]
                let rb = spotChannelRank[b]
                if ra != rb { return ra < rb }
                return spots[a].id < spots[b].id
            }
            let channelsPresent = orderedMembers.map { spotChannelLabels[$0] }
            let clusterSpots = orderedMembers.map { spots[$0] }
            let k = orderedMembers.count
            let cx = wc.sumX / Double(k)
            let cy = wc.sumY / Double(k)

            var maxDist = 0.0
            var sumDist = 0.0
            var pairCount = 0
            for a in 0..<k {
                for b in (a + 1)..<k {
                    let d = hypot(clusterSpots[a].xPx - clusterSpots[b].xPx, clusterSpots[a].yPx - clusterSpots[b].yPx)
                    if d > maxDist { maxDist = d }
                    sumDist += d
                    pairCount += 1
                }
            }
            let meanDist = pairCount > 0 ? sumDist / Double(pairCount) : 0.0

            // Majority positive cellID among cluster spots (tie-broken by smallest positive ID).
            var cellVotes: [UInt16: Int] = [:]
            for s in clusterSpots {
                if let cid = s.cellID, cid > 0 {
                    cellVotes[cid, default: 0] += 1
                }
            }
            let majorityCellID = cellVotes.max { a, b in
                if a.value != b.value { return a.value < b.value }
                return a.key > b.key
            }?.key

            let signature = channelsPresent.joined(separator: " + ")
            let shortSignature = channelsPresent.map(shortChannelName).joined(separator: " + ")

            drafts.append(DraftCluster(
                channelsPresent: channelsPresent,
                signature: signature,
                shortSignature: shortSignature,
                spots: clusterSpots,
                centroidX: cx,
                centroidY: cy,
                cellID: majorityCellID,
                maxPairwiseDistancePx: maxDist,
                meanPairwiseDistancePx: meanDist
            ))
        }

        drafts.sort { a, b in
            if a.channelsPresent.count != b.channelsPresent.count {
                return a.channelsPresent.count > b.channelsPresent.count
            }
            if a.meanPairwiseDistancePx != b.meanPairwiseDistancePx {
                return a.meanPairwiseDistancePx < b.meanPairwiseDistancePx
            }
            if a.centroidX != b.centroidX { return a.centroidX < b.centroidX }
            if a.centroidY != b.centroidY { return a.centroidY < b.centroidY }
            return a.signature < b.signature
        }

        var finalClusters: [SpotOverlapCluster] = []
        finalClusters.reserveCapacity(drafts.count)
        var clusterBySpotID: [Int: SpotOverlapCluster] = [:]
        clusterBySpotID.reserveCapacity(drafts.reduce(0) { $0 + $1.spots.count })

        for (idx, d) in drafts.enumerated() {
            let cluster = SpotOverlapCluster(
                id: idx + 1,
                channelsPresent: d.channelsPresent,
                signature: d.signature,
                shortSignature: d.shortSignature,
                colorCount: d.channelsPresent.count,
                spots: d.spots,
                centroidX: d.centroidX,
                centroidY: d.centroidY,
                cellID: d.cellID,
                maxPairwiseDistancePx: d.maxPairwiseDistancePx,
                meanPairwiseDistancePx: d.meanPairwiseDistancePx,
                maxPairwiseDistanceNm: nmPerPx.map { d.maxPairwiseDistancePx * $0 },
                meanPairwiseDistanceNm: nmPerPx.map { d.meanPairwiseDistancePx * $0 }
            )
            finalClusters.append(cluster)
            for s in cluster.spots {
                clusterBySpotID[s.id] = cluster
            }
        }

        // 6. Count singletons per channel.
        var singletons: [String: Int] = [:]
        singletons.reserveCapacity(orderedChannels.count)
        for lbl in orderedChannels { singletons[lbl] = 0 }
        for i in 0..<spots.count where clusterOfSpot[i] == -1 {
            singletons[spotChannelLabels[i], default: 0] += 1
        }

        // 7. Build combination summaries with Poisson CSR random expectation and enrichment ratio.
        var clustersBySignature: [String: [SpotOverlapCluster]] = [:]
        for c in finalClusters {
            clustersBySignature[c.signature, default: []].append(c)
        }

        let totalMultiColor = finalClusters.count
        let diskArea = Double.pi * radius * radius
        var combinations: [SpotCombinationSummary] = []
        combinations.reserveCapacity(clustersBySignature.count)

        for (sig, group) in clustersBySignature {
            guard let first = group.first else { continue }
            let channels = first.channelsPresent
            let sortedDists = group.map(\.meanPairwiseDistancePx).sorted()
            let medDist: Double = {
                let n = sortedDists.count
                guard n > 0 else { return 0.0 }
                if n % 2 == 1 { return sortedDists[n / 2] }
                return 0.5 * (sortedDists[n / 2 - 1] + sortedDists[n / 2])
            }()

            let expectedRandom: Double?
            let enrichment: Double?
            if let area = validAreaPx2, radius > 0 {
                // Anchor on the rarest channel in combination C:
                // E ≈ n_anchor * Π_{c != anchor} (1 - exp(-λ_c * π * r²))
                var anchorIdx = 0
                var minCount = Int.max
                for (i, ch) in channels.enumerated() {
                    let cnt = totalSpotsByChannel[ch] ?? 0
                    if cnt < minCount {
                        minCount = cnt
                        anchorIdx = i
                    }
                }
                var prob = 1.0
                for (i, ch) in channels.enumerated() where i != anchorIdx {
                    let lambdaC = Double(totalSpotsByChannel[ch] ?? 0) / area
                    prob *= (1.0 - exp(-lambdaC * diskArea))
                }
                let expVal = Double(minCount) * prob
                expectedRandom = expVal
                enrichment = expVal > 1e-6 ? Double(group.count) / expVal : nil
            } else {
                expectedRandom = nil
                enrichment = nil
            }

            combinations.append(SpotCombinationSummary(
                signature: sig,
                shortSignature: first.shortSignature,
                colorCount: first.colorCount,
                channels: channels,
                clusterCount: group.count,
                fractionOfMultiColor: totalMultiColor > 0 ? Double(group.count) / Double(totalMultiColor) : 0.0,
                expectedRandomCount: expectedRandom,
                enrichmentRatio: enrichment,
                medianDistancePx: medDist,
                medianDistanceNm: nmPerPx.map { medDist * $0 }
            ))
        }

        combinations.sort { a, b in
            if a.colorCount != b.colorCount { return a.colorCount > b.colorCount }
            if a.clusterCount != b.clusterCount { return a.clusterCount > b.clusterCount }
            return a.signature < b.signature
        }

        return SpotOverlapAnalysisResult(
            radiusPx: radius,
            radiusNm: radiusNm,
            channelLabels: orderedChannels,
            totalSpotsConsidered: spots.count,
            clusters: finalClusters,
            combinations: combinations,
            singleSpotCountsByChannel: singletons,
            clusterBySpotID: clusterBySpotID
        )
    }

    private static func sortChannelLabels(
        _ labels: [String],
        preferredOrder: [String],
        wavelengthHints: [String: Int]
    ) -> [String] {
        let preferredNorms: [(idx: Int, exact: String, norm: String, nm: Int?)] = preferredOrder.enumerated().map { idx, raw in
            (idx, raw, SpotiflowSpot.normalizedChannelLabel(raw), SpotiflowSpot.parseWavelengthNm(in: raw))
        }

        func rank(for label: String) -> (prefIdx: Int, wavelength: Int, name: String) {
            let norm = SpotiflowSpot.normalizedChannelLabel(label)
            let nm = wavelengthHints[label] ?? SpotiflowSpot.parseWavelengthNm(in: label)
            var prefIdx = Int.max
            for entry in preferredNorms {
                if entry.exact == label || (!norm.isEmpty && entry.norm == norm) {
                    prefIdx = entry.idx
                    break
                }
                if let nm, let pNm = entry.nm, nm == pNm {
                    prefIdx = entry.idx
                    break
                }
            }
            return (prefIdx, nm ?? Int.max, label)
        }

        return labels.sorted { a, b in
            let ra = rank(for: a)
            let rb = rank(for: b)
            if ra.prefIdx != rb.prefIdx { return ra.prefIdx < rb.prefIdx }
            if ra.wavelength != rb.wavelength { return ra.wavelength < rb.wavelength }
            return ra.name < rb.name
        }
    }
}
