import CoreGraphics
import Foundation

// MARK: - Spatial Compartment & Multi-Layer Combination Engine

public enum CompartmentRule: String, CaseIterable, Codable, Identifiable, Sendable, Hashable {
    case all = "All"
    case insidePrimary = "Inside Mask A"
    case outsidePrimary = "Outside Mask A"
    case cytoplasm = "Mask A − Mask B (Cytoplasm)"
    case both = "Mask A ∩ Mask B (Overlap)"
    case primaryRim = "Mask A Rim / Periphery"
    case primaryInterior = "Mask A Interior / Core"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .all: return "All"
        case .insidePrimary: return "Inside A"
        case .outsidePrimary: return "Outside A"
        case .cytoplasm: return "A − B"
        case .both: return "A ∩ B"
        case .primaryRim: return "Rim"
        case .primaryInterior: return "Interior"
        }
    }

    public var requiresSecondaryMask: Bool {
        self == .cytoplasm || self == .both
    }
}

public struct CompartmentSelectionConfig: Codable, Equatable, Hashable, Sendable {
    public var primaryMaskLayerID: UUID?
    public var secondaryMaskLayerID: UUID?
    public var rule: CompartmentRule
    public var rimWidthPx: Int
    public var restrictToROIs: Bool
    public var selectedROIIDs: Set<UUID>?
    public var selectedSpotLayerIDs: Set<String>?
    public var selectedMaskLayerIDs: Set<UUID>?

    public var clampedRimWidthPx: Int {
        min(32, max(1, rimWidthPx))
    }

    public init(
        primaryMaskLayerID: UUID? = nil,
        secondaryMaskLayerID: UUID? = nil,
        rule: CompartmentRule = .all,
        rimWidthPx: Int = 3,
        restrictToROIs: Bool = false,
        selectedROIIDs: Set<UUID>? = nil,
        selectedSpotLayerIDs: Set<String>? = nil,
        selectedMaskLayerIDs: Set<UUID>? = nil
    ) {
        self.primaryMaskLayerID = primaryMaskLayerID
        self.secondaryMaskLayerID = secondaryMaskLayerID
        self.rule = rule
        self.rimWidthPx = min(32, max(1, rimWidthPx))
        self.restrictToROIs = restrictToROIs
        self.selectedROIIDs = selectedROIIDs
        self.selectedSpotLayerIDs = selectedSpotLayerIDs
        self.selectedMaskLayerIDs = selectedMaskLayerIDs
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let primaryMaskLayerID = try c.decodeIfPresent(UUID.self, forKey: .primaryMaskLayerID)
        let secondaryMaskLayerID = try c.decodeIfPresent(UUID.self, forKey: .secondaryMaskLayerID)
        let rule = try c.decodeIfPresent(CompartmentRule.self, forKey: .rule) ?? .all
        let rimWidthPx = try c.decodeIfPresent(Int.self, forKey: .rimWidthPx) ?? 3
        let restrictToROIs = try c.decodeIfPresent(Bool.self, forKey: .restrictToROIs) ?? false
        let selectedROIIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .selectedROIIDs)
        let selectedSpotLayerIDs = try c.decodeIfPresent(Set<String>.self, forKey: .selectedSpotLayerIDs)
        let selectedMaskLayerIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .selectedMaskLayerIDs)
        self.init(
            primaryMaskLayerID: primaryMaskLayerID,
            secondaryMaskLayerID: secondaryMaskLayerID,
            rule: rule,
            rimWidthPx: rimWidthPx,
            restrictToROIs: restrictToROIs,
            selectedROIIDs: selectedROIIDs,
            selectedSpotLayerIDs: selectedSpotLayerIDs,
            selectedMaskLayerIDs: selectedMaskLayerIDs
        )
    }
}

public struct LabeledSpotSource: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let spots: [SpotiflowSpot]

    public init(id: String, name: String, spots: [SpotiflowSpot]) {
        self.id = id
        self.name = name
        self.spots = spots
    }
}

public struct CompartmentalizedSpotRecord: Identifiable, Sendable, Equatable {
    public let id: String
    public let spotLayerID: String
    public let spotLayerName: String
    public let spot: SpotiflowSpot
    public let primaryMaskID: UInt32
    public let secondaryMaskID: UInt32
    public let compartment: String
    /// Unbounded integer Euclidean distance to the nearest primary cell boundary (ceiling of exact EDT; `1` on boundary pixels, `nil` outside primary mask).
    public let distanceToPrimaryEdgePx: Int?
    /// Exact unbounded 2D Euclidean distance (px) to the nearest primary cell boundary (`1.0` on boundary pixels, `nil` outside primary mask).
    public let exactDistanceToPrimaryEdgePx: Double?
    public let roiName: String?

    public init(
        spotLayerID: String,
        spotLayerName: String,
        spot: SpotiflowSpot,
        primaryMaskID: UInt32,
        secondaryMaskID: UInt32,
        compartment: String,
        distanceToPrimaryEdgePx: Int?,
        roiName: String?,
        exactDistanceToPrimaryEdgePx: Double? = nil
    ) {
        self.id = "\(spotLayerID):\(spot.id)"
        self.spotLayerID = spotLayerID
        self.spotLayerName = spotLayerName
        self.spot = spot
        self.primaryMaskID = primaryMaskID
        self.secondaryMaskID = secondaryMaskID
        self.compartment = compartment
        self.distanceToPrimaryEdgePx = distanceToPrimaryEdgePx
        self.exactDistanceToPrimaryEdgePx = exactDistanceToPrimaryEdgePx ?? distanceToPrimaryEdgePx.map(Double.init)
        self.roiName = roiName
    }
}

public struct CompartmentalizedCellRecord: Identifiable, Sendable, Equatable {
    public let id: UInt32
    public let primaryMaskName: String
    public let secondaryMaskName: String?
    public let roiName: String?
    public let areaPx: Int
    public let areaUm2: Double?
    public let secondaryObjectCount: Int
    public let secondaryOverlapAreaPx: Int
    public let secondaryAreaFraction: Double
    public let totalSpots: Int
    public let inSecondarySpots: Int
    public let cytoplasmSpots: Int
    public let rimSpots: Int
    public let interiorSpots: Int
    public let secondarySpotFraction: Double?
    public let perChannelTotalSpots: [String: Int]
    public let perChannelInSecondarySpots: [String: Int]
    public let perChannelCytoplasmSpots: [String: Int]

    public init(
        id: UInt32,
        primaryMaskName: String,
        secondaryMaskName: String?,
        roiName: String?,
        areaPx: Int,
        areaUm2: Double?,
        secondaryObjectCount: Int,
        secondaryOverlapAreaPx: Int,
        secondaryAreaFraction: Double,
        totalSpots: Int,
        inSecondarySpots: Int,
        cytoplasmSpots: Int,
        rimSpots: Int,
        interiorSpots: Int,
        secondarySpotFraction: Double?,
        perChannelTotalSpots: [String: Int],
        perChannelInSecondarySpots: [String: Int],
        perChannelCytoplasmSpots: [String: Int]
    ) {
        self.id = id
        self.primaryMaskName = primaryMaskName
        self.secondaryMaskName = secondaryMaskName
        self.roiName = roiName
        self.areaPx = areaPx
        self.areaUm2 = areaUm2
        self.secondaryObjectCount = secondaryObjectCount
        self.secondaryOverlapAreaPx = secondaryOverlapAreaPx
        self.secondaryAreaFraction = secondaryAreaFraction
        self.totalSpots = totalSpots
        self.inSecondarySpots = inSecondarySpots
        self.cytoplasmSpots = cytoplasmSpots
        self.rimSpots = rimSpots
        self.interiorSpots = interiorSpots
        self.secondarySpotFraction = secondarySpotFraction
        self.perChannelTotalSpots = perChannelTotalSpots
        self.perChannelInSecondarySpots = perChannelInSecondarySpots
        self.perChannelCytoplasmSpots = perChannelCytoplasmSpots
    }
}

public struct CompartmentAnalysisResult: Sendable, Equatable {
    public let config: CompartmentSelectionConfig
    public let primaryMaskName: String?
    public let secondaryMaskName: String?
    public let channelLabels: [String]
    public let matchingSpots: [CompartmentalizedSpotRecord]
    public let allAnnotatedSpots: [CompartmentalizedSpotRecord]
    public let cells: [CompartmentalizedCellRecord]
    public let countsByCompartment: [(compartment: String, count: Int)]
    public let notes: [String]

