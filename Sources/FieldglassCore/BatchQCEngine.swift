import Darwin
import Foundation

// MARK: - Batch QC & Condition Comparison Statistics Data Models

public struct BatchFOVChannelMetrics: Identifiable, Equatable, Sendable {
    public let id: String               // "\(channelIndex)"
    public let channelIndex: Int
    public let channelLabel: String
    public let wavelengthNm: Int?
    public let mean: Double
    public let median: Double
    public let p99: Double
    public let stdDev: Double
    public let saturatedPercent: Double // % of pixels >= 65535 (or saturated ceiling)
    public let backgroundMode: Double
    public let estimatedSNR: Double     // (p99 - bgMode) / max(bgSigma, 1)
    public let focusSharpness: Double   // Strided Tenengrad Sobel gradient energy (mean squared gradient)
    public let correctedMean: Double    // max(0, mean - bgMode)

    public init(
        channelIndex: Int,
        channelLabel: String,
        wavelengthNm: Int?,
        mean: Double,
        median: Double,
        p99: Double,
        stdDev: Double,
        saturatedPercent: Double,
        backgroundMode: Double,
        estimatedSNR: Double,
        focusSharpness: Double,
        correctedMean: Double
    ) {
        self.id = "\(channelIndex)"
        self.channelIndex = channelIndex
        self.channelLabel = channelLabel
        self.wavelengthNm = wavelengthNm
        self.mean = mean
        self.median = median
        self.p99 = p99
        self.stdDev = stdDev
        self.saturatedPercent = saturatedPercent
        self.backgroundMode = backgroundMode
        self.estimatedSNR = estimatedSNR
        self.focusSharpness = focusSharpness
        self.correctedMean = correctedMean
    }
}

public struct BatchFOVRecord: Identifiable, Equatable, Sendable {
    public let id: String               // standardized path (unique even across duplicate filenames)
    public let uniqueKey: String        // canonical standardized file path
    public let url: URL
    public let filename: String
    public var condition: String
    public var replicate: String?       // biological replicate / experiment / well identifier (nil if unassigned)
    public let widthPx: Int
    public let heightPx: Int
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let channels: [BatchFOVChannelMetrics]
    public let overallFocusSharpness: Double
    public let maxSaturatedPercent: Double
    public let qualityFlag: String      // "OK", "Saturated", "Low Focus", "Low SNR"

    public var effectivePhysicalSizeYUm: Double? {
        physicalSizeYUm ?? physicalSizeXUm
    }

    public init(
        id: String? = nil,
        url: URL,
        filename: String? = nil,
        condition: String,
        replicate: String? = nil,
        widthPx: Int,
        heightPx: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        channels: [BatchFOVChannelMetrics],
        overallFocusSharpness: Double,
        maxSaturatedPercent: Double,
        qualityFlag: String
    ) {
        let resolvedFilename = filename ?? url.lastPathComponent
        let canonicalKey = FolderTriageStore.standardizedPath(for: url)
        let trimmedReplicate = replicate?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.uniqueKey = canonicalKey
        self.id = id ?? canonicalKey
        self.url = url
        self.filename = resolvedFilename
        self.condition = condition
        self.replicate = (trimmedReplicate?.isEmpty == false) ? trimmedReplicate : nil
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.channels = channels
        self.overallFocusSharpness = overallFocusSharpness
        self.maxSaturatedPercent = maxSaturatedPercent
        self.qualityFlag = qualityFlag
    }
}

public enum BatchStatUnit: String, CaseIterable, Identifiable, Sendable {
    case biologicalReplicate = "Biological Replicate"
    case fov = "FOV (Exploratory)"

    public var id: String { rawValue }
}

public struct ReplicateGroupMean: Identifiable, Equatable, Sendable {
    public var id: String { replicate }
    public let replicate: String
    public let fovCount: Int
    public let mean: Double

    public init(replicate: String, fovCount: Int, mean: Double) {
        self.replicate = replicate
        self.fovCount = fovCount
        self.mean = mean
    }
}

public enum BatchQCMetricKind: String, CaseIterable, Identifiable, Sendable {
    case mean = "Mean Intensity"
    case correctedMean = "BG-Subtracted Mean"
    case median = "Median Intensity"
    case p99 = "P99 Signal"
    case snr = "Estimated SNR"
    case focus = "Focus Sharpness"
    case saturatedPct = "Saturated %"

    public var id: String { rawValue }
}

public struct ConditionGroupSummary: Identifiable, Equatable, Sendable {
    public let id: String               // condition name
    public let condition: String
    public let n: Int                   // statistical sample size (biological replicates in SuperPlot mode, FOVs in FOV mode)
    public let values: [Double]         // statistical unit values (per-replicate means in SuperPlot mode, FOV values in FOV mode)
    public let mean: Double
    public let sd: Double
    public let sem: Double
    public let median: Double
    public let q25: Double
    public let q75: Double
    public let minVal: Double
    public let maxVal: Double
    public let statisticalUnit: BatchStatUnit
    public let fovCount: Int
    public let replicateMeans: [ReplicateGroupMean]
    /// Number of FOVs in this condition excluded from biological-replicate stats because they lacked a replicate label.
    public let unassignedFOVCount: Int

    public init(
        condition: String,
        n: Int,
        values: [Double],
        mean: Double,
        sd: Double,
        sem: Double,
        median: Double,
        q25: Double,
        q75: Double,
        minVal: Double,
        maxVal: Double,
        statisticalUnit: BatchStatUnit = .fov,
        fovCount: Int? = nil,
        replicateMeans: [ReplicateGroupMean] = [],
        unassignedFOVCount: Int = 0
    ) {
        self.id = condition
        self.condition = condition
        self.n = n
        self.values = values
        self.mean = mean
        self.sd = sd
        self.sem = sem
        self.median = median
        self.q25 = q25
        self.q75 = q75
        self.minVal = minVal
        self.maxVal = maxVal
        self.statisticalUnit = statisticalUnit
        self.fovCount = fovCount ?? n
        self.replicateMeans = replicateMeans
        self.unassignedFOVCount = unassignedFOVCount
    }
}

public struct PairwiseConditionStatTest: Identifiable, Equatable, Sendable {
    public let id: String
    public let groupA: String
    public let groupB: String
    public let nA: Int
    public let nB: Int
    public let foldChange: Double?      // meanB / meanA
    public let diffMean: Double         // meanB - meanA
    public let welchT: Double?
    public let welchDF: Double?
    public let welchPValue: Double?     // Holm-Bonferroni step-down adjusted two-sided Student-t p-value (p_adj)
    public let welchRawPValue: Double?  // Unadjusted exact two-sided Student-t p-value
    public let mannWhitneyU: Double?
    public let mannWhitneyPValue: Double?    // Holm-Bonferroni step-down adjusted two-sided Mann-Whitney U p-value (p_adj)
    public let mannWhitneyRawPValue: Double? // Unadjusted two-sided Mann-Whitney U p-value
    public var significanceStars: String // Derived from Holm-adjusted welchPValue: "****" <1e-4, "***" <1e-3, "**" <1e-2, "*" <0.05, "ns" >=0.05, "—" unavailable
    public let statisticalUnit: BatchStatUnit
    public let fovCountA: Int
    public let fovCountB: Int
    public let pseudoreplicationWarning: String?

    public init(
        id: String? = nil,
        groupA: String,
        groupB: String,
        nA: Int,
        nB: Int,
        foldChange: Double?,
        diffMean: Double,
        welchT: Double?,
        welchDF: Double?,
        welchPValue: Double?,
        welchRawPValue: Double? = nil,
        mannWhitneyU: Double?,
        mannWhitneyPValue: Double?,
        mannWhitneyRawPValue: Double? = nil,
        significanceStars: String? = nil,
        statisticalUnit: BatchStatUnit = .fov,
        fovCountA: Int? = nil,
        fovCountB: Int? = nil,
        pseudoreplicationWarning: String? = nil
    ) {
        self.id = id ?? "\(groupA)__vs__\(groupB)"
        self.groupA = groupA
        self.groupB = groupB
        self.nA = nA
        self.nB = nB
        self.foldChange = foldChange
        self.diffMean = diffMean
        self.welchT = welchT
        self.welchDF = welchDF
        self.welchPValue = welchPValue
        self.welchRawPValue = welchRawPValue ?? welchPValue
        self.mannWhitneyU = mannWhitneyU
        self.mannWhitneyPValue = mannWhitneyPValue
        self.mannWhitneyRawPValue = mannWhitneyRawPValue ?? mannWhitneyPValue
        self.significanceStars = significanceStars ?? BatchQCEngine.significanceStars(for: welchPValue)
        self.statisticalUnit = statisticalUnit
        self.fovCountA = fovCountA ?? nA
        self.fovCountB = fovCountB ?? nB
        self.pseudoreplicationWarning = pseudoreplicationWarning
    }
}

public struct BatchQCChannelDescriptor: Identifiable, Equatable, Hashable, Sendable {
    public let id: String               // canonical key ("nm:488" or "lbl:gfp")
    public let index: Int               // unified slot index across the batch
    public let label: String            // canonical display label
    public let wavelengthNm: Int?
    public let matchedFOVCount: Int
    public let totalFOVCount: Int

    public init(
        id: String,
        index: Int,
        label: String,
        wavelengthNm: Int?,
        matchedFOVCount: Int,
        totalFOVCount: Int
    ) {
        self.id = id
        self.index = index
        self.label = label
        self.wavelengthNm = wavelengthNm
        self.matchedFOVCount = matchedFOVCount
        self.totalFOVCount = totalFOVCount
    }
}

