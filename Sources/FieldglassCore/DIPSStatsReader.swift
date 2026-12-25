import Foundation

/// Loads DIPS per-cell `*_mask_stats.csv` tables for the open field of view.
public enum DIPSStatsReader {
    public static func findAndLoadCellTable(for imageURL: URL, maskURL: URL?) -> DIPSCellTable? {
        let fov = DIPSFiles.fovToken(imageURL) ?? maskURL.flatMap(DIPSFiles.fovToken)
        let stems = matchStems(imageURL: imageURL, maskURL: maskURL)
        guard let csv = locateCSV(imageURL: imageURL, maskURL: maskURL, fov: fov, stems: stems) else { return nil }
        let filter = csv.lastPathComponent.lowercased() == "combined_stats.csv"
        return load(csv, fov: fov, stems: stems, filterCombined: filter)
    }

    static func load(_ csv: URL, fov: String?, stems: [String], filterCombined: Bool) -> DIPSCellTable? {
        guard var text = try? String(contentsOf: csv, encoding: .utf8) else { return nil }
        if text.hasPrefix("\u{feff}") { text.removeFirst() }
        var rows = DIPSCSV.rows(text)
        guard let header = rows.first else { return nil }
        rows.removeFirst()
        let titles = header.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let columns = Dictionary(uniqueKeysWithValues: titles.enumerated().map { ($1.lowercased(), $0) })
        func field(_ names: String..., in row: [String]) -> String? {
            for name in names {
                guard let index = columns[name], index < row.count else { continue }
                let value = row[index].trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
            return nil
        }
        let metrics = channelColumns(titles)
        let wavelengths = metrics.keys.sorted()
        var cells: [UInt32: DIPSCellStats] = [:]
        var order: [UInt32] = []
        var profiles: [String: Int] = [:]
        for raw in rows where !raw.allSatisfy(\.isEmpty) {
            if filterCombined, let source = field("source_file", in: raw), !sourceMatches(source, fov: fov, stems: stems) {
                continue
            }
            guard let idText = field("cell_id", in: raw), let cellID = parseUInt32(idText), cells[cellID] == nil else { continue }
            let channels = wavelengths.map { nm -> DIPSCellChannelStats in
                let column = metrics[nm] ?? [:]
                func value(_ metric: ChannelMetric) -> String? {
                    guard let index = column[metric], index < raw.count else { return nil }
                    let text = raw[index].trimmingCharacters(in: .whitespacesAndNewlines)
                    return text.isEmpty ? nil : text
                }
                return DIPSCellChannelStats(
                    wavelengthNm: nm,
                    meanIntensity: parseDouble(value(.mean)),
                    medianIntensity: parseDouble(value(.median)),
                    correctedMean: parseDouble(value(.corrected)),
                    snr: parseDouble(value(.snr)),
                    localBleed: parseDouble(value(.bleed)),
                    signalPositive: parseBool(value(.positive)),
                    signalPositiveOtsu: parseBool(value(.positiveOtsu)),
                    gmmState: value(.gmmLabel) ?? value(.gmm)
                )
            }
            let profile = field("signal_profile", in: raw)
            if let profile { profiles[profile, default: 0] += 1 }
            let cell = DIPSCellStats(
                cellID: cellID,
                areaPx: parseDouble(field("area", in: raw)),
                areaUm2: parseDouble(field("area_um2", in: raw)),
                centroidX: parseDouble(field("centroid_x", in: raw)),
                centroidY: parseDouble(field("centroid_y", in: raw)),
                solidity: parseDouble(field("solidity", in: raw)),
                eccentricity: parseDouble(field("eccentricity", in: raw)),
                distanceToBorderUm: parseDouble(field("distance_to_border_um", in: raw)),
                nearestNeighborDistance: parseDouble(field("nearest_neighbor_distance", in: raw)),
                signalProfile: profile,
                nPositiveChannels: parseInt(field("n_positive_channels", in: raw)),
                channels: channels
            )
            cells[cellID] = cell
            order.append(cellID)
        }
        return DIPSCellTable(
            csvURL: csv,
            cellsByID32: cells,
            orderedCellIDs32: order,
            wavelengths: wavelengths,
            signalProfileCounts: profiles
        )
    }
}

// MARK: - CSV location

private extension DIPSStatsReader {
    static func locateCSV(imageURL: URL, maskURL: URL?, fov: String?, stems: [String]) -> URL? {
        var folders: [URL] = []
        let imageDir = imageURL.deletingLastPathComponent()
        folders.append(imageDir.appendingPathComponent("_statistics", isDirectory: true))
        folders.append(imageDir.deletingLastPathComponent().appendingPathComponent("_statistics", isDirectory: true))
        if let maskURL {
            let maskDir = maskURL.deletingLastPathComponent()
            folders.append(maskDir.appendingPathComponent("_statistics", isDirectory: true))
            folders.append(maskDir.deletingLastPathComponent().appendingPathComponent("_statistics", isDirectory: true))
        }
        if let experiment = DIPSFiles.experimentRoot(containing: imageURL) {
            if let projection = DIPSFiles.projectionRoot(for: imageURL, experiment: experiment) {
                folders.append(projection.appendingPathComponent("_statistics", isDirectory: true))
            }
            folders.append(experiment.appendingPathComponent("_statistics", isDirectory: true))
            var dir = imageDir
            var guardrail = 0
            while dir.path != experiment.path && dir.path != "/" && guardrail < 8 {
                guardrail += 1
                folders.append(dir.appendingPathComponent("_statistics", isDirectory: true))
                dir = dir.deletingLastPathComponent()
            }
        }
        var seen = Set<String>()
        var best: (score: Int, url: URL)?
        for folder in folders where seen.insert(folder.standardizedFileURL.path).inserted {
            for file in DIPSFiles.files(folder) {
                let score = scoreCSV(file, fov: fov, stems: stems)
                guard score > 0 else { continue }
                if best == nil || score > best!.score { best = (score, file) }
            }
        }
        return best?.url
    }

