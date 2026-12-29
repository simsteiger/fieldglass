import Foundation

// MARK: - Quiet Contextual Scientific Quality Auditor & Measurement Provenance Formatter
//
// Evaluates active microscopy workspace state for scientific caveats (missing calibration,
// channel saturation, downsampled >16k overview, legacy pre-provenance cell labels, partial/zero
// partner ROI overlap, high registration error, display-only preview modes, or stale cached stats)
// and formats copyable measurement provenance summaries for selected cells, ROIs, and spots.

public enum ScientificQualitySeverity: String, Sendable, Equatable, Comparable {
    case advisory
    case warning

    private var rank: Int {
        switch self {
        case .advisory: return 0
        case .warning: return 1
        }
    }

    public static func < (lhs: ScientificQualitySeverity, rhs: ScientificQualitySeverity) -> Bool {
        lhs.rank < rhs.rank
    }
}

public enum ScientificQualityAction: String, Sendable, Equatable {
    case openCalibration = "Calibrate…"
    case toggleClipOverlay = "Highlight Saturation"
    case openMaskManager = "Review Masks"
    case refreshMeasurements = "Refresh Stats"
    case openRegistration = "Inspect Registration"
    case disableDisplayPreview = "Return to Quantitative View"
}

public struct ScientificQualityWarning: Identifiable, Sendable, Equatable {
    public let id: String
    public let severity: ScientificQualitySeverity
    public let title: String
    public let detail: String
    public let action: ScientificQualityAction?

    public init(
        id: String,
        severity: ScientificQualitySeverity,
        title: String,
        detail: String,
        action: ScientificQualityAction? = nil
    ) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
        self.action = action
    }
}

public struct ScientificQualityAuditInput: Sendable, Equatable {
    public let isLabelMask: Bool
    public let isStandardRGB: Bool
    public let hasValidCalibration: Bool
    public let overviewDownsampleFactor: Int
    public let originalWidth: Int?
    public let originalHeight: Int?
    public let saturatedChannels: [(label: String, percent: Double)]
    public let legacyUnverifiedMaskNames: [String]
    public let partialOverlapPartnerROICount: Int
    public let zeroOverlapPartnerROICount: Int
    public let registrationMedianResidualPx: Double?
    public let isDepthColorProjectionActive: Bool
    public let isEnhancePreviewActive: Bool
    public let isMaskStatsStale: Bool
    public let unassignedBatchFOVCount: Int
    public let batchWellOnlyWarning: Bool

    public init(
        isLabelMask: Bool = false,
        isStandardRGB: Bool = false,
        hasValidCalibration: Bool = true,
        overviewDownsampleFactor: Int = 1,
        originalWidth: Int? = nil,
        originalHeight: Int? = nil,
        saturatedChannels: [(label: String, percent: Double)] = [],
        legacyUnverifiedMaskNames: [String] = [],
        partialOverlapPartnerROICount: Int = 0,
        zeroOverlapPartnerROICount: Int = 0,
        registrationMedianResidualPx: Double? = nil,
        isDepthColorProjectionActive: Bool = false,
        isEnhancePreviewActive: Bool = false,
        isMaskStatsStale: Bool = false,
        unassignedBatchFOVCount: Int = 0,
        batchWellOnlyWarning: Bool = false
    ) {
        self.isLabelMask = isLabelMask
        self.isStandardRGB = isStandardRGB
        self.hasValidCalibration = hasValidCalibration
        self.overviewDownsampleFactor = overviewDownsampleFactor
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
        self.saturatedChannels = saturatedChannels
        self.legacyUnverifiedMaskNames = legacyUnverifiedMaskNames
        self.partialOverlapPartnerROICount = partialOverlapPartnerROICount
        self.zeroOverlapPartnerROICount = zeroOverlapPartnerROICount
        self.registrationMedianResidualPx = registrationMedianResidualPx
        self.isDepthColorProjectionActive = isDepthColorProjectionActive
        self.isEnhancePreviewActive = isEnhancePreviewActive
        self.isMaskStatsStale = isMaskStatsStale
        self.unassignedBatchFOVCount = unassignedBatchFOVCount
        self.batchWellOnlyWarning = batchWellOnlyWarning
    }