public struct BatchQCResult: Sendable {
    public let folderURL: URL
    public let records: [BatchFOVRecord]
    public let channelLabels: [String]
    public let channelDescriptors: [BatchQCChannelDescriptor]
    public let channelWarnings: [String]
    public let failedFiles: [(filename: String, error: String)]
    public let scannedAt: Date

    public init(
        folderURL: URL,
        records: [BatchFOVRecord],
        channelLabels: [String],
        failedFiles: [(filename: String, error: String)],
        scannedAt: Date = Date(),
        channelDescriptors: [BatchQCChannelDescriptor]? = nil,
        channelWarnings: [String]? = nil
    ) {
        let resolvedDescriptors = channelDescriptors ?? BatchQCEngine.canonicalChannelDescriptors(for: records)
        let resolvedWarnings = channelWarnings ?? BatchQCEngine.channelMismatchWarnings(for: records, descriptors: resolvedDescriptors)
        self.folderURL = folderURL
        self.records = records
        self.channelLabels = channelLabels
        self.channelDescriptors = resolvedDescriptors
        self.channelWarnings = resolvedWarnings
        self.failedFiles = failedFiles
        self.scannedAt = scannedAt
    }
}

// MARK: - Batch QC & Inferential Statistics Engine

public enum BatchQCEngine {

    private struct RawFOVScan: Sendable {
        let index: Int
        let url: URL
        let filename: String
        let condition: String
        let replicate: String?
        let widthPx: Int
        let heightPx: Int
        let physicalSizeXUm: Double?
        let physicalSizeYUm: Double?
        let channels: [BatchFOVChannelMetrics]
        let overallFocusSharpness: Double
        let maxSaturatedPercent: Double
    }

    private enum ScanOutcome: Sendable {
        case success(RawFOVScan)
        case failure(index: Int, filename: String, error: String)
        case cancelled
    }

    /// Returns a map from `record.uniqueKey` to a display label.
    /// Unique filenames render as `"fov1.tif"`; colliding filenames are disambiguated with
    /// their nearest differing parent folder component(s) (e.g. `"ctrl/fov1.tif"` vs `"treated/fov1.tif"`).
    public static func disambiguatedDisplayLabels(
        for records: [BatchFOVRecord],
        relativeTo folderURL: URL? = nil
    ) -> [String: String] {
        var uniqueKeysByFilename: [String: Set<String>] = [:]
        for rec in records {
            uniqueKeysByFilename[rec.filename, default: []].insert(rec.uniqueKey)
        }

        var labels: [String: String] = [:]
        labels.reserveCapacity(records.count)

        var groupedDuplicates: [String: [BatchFOVRecord]] = [:]
        for rec in records {
            if (uniqueKeysByFilename[rec.filename]?.count ?? 0) <= 1 {
                labels[rec.uniqueKey] = rec.filename
            } else {
                groupedDuplicates[rec.filename, default: []].append(rec)
            }
        }

        for (_, dupes) in groupedDuplicates {
            let compsByKey: [String: [String]] = Dictionary(
                dupes.map { rec in
                    let parts = URL(fileURLWithPath: rec.uniqueKey).pathComponents
                        .filter { $0 != "/" }
                    return (rec.uniqueKey, parts)
                },
                uniquingKeysWith: { first, _ in first }
            )
            let maxDepth = compsByKey.values.map(\.count).max() ?? 1
            var chosenDepth = 2 // parent/filename (e.g. "ctrl/fov1.tif")
            while chosenDepth < maxDepth {
                var candidateSet = Set<String>()
                var allDistinct = true
                for (_, parts) in compsByKey {
                    let suffix = parts.suffix(min(chosenDepth, parts.count)).joined(separator: "/")
                    if !candidateSet.insert(suffix).inserted {
                        allDistinct = false
                        break
                    }
                }
                if allDistinct { break }
                chosenDepth += 1
            }

            for rec in dupes {
                if let folderURL,
                   let rel = FolderTriageStore.relativePath(for: rec.url, relativeTo: folderURL),
                   chosenDepth >= (compsByKey[rec.uniqueKey]?.count ?? 0) {
                    labels[rec.uniqueKey] = rel
                } else {
                    let parts = compsByKey[rec.uniqueKey] ?? [rec.filename]
                    let suffix = parts.suffix(min(chosenDepth, parts.count)).joined(separator: "/")
                    labels[rec.uniqueKey] = suffix.isEmpty ? rec.filename : suffix
                }
            }
        }

        return labels
    }

    /// Scans a folder's FOV files off-main with bounded concurrency (`maxConcurrency`, default 4),
    /// computing calibrated per-channel intensity, SNR, saturation, and strided Tenengrad focus metrics,
    /// then classifies folder-relative QC flags (`OK`, `Saturated`, `Low Focus`, `Low SNR`).
    public static func scan(
        urls: [URL],
        folderURL: URL,
        conditionsByFilename: [String: String] = [:],
        conditionsByPath: [String: String] = [:],
        replicatesByPath: [String: String] = [:],
        maxConcurrency: Int = 4,
        onProgress: (@Sendable (Int, Int, String) -> Void)? = nil
    ) async -> BatchQCResult {
        let total = urls.count
        guard total > 0 else {
            return BatchQCResult(
                folderURL: folderURL,
                records: [],
                channelLabels: [],
                failedFiles: [],
                scannedAt: Date()
            )
        }

        let concurrency = max(1, min(maxConcurrency, total))
        var rawSuccesses: [RawFOVScan] = []
        rawSuccesses.reserveCapacity(total)
        var rawFailures: [(index: Int, filename: String, error: String)] = []
        var completed = 0

        await withTaskGroup(of: ScanOutcome.self) { group in
            var nextIndex = 0

            func enqueueNext(into group: inout TaskGroup<ScanOutcome>) {
                guard !Task.isCancelled, nextIndex < total else { return }
                let idx = nextIndex
                let url = urls[idx]
                nextIndex += 1
                let filename = url.lastPathComponent
                let stdPath = FolderTriageStore.standardizedPath(for: url)
                let rawStdPath = url.standardizedFileURL.path
                let relPath = FolderTriageStore.relativePath(for: url, relativeTo: folderURL)
                let explicitRaw: String? =
                    conditionsByPath[stdPath]
                    ?? conditionsByPath[rawStdPath]
                    ?? relPath.flatMap { conditionsByPath[$0] }
                    ?? conditionsByFilename[stdPath]
                    ?? relPath.flatMap { conditionsByFilename[$0] }
                    ?? (conditionsByPath.isEmpty ? conditionsByFilename[filename] : nil)
                let explicitCond = explicitRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
                let condition = (explicitCond?.isEmpty == false)
                    ? explicitCond!
                    : FolderTriageStore.inferCondition(for: url, relativeTo: folderURL)

                let explicitRepRaw: String? =
                    replicatesByPath[stdPath]
                    ?? replicatesByPath[rawStdPath]
                    ?? relPath.flatMap { replicatesByPath[$0] }
                let explicitRep = explicitRepRaw?.trimmingCharacters(in: .whitespacesAndNewlines)
                let replicate: String? = (explicitRep?.isEmpty == false)
                    ? explicitRep
                    : FolderTriageStore.inferReplicate(for: url, relativeTo: folderURL)

                group.addTask(priority: .utility) {
                    if Task.isCancelled { return .cancelled }
                    return Self.measureSingleFOV(
                        index: idx,
                        url: url,
                        filename: filename,
                        condition: condition,
                        replicate: replicate
                    )
                }
            }

            for _ in 0..<concurrency {
                enqueueNext(into: &group)
            }

            while let outcome = await group.next() {
                switch outcome {
                case .success(let scan):
                    completed += 1
                    rawSuccesses.append(scan)
                    onProgress?(completed, total, scan.filename)
                case .failure(let idx, let filename, let err):
                    completed += 1
                    rawFailures.append((index: idx, filename: filename, error: err))
                    onProgress?(completed, total, filename)
                case .cancelled:
                    break
                }

                if Task.isCancelled {
                    group.cancelAll()
                } else {
                    enqueueNext(into: &group)
                }
            }
        }

        rawSuccesses.sort { $0.index < $1.index }
        rawFailures.sort { $0.index < $1.index }

        // Folder-wide median focus sharpness for relative "Low Focus" classification.
        let focusValues = rawSuccesses.map(\.overallFocusSharpness).filter(\.isFinite)
        let folderMedianFocus = quantileR7(sorted: focusValues.sorted(), p: 0.5)

        let rawRecords: [BatchFOVRecord] = rawSuccesses.map { raw in
            let maxSNR = raw.channels.map(\.estimatedSNR).max() ?? 0.0
            let qualityFlag: String
            if raw.maxSaturatedPercent > 0.5 {
                qualityFlag = "Saturated"
            } else if folderMedianFocus > 0.0 && raw.overallFocusSharpness < 0.25 * folderMedianFocus {
                qualityFlag = "Low Focus"
            } else if !raw.channels.isEmpty && maxSNR < 2.0 {
                qualityFlag = "Low SNR"
            } else {
                qualityFlag = "OK"
            }

            return BatchFOVRecord(
                url: raw.url,
                filename: raw.filename,
                condition: raw.condition,
                replicate: raw.replicate,
                widthPx: raw.widthPx,
                heightPx: raw.heightPx,
                physicalSizeXUm: raw.physicalSizeXUm,
                physicalSizeYUm: raw.physicalSizeYUm,
                channels: raw.channels,
                overallFocusSharpness: raw.overallFocusSharpness,
                maxSaturatedPercent: raw.maxSaturatedPercent,
                qualityFlag: qualityFlag
            )
        }

        // Unify channels across the batch by wavelength (or normalized channel label when wavelength is nil)
        // so mismatched fluorophores at the same raw channelIndex are NEVER compared against each other.
        let descriptors = canonicalChannelDescriptors(for: rawRecords)
        let warnings = channelMismatchWarnings(for: rawRecords, descriptors: descriptors)
        let slotByKey: [String: Int] = Dictionary(
            descriptors.map { ($0.id, $0.index) },
            uniquingKeysWith: { first, _ in first }
        )

        let records: [BatchFOVRecord] = rawRecords.map { rec in
            var seenInRecord: [String: Int] = [:]
            let remappedChannels: [BatchFOVChannelMetrics] = rec.channels.map { ch in
                let baseKey = canonicalChannelKey(for: ch)
                let occ = seenInRecord[baseKey, default: 0]
                seenInRecord[baseKey] = occ + 1
                let disambKey = occ == 0 ? baseKey : "\(baseKey)#\(occ + 1)"
                let unifiedIndex = slotByKey[disambKey] ?? ch.channelIndex
                guard unifiedIndex != ch.channelIndex else { return ch }
                return BatchFOVChannelMetrics(
                    channelIndex: unifiedIndex,
                    channelLabel: ch.channelLabel,
                    wavelengthNm: ch.wavelengthNm,
                    mean: ch.mean,
                    median: ch.median,
                    p99: ch.p99,
                    stdDev: ch.stdDev,
                    saturatedPercent: ch.saturatedPercent,
                    backgroundMode: ch.backgroundMode,
                    estimatedSNR: ch.estimatedSNR,
                    focusSharpness: ch.focusSharpness,
                    correctedMean: ch.correctedMean
                )
            }
            return BatchFOVRecord(
                id: rec.id,
                url: rec.url,
                filename: rec.filename,
                condition: rec.condition,
                replicate: rec.replicate,
                widthPx: rec.widthPx,
                heightPx: rec.heightPx,
                physicalSizeXUm: rec.physicalSizeXUm,
                physicalSizeYUm: rec.physicalSizeYUm,
                channels: remappedChannels,
                overallFocusSharpness: rec.overallFocusSharpness,
                maxSaturatedPercent: rec.maxSaturatedPercent,
                qualityFlag: rec.qualityFlag
            )
        }

        let channelLabels = descriptors.map(\.label)
        let failedFiles: [(filename: String, error: String)] = rawFailures.map { ($0.filename, $0.error) }
        return BatchQCResult(
            folderURL: folderURL,
            records: records,
            channelLabels: channelLabels,
            failedFiles: failedFiles,
            scannedAt: Date(),
            channelDescriptors: descriptors,
            channelWarnings: warnings
        )
    }