    private static let maskStatsSuffixes = [
        "_mask.ome_stats.csv",
        "_masks.ome_stats.csv",
        "_mask_stats.csv",
        "_masks_stats.csv"
    ]

    static func scoreCSV(_ url: URL, fov: String?, stems: [String]) -> Int {
        let name = url.lastPathComponent.lowercased()
        guard name.hasSuffix(".csv") else { return 0 }
        if name == "combined_stats.csv" { return 10 }
        let matchedSuffix = maskStatsSuffixes.first { name.hasSuffix($0) }
        guard matchedSuffix != nil || name.contains("mask_stats") || name.contains("mask.ome_stats") else { return 0 }
        let base: String
        if let suffix = matchedSuffix {
            base = String(name.dropLast(suffix.count))
        } else {
            base = name
                .replacingOccurrences(of: "_mask.ome_stats.csv", with: "")
                .replacingOccurrences(of: "_masks.ome_stats.csv", with: "")
                .replacingOccurrences(of: "_mask_stats.csv", with: "")
                .replacingOccurrences(of: "_masks_stats.csv", with: "")
        }
        if stems.contains(base) { return 100 }
        if let fov,
           name.contains("_" + fov + "_")
            || maskStatsSuffixes.contains(where: { name.hasSuffix("_" + fov + $0) }) {
            return 80
        }
        if stems.contains(where: { stemSharesPrefix($0, base) }) { return 60 }
        return 0
    }

    static func stemSharesPrefix(_ lhs: String, _ rhs: String) -> Bool {
        guard lhs != rhs else { return true }
        if lhs.hasPrefix(rhs) { return boundary(lhs, after: rhs.count) }
        if rhs.hasPrefix(lhs) { return boundary(rhs, after: lhs.count) }
        return false
    }

    static func boundary(_ text: String, after count: Int) -> Bool {
        let index = text.index(text.startIndex, offsetBy: count, limitedBy: text.endIndex) ?? text.endIndex
        return index == text.endIndex || text[index] == "_" || text[index] == "."
    }

