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
    public let cellID: UInt32?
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
        cellID: UInt32?,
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

    /// Exact count of spots participating in multi-color overlap clusters (accurate even when
    /// multiple spot runs share colliding `spot.id` values).
    public var spotsInOverlapsCount: Int {
        clusters.reduce(0) { $0 + $1.spots.count }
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
        physicalSizeYUm: Double? = nil,
        scopeAreaPx2: Double? = nil,
        channelOrder: [String] = []
    ) -> SpotOverlapAnalysisResult {
        let radius = max(0.0, maxDistancePx.isFinite ? maxDistancePx : 0.0)
        let nmPerPxX: Double? = (physicalSizeXUm != nil && physicalSizeXUm!.isFinite && physicalSizeXUm! > 0)
            ? physicalSizeXUm! * 1000.0
            : nil
        let nmPerPxY: Double? = {
            if let y = physicalSizeYUm, y.isFinite, y > 0 { return y * 1000.0 }
            return nmPerPxX
        }()
        let radiusNm: Double? = {
            guard let nx = nmPerPxX, let ny = nmPerPxY else { return nil }
            return radius * sqrt(nx * ny)
        }()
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

        // 5. Finalize multi-color clusters, compute exact pairwise distances (px & anisotropic nm), and sort deterministically.
        struct DraftCluster {
            let channelsPresent: [String]
            let channelRanks: [Int]
            let signature: String
            let shortSignature: String
            let spots: [SpotiflowSpot]
            let centroidX: Double
            let centroidY: Double
            let cellID: UInt32?
            let maxPairwiseDistancePx: Double
            let meanPairwiseDistancePx: Double
            let maxPairwiseDistanceNm: Double?
            let meanPairwiseDistanceNm: Double?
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
            let memberRanks = orderedMembers.map { spotChannelRank[$0] }
            let clusterSpots = orderedMembers.map { spots[$0] }
            let k = orderedMembers.count
            let cx = wc.sumX / Double(k)
            let cy = wc.sumY / Double(k)

            var maxDistPx = 0.0
            var sumDistPx = 0.0
            var maxDistNm = 0.0
            var sumDistNm = 0.0
            var pairCount = 0
            for a in 0..<k {
                for b in (a + 1)..<k {
                    let dx = clusterSpots[a].xPx - clusterSpots[b].xPx
                    let dy = clusterSpots[a].yPx - clusterSpots[b].yPx
                    let dPx = hypot(dx, dy)
                    if dPx > maxDistPx { maxDistPx = dPx }
                    sumDistPx += dPx
                    if let nx = nmPerPxX, let ny = nmPerPxY {
                        let dNm = hypot(dx * nx, dy * ny)
                        if dNm > maxDistNm { maxDistNm = dNm }
                        sumDistNm += dNm
                    }
                    pairCount += 1
                }
            }
            let meanDistPx = pairCount > 0 ? sumDistPx / Double(pairCount) : 0.0
            let hasPhys = (nmPerPxX != nil && nmPerPxY != nil)
            let meanDistNm: Double? = hasPhys ? (pairCount > 0 ? sumDistNm / Double(pairCount) : 0.0) : nil
            let maxDistNmOpt: Double? = hasPhys ? maxDistNm : nil

            // Majority positive cellID among cluster spots (tie-broken by smallest positive ID).
            var cellVotes: [UInt32: Int] = [:]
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
                channelRanks: memberRanks,
                signature: signature,
                shortSignature: shortSignature,
                spots: clusterSpots,
                centroidX: cx,
                centroidY: cy,
                cellID: majorityCellID,
                maxPairwiseDistancePx: maxDistPx,
                meanPairwiseDistancePx: meanDistPx,
                maxPairwiseDistanceNm: maxDistNmOpt,
                meanPairwiseDistanceNm: meanDistNm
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
                maxPairwiseDistanceNm: d.maxPairwiseDistanceNm,
                meanPairwiseDistanceNm: d.meanPairwiseDistanceNm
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

        // 7. Build combination summaries with unbiased Monte-Carlo / analytical-matched CSR expectation.
        var clustersBySignature: [String: [SpotOverlapCluster]] = [:]
        for c in finalClusters {
            clustersBySignature[c.signature, default: []].append(c)
        }

        let channelCounts: [Int] = orderedChannels.map { totalSpotsByChannel[$0] ?? 0 }
        let csrNull: CSRNullModel? = {
            guard let area = validAreaPx2, radius > 0, !clustersBySignature.isEmpty else { return nil }
            var minX = Double.infinity, maxX = -Double.infinity
            var minY = Double.infinity, maxY = -Double.infinity
            for s in spots {
                if s.xPx < minX { minX = s.xPx }
                if s.xPx > maxX { maxX = s.xPx }
                if s.yPx < minY { minY = s.yPx }
                if s.yPx > maxY { maxY = s.yPx }
            }
            let obsW = maxX - minX
            let obsH = maxY - minY
            let aspect = (obsW > 1e-3 && obsH > 1e-3) ? min(10.0, max(0.1, obsW / obsH)) : 1.0
            return buildCSRNullModel(
                channelCounts: channelCounts,
                areaPx2: area,
                radius: radius,
                aspectRatio: aspect
            )
        }()

        let totalMultiColor = finalClusters.count
        var combinations: [SpotCombinationSummary] = []
        combinations.reserveCapacity(clustersBySignature.count)

        for (sig, group) in clustersBySignature {
            guard let first = group.first else { continue }
            let channels = first.channelsPresent
            let ranks = channels.compactMap { channelRank[$0] }.sorted()

            let sortedDistsPx = group.map(\.meanPairwiseDistancePx).sorted()
            let medDistPx: Double = {
                let n = sortedDistsPx.count
                guard n > 0 else { return 0.0 }
                if n % 2 == 1 { return sortedDistsPx[n / 2] }
                return 0.5 * (sortedDistsPx[n / 2 - 1] + sortedDistsPx[n / 2])
            }()
            let sortedDistsNm = group.compactMap(\.meanPairwiseDistanceNm).sorted()
            let medDistNm: Double? = {
                let n = sortedDistsNm.count
                guard n > 0 else { return nil }
                if n % 2 == 1 { return sortedDistsNm[n / 2] }
                return 0.5 * (sortedDistsNm[n / 2 - 1] + sortedDistsNm[n / 2])
            }()

            let expectedRandom: Double?
            let enrichment: Double?
            if let nullModel = csrNull {
                let expVal = nullModel.expectedCount(forChannelRanks: ranks)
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
                medianDistancePx: medDistPx,
                medianDistanceNm: medDistNm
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

    /// Forwarding overload accepting `pixelSizeYUm` explicitly alongside `physicalSizeXUm`.
    public static func analyze(
        spots: [SpotiflowSpot],
        maxDistancePx: Double,
        physicalSizeXUm: Double? = nil,
        pixelSizeYUm: Double?,
        scopeAreaPx2: Double? = nil,
        channelOrder: [String] = []
    ) -> SpotOverlapAnalysisResult {
        analyze(
            spots: spots,
            maxDistancePx: maxDistancePx,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: pixelSizeYUm,
            scopeAreaPx2: scopeAreaPx2,
            channelOrder: channelOrder
        )
    }

    // MARK: - Unbiased Seeded Deterministic Greedy-Matched CSR Null Model

    private struct SplitMix64 {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
        }

        @inline(__always)
        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }

        @inline(__always)
        mutating func nextUnitDouble() -> Double {
            Double(nextUInt64() >> 11) * (1.0 / 9007199254740992.0)
        }
    }

    private struct CSRNullModel {
        let channelCounts: [Int]
        let areaPx2: Double
        let radius: Double
        let realizations: Int
        let areaScaleFactor: Double
        let didRunMonteCarlo: Bool
        let mcTotalsByMask: [UInt64: Int]
        let mcTotalsByRanks: [[Int]: Int]

        func expectedCount(forChannelRanks ranks: [Int]) -> Double {
            let analytic = analyticalConnectedExclusionExpectation(forChannelRanks: ranks)
            guard didRunMonteCarlo, realizations > 0 else { return analytic }

            let mcTotal: Int
            if let maxRank = ranks.last, maxRank < 64 {
                var mask: UInt64 = 0
                for r in ranks { mask |= (UInt64(1) << UInt64(r)) }
                mcTotal = mcTotalsByMask[mask] ?? 0
            } else {
                mcTotal = mcTotalsByRanks[ranks] ?? 0
            }

            if mcTotal >= 5 {
                return (Double(mcTotal) / Double(realizations)) * areaScaleFactor
            }
            if mcTotal == 0 {
                return analytic
            }
            // Smooth transition for rare events (1...4 hits across all realizations).
            let mcEst = (Double(mcTotal) / Double(realizations)) * areaScaleFactor
            let weight = Double(mcTotal) / 5.0
            return weight * mcEst + (1.0 - weight) * analytic
        }

        /// Closed-form sparse/exclusion-corrected connected-graph expectation for greedy multi-color clustering.
        /// Accounts for both union-of-disks triple geometry `(1 + 3*sqrt(3)/(2*pi))` and exclusion of non-member channels.
        private func analyticalConnectedExclusionExpectation(forChannelRanks ranks: [Int]) -> Double {
            let k = ranks.count
            guard k >= 2, areaPx2 > 0, radius > 0 else { return 0.0 }
            let diskFrac = (Double.pi * radius * radius) / areaPx2
            guard diskFrac > 0 else { return 0.0 }

            let rankSet = Set(ranks)
            var countsInCombo: [Int] = []
            countsInCombo.reserveCapacity(k)
            for r in ranks {
                let c = r < channelCounts.count ? channelCounts[r] : 0
                if c <= 0 { return 0.0 }
                countsInCombo.append(c)
            }
            countsInCombo.sort()

            // Probability that no excluded channel lies within the union of disks around the k-tuple.
            // Two points separated by average pair distance ~0.67r have union disk area ~1.413 * pi * r^2.
            let unionDiskMultiplier: Double = {
                if k == 2 { return 1.4135 }
                if k == 3 { return 1.75 }
                return Double(k) * 0.65
            }()
            var exclusionProb = 1.0
            for (idx, cnt) in channelCounts.enumerated() where !rankSet.contains(idx) && cnt > 0 {
                exclusionProb *= exp(-Double(cnt) * unionDiskMultiplier * diskFrac)
            }

            if k == 2 {
                let nSmall = Double(countsInCombo[0])
                let nLarge = Double(countsInCombo[1])
                let pMatch = 1.0 - exp(-nLarge * diskFrac)
                return nSmall * pMatch * exclusionProb
            }

            if k == 3 {
                // Exact probability that 3 uniform points form a connected distance graph at threshold r:
                // (1 + 3*sqrt(3)/(2*pi)) * (pi*r^2/A)^2 ≈ 1.826993 * diskFrac^2.
                let tripleGeomFactor = 1.0 + (3.0 * sqrt(3.0)) / (2.0 * Double.pi)
                let raw = tripleGeomFactor
                    * Double(countsInCombo[0])
                    * Double(countsInCombo[1])
                    * Double(countsInCombo[2])
                    * diskFrac * diskFrac
                let upperBound = Double(countsInCombo[0])
                    * (1.0 - exp(-Double(countsInCombo[1]) * diskFrac))
                    * (1.0 - exp(-Double(countsInCombo[2]) * diskFrac)) * tripleGeomFactor
                return min(Double(countsInCombo[0]), min(raw, upperBound)) * exclusionProb
            }

            // General k >= 4 connected-cluster estimate bounded by anchor count.
            var prob = 1.0
            for i in 1..<k {
                prob *= (1.0 - exp(-Double(countsInCombo[i]) * diskFrac))
            }
            let cayleyBoost = min(Double(k) * 1.25, pow(1.35, Double(k - 2)))
            return min(Double(countsInCombo[0]), Double(countsInCombo[0]) * prob * cayleyBoost) * exclusionProb
        }
    }

    private static func buildCSRNullModel(
        channelCounts: [Int],
        areaPx2: Double,
        radius: Double,
        aspectRatio: Double
    ) -> CSRNullModel {
        let totalSpots = channelCounts.reduce(0, +)
        guard totalSpots >= 2, areaPx2 > 0, radius > 0 else {
            return CSRNullModel(
                channelCounts: channelCounts,
                areaPx2: areaPx2,
                radius: radius,
                realizations: 0,
                areaScaleFactor: 1.0,
                didRunMonteCarlo: false,
                mcTotalsByMask: [:],
                mcTotalsByRanks: [:]
            )
        }

        // Preserve exact per-channel spatial densities λ_c = n_c / A.
        // For huge clouds (> 20,000 spots), simulate a density-matched sub-window of ~15,000 spots and rescale,
        // using stratified per-realization rounding so rare channels (< 1 expected spot in the sub-window)
        // preserve their EXACT fractional expected density instead of inflating via `max(1, ...)`.
        let maxSimSpots = 20_000
        let scale: Double
        let simArea: Double
        let areaScaleFactor: Double
        if totalSpots > maxSimSpots {
            let target = 15_000.0
            scale = target / Double(totalSpots)
            simArea = areaPx2 * scale
            areaScaleFactor = areaPx2 / simArea
        } else {
            scale = 1.0
            simArea = areaPx2
            areaScaleFactor = 1.0
        }

        let numChannels = channelCounts.count
        let expectedSimCounts: [Double] = channelCounts.map { Double($0) * scale }
        let baseSimCounts: [Int] = channelCounts.enumerated().map { idx, cnt in
            scale == 1.0 ? cnt : Int(floor(expectedSimCounts[idx]))
        }
        let fracSimCounts: [Double] = channelCounts.enumerated().map { idx, _ in
            scale == 1.0 ? 0.0 : max(0.0, min(1.0, expectedSimCounts[idx] - Double(baseSimCounts[idx])))
        }
        let maxSimTotal = channelCounts.enumerated().reduce(0) { acc, pair in
            let (idx, cnt) = pair
            if cnt <= 0 { return acc }
            if scale == 1.0 { return acc + cnt }
            return acc + baseSimCounts[idx] + (fracSimCounts[idx] > 1e-12 ? 1 : 0)
        }

        var crossPairs = 0.0
        for i in 0..<numChannels {
            for j in (i + 1)..<numChannels {
                crossPairs += expectedSimCounts[i] * expectedSimCounts[j]
            }
        }
        let estEdges = crossPairs * (Double.pi * radius * radius / max(1e-9, simArea))

        let cellSize = max(1.0, radius)
        let simW = sqrt(simArea * aspectRatio)
        let simH = simArea / max(1e-12, simW)
        let rawGridW = simW / cellSize
        let rawGridH = simH / cellSize

        // Guard against degenerate ultra-dense regimes or astronomical spatial domains (where analytical CSR is exact).
        guard estEdges.isFinite, estEdges <= 250_000.0, maxSimTotal >= 2,
              simW.isFinite, simH.isFinite, simW > 0, simH > 0,
              rawGridW.isFinite, rawGridH.isFinite,
              rawGridW < Double(Int32.max / 4), rawGridH < Double(Int32.max / 4) else {
            return CSRNullModel(
                channelCounts: channelCounts,
                areaPx2: areaPx2,
                radius: radius,
                realizations: 0,
                areaScaleFactor: 1.0,
                didRunMonteCarlo: false,
                mcTotalsByMask: [:],
                mcTotalsByRanks: [:]
            )
        }

        let realizations = estEdges <= 60_000.0 ? 16 : 12

        // Deterministic seed derived strictly from problem parameters via non-trapping bit patterns.
        var seed: UInt64 = 0x517C_C1B7_2722_0A95
        seed ^= UInt64(numChannels) &* 0x9E37_79B9_7F4A_7C15
        for c in channelCounts {
            seed = (seed &* 0xBF58_476D_1CE4_E5B9) ^ UInt64(bitPattern: Int64(c))
        }
        seed ^= areaPx2.bitPattern &* 0x94D0_49BB_1331_11EB
        seed ^= radius.bitPattern &* 0xBF58_476D_1CE4_E5B9
        var rng = SplitMix64(seed: seed)

        // Independent randomized phases per channel for low-variance stratified fractional counts across realizations.
        var channelPhases = [Double](repeating: 0.0, count: numChannels)
        if scale < 1.0 {
            for c in 0..<numChannels {
                channelPhases[c] = rng.nextUnitDouble()
            }
        }

        // Pre-allocate reusable SoA buffers across all Monte-Carlo realizations.
        var xs = [Double](repeating: 0.0, count: maxSimTotal)
        var ys = [Double](repeating: 0.0, count: maxSimTotal)
        var chRanks = [Int](repeating: 0, count: maxSimTotal)
        if scale == 1.0 {
            var pos = 0
            for c in 0..<numChannels {
                for _ in 0..<baseSimCounts[c] {
                    chRanks[pos] = c
                    pos += 1
                }
            }
        }

        let useBitmask = numChannels <= 64
        var mcTotalsByMask: [UInt64: Int] = [:]
        var mcTotalsByRanks: [[Int]: Int] = [:]

        let r2 = radius * radius
        let centroidLimit = 1.5 * radius
        let centroidLimit2 = centroidLimit * centroidLimit + 1e-12

        let useFlatGrid = (rawGridW <= 4095.0 && rawGridH <= 4095.0 && (rawGridW + 1.0) * (rawGridH + 1.0) <= 2_000_000.0)
        let gridW = useFlatGrid ? max(1, Int(ceil(rawGridW)) + 1) : 1
        let gridH = useFlatGrid ? max(1, Int(ceil(rawGridH)) + 1) : 1

        var cellCounts = useFlatGrid ? [Int](repeating: 0, count: gridW * gridH) : []
        var cellStarts = useFlatGrid ? [Int](repeating: 0, count: gridW * gridH + 1) : []
        var cellCursor = useFlatGrid ? [Int](repeating: 0, count: gridW * gridH) : []
        var sortedIdx = useFlatGrid ? [Int](repeating: 0, count: maxSimTotal) : []

        struct SimEdge {
            let i: Int
            let j: Int
            let d2: Double
        }
        struct SimCluster {
            var members: [Int]
            var mask: UInt64
            var channelSet: Set<Int>
            var sumX: Double
            var sumY: Double
            var active: Bool
        }

        var edges: [SimEdge] = []
        edges.reserveCapacity(max(64, Int(estEdges * 1.3)))
        var clusterOf = [Int](repeating: -1, count: maxSimTotal)
        var working: [SimCluster] = []
        working.reserveCapacity(max(64, Int(estEdges * 0.6)))

        for rIdx in 0..<realizations {
            let simTotal: Int
            if scale < 1.0 {
                var pos = 0
                for c in 0..<numChannels {
                    var cnt = baseSimCounts[c]
                    let frac = fracSimCounts[c]
                    if frac > 1e-12 {
                        let phase = channelPhases[c]
                        let prevTick = Int(floor((Double(rIdx) + phase) * frac))
                        let nextTick = Int(floor((Double(rIdx + 1) + phase) * frac))
                        if nextTick > prevTick {
                            cnt += 1
                        }
                    }
                    for _ in 0..<cnt {
                        chRanks[pos] = c
                        pos += 1
                    }
                }
                simTotal = pos
            } else {
                simTotal = maxSimTotal
            }
            guard simTotal >= 2 else { continue }

            for i in 0..<simTotal {
                xs[i] = rng.nextUnitDouble() * simW
                ys[i] = rng.nextUnitDouble() * simH
            }

            edges.removeAll(keepingCapacity: true)

            if useFlatGrid {
                let nCells = gridW * gridH
                for c in 0..<nCells { cellCounts[c] = 0 }
                for i in 0..<simTotal {
                    let cx = min(gridW - 1, max(0, Int(xs[i] / cellSize)))
                    let cy = min(gridH - 1, max(0, Int(ys[i] / cellSize)))
                    cellCounts[cy * gridW + cx] += 1
                }
                var sum = 0
                for c in 0..<nCells {
                    cellStarts[c] = sum
                    cellCursor[c] = sum
                    sum += cellCounts[c]
                }
                cellStarts[nCells] = sum
                for i in 0..<simTotal {
                    let cx = min(gridW - 1, max(0, Int(xs[i] / cellSize)))
                    let cy = min(gridH - 1, max(0, Int(ys[i] / cellSize)))
                    let cell = cy * gridW + cx
                    sortedIdx[cellCursor[cell]] = i
                    cellCursor[cell] += 1
                }

                // Visit each cell + its 4 forward neighbors: covers every 3×3 unordered pair exactly once.
                for cy in 0..<gridH {
                    let rowOff = cy * gridW
                    for cx in 0..<gridW {
                        let cell = rowOff + cx
                        let s0 = cellStarts[cell]
                        let e0 = cellStarts[cell + 1]
                        guard s0 < e0 else { continue }

                        // Same cell
                        if e0 - s0 >= 2 {
                            for p in s0..<(e0 - 1) {
                                let i = sortedIdx[p]
                                let xi = xs[i], yi = ys[i], ci = chRanks[i]
                                for q in (p + 1)..<e0 {
                                    let j = sortedIdx[q]
                                    if chRanks[j] == ci { continue }
                                    let dx = xi - xs[j]
                                    let dy = yi - ys[j]
                                    let d2 = dx * dx + dy * dy
                                    if d2 <= r2 {
                                        edges.append(SimEdge(i: i < j ? i : j, j: i < j ? j : i, d2: d2))
                                    }
                                }
                            }
                        }

                        // Forward neighbors: (+1, 0), (-1, +1), (0, +1), (+1, +1)
                        let neighborCells: [(Int, Int)] = [
                            (cx + 1, cy),
                            (cx - 1, cy + 1),
                            (cx, cy + 1),
                            (cx + 1, cy + 1),
                        ]
                        for (nx, ny) in neighborCells {
                            guard nx >= 0, nx < gridW, ny < gridH else { continue }
                            let nCell = ny * gridW + nx
                            let s1 = cellStarts[nCell]
                            let e1 = cellStarts[nCell + 1]
                            guard s1 < e1 else { continue }
                            for p in s0..<e0 {
                                let i = sortedIdx[p]
                                let xi = xs[i], yi = ys[i], ci = chRanks[i]
                                for q in s1..<e1 {
                                    let j = sortedIdx[q]
                                    if chRanks[j] == ci { continue }
                                    let dx = xi - xs[j]
                                    let dy = yi - ys[j]
                                    let d2 = dx * dx + dy * dy
                                    if d2 <= r2 {
                                        edges.append(SimEdge(i: i < j ? i : j, j: i < j ? j : i, d2: d2))
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                var hashGrid: [Int64: [Int]] = [:]
                hashGrid.reserveCapacity(simTotal)
                @inline(__always)
                func pack(_ cx: Int, _ cy: Int) -> Int64 {
                    (Int64(cx) << 32) | Int64(UInt32(bitPattern: Int32(cy)))
                }
                for i in 0..<simTotal {
                    let cx = Int(floor(xs[i] / cellSize))
                    let cy = Int(floor(ys[i] / cellSize))
                    hashGrid[pack(cx, cy), default: []].append(i)
                }
                for i in 0..<simTotal {
                    let xi = xs[i], yi = ys[i], ci = chRanks[i]
                    let cx = Int(floor(xi / cellSize))
                    let cy = Int(floor(yi / cellSize))
                    for dy in -1...1 {
                        for dx in -1...1 {
                            guard let bucket = hashGrid[pack(cx + dx, cy + dy)] else { continue }
                            for j in bucket where j > i {
                                if chRanks[j] == ci { continue }
                                let ddx = xi - xs[j]
                                let ddy = yi - ys[j]
                                let d2 = ddx * ddx + ddy * ddy
                                if d2 <= r2 {
                                    edges.append(SimEdge(i: i, j: j, d2: d2))
                                }
                            }
                        }
                    }
                }
            }

            edges.sort { a, b in
                if a.d2 != b.d2 { return a.d2 < b.d2 }
                return a.i != b.i ? a.i < b.i : a.j < b.j
            }

            for i in 0..<simTotal { clusterOf[i] = -1 }
            working.removeAll(keepingCapacity: true)

            func canAdd(_ spotIdx: Int, to cIdx: Int) -> Bool {
                let wc = working[cIdx]
                let ch = chRanks[spotIdx]
                if useBitmask {
                    if (wc.mask & (UInt64(1) << UInt64(ch))) != 0 { return false }
                } else {
                    if wc.channelSet.contains(ch) { return false }
                }
                let n = Double(wc.members.count)
                let curCX = wc.sumX / n
                let curCY = wc.sumY / n
                let sx = xs[spotIdx], sy = ys[spotIdx]
                let dxCur = sx - curCX
                let dyCur = sy - curCY
                guard dxCur * dxCur + dyCur * dyCur <= centroidLimit2 else { return false }

                let newN = n + 1.0
                let newCX = (wc.sumX + sx) / newN
                let newCY = (wc.sumY + sy) / newN
                let dxNew = sx - newCX
                let dyNew = sy - newCY
                guard dxNew * dxNew + dyNew * dyNew <= centroidLimit2 else { return false }
                for mIdx in wc.members {
                    let dmx = xs[mIdx] - newCX
                    let dmy = ys[mIdx] - newCY
                    if dmx * dmx + dmy * dmy > centroidLimit2 { return false }
                }
                return true
            }

            func canMergeSim(_ idxA: Int, _ idxB: Int) -> Bool {
                let a = working[idxA]
                let b = working[idxB]
                if useBitmask {
                    if (a.mask & b.mask) != 0 { return false }
                } else {
                    if !a.channelSet.isDisjoint(with: b.channelSet) { return false }
                }
                let totalN = Double(a.members.count + b.members.count)
                let mergedCX = (a.sumX + b.sumX) / totalN
                let mergedCY = (a.sumY + b.sumY) / totalN
                for mIdx in a.members {
                    let dmx = xs[mIdx] - mergedCX
                    let dmy = ys[mIdx] - mergedCY
                    if dmx * dmx + dmy * dmy > centroidLimit2 { return false }
                }
                for mIdx in b.members {
                    let dmx = xs[mIdx] - mergedCX
                    let dmy = ys[mIdx] - mergedCY
                    if dmx * dmx + dmy * dmy > centroidLimit2 { return false }
                }
                return true
            }

            for edge in edges {
                let ci = clusterOf[edge.i]
                let cj = clusterOf[edge.j]
                if ci == -1 && cj == -1 {
                    let newID = working.count
                    let rI = chRanks[edge.i]
                    let rJ = chRanks[edge.j]
                    let mask: UInt64 = useBitmask ? ((UInt64(1) << UInt64(rI)) | (UInt64(1) << UInt64(rJ))) : 0
                    let set: Set<Int> = useBitmask ? [] : [rI, rJ]
                    working.append(SimCluster(
                        members: [edge.i, edge.j],
                        mask: mask,
                        channelSet: set,
                        sumX: xs[edge.i] + xs[edge.j],
                        sumY: ys[edge.i] + ys[edge.j],
                        active: true
                    ))
                    clusterOf[edge.i] = newID
                    clusterOf[edge.j] = newID
                } else if ci >= 0 && cj == -1 {
                    if canAdd(edge.j, to: ci) {
                        working[ci].members.append(edge.j)
                        let rJ = chRanks[edge.j]
                        if useBitmask { working[ci].mask |= (UInt64(1) << UInt64(rJ)) }
                        else { working[ci].channelSet.insert(rJ) }
                        working[ci].sumX += xs[edge.j]
                        working[ci].sumY += ys[edge.j]
                        clusterOf[edge.j] = ci
                    }
                } else if ci == -1 && cj >= 0 {
                    if canAdd(edge.i, to: cj) {
                        working[cj].members.append(edge.i)
                        let rI = chRanks[edge.i]
                        if useBitmask { working[cj].mask |= (UInt64(1) << UInt64(rI)) }
                        else { working[cj].channelSet.insert(rI) }
                        working[cj].sumX += xs[edge.i]
                        working[cj].sumY += ys[edge.i]
                        clusterOf[edge.i] = cj
                    }
                } else if ci >= 0 && cj >= 0 && ci != cj {
                    if canMergeSim(ci, cj) {
                        let bMembers = working[cj].members
                        working[ci].members.append(contentsOf: bMembers)
                        if useBitmask { working[ci].mask |= working[cj].mask }
                        else { working[ci].channelSet.formUnion(working[cj].channelSet) }
                        working[ci].sumX += working[cj].sumX
                        working[ci].sumY += working[cj].sumY
                        working[cj].active = false
                        for mIdx in bMembers { clusterOf[mIdx] = ci }
                    }
                }
            }

            for wc in working where wc.active && wc.members.count >= 2 {
                if useBitmask {
                    mcTotalsByMask[wc.mask, default: 0] += 1
                } else {
                    mcTotalsByRanks[wc.channelSet.sorted(), default: 0] += 1
                }
            }
        }

        return CSRNullModel(
            channelCounts: channelCounts,
            areaPx2: areaPx2,
            radius: radius,
            realizations: realizations,
            areaScaleFactor: areaScaleFactor,
            didRunMonteCarlo: true,
            mcTotalsByMask: mcTotalsByMask,
            mcTotalsByRanks: mcTotalsByRanks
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