    // MARK: - Per-FOV Quantitative Measurement

    private static func measureSingleFOV(
        index: Int,
        url: URL,
        filename: String,
        condition: String,
        replicate: String?
    ) -> ScanOutcome {
        do {
            if Task.isCancelled { return .cancelled }
            let bundle = try ChannelLoader.load(urls: [url], includeDIPSContext: false)
            if Task.isCancelled { return .cancelled }

            var channelMetrics: [BatchFOVChannelMetrics] = []
            channelMetrics.reserveCapacity(bundle.channels.count)

            let urlStemLower = DIPSInspector.tiffStem(of: url).lowercased()
            for ch in bundle.channels {
                if Task.isCancelled { return .cancelled }
                let rawMetrics = computeChannelMetrics(channel: ch, isStandardRGB: bundle.isStandardRGB)
                // For unnamed single-channel TIFFs where ChannelLoader fell back to the filename stem,
                // normalize the label to "Channel 1" so single-channel FOVs in the same folder compare cleanly.
                let isUnnamedFilenameStem = bundle.channels.count == 1
                    && ch.wavelengthNm == nil
                    && (ch.plane.metadata.channelName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    && ch.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == urlStemLower
                if isUnnamedFilenameStem {
                    channelMetrics.append(BatchFOVChannelMetrics(
                        channelIndex: rawMetrics.channelIndex,
                        channelLabel: "Channel 1",
                        wavelengthNm: rawMetrics.wavelengthNm,
                        mean: rawMetrics.mean,
                        median: rawMetrics.median,
                        p99: rawMetrics.p99,
                        stdDev: rawMetrics.stdDev,
                        saturatedPercent: rawMetrics.saturatedPercent,
                        backgroundMode: rawMetrics.backgroundMode,
                        estimatedSNR: rawMetrics.estimatedSNR,
                        focusSharpness: rawMetrics.focusSharpness,
                        correctedMean: rawMetrics.correctedMean
                    ))
                } else {
                    channelMetrics.append(rawMetrics)
                }
            }

            let overallFocus: Double
            if channelMetrics.isEmpty {
                overallFocus = 0.0
            } else {
                overallFocus = channelMetrics.reduce(0.0) { $0 + $1.focusSharpness } / Double(channelMetrics.count)
            }
            let maxSat = channelMetrics.map(\.saturatedPercent).max() ?? 0.0

            // Keep pixel dimensions and physical pixel size strictly in the SAME coordinate frame
            // (never pair native originalWidth/Height with overview-multiplied physicalSizeXUm/YUm!).
            let reportedWidth: Int
            let reportedHeight: Int
            let resolvedPhysX: Double?
            let resolvedPhysY: Double?
            if let origW = bundle.originalWidth, origW > 0, bundle.width > 0 {
                reportedWidth = origW
                let scaleX = Double(origW) / Double(bundle.width)
                resolvedPhysX = bundle.physicalSizeXUm.map { $0 / scaleX }
            } else {
                reportedWidth = bundle.width
                resolvedPhysX = bundle.physicalSizeXUm
            }
            if let origH = bundle.originalHeight, origH > 0, bundle.height > 0 {
                reportedHeight = origH
                let scaleY = Double(origH) / Double(bundle.height)
                resolvedPhysY = bundle.effectivePhysicalSizeYUm.map { $0 / scaleY }
            } else {
                reportedHeight = bundle.height
                resolvedPhysY = bundle.effectivePhysicalSizeYUm
            }

            return .success(RawFOVScan(
                index: index,
                url: url,
                filename: filename,
                condition: condition,
                replicate: replicate,
                widthPx: reportedWidth,
                heightPx: reportedHeight,
                physicalSizeXUm: resolvedPhysX,
                physicalSizeYUm: resolvedPhysY,
                channels: channelMetrics,
                overallFocusSharpness: overallFocus,
                maxSaturatedPercent: maxSat
            ))
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failure(index: index, filename: filename, error: error.localizedDescription)
        }
    }

    /// Computes calibrated intensity distribution, background noise floor, estimated SNR,
    /// saturation percentage, and strided Tenengrad focus sharpness for a single channel plane.
    public static func computeChannelMetrics(
        channel: LoadedChannel,
        isStandardRGB: Bool = false
    ) -> BatchFOVChannelMetrics {
        let plane = channel.plane
        let pixels = plane.pixels
        let total = pixels.count
        guard total > 0 else {
            return BatchFOVChannelMetrics(
                channelIndex: channel.index,
                channelLabel: channel.label,
                wavelengthNm: channel.wavelengthNm,
                mean: 0, median: 0, p99: 0, stdDev: 0,
                saturatedPercent: 0, backgroundMode: 0,
                estimatedSNR: 0, focusSharpness: 0, correctedMean: 0
            )
        }

        let cal = plane.intensityCalibration
        let inverted = cal.isInverted

        // Build exact 65,536-bin histogram ordered by ascending physical intensity (`rawLevel`).
        var counts = [Int](repeating: 0, count: 65_536)
        var minLevel = 65_535
        var maxLevel = 0
        pixels.withUnsafeBufferPointer { srcBuf in
            guard let src = srcBuf.baseAddress else { return }
            counts.withUnsafeMutableBufferPointer { hBuf in
                guard let h = hBuf.baseAddress else { return }
                if inverted {
                    for i in 0..<total {
                        let lv = 65_535 - Int(src[i])
                        h[lv] &+= 1
                        if lv < minLevel { minLevel = lv }
                        if lv > maxLevel { maxLevel = lv }
                    }
                } else {
                    for i in 0..<total {
                        let lv = Int(src[i])
                        h[lv] &+= 1
                        if lv < minLevel { minLevel = lv }
                        if lv > maxLevel { maxLevel = lv }
                    }
                }
            }
        }

        @inline(__always)
        func physical(forRawLevel lv: Int) -> Double {
            cal.offset + Double(lv) * cal.scale
        }

        // Single cumulative scan over [minLevel...maxLevel] for mean and exact quantiles (p01, median, p75, p99).
        let rankP01 = max(1, Int(ceil(0.01 * Double(total))))
        let rankMed1 = (total % 2 == 1) ? (total / 2 + 1) : (total / 2)
        let rankMed2 = total / 2 + 1
        let rankP75 = max(1, Int(ceil(0.75 * Double(total))))
        let rankP99 = max(1, Int(ceil(0.99 * Double(total))))

        var sum = 0.0
        var cumulative = 0
        var p01Level = minLevel
        var med1Level = minLevel
        var med2Level = minLevel
        var p75Level = minLevel
        var p99Level = minLevel
        var gotP01 = false, gotMed1 = false, gotMed2 = false, gotP75 = false, gotP99 = false

        counts.withUnsafeBufferPointer { hBuf in
            guard let h = hBuf.baseAddress else { return }
            for lv in minLevel...maxLevel {
                let c = h[lv]
                if c == 0 { continue }
                sum += Double(c) * physical(forRawLevel: lv)
                cumulative += c
                if !gotP01 && cumulative >= rankP01 { p01Level = lv; gotP01 = true }
                if !gotMed1 && cumulative >= rankMed1 { med1Level = lv; gotMed1 = true }
                if !gotMed2 && cumulative >= rankMed2 { med2Level = lv; gotMed2 = true }
                if !gotP75 && cumulative >= rankP75 { p75Level = lv; gotP75 = true }
                if !gotP99 && cumulative >= rankP99 { p99Level = lv; gotP99 = true }
            }
        }

        let mean = sum / Double(total)
        let medPhys1 = physical(forRawLevel: med1Level)
        let medPhys2 = physical(forRawLevel: med2Level)
        let median = (rankMed1 == rankMed2) ? medPhys1 : 0.5 * (medPhys1 + medPhys2)
        let p99 = physical(forRawLevel: p99Level)

        // Centered sample variance over histogram bins.
        var m2 = 0.0
        counts.withUnsafeBufferPointer { hBuf in
            guard let h = hBuf.baseAddress else { return }
            for lv in minLevel...maxLevel {
                let c = h[lv]
                if c == 0 { continue }
                let diff = physical(forRawLevel: lv) - mean
                m2 += Double(c) * diff * diff
            }
        }
        let stdDev = total > 1 ? sqrt(max(0.0, m2 / Double(total - 1))) : 0.0

        // Saturation percentage (skipping normalized float32 and standard 8-bit RGB photos).
        // - WhiteIsZero (`inverted == true`): native sample 0 represents maximum bright white ceiling.
        // - 12-bit (`bitsPerSample == 12` or 12-bit detector data in a 16-bit container with ceiling pile-up at 4095):
        //   count pixels at 4095 instead of reporting 0%.
        let saturatedPercent: Double
        if plane.metadata.isFloat32Source || isStandardRGB {
            saturatedPercent = 0.0
        } else if inverted {
            saturatedPercent = (Double(counts[0]) / Double(total)) * 100.0
        } else if plane.metadata.bitsPerSample == 12 && maxLevel <= 4095 {
            saturatedPercent = (Double(counts[4095]) / Double(total)) * 100.0
        } else if !plane.metadata.isSignedInt16Source
                    && plane.metadata.bitsPerSample == 16
                    && maxLevel == 4095
                    && counts[4095] >= 2 {
            var neighborSum = 0
            for lv in 4080..<4095 { neighborSum += counts[lv] }
            let neighborAvg = Double(neighborSum) / 15.0
            if Double(counts[4095]) > neighborAvg * 2.5 {
                saturatedPercent = (Double(counts[4095]) / Double(total)) * 100.0
            } else {
                saturatedPercent = 0.0
            }
        } else {
            saturatedPercent = (Double(counts[65_535]) / Double(total)) * 100.0
        }

        // Background mode & lower-half Gaussian noise sigma (matches HistogramMath's fluorescence model).
        let detachedZeros = counts[0] > 0 && counts[0] < max(1, total / 20) && p01Level > 32
        var validMin = minLevel
        if detachedZeros {
            validMin = 1
            while validMin < maxLevel && counts[validMin] == 0 { validMin += 1 }
        }
        let loSearch = max(validMin, p01Level)
        let hiSearch = max(loSearch, min(65_535, p75Level))

        var modeLevel = loSearch
        var bestSmooth = -1
        for lv in loSearch...hiSearch {
            let a = max(loSearch, lv - 2)
            let b = min(hiSearch, lv + 2)
            var winSum = 0
            for k in a...b { winSum += counts[k] }
            if winSum > bestSmooth {
                bestSmooth = winSum
                modeLevel = lv
            }
        }

        var belowTotal = 0
        if validMin <= modeLevel {
            for lv in validMin...modeLevel { belowTotal += counts[lv] }
        }
        let bgSigmaRaw: Double
        if belowTotal > 100 {
            let targetRank = max(1, Int(ceil(0.16 * Double(belowTotal))))
            var acc = 0
            var p16Below = validMin
            for lv in validMin...modeLevel {
                acc += counts[lv]
                if acc >= targetRank { p16Below = lv; break }
            }
            bgSigmaRaw = Double(max(0, modeLevel - p16Below)) / 1.4
        } else {
            bgSigmaRaw = Double(max(0, modeLevel - p01Level)) / 2.0
        }

        let backgroundMode = physical(forRawLevel: modeLevel)
        let bgSigmaPhys = bgSigmaRaw * abs(cal.scale)
        let sigmaFloor: Double = (plane.metadata.isFloat32Source && abs(cal.scale) < 1e-2)
            ? max(abs(cal.scale) * 2.0, 1e-6)
            : 1.0
        let estimatedSNR = max(0.0, (p99 - backgroundMode) / max(bgSigmaPhys, sigmaFloor))
        let correctedMean = max(0.0, mean - backgroundMode)

        let focusSharpness = computeStridedTenengrad(plane: plane)

        return BatchFOVChannelMetrics(
            channelIndex: channel.index,
            channelLabel: channel.label,
            wavelengthNm: channel.wavelengthNm,
            mean: mean,
            median: median,
            p99: p99,
            stdDev: stdDev,
            saturatedPercent: saturatedPercent,
            backgroundMode: backgroundMode,
            estimatedSNR: estimatedSNR,
            focusSharpness: focusSharpness,
            correctedMean: correctedMean
        )
    }

    /// Strided Tenengrad Sobel gradient energy (mean squared gradient `E[Gx^2 + Gy^2]`)
    /// evaluated on a `<= 512 × 512` stride grid using immediate 3×3 optical neighbors.
    public static func computeStridedTenengrad(plane: TIFFPlane, maxGridSamplesPerAxis: Int = 512) -> Double {
        let w = plane.width
        let h = plane.height
        guard w >= 3, h >= 3, plane.pixels.count >= w * h else { return 0.0 }

        let gridCap = max(16, maxGridSamplesPerAxis)
        let step = max(1, max(w, h) / gridCap)
        var sumEnergy = 0.0
        var sampleCount = 0

        plane.pixels.withUnsafeBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            var y = 1
            let yLimit = h - 1
            let xLimit = w - 1
            while y < yLimit {
                let rPrev = (y - 1) * w
                let rCurr = y * w
                let rNext = (y + 1) * w
                var x = 1
                while x < xLimit {
                    let p00 = Double(ptr[rPrev + x - 1])
                    let p01 = Double(ptr[rPrev + x])
                    let p02 = Double(ptr[rPrev + x + 1])
                    let p10 = Double(ptr[rCurr + x - 1])
                    let p12 = Double(ptr[rCurr + x + 1])
                    let p20 = Double(ptr[rNext + x - 1])
                    let p21 = Double(ptr[rNext + x])
                    let p22 = Double(ptr[rNext + x + 1])

                    let gx = (p02 - p00) + 2.0 * (p12 - p10) + (p22 - p20)
                    let gy = (p20 - p00) + 2.0 * (p21 - p01) + (p22 - p02)
                    sumEnergy += gx * gx + gy * gy
                    sampleCount += 1
                    x += step
                }
                y += step
            }
        }

        guard sampleCount > 0 else { return 0.0 }
        let scaleSq = plane.intensityCalibration.scale * plane.intensityCalibration.scale
        return (sumEnergy / Double(sampleCount)) * scaleSq
    }