    public init(
        config: CompartmentSelectionConfig,
        primaryMaskName: String?,
        secondaryMaskName: String?,
        channelLabels: [String],
        matchingSpots: [CompartmentalizedSpotRecord],
        allAnnotatedSpots: [CompartmentalizedSpotRecord],
        cells: [CompartmentalizedCellRecord],
        countsByCompartment: [(compartment: String, count: Int)],
        notes: [String] = []
    ) {
        self.config = config
        self.primaryMaskName = primaryMaskName
        self.secondaryMaskName = secondaryMaskName
        self.channelLabels = channelLabels
        self.matchingSpots = matchingSpots
        self.allAnnotatedSpots = allAnnotatedSpots
        self.cells = cells
        self.countsByCompartment = countsByCompartment
        self.notes = notes
    }

    public static func == (lhs: CompartmentAnalysisResult, rhs: CompartmentAnalysisResult) -> Bool {
        guard lhs.config == rhs.config,
              lhs.primaryMaskName == rhs.primaryMaskName,
              lhs.secondaryMaskName == rhs.secondaryMaskName,
              lhs.channelLabels == rhs.channelLabels,
              lhs.matchingSpots == rhs.matchingSpots,
              lhs.allAnnotatedSpots == rhs.allAnnotatedSpots,
              lhs.cells == rhs.cells,
              lhs.notes == rhs.notes,
              lhs.countsByCompartment.count == rhs.countsByCompartment.count else {
            return false
        }
        for (a, b) in zip(lhs.countsByCompartment, rhs.countsByCompartment) {
            if a.compartment != b.compartment || a.count != b.count { return false }
        }
        return true
    }