    public static func == (lhs: ScientificQualityAuditInput, rhs: ScientificQualityAuditInput) -> Bool {
        lhs.isLabelMask == rhs.isLabelMask
            && lhs.isStandardRGB == rhs.isStandardRGB
            && lhs.hasValidCalibration == rhs.hasValidCalibration
            && lhs.overviewDownsampleFactor == rhs.overviewDownsampleFactor
            && lhs.originalWidth == rhs.originalWidth
            && lhs.originalHeight == rhs.originalHeight
            && lhs.saturatedChannels.count == rhs.saturatedChannels.count
            && zip(lhs.saturatedChannels, rhs.saturatedChannels).allSatisfy { $0.label == $1.label && $0.percent == $1.percent }
            && lhs.legacyUnverifiedMaskNames == rhs.legacyUnverifiedMaskNames
            && lhs.partialOverlapPartnerROICount == rhs.partialOverlapPartnerROICount
            && lhs.zeroOverlapPartnerROICount == rhs.zeroOverlapPartnerROICount
            && lhs.registrationMedianResidualPx == rhs.registrationMedianResidualPx
            && lhs.isDepthColorProjectionActive == rhs.isDepthColorProjectionActive
            && lhs.isEnhancePreviewActive == rhs.isEnhancePreviewActive
            && lhs.isMaskStatsStale == rhs.isMaskStatsStale
            && lhs.unassignedBatchFOVCount == rhs.unassignedBatchFOVCount
            && lhs.batchWellOnlyWarning == rhs.batchWellOnlyWarning
    }
}

public enum ScientificQualityAuditor {