    // MARK: - Condition Grouping & Inferential Statistics

    private static let baselineConditionNames: Set<String> = [
        "control", "ctrl", "wt", "wildtype", "wild_type", "wild-type",
        "vehicle", "veh", "dmso", "untreated", "mock", "basal", "baseline",
        "scramble", "scrambled", "non-targeting", "nt", "neg", "negative"
    ]

    public static func metricValue(
        for channel: BatchFOVChannelMetrics,
        metric: BatchQCMetricKind
    ) -> Double {
        switch metric {
        case .mean: return channel.mean
        case .correctedMean: return channel.correctedMean
        case .median: return channel.median
        case .p99: return channel.p99
        case .snr: return channel.estimatedSNR
        case .focus: return channel.focusSharpness
        case .saturatedPct: return channel.saturatedPercent
        }
    }

    /// Canonical cross-FOV channel identity key: groups by wavelength (`nm:<wavelength>`) whenever
    /// known (explicit or parsed from label), falling back to normalized channel label (`lbl:<lowercased>`)
    /// when wavelength is nil, and raw index only when both wavelength and label are absent.
    public static func canonicalChannelKey(for channel: BatchFOVChannelMetrics) -> String {
        if let nm = channel.wavelengthNm, nm > 0 {
            return "nm:\(nm)"
        }
        if let parsedNm = ChannelLoader.parseWavelengthNm(from: channel.channelLabel), parsedNm > 0 {
            return "nm:\(parsedNm)"
        }
        let normalized = channel.channelLabel
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !normalized.isEmpty {
            return "lbl:\(normalized)"
        }
        return "idx:\(channel.channelIndex)"
    }

    /// Builds the ordered canonical channel catalog across all FOV records, grouping strictly by
    /// wavelength (or normalized label when wavelength is nil) instead of raw `channelIndex`.
    public static func canonicalChannelDescriptors(for records: [BatchFOVRecord]) -> [BatchQCChannelDescriptor] {
        struct Accum {
            let key: String
            var label: String
            var wavelengthNm: Int?
            var matchedFOVCount: Int
        }
        var order: [String] = []
        var map: [String: Accum] = [:]

        for rec in records {
            var seenInRecord: [String: Int] = [:]
            for ch in rec.channels {
                let baseKey = canonicalChannelKey(for: ch)
                let occ = seenInRecord[baseKey, default: 0]
                seenInRecord[baseKey] = occ + 1
                let key = occ == 0 ? baseKey : "\(baseKey)#\(occ + 1)"

                let trimmedLabel = ch.channelLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                let resolvedNm = ch.wavelengthNm ?? ChannelLoader.parseWavelengthNm(from: trimmedLabel)
                let displayLabel = !trimmedLabel.isEmpty
                    ? trimmedLabel
                    : (resolvedNm.map { "\($0) nm" } ?? "Channel \(ch.channelIndex + 1)")

                if var existing = map[key] {
                    existing.matchedFOVCount += 1
                    if existing.wavelengthNm == nil, let nm = resolvedNm {
                        existing.wavelengthNm = nm
                    }
                    if displayLabel.count > existing.label.count && !trimmedLabel.isEmpty {
                        existing.label = displayLabel
                    }
                    map[key] = existing
                } else {
                    order.append(key)
                    map[key] = Accum(
                        key: key,
                        label: displayLabel,
                        wavelengthNm: resolvedNm,
                        matchedFOVCount: 1
                    )
                }
            }
        }

        let totalFOVs = records.count
        return order.enumerated().compactMap { idx, key in
            guard let acc = map[key] else { return nil }
            return BatchQCChannelDescriptor(
                id: acc.key,
                index: idx,
                label: acc.label,
                wavelengthNm: acc.wavelengthNm,
                matchedFOVCount: acc.matchedFOVCount,
                totalFOVCount: totalFOVs
            )
        }
    }