    private static func escapeCell(_ value: String, delimiter: String) -> String {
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

    public func formatSpotsTable(delimiter: String = ",") -> String {
        let includeROI = matchingSpots.contains { $0.roiName != nil }
        var header = [
            "Spot_Layer", "Spot_ID", "Channel", "Wavelength_nm", "X_px", "Y_px", "Probability",
            "Primary_Mask", "Primary_ID", "Secondary_Mask", "Secondary_ID", "Compartment", "Edge_Dist_px",
        ]
        if includeROI { header.append("ROI") }
        var lines = [header.map { Self.escapeCell($0, delimiter: delimiter) }.joined(separator: delimiter)]
        lines.reserveCapacity(matchingSpots.count + 1)

        let pName = primaryMaskName ?? ""
        let sName = secondaryMaskName ?? ""
        for rec in matchingSpots {
            var cols: [String] = [
                rec.spotLayerName,
                String(rec.spot.id),
                rec.spot.channelLabel,
                rec.spot.wavelengthNm.map(String.init) ?? "",
                String(format: "%.3f", rec.spot.xPx),
                String(format: "%.3f", rec.spot.yPx),
                String(format: "%.5f", rec.spot.probability),
                pName,
                String(rec.primaryMaskID),
                sName,
                String(rec.secondaryMaskID),
                rec.compartment,
                rec.exactDistanceToPrimaryEdgePx.map { String(format: "%.2f", $0) } ?? "",
            ]
            if includeROI { cols.append(rec.roiName ?? "") }
            lines.append(cols.map { Self.escapeCell($0, delimiter: delimiter) }.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public func formatCellsTable(delimiter: String = ",") -> String {
        let hasSecondary = secondaryMaskName != nil
        let hasROI = cells.contains { $0.roiName != nil }

        var header = ["Cell_ID", "Primary_Mask"]
        if hasSecondary { header.append("Secondary_Mask") }
        if hasROI { header.append("ROI") }
        header += ["Area_px", "Area_um2"]
        if hasSecondary {
            header += ["Secondary_Objects", "Secondary_Area_px", "Secondary_Area_Fraction"]
        }
        header.append("Total_Spots")
        if hasSecondary {
            header += ["In_Secondary_Spots", "Cytoplasm_Spots", "Secondary_Spot_Fraction"]
        }
        header += ["Rim_Spots", "Interior_Spots"]

        for ch in channelLabels {
            let safe = ch.replacingOccurrences(of: " ", with: "_")
            header.append("\(safe)_Total_Spots")
            if hasSecondary {
                header.append("\(safe)_In_Secondary_Spots")
                header.append("\(safe)_Cytoplasm_Spots")
            }
        }

        var lines = [header.map { Self.escapeCell($0, delimiter: delimiter) }.joined(separator: delimiter)]
        lines.reserveCapacity(cells.count + 1)

        for cell in cells {
            var cols: [String] = [String(cell.id), cell.primaryMaskName]
            if hasSecondary { cols.append(cell.secondaryMaskName ?? "") }
            if hasROI { cols.append(cell.roiName ?? "") }
            cols += [
                String(cell.areaPx),
                cell.areaUm2.map { String(format: "%.4f", $0) } ?? "",
            ]
            if hasSecondary {
                cols += [
                    String(cell.secondaryObjectCount),
                    String(cell.secondaryOverlapAreaPx),
                    String(format: "%.4f", cell.secondaryAreaFraction),
                ]
            }
            cols.append(String(cell.totalSpots))
            if hasSecondary {
                cols += [
                    String(cell.inSecondarySpots),
                    String(cell.cytoplasmSpots),
                    cell.secondarySpotFraction.map { String(format: "%.4f", $0) } ?? "",
                ]
            }
            cols += [String(cell.rimSpots), String(cell.interiorSpots)]

            for ch in channelLabels {
                cols.append(String(cell.perChannelTotalSpots[ch] ?? 0))
                if hasSecondary {
                    cols.append(String(cell.perChannelInSecondarySpots[ch] ?? 0))
                    cols.append(String(cell.perChannelCytoplasmSpots[ch] ?? 0))
                }
            }
            lines.append(cols.map { Self.escapeCell($0, delimiter: delimiter) }.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Summarizes per-cell compartment distributions (or compartment spot counts when no masks are loaded)
    /// using `SummaryTableEngine` for complete statistical parity and strict channel stratification.
    public func summarize(config summaryConfig: SummaryConfig) -> SummaryTableResult {
        let metrics = summaryConfig.effectiveMetrics
        var summaryNotes: [String] = notes

        func makeRow(
            id: String,
            groupLabel: String,
            metricLabel: String,
            values: [Double],
            decimals: Int = 2,
            isIntegerQuantity: Bool = false
        ) -> SummaryRow {
            SummaryTableEngine.makeDistributionRow(
                id: id,
                groupLabel: groupLabel,
                metricLabel: metricLabel,
                values: values,
                metrics: metrics,
                decimals: decimals,
                isIntegerQuantity: isIntegerQuantity
            )
        }

        if cells.isEmpty {
            if !matchingSpots.isEmpty {
                var spotTable = SummaryTableEngine.summarizeSpots(
                    matchingSpots.map(\.spot),
                    config: summaryConfig
                )
                if !summaryNotes.isEmpty {
                    spotTable.notes = summaryNotes + spotTable.notes
                }
                return spotTable
            }
            let columns = SummaryTableEngine.makeColumns(groupTitle: "Group", metrics: metrics)
            if summaryNotes.isEmpty {
                summaryNotes.append("No compartmentalized cells or matching spots available to summarize.")
            }
            return SummaryTableResult(
                title: "Compartment Analysis Summary",
                subtitle: "0 cells · 0 matching spots",
                columns: columns,
                rows: [],
                notes: summaryNotes,
                effectiveGrouping: .overall
            )
        }

        let hasSecondary = secondaryMaskName != nil
        let hasCalibratedArea = cells.contains { $0.areaUm2 != nil }
        let selectedChannels = channelLabels.filter { summaryConfig.includesChannel($0) }

        let effectiveGrouping: SummaryGrouping
        switch summaryConfig.grouping {
        case .overall, .byChannel, .byROI:
            effectiveGrouping = summaryConfig.grouping
        case .byFlagStatus, .byMaskLayer, .byLayerAndChannel, .bySignalProfile, .byCellMembership, .perROIPivot, .perMaskLayerPivot, .perMaskObjectPivot:
            effectiveGrouping = .byChannel
            summaryNotes.append("Grouping '\(summaryConfig.grouping.rawValue)' is not applicable to compartment records; displaying By Channel.")
        }

        let groupTitle: String = {
            switch effectiveGrouping {
            case .overall: return "Group"
            case .byChannel: return "Channel"
            case .byROI: return "ROI"
            default: return "Channel"
            }
        }()
        let columns = SummaryTableEngine.makeColumns(groupTitle: groupTitle, metrics: metrics)

        func appendCellGeometryAndTotals(
            idPrefix: String,
            groupLabel: String,
            subset: [CompartmentalizedCellRecord],
            into rows: inout [SummaryRow]
        ) {
            guard !subset.isEmpty else { return }
            if summaryConfig.includeGeometry {
                if hasCalibratedArea {
                    rows.append(makeRow(
                        id: "\(idPrefix).area_um2",
                        groupLabel: groupLabel,
                        metricLabel: "Area (µm²)",
                        values: subset.compactMap(\.areaUm2),
                        decimals: 2
                    ))
                } else {
                    rows.append(makeRow(
                        id: "\(idPrefix).area_px",
                        groupLabel: groupLabel,
                        metricLabel: "Area (px)",
                        values: subset.map { Double($0.areaPx) },
                        decimals: 1,
                        isIntegerQuantity: true
                    ))
                }
                if hasSecondary {
                    rows.append(makeRow(
                        id: "\(idPrefix).sec_objects",
                        groupLabel: groupLabel,
                        metricLabel: "Secondary Objects",
                        values: subset.map { Double($0.secondaryObjectCount) },
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                    rows.append(makeRow(
                        id: "\(idPrefix).sec_area_frac",
                        groupLabel: groupLabel,
                        metricLabel: "Secondary Area Fraction",
                        values: subset.map(\.secondaryAreaFraction),
                        decimals: 3
                    ))
                }
            }
            if summaryConfig.includeSpots && !allAnnotatedSpots.isEmpty {
                rows.append(makeRow(
                    id: "\(idPrefix).total_spots",
                    groupLabel: groupLabel,
                    metricLabel: "Total Spots",
                    values: subset.map { Double($0.totalSpots) },
                    decimals: 2,
                    isIntegerQuantity: true
                ))
                if hasSecondary {
                    rows.append(makeRow(
                        id: "\(idPrefix).in_sec_spots",
                        groupLabel: groupLabel,
                        metricLabel: "In Secondary Spots",
                        values: subset.map { Double($0.inSecondarySpots) },
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                    rows.append(makeRow(
                        id: "\(idPrefix).cyto_spots",
                        groupLabel: groupLabel,
                        metricLabel: "Cytoplasm Spots",
                        values: subset.map { Double($0.cytoplasmSpots) },
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                    let fracs = subset.compactMap(\.secondarySpotFraction)
                    if !fracs.isEmpty {
                        rows.append(makeRow(
                            id: "\(idPrefix).sec_spot_frac",
                            groupLabel: groupLabel,
                            metricLabel: "Secondary Spot Fraction",
                            values: fracs,
                            decimals: 3
                        ))
                    }
                }
                rows.append(makeRow(
                    id: "\(idPrefix).rim_spots",
                    groupLabel: groupLabel,
                    metricLabel: "Rim Spots",
                    values: subset.map { Double($0.rimSpots) },
                    decimals: 2,
                    isIntegerQuantity: true
                ))
                rows.append(makeRow(
                    id: "\(idPrefix).interior_spots",
                    groupLabel: groupLabel,
                    metricLabel: "Interior Spots",
                    values: subset.map { Double($0.interiorSpots) },
                    decimals: 2,
                    isIntegerQuantity: true
                ))
            }
        }

        /// Stratifies spot peak intensities strictly by compartment × channel (never pools across channels).
        func appendCompartmentSpotIntensities(
            idPrefix: String,
            roiFilter: String?,
            into rows: inout [SummaryRow]
        ) {
            guard summaryConfig.includeIntensity, summaryConfig.includeSpots, !allAnnotatedSpots.isEmpty else { return }
            let compOrder = countsByCompartment.map(\.compartment)
            for (cIdx, compName) in compOrder.enumerated() {
                for ch in selectedChannels {
                    let peaks: [Double] = allAnnotatedSpots.compactMap { rec in
                        guard rec.compartment == compName else { return nil }
                        if let roiFilter {
                            let recROI = (rec.roiName?.isEmpty == false) ? rec.roiName! : "Full Image"
                            guard recROI == roiFilter else { return nil }
                        }
                        let recCh = SummaryTableEngine.normalizeChannelLabel(rec.spot.channelLabel, wavelengthNm: rec.spot.wavelengthNm)
                        guard recCh == ch else { return nil }
                        return rec.spot.peakIntensity.map(Double.init)
                    }
                    guard !peaks.isEmpty else { continue }
                    let groupLbl: String = {
                        if let roiFilter { return roiFilter }
                        return "\(compName) · \(ch)"
                    }()
                    let metricLbl: String = roiFilter != nil
                        ? "\(ch) \(compName) Peak Intensity"
                        : "Spot Peak Intensity"
                    rows.append(makeRow(
                        id: "\(idPrefix).c\(cIdx).ch.\(ch).peak",
                        groupLabel: groupLbl,
                        metricLabel: metricLbl,
                        values: peaks,
                        decimals: 1,
                        isIntegerQuantity: true
                    ))
                }
            }
        }

        var rows: [SummaryRow] = []

        switch effectiveGrouping {
        case .overall:
            appendCellGeometryAndTotals(idPrefix: "comp.overall", groupLabel: "All Cells", subset: cells, into: &rows)
            if summaryConfig.includeSpots {
                for ch in selectedChannels {
                    rows.append(makeRow(
                        id: "comp.overall.ch.\(ch).total",
                        groupLabel: "All Cells",
                        metricLabel: "\(ch) Total Spots",
                        values: cells.map { Double($0.perChannelTotalSpots[ch] ?? 0) },
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                    if hasSecondary {
                        rows.append(makeRow(
                            id: "comp.overall.ch.\(ch).in_sec",
                            groupLabel: "All Cells",
                            metricLabel: "\(ch) In Secondary Spots",
                            values: cells.map { Double($0.perChannelInSecondarySpots[ch] ?? 0) },
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                        rows.append(makeRow(
                            id: "comp.overall.ch.\(ch).cyto",
                            groupLabel: "All Cells",
                            metricLabel: "\(ch) Cytoplasm Spots",
                            values: cells.map { Double($0.perChannelCytoplasmSpots[ch] ?? 0) },
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
                appendCompartmentSpotIntensities(idPrefix: "comp.overall.spot", roiFilter: nil, into: &rows)
            }

        case .byChannel:
            appendCellGeometryAndTotals(
                idPrefix: "comp.bych.all",
                groupLabel: "All Cells (Compartment)",
                subset: cells,
                into: &rows
            )
            if summaryConfig.includeSpots {
                for ch in selectedChannels {
                    rows.append(makeRow(
                        id: "comp.bych.\(ch).total",
                        groupLabel: ch,
                        metricLabel: "Total Spots",
                        values: cells.map { Double($0.perChannelTotalSpots[ch] ?? 0) },
                        decimals: 2,
                        isIntegerQuantity: true
                    ))
                    if hasSecondary {
                        rows.append(makeRow(
                            id: "comp.bych.\(ch).in_sec",
                            groupLabel: ch,
                            metricLabel: "In Secondary Spots",
                            values: cells.map { Double($0.perChannelInSecondarySpots[ch] ?? 0) },
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                        rows.append(makeRow(
                            id: "comp.bych.\(ch).cyto",
                            groupLabel: ch,
                            metricLabel: "Cytoplasm Spots",
                            values: cells.map { Double($0.perChannelCytoplasmSpots[ch] ?? 0) },
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                    }
                }
                appendCompartmentSpotIntensities(idPrefix: "comp.bych.spot", roiFilter: nil, into: &rows)
            }

        case .byROI:
            var order: [String] = []
            var buckets: [String: [CompartmentalizedCellRecord]] = [:]
            for cell in cells {
                let key = (cell.roiName?.isEmpty == false) ? cell.roiName! : "Full Image"
                if buckets[key] == nil { order.append(key) }
                buckets[key, default: []].append(cell)
            }
            for (idx, roiKey) in order.enumerated() {
                let subset = buckets[roiKey] ?? []
                appendCellGeometryAndTotals(
                    idPrefix: "comp.roi.\(idx)",
                    groupLabel: roiKey,
                    subset: subset,
                    into: &rows
                )
                if summaryConfig.includeSpots {
                    for ch in selectedChannels {
                        rows.append(makeRow(
                            id: "comp.roi.\(idx).ch.\(ch).total",
                            groupLabel: roiKey,
                            metricLabel: "\(ch) Total Spots",
                            values: subset.map { Double($0.perChannelTotalSpots[ch] ?? 0) },
                            decimals: 2,
                            isIntegerQuantity: true
                        ))
                        if hasSecondary {
                            rows.append(makeRow(
                                id: "comp.roi.\(idx).ch.\(ch).in_sec",
                                groupLabel: roiKey,
                                metricLabel: "\(ch) In Secondary Spots",
                                values: subset.map { Double($0.perChannelInSecondarySpots[ch] ?? 0) },
                                decimals: 2,
                                isIntegerQuantity: true
                            ))
                            rows.append(makeRow(
                                id: "comp.roi.\(idx).ch.\(ch).cyto",
                                groupLabel: roiKey,
                                metricLabel: "\(ch) Cytoplasm Spots",
                                values: subset.map { Double($0.perChannelCytoplasmSpots[ch] ?? 0) },
                                decimals: 2,
                                isIntegerQuantity: true
                            ))
                        }
                    }
                    appendCompartmentSpotIntensities(idPrefix: "comp.roi.\(idx).spot", roiFilter: roiKey, into: &rows)
                }
            }

        default:
            break
        }

        let maskTag: String = {
            if let p = primaryMaskName, let s = secondaryMaskName { return "\(p) + \(s)" }
            if let p = primaryMaskName { return p }
            return "Unmasked"
        }()
        let subtitle = "\(cells.count) cell\(cells.count == 1 ? "" : "s") · \(matchingSpots.count) matching spots · \(maskTag) · \(config.rule.shortLabel)"
        return SummaryTableResult(
            title: "Compartment Analysis Summary",
            subtitle: subtitle,
            columns: columns,
            rows: rows,
            notes: summaryNotes,
            effectiveGrouping: effectiveGrouping
        )
    }
}

public enum CompartmentAnalysisEngine {

    // MARK: - Exact O(W×H) 2D Euclidean Distance Transform (Felzenszwalb-Huttenlocher)

    /// 1D Felzenszwalb-Huttenlocher exact squared Euclidean distance transform on `n` samples.
    /// Finite sites (`input[q] < 1e29`) form the lower envelope of parabolas `(p - q)² + input[q]`.
    private static func edt1D(
        input: UnsafePointer<Float>,
        count n: Int,
        output: UnsafeMutablePointer<Float>,
        v: inout [Int],
        z: inout [Double]
    ) {
        let inf: Float = 1e30
        var k = -1
        for q in 0..<n {
            let fq = Double(input[q])
            guard fq < 1e29 else { continue }
            if k < 0 {
                k = 0
                v[0] = q
                z[0] = -.infinity
                z[1] = .infinity
                continue
            }
            let dq = Double(q)
            let fqPlusQ2 = fq + dq * dq
            var s = 0.0
            while true {
                let vk = v[k]
                let dvk = Double(vk)
                let fvk = Double(input[vk])
                s = (fqPlusQ2 - (fvk + dvk * dvk)) / (2.0 * (dq - dvk))
                if s <= z[k] {
                    k -= 1
                    if k < 0 { break }
                } else {
                    break
                }
            }
            if k < 0 {
                k = 0
                v[0] = q
                z[0] = -.infinity
                z[1] = .infinity
            } else {
                k += 1
                v[k] = q
                z[k] = s
                z[k + 1] = .infinity
            }
        }
        if k < 0 {
            for q in 0..<n { output[q] = inf }
            return
        }
        var cur = 0
        for q in 0..<n {
            let dq = Double(q)
            while z[cur + 1] < dq {
                cur += 1
            }
            let vc = v[cur]
            let diff = dq - Double(vc)
            output[q] = Float(diff * diff + Double(input[vc]))
        }
    }

    /// Runs the 2-pass Felzenszwalb-Huttenlocher 2D squared EDT over an initialized seed grid
    /// (`0` on background & 4-connected cell boundary pixels, `1e30` inside cell interiors)
    /// and returns unbounded Euclidean edge distance (`0` on background, `1.0` on boundary pixels,
    /// `sqrt(dx² + dy²) + 1.0` everywhere inside each cell).
    private static func finishExact2DEDT(
        seed: [Float],
        width w: Int,
        height h: Int,
        isPositive: (Int) -> Bool
    ) -> [Float] {
        let pxCount = w * h
        guard w > 0, h > 0, seed.count == pxCount else { return [] }

        var horiz = [Float](repeating: 0, count: pxCount)
        let maxDim = max(w, h)
        var v = [Int](repeating: 0, count: maxDim)
        var z = [Double](repeating: 0, count: maxDim + 1)

        // Pass 1: horizontal 1D EDT row-by-row.
        seed.withUnsafeBufferPointer { sBuf in
            horiz.withUnsafeMutableBufferPointer { hBuf in
                guard let sBase = sBuf.baseAddress, let hBase = hBuf.baseAddress else { return }
                for y in 0..<h {
                    let rowOff = y * w
                    edt1D(input: sBase + rowOff, count: w, output: hBase + rowOff, v: &v, z: &z)
                }
            }
        }

        // Pass 2: vertical 1D EDT column-by-column using contiguous scratch buffers for cache locality.
        var out = [Float](repeating: 0, count: pxCount)
        var colIn = [Float](repeating: 0, count: h)
        var colOut = [Float](repeating: 0, count: h)

        horiz.withUnsafeBufferPointer { hBuf in
            out.withUnsafeMutableBufferPointer { oBuf in
                colIn.withUnsafeMutableBufferPointer { ciBuf in
                    colOut.withUnsafeMutableBufferPointer { coBuf in
                        guard let hBase = hBuf.baseAddress,
                              let oBase = oBuf.baseAddress,
                              let ciBase = ciBuf.baseAddress,
                              let coBase = coBuf.baseAddress else { return }
                        for x in 0..<w {
                            for y in 0..<h {
                                ciBase[y] = hBase[y * w + x]
                            }
                            edt1D(input: ciBase, count: h, output: coBase, v: &v, z: &z)
                            for y in 0..<h {
                                let idx = y * w + x
                                if isPositive(idx) {
                                    let sq = coBase[y]
                                    oBase[idx] = (sq >= 0 && sq < 1e29) ? (sqrtf(sq) + 1.0) : 1.0
                                } else {
                                    oBase[idx] = 0.0
                                }
                            }
                        }
                    }
                }
            }
        }
        return out
    }

    /// Computes exact unbounded 2D Euclidean distance to the nearest cell boundary for every pixel
    /// of a 16-bit label mask in O(W×H) time using the 2-pass Felzenszwalb-Huttenlocher EDT.
    /// - Background pixels (`label == 0`) receive `0.0`.
    /// - Boundary pixels (adjacent to background, another cell label, or image border) receive `1.0`.
    /// - Interior pixels receive exact `sqrt(dx² + dy²) + 1.0` to the nearest boundary pixel of their cell.
    public static func computeExactEuclideanDistanceMap(maskPlane: TIFFPlane) -> [Float] {
        let w = maskPlane.width
        let h = maskPlane.height
        let pxCount = w * h
        guard w > 0, h > 0, maskPlane.pixels.count == pxCount else { return [] }

        let inf: Float = 1e30
        var seed = [Float](repeating: 0, count: pxCount)
        maskPlane.pixels.withUnsafeBufferPointer { mBuf in
            seed.withUnsafeMutableBufferPointer { sBuf in
                guard let m = mBuf.baseAddress, let s = sBuf.baseAddress else { return }
                for y in 0..<h {
                    let row = y * w
                    let isTopOrBottom = (y == 0 || y == h - 1)
                    for x in 0..<w {
                        let idx = row + x
                        let lbl = m[idx]
                        guard lbl > 0 else {
                            s[idx] = 0
                            continue
                        }
                        let isEdge = isTopOrBottom
                            || x == 0 || x == w - 1
                            || m[idx - 1] != lbl
                            || m[idx + 1] != lbl
                            || m[idx - w] != lbl
                            || m[idx + w] != lbl
                        s[idx] = isEdge ? 0 : inf
                    }
                }
            }
        }
        return finishExact2DEDT(seed: seed, width: w, height: h) { maskPlane.pixels[$0] > 0 }
    }

    /// 32-bit `MaskPlane` overload of `computeExactEuclideanDistanceMap` supporting whole-slide masks
    /// with arbitrary `UInt32` cell IDs (>65,535) without 16-bit clamping or label merging.
    public static func computeExactEuclideanDistanceMap(maskPlane32: MaskPlane) -> [Float] {
        let w = maskPlane32.width
        let h = maskPlane32.height
        let pxCount = w * h
        guard w > 0, h > 0, maskPlane32.labels.count == pxCount else { return [] }

        let inf: Float = 1e30
        var seed = [Float](repeating: 0, count: pxCount)
        maskPlane32.labels.withUnsafeBufferPointer { mBuf in
            seed.withUnsafeMutableBufferPointer { sBuf in
                guard let m = mBuf.baseAddress, let s = sBuf.baseAddress else { return }
                for y in 0..<h {
                    let row = y * w
                    let isTopOrBottom = (y == 0 || y == h - 1)
                    for x in 0..<w {
                        let idx = row + x
                        let lbl = m[idx]
                        guard lbl > 0 else {
                            s[idx] = 0
                            continue
                        }
                        let isEdge = isTopOrBottom
                            || x == 0 || x == w - 1
                            || m[idx - 1] != lbl
                            || m[idx + 1] != lbl
                            || m[idx - w] != lbl
                            || m[idx + w] != lbl
                        s[idx] = isEdge ? 0 : inf
                    }
                }
            }
        }
        return finishExact2DEDT(seed: seed, width: w, height: h) { maskPlane32.labels[$0] > 0 }
    }

    private static func quantizeEDTToUInt8(_ exactDist: [Float]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: exactDist.count)
        exactDist.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let src = srcBuf.baseAddress, let dst = dstBuf.baseAddress else { return }
                for i in 0..<exactDist.count {
                    let d = Double(src[i])
                    if d > 0 {
                        dst[i] = UInt8(min(255, max(1, Int(ceil(d - 1e-6)))))
                    }
                }
            }
        }
        return out
    }

    /// Computes exact 2D Euclidean pixel distance to the nearest boundary for every non-zero labeled pixel,
    /// quantized to `UInt8` (`0` = background, `1` = boundary, `1...255` = exact ceiling Euclidean distance)
    /// so `dist <= UInt8(rimWidthPx)` matches `exactEuclideanDist <= Double(rimWidthPx)` identically.
    public static func computeBoundaryDistanceMap(
        maskPlane: TIFFPlane,
        rimWidthPx: Int
    ) -> [UInt8] {
        _ = rimWidthPx
        return quantizeEDTToUInt8(computeExactEuclideanDistanceMap(maskPlane: maskPlane))
    }

    /// 32-bit `MaskPlane` overload of `computeBoundaryDistanceMap` supporting whole-slide masks
    /// with arbitrary `UInt32` cell IDs (>65,535) without 16-bit clamping or label merging.
    public static func computeBoundaryDistanceMap(
        maskPlane32: MaskPlane,
        rimWidthPx: Int
    ) -> [UInt8] {
        _ = rimWidthPx
        return quantizeEDTToUInt8(computeExactEuclideanDistanceMap(maskPlane32: maskPlane32))
    }

    // MARK: - Geometric Primary (Cell Body) vs Secondary (Nucleus) Auto-Pairing

    /// Resolves Primary (enclosing cell body) and Secondary (enclosed nucleus) mask layers.
    /// Explicit IDs in `config` are always honored verbatim. When both IDs are unspecified and `>= 2`
    /// masks are eligible, infers geometrically which mask is enclosed (Nuclei: higher fractional
    /// containment inside the other mask and/or smaller median object area) vs enclosing (Cells).
    public static func resolvePrimaryAndSecondaryLayers(
        eligibleMasks: [SegmentationMaskLayer],
        allMasks: [SegmentationMaskLayer],
        config: CompartmentSelectionConfig,
        maskPlanes32ByID: [UUID: MaskPlane] = [:]
    ) -> (primary: SegmentationMaskLayer?, secondary: SegmentationMaskLayer?) {
        if let pid = config.primaryMaskLayerID {
            let primary = eligibleMasks.first(where: { $0.id == pid })
                ?? allMasks.first(where: { $0.id == pid })
            let secondary: SegmentationMaskLayer? = {
                guard let sid = config.secondaryMaskLayerID, sid != primary?.id else { return nil }
                return eligibleMasks.first(where: { $0.id == sid })
                    ?? allMasks.first(where: { $0.id == sid })
            }()
            return (primary, secondary)
        }

        if let sid = config.secondaryMaskLayerID {
            let secondary = eligibleMasks.first(where: { $0.id == sid })
                ?? allMasks.first(where: { $0.id == sid })
            let primary = eligibleMasks.first(where: { $0.id != secondary?.id })
            return (primary, secondary)
        }

        guard eligibleMasks.count >= 2 else {
            return (eligibleMasks.first, nil)
        }

        let m0 = eligibleMasks[0]
        let m1 = eligibleMasks[1]
        let p0_32 = maskPlanes32ByID[m0.id].flatMap { raw -> MaskPlane? in
            guard raw.width > 0, raw.height > 0, raw.labels.count == raw.width * raw.height else { return nil }
            return raw.applyingExclusions(m0.excludedCellIDs)
        }
        let p0_16: TIFFPlane? = p0_32 == nil ? m0.effectivePlane() : nil
        let w0 = p0_32?.width ?? p0_16?.width ?? 0
        let h0 = p0_32?.height ?? p0_16?.height ?? 0

        let p1_32 = maskPlanes32ByID[m1.id].flatMap { raw -> MaskPlane? in
            guard raw.width == w0, raw.height == h0, raw.labels.count == w0 * h0 else { return nil }
            return raw.applyingExclusions(m1.excludedCellIDs)
        }
        let p1_16: TIFFPlane? = p1_32 == nil ? m1.effectivePlane() : nil
        let w1 = p1_32?.width ?? p1_16?.width ?? 0
        let h1 = p1_32?.height ?? p1_16?.height ?? 0

        let pxCount = w0 * h0
        guard pxCount > 0, w0 == w1, h0 == h1 else {
            return (m0, m1)
        }

        var areas0: [UInt32: Int] = [:]
        var areas1: [UInt32: Int] = [:]
        var totalPx0 = 0
        var totalPx1 = 0
        var overlapPx = 0

        let l0_32 = p0_32?.labels
        let l0_16 = p0_16?.pixels
        let l1_32 = p1_32?.labels
        let l1_16 = p1_16?.pixels

        for idx in 0..<pxCount {
            let v0: UInt32 = l0_32?[idx] ?? (l0_16.map { UInt32($0[idx]) } ?? 0)
            let v1: UInt32 = l1_32?[idx] ?? (l1_16.map { UInt32($0[idx]) } ?? 0)
            if v0 > 0 {
                areas0[v0, default: 0] += 1
                totalPx0 += 1
            }
            if v1 > 0 {
                areas1[v1, default: 0] += 1
                totalPx1 += 1
            }
            if v0 > 0 && v1 > 0 {
                overlapPx += 1
            }
        }

        // Containment of M0 inside M1 vs M1 inside M0:
        // Nuclei sit inside Cell bodies -> containment(Nuclei in Cells) > containment(Cells in Nuclei).
        let contain0In1 = totalPx0 > 0 ? Double(overlapPx) / Double(totalPx0) : 0.0
        let contain1In0 = totalPx1 > 0 ? Double(overlapPx) / Double(totalPx1) : 0.0

        if contain0In1 > contain1In0 + 0.05 {
            return (primary: m1, secondary: m0)
        }
        if contain1In0 > contain0In1 + 0.05 {
            return (primary: m0, secondary: m1)
        }

        // Fallback when containment is symmetric: smaller median object area is Nuclei (secondary).
        func medianArea(_ map: [UInt32: Int]) -> Double {
            guard !map.isEmpty else { return 0 }
            let sorted = map.values.sorted()
            let mid = sorted.count / 2
            if sorted.count % 2 == 1 { return Double(sorted[mid]) }
            return 0.5 * Double(sorted[mid - 1] + sorted[mid])
        }
        let med0 = medianArea(areas0)
        let med1 = medianArea(areas1)
        if med0 > 0 && med1 > 0 && med0 < med1 * 0.90 {
            return (primary: m1, secondary: m0)
        }
        return (primary: m0, secondary: m1)
    }

    public static func analyze(
        bundle: ChannelBundle,
        spotSources: [LabeledSpotSource],
        maskLayers: [SegmentationMaskLayer],
        rois: [ImageJROI] = [],
        config: CompartmentSelectionConfig = CompartmentSelectionConfig(),
        maskPlanes32ByID: [UUID: MaskPlane] = [:]
    ) -> CompartmentAnalysisResult {
        var effectiveConfig = config
        effectiveConfig.rimWidthPx = config.clampedRimWidthPx
        let rimWidth = effectiveConfig.rimWidthPx

        // 1. Resolve Primary & Secondary mask layers honoring selectedMaskLayerIDs, explicit IDs,
        //    and geometric cell-vs-nucleus auto-pairing when neither mask ID is explicitly specified.
        let eligibleMasks: [SegmentationMaskLayer] = {
            if let sel = effectiveConfig.selectedMaskLayerIDs {
                return maskLayers.filter { sel.contains($0.id) }
            }
            return maskLayers
        }()

        let resolvedPair = resolvePrimaryAndSecondaryLayers(
            eligibleMasks: eligibleMasks,
            allMasks: maskLayers,
            config: effectiveConfig,
            maskPlanes32ByID: maskPlanes32ByID
        )
        let primaryLayer = resolvedPair.primary
        let secondaryLayer = resolvedPair.secondary

        let primaryPlane32: MaskPlane? = {
            guard let layer = primaryLayer, let raw32 = maskPlanes32ByID[layer.id],
                  raw32.width > 0, raw32.height > 0, raw32.labels.count == raw32.width * raw32.height else {
                return nil
            }
            return raw32.applyingExclusions(layer.excludedCellIDs)
        }()

        let primaryPlane: TIFFPlane? = {
            guard primaryPlane32 == nil, let layer = primaryLayer else { return nil }
            let eff = layer.effectivePlane()
            guard eff.width > 0, eff.height > 0, eff.pixels.count == eff.width * eff.height else { return nil }
            return eff
        }()

        let primaryWidth = primaryPlane32?.width ?? primaryPlane?.width
        let primaryHeight = primaryPlane32?.height ?? primaryPlane?.height
        let hasPrimary = (primaryPlane32 != nil || primaryPlane != nil)

        let secondaryPlane32: MaskPlane? = {
            guard let pw = primaryWidth, let ph = primaryHeight, let layer = secondaryLayer,
                  let raw32 = maskPlanes32ByID[layer.id],
                  raw32.width == pw, raw32.height == ph, raw32.labels.count == pw * ph else {
                return nil
            }
            return raw32.applyingExclusions(layer.excludedCellIDs)
        }()

        let secondaryPlane: TIFFPlane? = {
            guard secondaryPlane32 == nil, let pw = primaryWidth, let ph = primaryHeight, let layer = secondaryLayer else {
                return nil
            }
            let eff = layer.effectivePlane()
            guard eff.width == pw, eff.height == ph, eff.pixels.count == pw * ph else {
                return nil
            }
            return eff
        }()

        let hasSecondary = (secondaryPlane32 != nil || secondaryPlane != nil)
        let primaryMaskName = hasPrimary ? primaryLayer?.name : nil
        let secondaryMaskName = hasSecondary ? secondaryLayer?.name : nil
        var resultNotes: [String] = []
        let missingRequiredSecondary = effectiveConfig.rule.requiresSecondaryMask && !hasSecondary
        if missingRequiredSecondary {
            if effectiveConfig.rule == .cytoplasm {
                resultNotes.append("Cytoplasm (Mask A − Mask B) requires a secondary (cell/cytoplasm) mask layer; 0 pixels and 0 spots matched.")
            } else {
                resultNotes.append("\(effectiveConfig.rule.rawValue) requires a secondary mask layer; 0 pixels and 0 spots matched.")
            }
        }

        // 2. Resolve active ROIs and ROI pixel membership grid.
        let scopedROIs: [ImageJROI] = {
            if let sel = effectiveConfig.selectedROIIDs {
                return rois.filter { sel.contains($0.id) }
            }
            return rois
        }()
        let enforceROIFilter: Bool = {
            guard effectiveConfig.restrictToROIs else { return false }
            // When user explicitly selected ROI IDs (even an empty set) or ROIs exist, strictly enforce scope.
            return effectiveConfig.selectedROIIDs != nil || !rois.isEmpty
        }()

        let gridW = primaryWidth ?? bundle.width
        let gridH = primaryHeight ?? bundle.height
        let pxCount = gridW * gridH

        var roiIndexGrid: [UInt16]? = nil
        if !scopedROIs.isEmpty && gridW > 0 && gridH > 0 {
            var grid = [UInt16](repeating: 0, count: pxCount)
            for (rIdx, roi) in scopedROIs.enumerated() {
                let code = UInt16(clamping: rIdx + 1)
                let indices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: gridW, height: gridH)
                for idx in indices where grid[idx] == 0 {
                    grid[idx] = code
                }
            }
            roiIndexGrid = grid
        }

        // 3. Filter spot sources by selectedSpotLayerIDs.
        let activeSpotSources: [LabeledSpotSource] = {
            if let sel = effectiveConfig.selectedSpotLayerIDs {
                return spotSources.filter { sel.contains($0.id) }
            }
            return spotSources
        }()

        // 4. Compute exact unbounded 2D Euclidean distance transform on full primary plane (true cell perimeter).
        let exactDistMap: [Float] = {
            if let p32 = primaryPlane32 {
                return computeExactEuclideanDistanceMap(maskPlane32: p32)
            }
            if let pPlane = primaryPlane {
                return computeExactEuclideanDistanceMap(maskPlane: pPlane)
            }
            return []
        }()

        // 4b. Assign each secondary (nuclear) object to its majority-overlapping parent primary (cell)
        //     object so a 1-px touch from a neighbor's nucleus never pollutes another cell's A∩B compartment.
        var parentPrimaryOfSecondary: [UInt32: UInt32] = [:]
        if hasPrimary && hasSecondary && pxCount > 0 {
            var pairOverlaps: [UInt64: Int] = [:]
            let sLabels32 = secondaryPlane32?.labels
            let sPixels16 = secondaryPlane?.pixels
            if let p32 = primaryPlane32 {
                p32.labels.withUnsafeBufferPointer { pBuf in
                    guard let p = pBuf.baseAddress else { return }
                    for idx in 0..<pxCount {
                        let pLbl = p[idx]
                        guard pLbl > 0 else { continue }
                        let sLbl: UInt32 = sLabels32?[idx] ?? (sPixels16.map { UInt32($0[idx]) } ?? 0)
                        if sLbl > 0 {
                            let key = (UInt64(sLbl) << 32) | UInt64(pLbl)
                            pairOverlaps[key, default: 0] += 1
                        }
                    }
                }
            } else if let pPlane = primaryPlane {
                pPlane.pixels.withUnsafeBufferPointer { pBuf in
                    guard let p = pBuf.baseAddress else { return }
                    for idx in 0..<pxCount {
                        let pLbl = UInt32(p[idx])
                        guard pLbl > 0 else { continue }
                        let sLbl: UInt32 = sLabels32?[idx] ?? (sPixels16.map { UInt32($0[idx]) } ?? 0)
                        if sLbl > 0 {
                            let key = (UInt64(sLbl) << 32) | UInt64(pLbl)
                            pairOverlaps[key, default: 0] += 1
                        }
                    }
                }
            }

            var bestCountBySec: [UInt32: (parent: UInt32, count: Int)] = [:]
            bestCountBySec.reserveCapacity(pairOverlaps.count)
            for (key, cnt) in pairOverlaps {
                let sLbl = UInt32(key >> 32)
                let pLbl = UInt32(key & 0xFFFF_FFFF)
                if let cur = bestCountBySec[sLbl] {
                    if cnt > cur.count || (cnt == cur.count && pLbl < cur.parent) {
                        bestCountBySec[sLbl] = (pLbl, cnt)
                    }
                } else {
                    bestCountBySec[sLbl] = (pLbl, cnt)
                }
            }
            parentPrimaryOfSecondary.reserveCapacity(bestCountBySec.count)
            for (sLbl, win) in bestCountBySec {
                parentPrimaryOfSecondary[sLbl] = win.parent
            }
        }

        // 5. Accumulate per-primary-cell pixel geometry and majority-assigned secondary overlap in one O(W * H) pass.
        struct CellAccum {
            var areaPx: Int = 0
            var secondaryOverlapAreaPx: Int = 0
            var secondaryLabels: Set<UInt32> = []
            var primaryROICode: UInt16 = 0
            var primaryROICount: Int = 0
            var roiVotes: [UInt16: Int]? = nil

            mutating func recordROI(_ code: UInt16) {
                guard code > 0 else { return }
                if roiVotes != nil {
                    roiVotes![code, default: 0] += 1
                } else if primaryROICode == 0 || primaryROICode == code {
                    primaryROICode = code
                    primaryROICount += 1
                } else {
                    roiVotes = [primaryROICode: primaryROICount, code: 1]
                }
            }

            var majorityROICode: UInt16 {
                guard let votes = roiVotes else { return primaryROICode }
                var bestCode: UInt16 = 0
                var bestCount = -1
                for (code, cnt) in votes {
                    if cnt > bestCount || (cnt == bestCount && code < bestCode) {
                        bestCode = code
                        bestCount = cnt
                    }
                }
                return bestCode
            }
        }
        var cellAccumByID: [UInt32: CellAccum] = [:]

        if hasPrimary, !missingRequiredSecondary, !(enforceROIFilter && scopedROIs.isEmpty) {
            cellAccumByID.reserveCapacity(max(16, primaryLayer?.activeObjectCount ?? 64))
            let sLabels32 = secondaryPlane32?.labels
            let sPixels16 = secondaryPlane?.pixels
            let rGrid = roiIndexGrid
            if let p32 = primaryPlane32 {
                p32.labels.withUnsafeBufferPointer { pBuf in
                    guard let p = pBuf.baseAddress else { return }
                    for idx in 0..<pxCount {
                        let rCode: UInt16 = rGrid?[idx] ?? 0
                        if enforceROIFilter && rCode == 0 { continue }
                        let pLbl = p[idx]
                        guard pLbl > 0 else { continue }
                        var acc = cellAccumByID[pLbl] ?? CellAccum()
                        acc.areaPx += 1
                        acc.recordROI(rCode)
                        let sLbl: UInt32 = sLabels32?[idx] ?? (sPixels16.map { UInt32($0[idx]) } ?? 0)
                        if sLbl > 0 && parentPrimaryOfSecondary[sLbl] == pLbl {
                            acc.secondaryOverlapAreaPx += 1
                            acc.secondaryLabels.insert(sLbl)
                        }
                        cellAccumByID[pLbl] = acc
                    }
                }
            } else if let pPlane = primaryPlane {
                pPlane.pixels.withUnsafeBufferPointer { pBuf in
                    guard let p = pBuf.baseAddress else { return }
                    for idx in 0..<pxCount {
                        let rCode: UInt16 = rGrid?[idx] ?? 0
                        if enforceROIFilter && rCode == 0 { continue }
                        let pLbl = UInt32(p[idx])
                        guard pLbl > 0 else { continue }
                        var acc = cellAccumByID[pLbl] ?? CellAccum()
                        acc.areaPx += 1
                        acc.recordROI(rCode)
                        let sLbl: UInt32 = sLabels32?[idx] ?? (sPixels16.map { UInt32($0[idx]) } ?? 0)
                        if sLbl > 0 && parentPrimaryOfSecondary[sLbl] == pLbl {
                            acc.secondaryOverlapAreaPx += 1
                            acc.secondaryLabels.insert(sLbl)
                        }
                        cellAccumByID[pLbl] = acc
                    }
                }
            }
        }

        // 6. Classify every spot in ROI scope and aggregate per-cell spot counts.
        let useRimClassification = (effectiveConfig.rule == .primaryRim || effectiveConfig.rule == .primaryInterior)
        let roiBoundsCache: [(roi: ImageJROI, expanded: CGRect)] = scopedROIs.map {
            let pad = CGFloat(max(2.0, $0.strokeWidth * 0.5 + 1.0))
            return ($0, $0.bounds.standardized.insetBy(dx: -pad, dy: -pad))
        }

        func matchingROIName(for point: CGPoint) -> String? {
            for entry in roiBoundsCache {
                if entry.expanded.contains(point), ROIMeasurementEngine.contains(point: point, in: entry.roi) {
                    return entry.roi.name
                }
            }
            return nil
        }

        func canonicalSpotChannel(_ spot: SpotiflowSpot) -> String {
            let trimmed = spot.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
            if let nm = spot.wavelengthNm, nm > 0 { return "\(nm) nm" }
            return "Unassigned"
        }

        struct CellSpotAccum {
            var total: Int = 0
            var inSecondary: Int = 0
            var cytoplasm: Int = 0
            var rim: Int = 0
            var interior: Int = 0
            var perChTotal: [String: Int] = [:]
            var perChInSecondary: [String: Int] = [:]
            var perChCytoplasm: [String: Int] = [:]
        }
        var cellSpotsByID: [UInt32: CellSpotAccum] = [:]
        var discoveredChannels = Set<String>()
        var allAnnotated: [CompartmentalizedSpotRecord] = []
        var matching: [CompartmentalizedSpotRecord] = []
        var compartmentCounts: [String: Int] = [:]

        if !(enforceROIFilter && scopedROIs.isEmpty) {
            let estimatedSpots = activeSpotSources.reduce(0) { $0 + $1.spots.count }
            allAnnotated.reserveCapacity(estimatedSpots)
            matching.reserveCapacity(estimatedSpots)

            for source in activeSpotSources {
                for spot in source.spots {
                    // Pixel-center canvas coordinates (xPx + 0.5, yPx + 0.5) matching ROIMeasurementEngine.
                    let roiName: String? = (scopedROIs.isEmpty || !spot.xPx.isFinite || !spot.yPx.isFinite)
                        ? nil
                        : matchingROIName(for: CGPoint(x: spot.xPx + 0.5, y: spot.yPx + 0.5))
                    if enforceROIFilter && roiName == nil {
                        continue
                    }

                    let chKey = canonicalSpotChannel(spot)
                    discoveredChannels.insert(chKey)

                    var labelA: UInt32 = 0
                    var labelB: UInt32 = 0
                    var edgeDist: Int? = nil
                    var exactEdgeDist: Double? = nil

                    if let pw = primaryWidth, let ph = primaryHeight,
                       spot.xPx.isFinite, spot.yPx.isFinite,
                       spot.xPx >= -0.5, spot.yPx >= -0.5,
                       spot.xPx < Double(pw), spot.yPx < Double(ph) {
                        let sx = Int(spot.xPx.rounded())
                        let sy = Int(spot.yPx.rounded())
                        if sx >= 0 && sx < pw && sy >= 0 && sy < ph {
                            let idx = sy * pw + sx
                            if let p32 = primaryPlane32 {
                                labelA = p32.labels[idx]
                            } else if let pPlane = primaryPlane {
                                labelA = UInt32(pPlane.pixels[idx])
                            }
                            var rawLabelB: UInt32 = 0
                            if let s32 = secondaryPlane32 {
                                rawLabelB = s32.labels[idx]
                            } else if let sPlane = secondaryPlane {
                                rawLabelB = UInt32(sPlane.pixels[idx])
                            }
                            // Only count a secondary (nuclear) object as belonging to labelA when labelA
                            // is its majority-overlapping parent cell (prevents 1-px neighbor bleed).
                            if labelA > 0 && rawLabelB > 0 {
                                labelB = (parentPrimaryOfSecondary[rawLabelB] == labelA) ? rawLabelB : 0
                            } else {
                                labelB = rawLabelB
                            }
                            if labelA > 0 && idx < exactDistMap.count {
                                let d = Double(exactDistMap[idx])
                                exactEdgeDist = d
                                edgeDist = Int(ceil(d - 1e-6))
                            }
                        }
                    }

                    let rimThreshold = Double(rimWidth) + 1e-6
                    let isWithinRim = (exactEdgeDist ?? Double.infinity) <= rimThreshold

                    let compartment: String
                    if labelA == 0 {
                        compartment = "Outside"
                    } else if useRimClassification {
                        compartment = isWithinRim ? "Rim" : "Interior"
                    } else if hasSecondary {
                        compartment = (labelB > 0) ? "Overlap (A∩B)" : "Cytoplasm (A−B)"
                    } else {
                        compartment = "Inside A"
                    }

                    let record = CompartmentalizedSpotRecord(
                        spotLayerID: source.id,
                        spotLayerName: source.name,
                        spot: spot,
                        primaryMaskID: labelA,
                        secondaryMaskID: labelB,
                        compartment: compartment,
                        distanceToPrimaryEdgePx: edgeDist,
                        roiName: roiName,
                        exactDistanceToPrimaryEdgePx: exactEdgeDist
                    )
                    allAnnotated.append(record)
                    compartmentCounts[compartment, default: 0] += 1

                    let passesRule: Bool
                    switch effectiveConfig.rule {
                    case .all:
                        passesRule = true
                    case .insidePrimary:
                        passesRule = (labelA > 0)
                    case .outsidePrimary:
                        passesRule = (labelA == 0)
                    case .cytoplasm:
                        passesRule = hasSecondary && (labelA > 0 && labelB == 0)
                    case .both:
                        passesRule = hasSecondary && (labelA > 0 && labelB > 0)
                    case .primaryRim:
                        passesRule = (labelA > 0 && isWithinRim)
                    case .primaryInterior:
                        passesRule = (labelA > 0 && !isWithinRim)
                    }
                    if passesRule {
                        matching.append(record)
                    }

                    if labelA > 0 {
                        var cs = cellSpotsByID[labelA] ?? CellSpotAccum()
                        cs.total += 1
                        cs.perChTotal[chKey, default: 0] += 1
                        if hasSecondary {
                            if labelB > 0 {
                                cs.inSecondary += 1
                                cs.perChInSecondary[chKey, default: 0] += 1
                            } else {
                                cs.cytoplasm += 1
                                cs.perChCytoplasm[chKey, default: 0] += 1
                            }
                        }
                        if isWithinRim {
                            cs.rim += 1
                        } else {
                            cs.interior += 1
                        }
                        cellSpotsByID[labelA] = cs
                    }
                }
            }
        }

        // 7. Deterministically order channel labels by bundle channel index -> wavelength -> lexicographical.
        let orderedChannels = orderChannelLabels(Array(discoveredChannels), bundle: bundle)

        // 8. Build final sorted CompartmentalizedCellRecord array.
        let pxAreaUm2: Double? = {
            guard bundle.hasValidCalibration, let sx = bundle.physicalSizeXUm, sx > 0 else { return nil }
            let sy = (bundle.effectivePhysicalSizeYUm ?? sx)
            return sx * (sy > 0 ? sy : sx)
        }()

        let sortedCellIDs = cellAccumByID.keys.sorted()
        var cellRecords: [CompartmentalizedCellRecord] = []
        cellRecords.reserveCapacity(sortedCellIDs.count)

        if let pName = primaryMaskName {
            for cid in sortedCellIDs {
                guard let acc = cellAccumByID[cid] else { continue }
                let cs = cellSpotsByID[cid] ?? CellSpotAccum()
                let winCode = acc.majorityROICode
                let roiName: String? = (winCode > 0 && Int(winCode - 1) < scopedROIs.count)
                    ? scopedROIs[Int(winCode - 1)].name
                    : nil
                let secFrac = acc.areaPx > 0
                    ? Double(acc.secondaryOverlapAreaPx) / Double(acc.areaPx)
                    : 0.0
                let secSpotFrac: Double? = (hasSecondary && cs.total > 0)
                    ? Double(cs.inSecondary) / Double(cs.total)
                    : nil

                var perChTotal: [String: Int] = [:]
                var perChInSec: [String: Int] = [:]
                var perChCyto: [String: Int] = [:]
                perChTotal.reserveCapacity(orderedChannels.count)
                perChInSec.reserveCapacity(orderedChannels.count)
                perChCyto.reserveCapacity(orderedChannels.count)
                for ch in orderedChannels {
                    perChTotal[ch] = cs.perChTotal[ch] ?? 0
                    perChInSec[ch] = cs.perChInSecondary[ch] ?? 0
                    perChCyto[ch] = cs.perChCytoplasm[ch] ?? 0
                }

                cellRecords.append(CompartmentalizedCellRecord(
                    id: cid,
                    primaryMaskName: pName,
                    secondaryMaskName: secondaryMaskName,
                    roiName: roiName,
                    areaPx: acc.areaPx,
                    areaUm2: pxAreaUm2.map { Double(acc.areaPx) * $0 },
                    secondaryObjectCount: acc.secondaryLabels.count,
                    secondaryOverlapAreaPx: acc.secondaryOverlapAreaPx,
                    secondaryAreaFraction: secFrac,
                    totalSpots: cs.total,
                    inSecondarySpots: cs.inSecondary,
                    cytoplasmSpots: cs.cytoplasm,
                    rimSpots: cs.rim,
                    interiorSpots: cs.interior,
                    secondarySpotFraction: secSpotFrac,
                    perChannelTotalSpots: perChTotal,
                    perChannelInSecondarySpots: perChInSec,
                    perChannelCytoplasmSpots: perChCyto
                ))
            }
        }

        // 9. Deterministically order compartment counts.
        let canonicalCompartmentOrder = [
            "Overlap (A∩B)",
            "Cytoplasm (A−B)",
            "Rim",
            "Interior",
            "Inside A",
            "Outside",
        ]
        var countsOrdered: [(compartment: String, count: Int)] = []
        var emitted = Set<String>()
        for label in canonicalCompartmentOrder {
            if let cnt = compartmentCounts[label], cnt > 0 {
                countsOrdered.append((compartment: label, count: cnt))
                emitted.insert(label)
            }
        }
        for label in compartmentCounts.keys.sorted() where !emitted.contains(label) {
            if let cnt = compartmentCounts[label], cnt > 0 {
                countsOrdered.append((compartment: label, count: cnt))
            }
        }

        return CompartmentAnalysisResult(
            config: effectiveConfig,
            primaryMaskName: primaryMaskName,
            secondaryMaskName: secondaryMaskName,
            channelLabels: orderedChannels,
            matchingSpots: matching,
            allAnnotatedSpots: allAnnotated,
            cells: cellRecords,
            countsByCompartment: countsOrdered,
            notes: resultNotes
        )
    }

    private static func orderChannelLabels(_ labels: [String], bundle: ChannelBundle) -> [String] {
        let totalCh = bundle.channels.count
        func rank(for label: String) -> (bundleIdx: Int, wavelength: Int, name: String) {
            let norm = SpotiflowSpot.normalizedChannelLabel(label)
            let parsedNm = SpotiflowSpot.parseWavelengthNm(in: label)
            var matchedIdx = Int.max
            for (i, ch) in bundle.channels.enumerated() {
                if ch.label == label || SpotiflowSpot.normalizedChannelLabel(ch.label) == norm {
                    matchedIdx = i
                    break
                }
                let probe = SpotiflowSpot(id: 0, xPx: 0, yPx: 0, probability: 1, wavelengthNm: parsedNm, channelLabel: label)
                if SpotiflowSpot.spot(probe, matchesChannelIndex: ch.index, label: ch.label, wavelengthNm: ch.wavelengthNm, totalChannelCount: max(1, totalCh)) {
                    matchedIdx = i
                    break
                }
            }
            return (matchedIdx, parsedNm ?? Int.max, label)
        }
        return labels.sorted { a, b in
            let ra = rank(for: a)
            let rb = rank(for: b)
            if ra.bundleIdx != rb.bundleIdx { return ra.bundleIdx < rb.bundleIdx }
            if ra.wavelength != rb.wavelength { return ra.wavelength < rb.wavelength }
            return ra.name < rb.name
        }
    }
}