    static func matchStems(imageURL: URL, maskURL: URL?) -> [String] {
        var stems = [stripStem(DIPSInspector.tiffStem(of: imageURL))]
        if let maskURL { stems.append(stripStem(DIPSInspector.tiffStem(of: maskURL))) }
        return Array(Set(stems.map { $0.lowercased() })).filter { !$0.isEmpty }
    }

    static func stripStem(_ stem: String) -> String {
        var text = stem.lowercased()
        for suffix in [
            "_mask.ome_stats", "_masks.ome_stats",
            "_mask_stats", "_masks_stats",
            "_mask.ome", "_masks.ome",
            "_masks", "_mask", "_seg"
        ] where text.hasSuffix(suffix) {
            text.removeLast(suffix.count)
        }
        return text
    }

    static func sourceMatches(_ source: String, fov: String?, stems: [String]) -> Bool {
        let base = stripStem(URL(fileURLWithPath: source).deletingPathExtension().lastPathComponent)
        if stems.contains(base) { return true }
        if stems.contains(where: { base.hasPrefix($0) || $0.hasPrefix(base) }) { return true }
        if let fov, base.contains("_" + fov + "_") || base.hasSuffix("_" + fov) { return true }
        return false
    }
}

// MARK: - Field parsing

private enum ChannelMetric: Hashable {
    case mean, median, corrected, snr, bleed, positive, positiveOtsu, gmm, gmmLabel
}

private extension DIPSStatsReader {
    static func channelColumns(_ titles: [String]) -> [Int: [ChannelMetric: Int]] {
        let prefixes: [(String, ChannelMetric)] = [
            ("corrected_mean_intensity_", .corrected),
            ("mean_intensity_", .mean),
            ("median_intensity_", .median),
            ("signal_positive_otsu_", .positiveOtsu),
            ("signal_positive_", .positive),
            ("local_bleed_", .bleed),
            ("gmm_label_", .gmmLabel),
            ("gmm_state_", .gmm),
            ("snr_", .snr)
        ]
        var found: [Int: [ChannelMetric: Int]] = [:]
        for (index, title) in titles.enumerated() {
            let name = title.lowercased()
            for (prefix, metric) in prefixes where name.hasPrefix(prefix) {
                let suffix = name.dropFirst(prefix.count)
                guard let nm = Int(suffix), (300...900).contains(nm) else { continue }
                found[nm, default: [:]][metric] = index
                break
            }
        }
        return found
    }

    static func parseDouble(_ text: String?) -> Double? {
        guard var text else { return nil }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text == "nan" || text == "NaN" || text == "NA" || text == "null" || text == "None" { return nil }
        guard let value = Double(text), value.isFinite else { return nil }
        return value
    }

    static func parseInt(_ text: String?) -> Int? {
        guard let value = parseDouble(text) else { return nil }
        return Int(value)
    }

    static func parseUInt32(_ text: String) -> UInt32? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = UInt32(trimmed) { return exact }
        guard let value = parseDouble(trimmed),
              value >= 0,
              value <= Double(UInt32.max),
              value.rounded() == value else {
            return nil
        }
        return UInt32(value)
    }

    static func parseBool(_ text: String?) -> Bool? {
        guard let text else { return nil }
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1", "yes", "y": return true
        case "false", "0", "no", "n": return false
        default: return nil
        }
    }
}

enum DIPSCSV {
    static func rows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var iterator = text.makeIterator()
        while let character = iterator.next() {
            if quoted {
                if character == "\"" {
                    if let next = iterator.next() {
                        if next == "\"" { field.append("\"") }
                        else {
                            quoted = false
                            if next == "," { row.append(field); field = "" }
                            else if next == "\n" { row.append(field); field = ""; rows.append(row); row = [] }
                            else if next == "\r" { row.append(field); field = "" }
                            else { field.append(next) }
                        }
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(character)
                }
            } else if character == "\"" && field.isEmpty {
                quoted = true
            } else if character == "," {
                row.append(field)
                field = ""
            } else if character == "\n" {
                row.append(field)
                field = ""
                rows.append(row)
                row = []
            } else if character != "\r" {
                field.append(character)
            }
        }
        if quoted || !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    static func splitLine(_ line: String) -> [String] {
        rows(line).first ?? []
    }
}