    /// Returns human-readable warnings when any canonical channel is absent from one or more FOVs.
    public static func channelMismatchWarnings(
        for records: [BatchFOVRecord],
        descriptors: [BatchQCChannelDescriptor]? = nil
    ) -> [String] {
        guard records.count >= 2 else { return [] }
        let catalog = descriptors ?? canonicalChannelDescriptors(for: records)
        var warnings: [String] = []
        for desc in catalog {
            let matchedCount: Int
            if desc.totalFOVCount == records.count {
                matchedCount = desc.matchedFOVCount
            } else {
                matchedCount = records.reduce(0) { acc, rec in
                    acc + (matchingChannel(in: rec, forCanonicalKey: desc.id) != nil ? 1 : 0)
                }
            }
            guard matchedCount < records.count else { continue }
            let missing = records.count - matchedCount
            warnings.append(
                "Channel '\(desc.label)' matched \(matchedCount)/\(records.count) FOVs; \(missing) unmatched FOV\(missing == 1 ? "" : "s") excluded."
            )
        }
        return warnings
    }

    private static func matchingChannel(
        in record: BatchFOVRecord,
        forCanonicalKey targetKey: String
    ) -> BatchFOVChannelMetrics? {
        var seenInRecord: [String: Int] = [:]
        for ch in record.channels {
            let baseKey = canonicalChannelKey(for: ch)
            let occ = seenInRecord[baseKey, default: 0]
            seenInRecord[baseKey] = occ + 1
            let key = occ == 0 ? baseKey : "\(baseKey)#\(occ + 1)"
            if key == targetKey {
                return ch
            }
        }
        return nil
    }

    /// Returns `[channelIndex: disambiguatedCanonicalKey]` when every observed `channelIndex` across `records`
    /// maps to a single consistent canonical key (as guaranteed for unified-slot records emitted by `scan`),
    /// or `nil` when different fluorophores collide at the same raw `channelIndex`.
    private static func nonCollidingUnifiedSlotKeys(in records: [BatchFOVRecord]) -> [Int: String]? {
        var map: [Int: String] = [:]
        for rec in records {
            var seenInRecord: [String: Int] = [:]
            for ch in rec.channels {
                let baseKey = canonicalChannelKey(for: ch)
                let occ = seenInRecord[baseKey, default: 0]
                seenInRecord[baseKey] = occ + 1
                let disambKey = occ == 0 ? baseKey : "\(baseKey)#\(occ + 1)"
                if let existing = map[ch.channelIndex] {
                    if existing != disambKey { return nil }
                } else {
                    map[ch.channelIndex] = disambKey
                }
            }
        }
        return map.isEmpty ? nil : map
    }

    /// Returns `true` when at least two distinct experimental conditions each contain at least two
    /// distinct non-empty biological replicate labels across `records`.
    public static func hasSufficientBiologicalReplicates(in records: [BatchFOVRecord]) -> Bool {
        var repsByCondition: [String: Set<String>] = [:]
        for record in records {
            guard let rep = record.replicate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rep.isEmpty else {
                continue
            }
            let condKey = record.condition.trimmingCharacters(in: .whitespacesAndNewlines)
            let cond = condKey.isEmpty ? "Default" : condKey
            repsByCondition[cond, default: []].insert(rep)
        }
        let qualifiedConditions = repsByCondition.values.filter { $0.count >= 2 }.count
        return qualifiedConditions >= 2
    }

    /// Aggregates FOV metrics by experimental condition for the canonical channel at `channelIndex`
    /// (resolved by wavelength or normalized label — NEVER pooling mismatched fluorophores by raw index)
    /// and runs all pairwise Welch's t-tests and tie-corrected Mann-Whitney U tests between conditions.
    ///
    /// When `channelKey` is supplied, resolves strictly by that canonical key across every record
    /// (excluding records lacking it and NEVER shifting to another wavelength). When `channelDescriptors`
    /// is supplied, resolves `channelIndex` against that unfiltered batch catalog rather than rebuilding
    /// descriptors from a filtered subset of `records`.
    ///
    /// When `statUnit` is `nil`, automatically aggregates at the biological replicate level (Lord et al.
    /// *JCB* 2020 SuperPlot) whenever at least 2 conditions each have >= 2 distinct biological replicates,
    /// falling back to FOV-level exploratory comparisons otherwise.
    public static func summarizeByCondition(
        records: [BatchFOVRecord],
        channelIndex: Int,
        metric: BatchQCMetricKind,
        channelKey: String? = nil,
        channelDescriptors: [BatchQCChannelDescriptor]? = nil,
        statUnit: BatchStatUnit? = nil
    ) -> (groups: [ConditionGroupSummary], tests: [PairwiseConditionStatTest]) {
        if let explicitKey = channelKey {
            let trimmed = explicitKey.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return ([], []) }
            return summarizeByCondition(
                records: records,
                channelKey: trimmed,
                metric: metric,
                statUnit: statUnit
            )
        }

        if let suppliedDescriptors = channelDescriptors {
            let matched = suppliedDescriptors.first(where: { $0.index == channelIndex })
                ?? (suppliedDescriptors.indices.contains(channelIndex) ? suppliedDescriptors[channelIndex] : nil)
            guard let desc = matched else {
                return ([], [])
            }
            return summarizeByCondition(
                records: records,
                channelKey: desc.id,
                metric: metric,
                statUnit: statUnit
            )
        }

        // Preserve unfiltered unified batch slot indices even when callers omit `channelDescriptors`
        // (e.g. rejecting FOV 0 with slot 0 = 405 nm leaves remaining FOVs with slots {1: 488, 2: 561}).
        if let slotMap = nonCollidingUnifiedSlotKeys(in: records) {
            let hasSlotGap = slotMap.keys.contains(where: { $0 < 0 || $0 >= slotMap.count })
            if hasSlotGap {
                guard let key = slotMap[channelIndex] else {
                    return ([], [])
                }
                return summarizeByCondition(
                    records: records,
                    channelKey: key,
                    metric: metric,
                    statUnit: statUnit
                )
            }
        }