    /// Audits active workspace inputs and returns ranked scientific quality warnings (highest severity first).
    public static func audit(_ input: ScientificQualityAuditInput) -> [ScientificQualityWarning] {
        var warnings: [ScientificQualityWarning] = []

        if input.isDepthColorProjectionActive {
            warnings.append(ScientificQualityWarning(
                id: "depth-color-projection",
                severity: .warning,
                title: "Depth-Color Z preview active",
                detail: "Color-coded Z-depth is a visualization mode; quantitative intensity measurements and classification are blocked until you switch back to a slice or Max/Mean/Sum projection.",
                action: .disableDisplayPreview
            ))
        }

        if !input.legacyUnverifiedMaskNames.isEmpty {
            let names = input.legacyUnverifiedMaskNames.prefix(3).joined(separator: ", ")
            let suffix = input.legacyUnverifiedMaskNames.count > 3 ? " +\(input.legacyUnverifiedMaskNames.count - 3) more" : ""
            warnings.append(ScientificQualityWarning(
                id: "legacy-unverified-labels",
                severity: .warning,
                title: "Unverified legacy cell label provenance",
                detail: "Loaded cell classes in \(names)\(suffix) lack manual-vs-predicted provenance metadata and may contain earlier model predictions.",
                action: .openMaskManager
            ))
        }

        if input.overviewDownsampleFactor > 1 {
            let dimDetail: String = {
                if let ow = input.originalWidth, let oh = input.originalHeight {
                    return " (\(ow)×\(oh) px native)"
                }
                return ""
            }()
            warnings.append(ScientificQualityWarning(
                id: "downsampled-overview",
                severity: .warning,
                title: "Viewing \(input.overviewDownsampleFactor)× downsampled overview",
                detail: "Image exceeds the 16,384 px GPU texture limit\(dimDetail). Interactive ROI and mask measurements evaluate the calibrated \(input.overviewDownsampleFactor)× overview grid.",
                action: nil
            ))
        }

        if !input.isStandardRGB && !input.isLabelMask {
            let significantSat = input.saturatedChannels.filter { $0.percent >= 0.1 }
            if !significantSat.isEmpty {
                let parts = significantSat.prefix(3).map { ch in
                    String(format: "%@ (%.2f%%)", ch.label, ch.percent)
                }.joined(separator: ", ")
                let more = significantSat.count > 3 ? " +\(significantSat.count - 3) more" : ""
                warnings.append(ScientificQualityWarning(
                    id: "channel-saturation",
                    severity: .warning,
                    title: "Saturated fluorescence signal detected",
                    detail: "Pixels reached the stored maximum in \(parts)\(more). Peak intensities and ratios in saturated regions may be clipped.",
                    action: .toggleClipOverlay
                ))
            }
        }

        if input.zeroOverlapPartnerROICount > 0 || input.partialOverlapPartnerROICount > 0 {
            var pieces: [String] = []
            if input.zeroOverlapPartnerROICount > 0 {
                pieces.append("\(input.zeroOverlapPartnerROICount) ROI\(input.zeroOverlapPartnerROICount == 1 ? "" : "s") outside partner field")
            }
            if input.partialOverlapPartnerROICount > 0 {
                pieces.append("\(input.partialOverlapPartnerROICount) ROI\(input.partialOverlapPartnerROICount == 1 ? "" : "s") partially overlapping partner field")
            }
            warnings.append(ScientificQualityWarning(
                id: "partner-roi-overlap",
                severity: .warning,
                title: "Incomplete partner registration overlap",
                detail: "\(pieces.joined(separator: "; ")). Partner intensities are computed strictly over in-bounds pixels.",
                action: .openRegistration
            ))
        }

        if let resPx = input.registrationMedianResidualPx, resPx.isFinite, resPx > 2.5 {
            warnings.append(ScientificQualityWarning(
                id: "registration-residual",
                severity: .warning,
                title: String(format: "High registration residual (%.2f px)", resPx),
                detail: "Landmark median alignment error exceeds 2.5 px — verify local partner alignment before cross-modality quantification.",
                action: .openRegistration
            ))
        }

        if input.isMaskStatsStale {
            warnings.append(ScientificQualityWarning(
                id: "stale-mask-stats",
                severity: .warning,
                title: "Cached mask measurements out of date",
                detail: "Image plane, calibration, spot curation, or background ROIs changed since mask stats were extracted.",
                action: .refreshMeasurements
            ))
        }

        if !input.hasValidCalibration && !input.isLabelMask && !input.isStandardRGB {
            warnings.append(ScientificQualityWarning(
                id: "missing-calibration",
                severity: .advisory,
                title: "Missing physical pixel calibration",
                detail: "No µm/px metadata found — areas, perimeters, distances, and scale bars are reported in raw pixels only.",
                action: .openCalibration
            ))
        }

        if input.isEnhancePreviewActive {
            warnings.append(ScientificQualityWarning(
                id: "enhance-preview-active",
                severity: .advisory,
                title: "Display enhancement preview active",
                detail: "Visual denoising/sharpening affects display only; all ROI, mask, spot, and colocalization measurements still read unmodified pixel data.",
                action: .disableDisplayPreview
            ))
        }

        if input.unassignedBatchFOVCount > 0 {
            warnings.append(ScientificQualityWarning(
                id: "batch-unassigned-fovs",
                severity: .advisory,
                title: "\(input.unassignedBatchFOVCount) Batch QC FOV\(input.unassignedBatchFOVCount == 1 ? "" : "s") lack replicate tags",
                detail: "Unassigned FOVs are excluded from biological-replicate statistics to prevent synthetic replicate inflation.",
                action: nil
            ))
        } else if input.batchWellOnlyWarning {
            warnings.append(ScientificQualityWarning(
                id: "batch-well-replicates",
                severity: .advisory,
                title: "Well-level Batch QC replicates detected",
                detail: "Verify that wells represent independent biological replicates rather than technical replicates on one plate.",
                action: nil
            ))
        }

        return warnings
    }
}

// MARK: - Universal Measurement Provenance Card Formatter

public struct MeasurementProvenanceRow: Identifiable, Sendable, Equatable {
    public let id: String
    public let label: String
    public let value: String

    public init(label: String, value: String) {
        self.id = "\(label)::\(value)"
        self.label = label
        self.value = value
    }
}

public struct MeasurementProvenanceSummary: Sendable, Equatable {
    public let kindBadge: String      // "CELL", "ROI", "SPOT", "IMAGE"
    public let title: String
    public let subtitle: String
    public let rows: [MeasurementProvenanceRow]

    public init(kindBadge: String, title: String, subtitle: String, rows: [MeasurementProvenanceRow]) {
        self.kindBadge = kindBadge
        self.title = title
        self.subtitle = subtitle
        self.rows = rows
    }

    /// Clean plain-text / Markdown provenance block ready to paste into lab notebooks or Methods sections.
    public var formattedClipboardReport: String {
        var lines: [String] = [
            "[\(kindBadge)] \(title)",
            subtitle,
            String(repeating: "-", count: max(24, min(60, title.count + kindBadge.count + 3))),
        ]
        for row in rows {
            lines.append("\(row.label): \(row.value)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