        let descriptors = canonicalChannelDescriptors(for: records)
        guard descriptors.indices.contains(channelIndex) else {
            return ([], [])
        }
        return summarizeByCondition(
            records: records,
            channelKey: descriptors[channelIndex].id,
            metric: metric,
            statUnit: statUnit
        )
    }

    /// Aggregates FOV metrics by experimental condition for a specific fluorescence wavelength (nm).
    public static func summarizeByCondition(
        records: [BatchFOVRecord],
        wavelengthNm: Int,
        metric: BatchQCMetricKind,
        statUnit: BatchStatUnit? = nil
    ) -> (groups: [ConditionGroupSummary], tests: [PairwiseConditionStatTest]) {
        summarizeByCondition(
            records: records,
            channelKey: "nm:\(wavelengthNm)",
            metric: metric,
            statUnit: statUnit
        )
    }

    /// Aggregates FOV metrics by experimental condition for a canonical channel key (`"nm:488"` or `"lbl:gfp"`),
    /// strictly excluding FOVs that do not contain that fluorophore channel.
    ///
    /// When `statUnit` is `.biologicalReplicate` (or `nil` and >= 2 conditions each have >= 2 distinct
    /// assigned replicates), FOVs within each `(condition, replicate)` are collapsed into per-replicate
    /// means prior to computing summary statistics and inferential tests (anti-pseudoreplication SuperPlot
    /// hierarchy, Lord et al. *J. Cell Biol.* 2020).
    public static func summarizeByCondition(
        records: [BatchFOVRecord],
        channelKey: String,
        metric: BatchQCMetricKind,
        statUnit: BatchStatUnit? = nil
    ) -> (groups: [ConditionGroupSummary], tests: [PairwiseConditionStatTest]) {
        struct MeasurementEntry {
            let replicate: String?
            let value: Double
        }

        var bucketed: [String: [MeasurementEntry]] = [:]
        for record in records {
            guard let ch = matchingChannel(in: record, forCanonicalKey: channelKey) else {
                continue
            }
            let val = metricValue(for: ch, metric: metric)
            guard val.isFinite else { continue }
            let key = record.condition.trimmingCharacters(in: .whitespacesAndNewlines)
            let cond = key.isEmpty ? "Default" : key
            let trimmedRep = record.replicate?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedRep = (trimmedRep?.isEmpty == false) ? trimmedRep : nil
            bucketed[cond, default: []].append(MeasurementEntry(replicate: normalizedRep, value: val))
        }

        let orderedConditions = bucketed.keys.sorted { lhs, rhs in
            let lBase = baselineConditionNames.contains(lhs.lowercased())
            let rBase = baselineConditionNames.contains(rhs.lowercased())
            if lBase != rBase { return lBase }
            return lhs.localizedStandardCompare(rhs) == .orderedAscending
        }

        var assignedRepCountByCond: [String: Int] = [:]
        var unassignedCountByCond: [String: Int] = [:]
        for cond in orderedConditions {
            let entries = bucketed[cond] ?? []
            var assigned = Set<String>()
            var unassigned = 0
            for item in entries {
                if let rep = item.replicate {
                    assigned.insert(rep)
                } else {
                    unassigned += 1
                }
            }
            assignedRepCountByCond[cond] = assigned.count
            unassignedCountByCond[cond] = unassigned
        }

        let conditionsWithMultipleAssignedReps = orderedConditions.reduce(0) { acc, cond in
            acc + ((assignedRepCountByCond[cond] ?? 0) >= 2 ? 1 : 0)
        }

        let effectiveUnit: BatchStatUnit
        if let requested = statUnit {
            effectiveUnit = requested
        } else {
            effectiveUnit = conditionsWithMultipleAssignedReps >= 2 ? .biologicalReplicate : .fov
        }

        let groups: [ConditionGroupSummary] = orderedConditions.compactMap { cond in
            guard let entries = bucketed[cond], !entries.isEmpty else { return nil }
            let unassignedCount = unassignedCountByCond[cond] ?? 0

            let vals: [Double]
            let repMeans: [ReplicateGroupMean]
            let includedFOVCount: Int
            if effectiveUnit == .biologicalReplicate {
                // Strictly include ONLY named biological replicates — NEVER fabricate a synthetic
                // biological replicate from unassigned FOVs (which would inflate N and distort p-values).
                var byRep: [String: [Double]] = [:]
                for item in entries {
                    guard let repKey = item.replicate else { continue }
                    byRep[repKey, default: []].append(item.value)
                }
                let sortedRepKeys = byRep.keys.sorted { lhs, rhs in
                    lhs.localizedStandardCompare(rhs) == .orderedAscending
                }
                repMeans = sortedRepKeys.compactMap { repKey in
                    guard let repVals = byRep[repKey], !repVals.isEmpty else { return nil }
                    let repMean = repVals.reduce(0.0, +) / Double(repVals.count)
                    return ReplicateGroupMean(replicate: repKey, fovCount: repVals.count, mean: repMean)
                }
                includedFOVCount = repMeans.reduce(0) { $0 + $1.fovCount }
                vals = repMeans.map(\.mean)
            } else {
                repMeans = []
                includedFOVCount = entries.count
                vals = entries.map(\.value)
            }

            guard !vals.isEmpty else {
                // Preserve group presence with n = 0 when requested biologicalReplicate mode has only unassigned FOVs.
                guard effectiveUnit == .biologicalReplicate else { return nil }
                return ConditionGroupSummary(
                    condition: cond,
                    n: 0,
                    values: [],
                    mean: 0,
                    sd: 0,
                    sem: 0,
                    median: 0,
                    q25: 0,
                    q75: 0,
                    minVal: 0,
                    maxVal: 0,
                    statisticalUnit: effectiveUnit,
                    fovCount: 0,
                    replicateMeans: [],
                    unassignedFOVCount: unassignedCount
                )
            }
            let n = vals.count
            let sorted = vals.sorted()
            let mean = vals.reduce(0.0, +) / Double(n)
            let sd: Double
            if n > 1 {
                let ss = vals.reduce(0.0) { acc, v in
                    let d = v - mean
                    return acc + d * d
                }
                sd = sqrt(max(0.0, ss / Double(n - 1)))
            } else {
                sd = 0.0
            }
            let sem = n > 1 ? sd / sqrt(Double(n)) : 0.0
            let median = quantileR7(sorted: sorted, p: 0.5)
            let q25 = quantileR7(sorted: sorted, p: 0.25)
            let q75 = quantileR7(sorted: sorted, p: 0.75)

            return ConditionGroupSummary(
                condition: cond,
                n: n,
                values: vals,
                mean: mean,
                sd: sd,
                sem: sem,
                median: median,
                q25: q25,
                q75: q75,
                minVal: sorted.first ?? 0.0,
                maxVal: sorted.last ?? 0.0,
                statisticalUnit: effectiveUnit,
                fovCount: includedFOVCount,
                replicateMeans: repMeans,
                unassignedFOVCount: effectiveUnit == .biologicalReplicate ? unassignedCount : 0
            )
        }

        var tests: [PairwiseConditionStatTest] = []
        if groups.count >= 2 {
            struct RawPairComparison {
                let groupA: String
                let groupB: String
                let nA: Int
                let nB: Int
                let fovCountA: Int
                let fovCountB: Int
                let foldChange: Double?
                let diffMean: Double
                let welchT: Double?
                let welchDF: Double?
                let welchRawP: Double?
                let mannWhitneyU: Double?
                let mannWhitneyRawP: Double?
                let warning: String?
            }

            var rawPairs: [RawPairComparison] = []
            rawPairs.reserveCapacity(groups.count * (groups.count - 1) / 2)
            for i in 0..<(groups.count - 1) {
                for j in (i + 1)..<groups.count {
                    let gA = groups[i]
                    let gB = groups[j]
                    let diffMean = gB.mean - gA.mean
                    let foldChange: Double? = abs(gA.mean) > 1e-12 ? (gB.mean / gA.mean) : nil

                    let assignedA = assignedRepCountByCond[gA.condition] ?? 0
                    let assignedB = assignedRepCountByCond[gB.condition] ?? 0
                    let unassignedA = unassignedCountByCond[gA.condition] ?? 0
                    let unassignedB = unassignedCountByCond[gB.condition] ?? 0

                    let welch: (tStatistic: Double, degreesOfFreedom: Double, pValue: Double)?
                    let mwu: (uStatistic: Double, pValue: Double)?
                    let warning: String?

                    if effectiveUnit == .biologicalReplicate {
                        if conditionsWithMultipleAssignedReps < 2 || assignedA < 2 || assignedB < 2 {
                            welch = nil
                            mwu = nil
                            warning = "Need ≥2 biological replicates per condition (assign Rep/Exp/Well labels or switch to FOV exploratory mode)."
                        } else {
                            welch = welchTTest(groupA: gA.values, groupB: gB.values)
                            mwu = mannWhitneyUTest(groupA: gA.values, groupB: gB.values)
                            var notes: [String] = []
                            let excludedUnassigned = unassignedA + unassignedB
                            if excludedUnassigned > 0 {
                                notes.append("Excluded \(excludedUnassigned) FOV\(excludedUnassigned == 1 ? "" : "s") without a replicate label from biological-replicate statistics (assign Rep/Exp/Well labels to include them).")
                            }
                            if let wellNote = Self.wellLevelIndependenceWarning(groupA: gA, groupB: gB) {
                                notes.append(wellNote)
                            }
                            warning = notes.isEmpty ? nil : notes.joined(separator: " ")
                        }
                    } else {
                        welch = welchTTest(groupA: gA.values, groupB: gB.values)
                        mwu = mannWhitneyUTest(groupA: gA.values, groupB: gB.values)
                        let hasNestedReplicates = (assignedA > 0 && gA.fovCount > assignedA)
                            || (assignedB > 0 && gB.fovCount > assignedB)
                        if hasNestedReplicates {
                            let totalFOVs = gA.fovCount + gB.fovCount
                            let totalReps = assignedA + assignedB
                            let repWord = totalReps == 1 ? "replicate" : "replicates"
                            warning = "Pseudoreplication risk: testing across \(totalFOVs) FOVs from \(totalReps) \(repWord) instead of biological replicate means."
                        } else if statUnit == nil {
                            warning = "FOV-level (exploratory): no biological replicates assigned."
                        } else if gA.n > 1 || gB.n > 1 {
                            warning = "FOV-level (exploratory): multiple FOVs per sample are not independent biological replicates."
                        } else {
                            warning = nil
                        }
                    }

                    rawPairs.append(RawPairComparison(
                        groupA: gA.condition,
                        groupB: gB.condition,
                        nA: gA.n,
                        nB: gB.n,
                        fovCountA: gA.fovCount,
                        fovCountB: gB.fovCount,
                        foldChange: foldChange,
                        diffMean: diffMean,
                        welchT: welch?.tStatistic,
                        welchDF: welch?.degreesOfFreedom,
                        welchRawP: welch?.pValue,
                        mannWhitneyU: mwu?.uStatistic,
                        mannWhitneyRawP: mwu?.pValue,
                        warning: warning
                    ))
                }
            }

            // Holm-Bonferroni step-down multiple-testing correction across all pairwise comparisons
            // in this channel × metric family (equals raw p when only 1 pair / 2 conditions exist).
            let adjWelchPs = holmBonferroniAdjust(rawPairs.map(\.welchRawP))
            let adjMWUPs = holmBonferroniAdjust(rawPairs.map(\.mannWhitneyRawP))

            tests.reserveCapacity(rawPairs.count)
            for (idx, raw) in rawPairs.enumerated() {
                let adjWelchP = adjWelchPs[idx]
                let adjMWUP = adjMWUPs[idx]
                tests.append(PairwiseConditionStatTest(
                    groupA: raw.groupA,
                    groupB: raw.groupB,
                    nA: raw.nA,
                    nB: raw.nB,
                    foldChange: raw.foldChange,
                    diffMean: raw.diffMean,
                    welchT: raw.welchT,
                    welchDF: raw.welchDF,
                    welchPValue: adjWelchP,
                    welchRawPValue: raw.welchRawP,
                    mannWhitneyU: raw.mannWhitneyU,
                    mannWhitneyPValue: adjMWUP,
                    mannWhitneyRawPValue: raw.mannWhitneyRawP,
                    significanceStars: significanceStars(for: adjWelchP),
                    statisticalUnit: effectiveUnit,
                    fovCountA: raw.fovCountA,
                    fovCountB: raw.fovCountB,
                    pseudoreplicationWarning: raw.warning
                ))
            }
        }

        return (groups, tests)
    }

    /// Detects when biological-replicate statistics rely on well-level identifiers (`Well A01`, `A01`, or multiple
    /// wells sharing a single plate/experiment such as `Plate1 · A01`, `Plate1 · B02`) where wells may be technical
    /// rather than biologically independent replicates. Distinct biological replicates (`Rep1`–`Rep3`) or distinct
    /// experiments (`Exp1 · A01`, `Exp2 · A01`, `Exp3 · A01`) return `nil`.
    private static func wellLevelIndependenceWarning(
        groupA: ConditionGroupSummary,
        groupB: ConditionGroupSummary
    ) -> String? {
        func isWellCodeToken(_ token: String) -> Bool {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let upper = trimmed.uppercased()
            let code: Substring
            if upper.hasPrefix("WELL ") {
                code = upper.dropFirst(5).trimmingCharacters(in: .whitespaces)[...]
            } else if upper.hasPrefix("WELL_") || upper.hasPrefix("WELL-") {
                code = upper.dropFirst(5)
            } else {
                code = upper[...]
            }
            guard code.count >= 2, code.count <= 3,
                  let row = code.first, ("A"..."H").contains(row) else {
                return false
            }
            guard let col = Int(code.dropFirst()), (1...12).contains(col) else {
                return false
            }
            return true
        }

        func groupUsesAmbiguousWellReplicates(_ group: ConditionGroupSummary) -> Bool {
            let labels = group.replicateMeans.map(\.replicate)
            guard labels.count >= 2 else { return false }
            var sawWellLabel = false
            var parentBuckets = Set<String>()
            for label in labels {
                let parts = label.components(separatedBy: "·")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if parts.count == 1, isWellCodeToken(parts[0]) {
                    // Pure well-only replicate tag (e.g. "Well A01", "A01") without an experiment/replicate ID.
                    return true
                }
                if parts.count >= 2, let last = parts.last, isWellCodeToken(last) {
                    sawWellLabel = true
                    let parent = parts.dropLast().joined(separator: " · ").lowercased()
                    parentBuckets.insert(parent)
                } else {
                    parentBuckets.insert(label.lowercased())
                }
            }
            // Multiple wells sharing fewer parent experiments/plates than replicate count (e.g. Plate1 · A01 & Plate1 · B02).
            return sawWellLabel && parentBuckets.count < labels.count
        }

        if groupUsesAmbiguousWellReplicates(groupA) || groupUsesAmbiguousWellReplicates(groupB) {
            return "Well-level replicates detected — verify wells represent independent biological replicates rather than technical replicates on one plate."
        }
        return nil
    }

    /// Holm-Bonferroni step-down adjustment across a family of raw p-values.
    /// Non-finite / `nil` entries remain `nil` and do not inflate family size `m`.
    /// Enforces monotonicity `p_adj(k) = min(1, max(p_adj(k-1), (m - k) * p_(k)))`.
    public static func holmBonferroniAdjust(_ rawPValues: [Double?]) -> [Double?] {
        var valid: [(index: Int, p: Double)] = []
        valid.reserveCapacity(rawPValues.count)
        for (idx, maybeP) in rawPValues.enumerated() {
            if let p = maybeP, p.isFinite {
                valid.append((idx, min(1.0, max(0.0, p))))
            }
        }
        let m = valid.count
        guard m > 0 else { return rawPValues }

        valid.sort { lhs, rhs in
            if lhs.p != rhs.p { return lhs.p < rhs.p }
            return lhs.index < rhs.index
        }

        var adjusted = [Double?](repeating: nil, count: rawPValues.count)
        var runningMax = 0.0
        for (rank, item) in valid.enumerated() {
            let scaled = item.p * Double(m - rank)
            runningMax = min(1.0, max(runningMax, scaled))
            adjusted[item.index] = runningMax
        }
        return adjusted
    }

    public static func significanceStars(for pValue: Double?) -> String {
        guard let p = pValue, p.isFinite else { return "—" }
        if p < 1e-4 { return "****" }
        if p < 1e-3 { return "***" }
        if p < 1e-2 { return "**" }
        if p < 0.05 { return "*" }
        return "ns"
    }

    // MARK: - Welch's Unpooled Two-Sample t-Test (Exact Student-t CDF)

    /// Two-sided Welch's t-test comparing `groupB - groupA` with exact Student-t p-value
    /// evaluated via the regularized incomplete beta function `I_x(df/2, 1/2)`.
    public static func welchTTest(
        groupA: [Double],
        groupB: [Double]
    ) -> (tStatistic: Double, degreesOfFreedom: Double, pValue: Double)? {
        let nA = groupA.count
        let nB = groupB.count
        guard nA >= 2, nB >= 2 else { return nil }

        let meanA = groupA.reduce(0.0, +) / Double(nA)
        let meanB = groupB.reduce(0.0, +) / Double(nB)
        let varA = groupA.reduce(0.0) { acc, v in let d = v - meanA; return acc + d * d } / Double(nA - 1)
        let varB = groupB.reduce(0.0) { acc, v in let d = v - meanB; return acc + d * d } / Double(nB - 1)

        let seA = varA / Double(nA)
        let seB = varB / Double(nB)
        let se2 = seA + seB
        let diff = meanB - meanA

        if se2 <= 0.0 {
            if abs(diff) <= 0.0 {
                return (0.0, Double(nA + nB - 2), 1.0)
            }
            return nil
        }

        let t = diff / sqrt(se2)
        let denom = (seA * seA) / Double(nA - 1) + (seB * seB) / Double(nB - 1)
        let df = denom > 0.0 ? (se2 * se2) / denom : Double(nA + nB - 2)
        let x = df / (df + t * t)
        let p = min(1.0, max(0.0, regularizedIncompleteBeta(x: x, a: 0.5 * df, b: 0.5)))
        return (t, df, p)
    }

    /// Regularized incomplete beta function `I_x(a, b)` computed via `lgamma` and the
    /// modified Lentz continued fraction expansion (14-digit IEEE-754 precision).
    public static func regularizedIncompleteBeta(x: Double, a: Double, b: Double) -> Double {
        guard x.isFinite, a > 0.0, b > 0.0 else { return .nan }
        if x <= 0.0 { return 0.0 }
        if x >= 1.0 { return 1.0 }

        let lnBeta = lgamma(a) + lgamma(b) - lgamma(a + b)
        let logFront = a * log(x) + b * log(1.0 - x) - lnBeta
        let front = logFront < -745.0 ? 0.0 : exp(logFront)

        if x < (a + 1.0) / (a + b + 2.0) {
            return min(1.0, max(0.0, front * betaContinuedFraction(a: a, b: b, x: x) / a))
        } else {
            return min(1.0, max(0.0, 1.0 - front * betaContinuedFraction(a: b, b: a, x: 1.0 - x) / b))
        }
    }

    private static func betaContinuedFraction(a: Double, b: Double, x: Double) -> Double {
        let maxIterations = 300
        let eps = 3.0e-14
        let fpMin = 1.0e-300

        let qab = a + b
        let qap = a + 1.0
        let qam = a - 1.0

        var c = 1.0
        var d = 1.0 - qab * x / qap
        if abs(d) < fpMin { d = fpMin }
        d = 1.0 / d
        var h = d

        for m in 1...maxIterations {
            let dm = Double(m)
            let m2 = 2.0 * dm

            // Even coefficient d_{2m}
            var aa = dm * (b - dm) * x / ((qam + m2) * (a + m2))
            d = 1.0 + aa * d
            if abs(d) < fpMin { d = fpMin }
            c = 1.0 + aa / c
            if abs(c) < fpMin { c = fpMin }
            d = 1.0 / d
            h *= d * c

            // Odd coefficient d_{2m+1}
            aa = -(a + dm) * (qab + dm) * x / ((a + m2) * (qap + m2))
            d = 1.0 + aa * d
            if abs(d) < fpMin { d = fpMin }
            c = 1.0 + aa / c
            if abs(c) < fpMin { c = fpMin }
            d = 1.0 / d
            let delta = d * c
            h *= delta

            if abs(delta - 1.0) <= eps {
                break
            }
        }
        return h
    }

    // MARK: - Mann-Whitney U Test (Exact DP for Small Untied N + Tie-Corrected Normal Approx)

    /// Two-sided Mann-Whitney U test returning `min(U_A, U_B)` and its two-sided p-value:
    /// exact combinatorial distribution via dynamic programming for untied small samples (`nA + nB <= 24`),
    /// and tie-corrected normal approximation with 0.5 continuity correction (`erfc`) otherwise.
    public static func mannWhitneyUTest(
        groupA: [Double],
        groupB: [Double]
    ) -> (uStatistic: Double, pValue: Double)? {
        let n1 = groupA.count
        let n2 = groupB.count
        guard n1 >= 1, n2 >= 1 else { return nil }

        let totalN = n1 + n2
        var combined: [(value: Double, isA: Bool)] = []
        combined.reserveCapacity(totalN)
        for v in groupA { combined.append((v, true)) }
        for v in groupB { combined.append((v, false)) }
        combined.sort { $0.value < $1.value }

        var rankSumA = 0.0
        var tieSum = 0.0
        var i = 0
        while i < totalN {
            var j = i + 1
            while j < totalN && combined[j].value == combined[i].value {
                j += 1
            }
            let runLen = j - i
            let avgRank = Double(i + 1 + j) * 0.5
            for k in i..<j where combined[k].isA {
                rankSumA += avgRank
            }
            if runLen > 1 {
                let t = Double(runLen)
                tieSum += t * t * t - t
            }
            i = j
        }

        let uA = rankSumA - Double(n1 * (n1 + 1)) * 0.5
        let uB = Double(n1 * n2) - uA
        let uMin = max(0.0, min(uA, uB))

        // Exact distribution for tiny untied samples (`n1 + n2 <= 24`, no ties).
        if tieSum == 0.0 && totalN <= 24 {
            let pExact = exactMannWhitneyTwoSidedP(n1: n1, n2: n2, uMin: Int(uMin.rounded()))
            return (uMin, pExact)
        }

        // Tie-corrected normal approximation with 0.5 continuity correction.
        let meanU = Double(n1 * n2) * 0.5
        let dN = Double(totalN)
        let tieCorrection = dN > 1.0 ? tieSum / (dN * (dN - 1.0)) : 0.0
        let varU = (Double(n1 * n2) / 12.0) * ((dN + 1.0) - tieCorrection)

        guard varU > 1e-15 else {
            return (uMin, 1.0)
        }

        let delta = abs(uMin - meanU)
        let z = max(0.0, delta - 0.5) / sqrt(varU)
        let p = min(1.0, max(0.0, erfc(z / sqrt(2.0))))
        return (uMin, p)
    }

    /// Exact Mann-Whitney U two-sided p-value via dynamic programming over rank-inversion counts.
    private static func exactMannWhitneyTwoSidedP(n1: Int, n2: Int, uMin: Int) -> Double {
        let smallN = min(n1, n2)
        let largeN = max(n1, n2)
        let totalN = smallN + largeN
        let maxU = smallN * largeN
        let clampedU = min(max(0, uMin), maxU)

        // dp[k][u] = number of ways to pick k elements for the smaller group with inversion count u,
        // subject to 0 <= k <= smallN and 0 <= (pos - k) <= largeN.
        var dp = Array(repeating: [Double](repeating: 0.0, count: maxU + 1), count: smallN + 1)
        dp[0][0] = 1.0

        for pos in 0..<totalN {
            let kMin = max(0, pos - largeN)
            let kMax = min(smallN - 1, pos)
            if kMax >= kMin {
                for k in stride(from: kMax, through: kMin, by: -1) {
                    let addU = pos - k
                    let maxExistingU = min(maxU - addU, k * addU)
                    for u in 0...maxExistingU {
                        let count = dp[k][u]
                        if count > 0.0 {
                            dp[k + 1][u + addU] += count
                        }
                    }
                }
            }
        }

        var totalWays = 0.0
        var lowerTailWays = 0.0
        for u in 0...maxU {
            let c = dp[smallN][u]
            totalWays += c
            if u <= clampedU {
                lowerTailWays += c
            }
        }
        guard totalWays > 0.0 else { return 1.0 }
        return min(1.0, max(0.0, 2.0 * (lowerTailWays / totalWays)))
    }

    /// Standard R-7 / NumPy linear-interpolated quantile on a pre-sorted array.
    private static func quantileR7(sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0.0 }
        if sorted.count == 1 { return sorted[0] }
        let clampedP = min(1.0, max(0.0, p))
        let pos = clampedP * Double(sorted.count - 1)
        let lo = Int(floor(pos))
        let hi = min(sorted.count - 1, lo + 1)
        let frac = pos - Double(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }

    // MARK: - RFC-4180 CSV / TSV Export

    /// Formats all per-FOV × per-channel QC measurements plus condition pairwise statistical comparisons
    /// into a clean RFC-4180 CSV (or TSV when `delimiter == "\t"`).
    public static func formatCSV(
        result: BatchQCResult,
        delimiter: String = ",",
        statUnit: BatchStatUnit? = nil
    ) -> String {
        var lines: [String] = []
        lines.reserveCapacity(result.records.count * max(1, result.channelLabels.count) + 32)

        func row(_ fields: [String]) -> String {
            fields.map { escapeRFC4180($0, delimiter: delimiter) }.joined(separator: delimiter)
        }

        lines.append(row([
            "Filename",
            "Condition",
            "Replicate",
            "Width_px",
            "Height_px",
            "PixelSize_um",
            "QualityFlag",
            "OverallFocusSharpness",
            "MaxSaturated_pct",
            "ChannelIndex",
            "ChannelLabel",
            "Wavelength_nm",
            "Mean",
            "BGSubtractedMean",
            "Median",
            "P99",
            "StdDev",
            "BackgroundMode",
            "EstimatedSNR",
            "FocusSharpness",
            "Saturated_pct"
        ]))

        let displayLabels = disambiguatedDisplayLabels(for: result.records, relativeTo: result.folderURL)

        for rec in result.records {
            let displayFilename = displayLabels[rec.uniqueKey] ?? rec.filename
            let replicateLabel = rec.replicate ?? ""
            let pxSize = rec.physicalSizeXUm.map { formatNumber($0) } ?? ""
            let overallFocus = formatNumber(rec.overallFocusSharpness)
            let maxSat = formatNumber(rec.maxSaturatedPercent)

            if rec.channels.isEmpty {
                lines.append(row([
                    displayFilename,
                    rec.condition,
                    replicateLabel,
                    "\(rec.widthPx)",
                    "\(rec.heightPx)",
                    pxSize,
                    rec.qualityFlag,
                    overallFocus,
                    maxSat,
                    "", "", "", "", "", "", "", "", "", "", "", ""
                ]))
            } else {
                for ch in rec.channels {
                    lines.append(row([
                        displayFilename,
                        rec.condition,
                        replicateLabel,
                        "\(rec.widthPx)",
                        "\(rec.heightPx)",
                        pxSize,
                        rec.qualityFlag,
                        overallFocus,
                        maxSat,
                        "\(ch.channelIndex)",
                        ch.channelLabel,
                        ch.wavelengthNm.map(String.init) ?? "",
                        formatNumber(ch.mean),
                        formatNumber(ch.correctedMean),
                        formatNumber(ch.median),
                        formatNumber(ch.p99),
                        formatNumber(ch.stdDev),
                        formatNumber(ch.backgroundMode),
                        formatNumber(ch.estimatedSNR),
                        formatNumber(ch.focusSharpness),
                        formatNumber(ch.saturatedPercent)
                    ]))
                }
            }
        }

        // Pairwise condition comparison table when >= 2 distinct conditions exist.
        let distinctConditions = Set(result.records.map {
            let c = $0.condition.trimmingCharacters(in: .whitespacesAndNewlines)
            return c.isEmpty ? "Default" : c
        })
        let descriptors = result.channelDescriptors.isEmpty
            ? canonicalChannelDescriptors(for: result.records)
            : result.channelDescriptors
        if distinctConditions.count >= 2 && !descriptors.isEmpty {
            lines.append("")
            lines.append(row([
                "ChannelIndex",
                "ChannelLabel",
                "Metric",
                "StatUnit",
                "GroupA",
                "GroupB",
                "nA",
                "nB",
                "FOVs_A",
                "FOVs_B",
                "MeanA",
                "SDA",
                "MeanB",
                "SDB",
                "DiffMean",
                "FoldChange",
                "Welch_t",
                "Welch_df",
                "Welch_p_raw",
                "Welch_p_holm_adj",
                "MannWhitney_U",
                "MannWhitney_p_raw",
                "MannWhitney_p_holm_adj",
                "Significance_Holm",
                "PseudoreplicationWarning"
            ]))

            for desc in descriptors {
                let chIdx = desc.index
                let chLabel = desc.label
                for metric in BatchQCMetricKind.allCases {
                    let (groups, tests) = summarizeByCondition(
                        records: result.records,
                        channelKey: desc.id,
                        metric: metric,
                        statUnit: statUnit
                    )
                    let groupByName = Dictionary(
                        groups.map { ($0.condition, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    for test in tests {
                        let gA = groupByName[test.groupA]
                        let gB = groupByName[test.groupB]
                        lines.append(row([
                            "\(chIdx)",
                            chLabel,
                            metric.rawValue,
                            test.statisticalUnit.rawValue,
                            test.groupA,
                            test.groupB,
                            "\(test.nA)",
                            "\(test.nB)",
                            "\(test.fovCountA)",
                            "\(test.fovCountB)",
                            gA.map { formatNumber($0.mean) } ?? "",
                            gA.map { formatNumber($0.sd) } ?? "",
                            gB.map { formatNumber($0.mean) } ?? "",
                            gB.map { formatNumber($0.sd) } ?? "",
                            formatNumber(test.diffMean),
                            test.foldChange.map(formatNumber) ?? "",
                            test.welchT.map(formatNumber) ?? "",
                            test.welchDF.map(formatNumber) ?? "",
                            test.welchRawPValue.map(formatPValue) ?? "",
                            test.welchPValue.map(formatPValue) ?? "",
                            test.mannWhitneyU.map(formatNumber) ?? "",
                            test.mannWhitneyRawPValue.map(formatPValue) ?? "",
                            test.mannWhitneyPValue.map(formatPValue) ?? "",
                            test.welchPValue.flatMap { $0.isFinite ? significanceStars(for: $0) : nil } ?? "",
                            test.pseudoreplicationWarning ?? ""
                        ]))
                    }
                }
            }
        }

        return lines.joined(separator: "\n") + "\n"
    }

    private static func escapeRFC4180(_ value: String, delimiter: String) -> String {
        let needsQuotes = value.contains(delimiter)
            || value.contains("\"")
            || value.contains("\n")
            || value.contains("\r")
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func formatNumber(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        if value == 0.0 { return "0" }
        let absVal = abs(value)
        if absVal >= 1e7 || absVal < 1e-4 {
            return String(format: "%.6e", value)
        }
        return String(format: "%.6g", value)
    }

    private static func formatPValue(_ p: Double) -> String {
        guard p.isFinite else { return "" }
        if p == 0.0 { return "0" }
        if p < 1e-4 {
            return String(format: "%.4e", p)
        }
        return String(format: "%.6f", p)
    }
}
