import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Multi-Layer Segmentation Mask Manager, Direct Mask Object Stats & Optional Auto-Save Sidecar

enum ROIRasterizeMode: Sendable {
    case addNewLayer
    case mergeIntoActive
}

struct MaskCurationSidecar: Codable, Sendable, Equatable {
    static let currentLabelProvenanceVersion = 1

    let excludedCellIDs: [UInt32]
    let flaggedCellIDs: [UInt32]
    let cellClasses: [UInt32: Int]?
    let predictedCellIDs: [UInt32]?
    let predictedCellConfidences: [UInt32: Double]?
    let labelProvenanceVersion: Int?

    var hasUnverifiedLegacyCellClasses: Bool {
        !(cellClasses?.isEmpty ?? true) && labelProvenanceVersion == nil && predictedCellIDs == nil
    }

    private enum CodingKeys: String, CodingKey {
        case excludedCellIDs, flaggedCellIDs, cellClasses
        case predictedCellIDs, predictedCellConfidences, labelProvenanceVersion
    }

    init(
        excludedCellIDs: [UInt32],
        flaggedCellIDs: [UInt32],
        cellClasses: [UInt32: Int]? = nil,
        predictedCellIDs: [UInt32]? = nil,
        predictedCellConfidences: [UInt32: Double]? = nil,
        labelProvenanceVersion: Int? = nil
    ) {
        self.excludedCellIDs = excludedCellIDs
        self.flaggedCellIDs = flaggedCellIDs
        self.cellClasses = cellClasses
        self.predictedCellIDs = predictedCellIDs
        self.predictedCellConfidences = predictedCellConfidences
        self.labelProvenanceVersion = labelProvenanceVersion
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        excludedCellIDs = try c.decodeIfPresent([UInt32].self, forKey: .excludedCellIDs) ?? []
        flaggedCellIDs = try c.decodeIfPresent([UInt32].self, forKey: .flaggedCellIDs) ?? []
        if c.contains(.cellClasses), try !c.decodeNil(forKey: .cellClasses) {
            if let rawMap = try? c.decode([String: Int].self, forKey: .cellClasses) {
                var parsed: [UInt32: Int] = [:]
                parsed.reserveCapacity(rawMap.count)
                for (k, v) in rawMap {
                    if let id = UInt32(k) {
                        parsed[id] = v
                    }
                }
                cellClasses = parsed
            } else {
                cellClasses = try c.decode([UInt32: Int].self, forKey: .cellClasses)
            }
        } else {
            cellClasses = nil
        }
        predictedCellIDs = try c.decodeIfPresent([UInt32].self, forKey: .predictedCellIDs)
        if c.contains(.predictedCellConfidences), try !c.decodeNil(forKey: .predictedCellConfidences) {
            if let rawMap = try? c.decode([String: Double].self, forKey: .predictedCellConfidences) {
                var parsed: [UInt32: Double] = [:]
                parsed.reserveCapacity(rawMap.count)
                for (k, v) in rawMap where v.isFinite {
                    if let id = UInt32(k) {
                        parsed[id] = v
                    }
                }
                predictedCellConfidences = parsed
            } else {
                let direct = try c.decode([UInt32: Double].self, forKey: .predictedCellConfidences)
                predictedCellConfidences = direct.filter { $0.value.isFinite }
            }
        } else {
            predictedCellConfidences = nil
        }
        labelProvenanceVersion = try c.decodeIfPresent(Int.self, forKey: .labelProvenanceVersion)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(excludedCellIDs, forKey: .excludedCellIDs)
        try c.encode(flaggedCellIDs, forKey: .flaggedCellIDs)
        if let cellClasses, !cellClasses.isEmpty {
            let stringKeyed = Dictionary(uniqueKeysWithValues: cellClasses.map { (String($0.key), $0.value) })
            try c.encode(stringKeyed, forKey: .cellClasses)
        }
        if let predictedCellIDs, !predictedCellIDs.isEmpty {
            try c.encode(predictedCellIDs, forKey: .predictedCellIDs)
        }
        if let predictedCellConfidences, !predictedCellConfidences.isEmpty {
            var stringKeyed: [String: Double] = [:]
            stringKeyed.reserveCapacity(predictedCellConfidences.count)
            for (k, v) in predictedCellConfidences where v.isFinite {
                stringKeyed[String(k)] = v
            }
            if !stringKeyed.isEmpty {
                try c.encode(stringKeyed, forKey: .predictedCellConfidences)
            }
        }
        try c.encodeIfPresent(labelProvenanceVersion, forKey: .labelProvenanceVersion)
    }
}

struct SidecarSaveOutcome: Sendable {
    let savedParts: [String]
    let updatedMaskURLs: [(id: UUID, url: URL, editGeneration: Int)]
    let trashedPaths: [String]
    let roiWriteSucceeded: Bool
    let errors: [String]
    let omittedROICount: Int
    let wasCancelled: Bool

    init(
        savedParts: [String],
        updatedMaskURLs: [(id: UUID, url: URL, editGeneration: Int)],
        trashedPaths: [String],
        roiWriteSucceeded: Bool,
        errors: [String],
        omittedROICount: Int = 0,
        wasCancelled: Bool = false
    ) {
        self.savedParts = savedParts
        self.updatedMaskURLs = updatedMaskURLs
        self.trashedPaths = trashedPaths
        self.roiWriteSucceeded = roiWriteSucceeded
        self.errors = errors
        self.omittedROICount = omittedROICount
        self.wasCancelled = wasCancelled
    }
}

/// Thread-safe generation gate for background auto-save sidecar writes.
/// Invalidating a `snapToken` on Discard guarantees any already-queued or in-flight background write
/// checks the gate before touching disk and aborts cleanly instead of writing stale files after Discard.
final class AutoSaveGenerationGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generationBySnapToken: [Int: UInt64] = [:]

    func currentGeneration(for snapToken: Int) -> UInt64 {
        lock.withLock { generationBySnapToken[snapToken] ?? 0 }
    }

    @discardableResult
    func invalidate(snapToken: Int) -> UInt64 {
        lock.withLock {
            let next = (generationBySnapToken[snapToken] ?? 0) &+ 1
            generationBySnapToken[snapToken] = next
            return next
        }
    }

    func isValid(snapToken: Int, generation: UInt64) -> Bool {
        lock.withLock { (generationBySnapToken[snapToken] ?? 0) == generation }
    }
}

/// Retained immutable payload of an auto-save sidecar write (ROIs, dirty masks, and source bundle info)
/// that failed during or after an image switch, enabling Retry or Save As… without losing edits.
struct PendingSidecarWriteSnapshot: Sendable {
    let id: UUID
    let snapToken: Int
    let snapshot: AppModel.SidecarSaveSnapshot
    let errors: [String]
    let failedAt: Date

    var bundleTitle: String { snapshot.bundleTitle }
    var sourceDirectory: URL { snapshot.sourceDirectory }
    var sourceURLs: [URL] { snapshot.sourceURLs }
    var dirtyMaskEntries: [AppModel.SidecarMaskEntrySnapshot] {
        snapshot.maskEntries.filter(\.isDirty)
    }
}

/// Thread-safe handle for an in-flight background sidecar write so synchronous or async quit/close
/// flushes can wait for completion with a bounded timeout and apply the outcome exactly once.
final class SidecarInFlightWrite: @unchecked Sendable {
    let snapToken: Int
    let saveGeneration: UInt64
    let bundleTitle: String
    let silent: Bool
    let roiURL: URL
    let coveredMaskGenerations: [UUID: Int]
    let snapshot: AppModel.SidecarSaveSnapshot
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _outcome: SidecarSaveOutcome?
    private var waiters: [CheckedContinuation<SidecarSaveOutcome?, Never>] = []

    init(
        snapToken: Int,
        saveGeneration: UInt64,
        bundleTitle: String,
        silent: Bool,
        roiURL: URL,
        coveredMaskGenerations: [UUID: Int],
        snapshot: AppModel.SidecarSaveSnapshot
    ) {
        self.snapToken = snapToken
        self.saveGeneration = saveGeneration
        self.bundleTitle = bundleTitle
        self.silent = silent
        self.roiURL = roiURL
        self.coveredMaskGenerations = coveredMaskGenerations
        self.snapshot = snapshot
    }

    func complete(with outcome: SidecarSaveOutcome) {
        let toResume: [CheckedContinuation<SidecarSaveOutcome?, Never>]
        lock.lock()
        _outcome = outcome
        toResume = waiters
        waiters.removeAll()
        lock.unlock()
        semaphore.signal()
        for continuation in toResume {
            continuation.resume(returning: outcome)
        }
    }

    func waitSynchronously(timeoutSeconds: Double) -> SidecarSaveOutcome? {
        if let existing = currentOutcome() {
            return existing
        }
        _ = semaphore.wait(timeout: .now() + max(0.05, timeoutSeconds))
        return currentOutcome()
    }

    func waitAsync(timeoutSeconds: Double) async -> SidecarSaveOutcome? {
        if let existing = currentOutcome() {
            return existing
        }
        let timeoutNanos = UInt64(max(0.05, timeoutSeconds) * 1_000_000_000)
        return await withCheckedContinuation { continuation in
            if let immediate = registerWaiterOrReadOutcome(continuation) {
                continuation.resume(returning: immediate)
                return
            }
            let clampedNanos = Int(min(timeoutNanos, UInt64(Int.max)))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .nanoseconds(clampedNanos)) { [weak self] in
                self?.expireWaiters()
            }
        }
    }

    private func currentOutcome() -> SidecarSaveOutcome? {
        lock.lock()
        let res = _outcome
        lock.unlock()
        return res
    }

    private func registerWaiterOrReadOutcome(
        _ continuation: CheckedContinuation<SidecarSaveOutcome?, Never>
    ) -> SidecarSaveOutcome? {
        lock.lock()
        if let existing = _outcome {
            lock.unlock()
            return existing
        }
        waiters.append(continuation)
        lock.unlock()
        return nil
    }

    private func expireWaiters() {
        let toResume: [CheckedContinuation<SidecarSaveOutcome?, Never>]
        let outcome: SidecarSaveOutcome?
        lock.lock()
        outcome = _outcome
        toResume = waiters
        waiters.removeAll()
        lock.unlock()
        for continuation in toResume {
            continuation.resume(returning: outcome)
        }
    }
}

@MainActor
private enum TrashedMaskFileLedger {
    private static var trashedByOriginalPath: [String: URL] = [:]
    private static var insertionOrder: [String] = []
    private static let maxEntries = 256

    static func record(originalURL: URL, trashedURL: URL) {
        let key = originalURL.standardizedFileURL.path
        trashedByOriginalPath[key] = trashedURL
        insertionOrder.removeAll { $0 == key }
        insertionOrder.append(key)
        if insertionOrder.count > maxEntries {
            let overflow = insertionOrder.count - maxEntries
            for evicted in insertionOrder.prefix(overflow) {
                trashedByOriginalPath.removeValue(forKey: evicted)
            }
            insertionOrder.removeFirst(overflow)
        }
    }

    static func restoreIfRecorded(to originalURL: URL) -> Bool {
        let key = originalURL.standardizedFileURL.path
        guard let trashedURL = trashedByOriginalPath[key] else { return false }
        let fm = FileManager.default
        guard fm.fileExists(atPath: trashedURL.path) else {
            trashedByOriginalPath.removeValue(forKey: key)
            insertionOrder.removeAll { $0 == key }
            return false
        }
        do {
            try fm.createDirectory(at: originalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: trashedURL, to: originalURL)
            trashedByOriginalPath.removeValue(forKey: key)
            insertionOrder.removeAll { $0 == key }
            return true
        } catch {
            return false
        }
    }
}

@MainActor
private enum DismissedMasksSidecarWriter {
    private static var lastTaskByURL: [String: Task<Void, Never>] = [:]
    private static var latestGenerationByURL: [String: UInt64] = [:]

    static func enqueueWrite(paths: [String], to sidecarURL: URL) {
        let key = sidecarURL.standardizedFileURL.path
        let nextGen = (latestGenerationByURL[key] ?? 0) &+ 1
        latestGenerationByURL[key] = nextGen
        let previousTask = lastTaskByURL[key]
        let newTask = Task(priority: .utility) {
            if let previousTask {
                await previousTask.value
            }
            guard latestGenerationByURL[key] == nextGen else { return }
            await Task.detached(priority: .utility) {
                let fm = FileManager.default
                if paths.isEmpty {
                    if fm.fileExists(atPath: sidecarURL.path) {
                        try? fm.removeItem(at: sidecarURL)
                    }
                    return
                }
                try? fm.createDirectory(at: sidecarURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let data = try? JSONEncoder().encode(paths) {
                    try? data.write(to: sidecarURL, options: .atomic)
                }
            }.value
            if latestGenerationByURL[key] == nextGen {
                lastTaskByURL.removeValue(forKey: key)
            }
        }
        lastTaskByURL[key] = newTask
    }
}

extension AppModel {

    nonisolated static func normalizedMaskPathVariants(for url: URL) -> [String] {
        let std = url.standardizedFileURL.path
        let resolved = url.resolvingSymlinksInPath().path
        return std == resolved ? [std] : [std, resolved]
    }

    nonisolated static func expandedMaskPathSet(_ paths: Set<String>) -> Set<String> {
        var out = Set<String>()
        out.reserveCapacity(paths.count * 2)
        for raw in paths {
            out.insert(raw)
            let u = URL(fileURLWithPath: raw)
            out.insert(u.standardizedFileURL.path)
            out.insert(u.resolvingSymlinksInPath().path)
        }
        return out
    }

    nonisolated static func maskCurationSidecarURL(forMaskURL maskURL: URL) -> URL {
        let stem = maskURL.deletingPathExtension().lastPathComponent
        return maskURL.deletingLastPathComponent().appendingPathComponent("\(stem).curation.json")
    }

    nonisolated static func loadMaskCurationSidecar(forMaskURL maskURL: URL) -> (
        excluded: Set<UInt32>,
        flagged: Set<UInt32>,
        cellClasses: [UInt32: Int],
        predictedCellIDs: Set<UInt32>,
        predictedCellConfidences: [UInt32: Double],
        hasUnverifiedLegacyCellClasses: Bool
    ) {
        let url = maskCurationSidecarURL(forMaskURL: maskURL)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(MaskCurationSidecar.self, from: data) else {
            return ([], [], [:], [], [:], false)
        }
        return (
            Set(decoded.excludedCellIDs),
            Set(decoded.flaggedCellIDs),
            decoded.cellClasses ?? [:],
            Set(decoded.predictedCellIDs ?? []),
            decoded.predictedCellConfidences ?? [:],
            decoded.hasUnverifiedLegacyCellClasses
        )
    }

    nonisolated static func writeMaskCurationSidecar(
        excludedCellIDs: Set<UInt32>,
        flaggedCellIDs: Set<UInt32>,
        cellClasses: [UInt32: Int] = [:],
        predictedCellIDs: Set<UInt32> = [],
        predictedCellConfidences: [UInt32: Double] = [:],
        hasUnverifiedLegacyCellClasses: Bool = false,
        forMaskURL maskURL: URL
    ) {
        try? writeMaskCurationSidecarThrowing(
            excludedCellIDs: excludedCellIDs,
            flaggedCellIDs: flaggedCellIDs,
            cellClasses: cellClasses,
            predictedCellIDs: predictedCellIDs,
            predictedCellConfidences: predictedCellConfidences,
            hasUnverifiedLegacyCellClasses: hasUnverifiedLegacyCellClasses,
            forMaskURL: maskURL
        )
    }

    nonisolated static func writeMaskCurationSidecarThrowing(
        excludedCellIDs: Set<UInt32>,
        flaggedCellIDs: Set<UInt32>,
        cellClasses: [UInt32: Int] = [:],
        predictedCellIDs: Set<UInt32> = [],
        predictedCellConfidences: [UInt32: Double] = [:],
        hasUnverifiedLegacyCellClasses: Bool = false,
        forMaskURL maskURL: URL
    ) throws {
        let fm = FileManager.default
        let url = maskCurationSidecarURL(forMaskURL: maskURL)
        if excludedCellIDs.isEmpty && flaggedCellIDs.isEmpty && cellClasses.isEmpty
            && predictedCellIDs.isEmpty && predictedCellConfidences.isEmpty {
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
            return
        }
        let payload = MaskCurationSidecar(
            excludedCellIDs: excludedCellIDs.sorted(),
            flaggedCellIDs: flaggedCellIDs.sorted(),
            cellClasses: cellClasses.isEmpty ? nil : cellClasses,
            predictedCellIDs: predictedCellIDs.isEmpty ? nil : predictedCellIDs.sorted(),
            predictedCellConfidences: predictedCellConfidences.isEmpty ? nil : predictedCellConfidences,
            labelProvenanceVersion: (cellClasses.isEmpty || hasUnverifiedLegacyCellClasses)
                ? nil
                : MaskCurationSidecar.currentLabelProvenanceVersion
        )
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(payload)
        try data.write(to: url, options: .atomic)
    }

    func recordTrashedMaskFile(originalURL: URL, trashedURL: URL) {
        TrashedMaskFileLedger.record(originalURL: originalURL, trashedURL: trashedURL)
    }

    @discardableResult
    func restoreTrashedMaskFileIfRecorded(to originalURL: URL) -> Bool {
        let restored = TrashedMaskFileLedger.restoreIfRecorded(to: originalURL)
        if restored {
            let curationURL = Self.maskCurationSidecarURL(forMaskURL: originalURL)
            if !FileManager.default.fileExists(atPath: curationURL.path) {
                _ = TrashedMaskFileLedger.restoreIfRecorded(to: curationURL)
            }
        }
        return restored
    }

    /// Moves a mask file (and its sibling `.curation.json` if present) to macOS Trash and records
    /// both in `TrashedMaskFileLedger` so `⌘Z` can restore them. Returns `false` if the mask file
    /// does not exist on disk.
    @discardableResult
    func trashMaskFileWithCurationAndRecord(_ fileURL: URL) throws -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return false }
        var trashedDest: NSURL? = nil
        try fm.trashItem(at: fileURL, resultingItemURL: &trashedDest)
        if let destURL = trashedDest as URL? {
            recordTrashedMaskFile(originalURL: fileURL, trashedURL: destURL)
        }
        let curationURL = Self.maskCurationSidecarURL(forMaskURL: fileURL)
        if fm.fileExists(atPath: curationURL.path) {
            var trashedCuration: NSURL? = nil
            try? fm.trashItem(at: curationURL, resultingItemURL: &trashedCuration)
            if let destCuration = trashedCuration as URL? {
                recordTrashedMaskFile(originalURL: curationURL, trashedURL: destCuration)
            }
        }
        return true
    }

    @discardableResult
    func unDismissMaskURL(_ url: URL) -> Bool {
        var changed = false
        for variant in Self.normalizedMaskPathVariants(for: url) {
            if removedMaskLayerPaths.remove(variant) != nil {
                changed = true
            }
        }
        return changed
    }

    // MARK: Mask Manager Window

    var showMaskManager: Bool {
        get { openWorkbenchWindows.contains(.maskManager) }
        set { if newValue { presentSheet(.maskManager) } else { closeSubwindow(.maskManager) } }
    }

    func openMaskManager() {
        presentSheet(.maskManager)
    }

    func toggleMaskManager() {
        if showMaskManager { closeSubwindow(.maskManager) } else { openMaskManager() }
    }

    var activeMaskLayer: SegmentationMaskLayer? {
        if let id = activeMaskLayerID, let hit = maskLayers.first(where: { $0.id == id }) {
            return hit
        }
        return maskLayers.first
    }

    /// Resolves the raw 32-bit `MaskPlane` backing `layer` (ignoring `excludedCellIDs`), or nil if none.
    func rawMask32Plane(for layer: SegmentationMaskLayer) -> MaskPlane? {
        if let mapped = maskPlanes32ByID[layer.id],
           mapped.width == layer.plane.width, mapped.height == layer.plane.height {
            return mapped
        }
        guard !dirtyMaskLayerIDs.contains(layer.id),
              let url = layer.url?.standardizedFileURL else {
            return nil
        }
        if let mA = spatialMaskA, mA.width == layer.plane.width, mA.height == layer.plane.height,
           url == mA.url.standardizedFileURL {
            return mA
        }
        if let mB = spatialMaskB, mB.width == layer.plane.width, mB.height == layer.plane.height,
           url == mB.url.standardizedFileURL {
            return mB
        }
        return nil
    }

    /// Returns a 32-bit `MaskPlane` with `excludedCellIDs` zeroed out (O(1) when empty).
    nonisolated static func effectiveMask32Plane(from raw: MaskPlane, excludedCellIDs: Set<UInt32>) -> MaskPlane {
        raw.applyingExclusions(excludedCellIDs)
    }

    /// Resolves the effective 32-bit `MaskPlane` for `layer` (applying `excludedCellIDs` with memoized caching).
    func effectiveMask32Plane(for layer: SegmentationMaskLayer) -> MaskPlane? {
        guard let raw = rawMask32Plane(for: layer) else { return nil }
        guard !layer.excludedCellIDs.isEmpty else { return raw }
        if let cached = effectiveMask32Cache[layer.id],
           cached.excluded == layer.excludedCellIDs,
           cached.rawCount == raw.uniqueCellCount,
           cached.rawMax == raw.maxLabelID,
           cached.plane.width == raw.width, cached.plane.height == raw.height {
            return cached.plane
        }
        let filtered = Self.effectiveMask32Plane(from: raw, excludedCellIDs: layer.excludedCellIDs)
        effectiveMask32Cache[layer.id] = (layer.excludedCellIDs, raw.uniqueCellCount, raw.maxLabelID, filtered)
        return filtered
    }

    /// Returns a cached 16-bit `TIFFPlane` projection of `layer`'s effective mask, avoiding repeated
    /// 32→16-bit conversions on every Z/T slice step while invalidating automatically on any edit or curation change.
    func cachedEffectiveMask16Plane(for layer: SegmentationMaskLayer) -> TIFFPlane {
        let editGen = maskLayerEditGenerations[layer.id] ?? 0
        if let eff32 = effectiveMask32Plane(for: layer) {
            let key = CachedMask16Key(
                layerID: layer.id,
                editGeneration: editGen,
                excluded: layer.excludedCellIDs,
                width: eff32.width,
                height: eff32.height,
                maxLabelID: eff32.maxLabelID,
                uniqueCellCount: eff32.uniqueCellCount,
                is32BitSource: true
            )
            if let hit = effectiveMask16Cache[layer.id], hit.key == key {
                return hit.plane
            }
            let converted = eff32.toUInt16TIFFPlane()
            effectiveMask16Cache[layer.id] = (key, converted)
            return converted
        }
        guard !layer.excludedCellIDs.isEmpty else { return layer.plane }
        let key = CachedMask16Key(
            layerID: layer.id,
            editGeneration: editGen,
            excluded: layer.excludedCellIDs,
            width: layer.plane.width,
            height: layer.plane.height,
            maxLabelID: 0,
            uniqueCellCount: layer.activeObjectCount,
            is32BitSource: false
        )
        if let hit = effectiveMask16Cache[layer.id], hit.key == key {
            return hit.plane
        }
        let eff = layer.effectivePlane()
        effectiveMask16Cache[layer.id] = (key, eff)
        return eff
    }

    /// Resolves the 32-bit `MaskPlane` ONLY when the active mask layer (or primary bundle mask) truly owns
    /// a 32-bit plane (never letting `spatialMaskA` shadow a switched/created Cellpose, Threshold, Clean, Merged, or Imported layer!).
    func activeMask32Plane(for b: ChannelBundle) -> MaskPlane? {
        if maskLayers.isEmpty {
            if let mA = spatialMaskA, mA.width == b.width, mA.height == b.height { return mA }
            if let b32 = b.maskPlane32, b32.width == b.width, b32.height == b.height { return b32 }
            return nil
        }
        guard let active = activeMaskLayer else { return nil }
        if let eff = effectiveMask32Plane(for: active),
           eff.width == b.width, eff.height == b.height {
            return eff
        }
        if active.id == bundleMaskSourceLayerID,
           let b32 = b.maskPlane32, b32.width == b.width, b32.height == b.height {
            return active.excludedCellIDs.isEmpty ? b32 : Self.effectiveMask32Plane(from: b32, excludedCellIDs: active.excludedCellIDs)
        }
        return nil
    }

    /// Visible mask layers matching the active image dimensions for live WYSIWYG compositing.
    var visibleMaskLayersForLiveComposite: [SegmentationMaskLayer] {
        guard showMasks, let b = bundle, !b.isLabelMask, !showDualMaskOverlay else { return [] }
        return maskLayers.filter { $0.isVisible && $0.plane.width == b.width && $0.plane.height == b.height }
    }

    /// True whenever multiple mask layers are visible simultaneously, a non-active layer is visible,
    /// any visible layer has per-cell class tags, or uses an explicit custom tint color (matches Export Studio WYSIWYG!).
    var usesMultiLayerMaskComposite: Bool {
        let vis = visibleMaskLayersForLiveComposite
        guard !vis.isEmpty else { return false }
        if vis.count > 1 { return true }
        if vis.contains(where: { !$0.cellClasses.isEmpty }) { return true }
        if vis[0].id != activeMaskLayerID { return true }
        return customColoredMaskLayerIDs.contains(vis[0].id)
    }

    // MARK: Auto-Discovery of All Mask Layers for Stacks, DIPS & Combined Datasets

    /// Synchronizes the primary mask plane already attached to `bundle` into `maskLayers` (idempotent).
    func syncMaskLayersFromBundle() {
        guard let b = bundle else {
            maskLayers = []
            activeMaskLayerID = nil
            bundleMaskSourceLayerID = nil
            dirtyMaskLayerIDs = []
            maskLayerEditGenerations = [:]
            loadedOrWrittenFGMaskPaths = []
            return
        }
        for layer in maskLayers {
            recordKnownFGMaskURL(layer.url)
        }
        if let srcID = bundleMaskSourceLayerID,
           maskLayers.contains(where: { $0.id == srcID }) {
            return
        }

        let primaryPlane = b.isLabelMask ? b.channels.first?.plane : b.maskPlane
        if maskLayers.isEmpty {
            if let plane = primaryPlane {
                let url = b.maskURL ?? plane.url
                let rawName = url.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "_mask", with: "")
                    .replacingOccurrences(of: "_cp_masks", with: "")
                let friendly = b.dipsOverview != nil ? "Nuclei / Cells (DIPS)" : (rawName.isEmpty ? "Primary Mask" : rawName)
                let curation = b.isLabelMask
                    ? (excluded: Set<UInt32>(), flagged: Set<UInt32>(), cellClasses: [UInt32: Int](), predictedCellIDs: Set<UInt32>(), predictedCellConfidences: [UInt32: Double](), hasUnverifiedLegacyCellClasses: false)
                    : Self.loadMaskCurationSidecar(forMaskURL: url)
                let layer = SegmentationMaskLayer(
                    name: friendly,
                    source: b.dipsOverview != nil ? .dips : .imported,
                    url: url,
                    plane: plane,
                    objectCount: b.maskCellCount > 0 ? b.maskCellCount : DIPSInspector.countUniqueLabels(in: plane.pixels),
                    isVisible: true,
                    colorARGB: SegmentationMaskLayer.defaultPaletteARGB[0],
                    roiScopeLabel: "Full Image",
                    excludedCellIDs: curation.excluded,
                    flaggedCellIDs: curation.flagged,
                    cellClasses: curation.cellClasses,
                    predictedCellIDs: curation.predictedCellIDs,
                    predictedCellConfidences: curation.predictedCellConfidences,
                    hasUnverifiedLegacyCellClasses: curation.hasUnverifiedLegacyCellClasses
                )
                maskLayers.insert(layer, at: 0)
                recordKnownFGMaskURL(url)
                activeMaskLayerID = layer.id
                bundleMaskSourceLayerID = layer.id
                if let b32 = b.maskPlane32, b32.width == plane.width, b32.height == plane.height {
                    maskPlanes32ByID[layer.id] = b32
                }
                if !curation.excluded.isEmpty, !b.isLabelMask {
                    let eff32 = effectiveMask32Plane(for: layer)
                    let eff = eff32?.toUInt16TIFFPlane() ?? layer.effectivePlane()
                    attachMaskPlane(eff, url: layer.url, cellCount: layer.activeObjectCount, sourceLayerID: layer.id, forceShowMasks: showMasks, mask32: eff32)
                }
            } else if let mA = spatialMaskA {
                let plane16 = mA.toUInt16TIFFPlane()
                let scopeLabel = mA.maxLabelID > UInt32(UInt16.max) ? "32-bit Spatial" : "Full Image"
                let curation = Self.loadMaskCurationSidecar(forMaskURL: mA.url)
                let layer = SegmentationMaskLayer(
                    name: "Spatial Mask A",
                    source: .spatial,
                    url: mA.url,
                    plane: plane16,
                    objectCount: mA.uniqueCellCount,
                    isVisible: showMasks,
                    colorARGB: SegmentationMaskLayer.defaultPaletteARGB[0],
                    roiScopeLabel: scopeLabel,
                    excludedCellIDs: curation.excluded,
                    flaggedCellIDs: curation.flagged,
                    cellClasses: curation.cellClasses,
                    predictedCellIDs: curation.predictedCellIDs,
                    predictedCellConfidences: curation.predictedCellConfidences,
                    hasUnverifiedLegacyCellClasses: curation.hasUnverifiedLegacyCellClasses
                )
                maskLayers.insert(layer, at: 0)
                recordKnownFGMaskURL(mA.url)
                activeMaskLayerID = layer.id
                bundleMaskSourceLayerID = layer.id
                maskPlanes32ByID[layer.id] = mA
                if !curation.excluded.isEmpty {
                    let eff = effectiveMask32Plane(for: layer)?.toUInt16TIFFPlane() ?? layer.effectivePlane()
                    attachMaskPlane(eff, url: layer.url, cellCount: layer.activeObjectCount, sourceLayerID: layer.id, forceShowMasks: showMasks)
                }
            }
            return
        }

        // Non-empty `maskLayers`: bind `bundleMaskSourceLayerID` without blindly overwriting dirty/curated layers
        // or inserting phantom duplicate layers.
        if let plane = primaryPlane {
            let url = b.maskURL ?? plane.url
            let stdPath = url.standardizedFileURL.path
            if let existingIdx = maskLayers.firstIndex(where: { $0.url?.standardizedFileURL.path == stdPath }) {
                let existingID = maskLayers[existingIdx].id
                recordKnownFGMaskURL(url)
                if !dirtyMaskLayerIDs.contains(existingID) && maskLayers[existingIdx].excludedCellIDs.isEmpty {
                    maskLayers[existingIdx].plane = plane
                    maskLayers[existingIdx].objectCount = b.maskCellCount > 0
                        ? b.maskCellCount
                        : DIPSInspector.countUniqueLabels(in: plane.pixels)
                }
                bundleMaskSourceLayerID = existingID
                if activeMaskLayerID == nil { activeMaskLayerID = existingID }
            } else if let active = activeMaskLayer,
                      active.plane.width == plane.width, active.plane.height == plane.height {
                bundleMaskSourceLayerID = active.id
                if activeMaskLayerID == nil { activeMaskLayerID = active.id }
            }
        }
    }

    /// Strips trailing wavelength/channel suffixes (e.g. `_405nm`, `_ch0`, `_C1`, `_dapi`) for cross-folder `_detect/` stem matching.
    private nonisolated static func cleanMaskStem(_ stem: String) -> String {
        var s = stem.lowercased()
        let patterns = [
            #"[_\-.](?:ch|c)?\d{3,4}nm$"#,
            #"[_\-.](?:ch|c)\d+$"#,
            #"[_\-.](?:dapi|hoechst|fitc|gfp|cy3|cy5|tritc|txred|af\d{3})$"#,
        ]
        for pat in patterns {
            if let r = s.range(of: pat, options: .regularExpression) {
                let trimmed = String(s[..<r.lowerBound])
                if !trimmed.isEmpty { s = trimmed }
            }
        }
        return s
    }

    /// Formats friendly layer names for `chromasuite detect` `_labels_*.tif` masks (e.g. `"Compartments (405nm)"`, `"Dense Regions"`).
    private nonisolated static func friendlyDetectMaskLabel(baseName: String, fallbackIndex: Int) -> String {
        let lower = baseName.lowercased()
        let suffixRaw: String = {
            if let r = lower.range(of: "_labels_") {
                return String(baseName[r.upperBound...])
            }
            if let r = lower.range(of: "_labels") {
                return String(baseName[r.upperBound...])
            }
            return baseName
        }()
        let cleaned = suffixRaw.trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
        let cleanLower = cleaned.lowercased()

        let nmToken: String? = {
            if let r = cleanLower.range(of: #"\b\d{3,4}nm\b"#, options: .regularExpression) {
                return String(cleanLower[r])
            }
            if let r = cleanLower.range(of: #"(?:^|[_\-])(\d{3,4})nm(?:$|[_\-])"#, options: .regularExpression) {
                let matched = String(cleanLower[r]).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
                return matched
            }
            return nil
        }()

        if cleanLower.contains("dense") {
            return nmToken.map { "Dense Regions (\($0))" } ?? "Dense Regions"
        }
        if cleanLower.contains("compartment") || cleanLower.contains("nuclei") || cleanLower.contains("cell") || cleanLower.hasPrefix("l1") {
            return nmToken.map { "Compartments (\($0))" } ?? "Compartments"
        }
        if cleanLower.contains("puncta") || cleanLower.hasPrefix("l2") {
            return nmToken.map { "Puncta Regions (\($0))" } ?? "Puncta Regions"
        }
        if let nm = nmToken, cleanLower == nm || cleanLower == "ch_\(nm)" || cleanLower == "ch\(nm)" {
            return "Compartments (\(nm))"
        }
        if cleaned.isEmpty {
            return "Detect Mask \(fallbackIndex + 1)"
        }
        let words = cleaned
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { tok -> String in
                let s = String(tok)
                if s.lowercased().hasSuffix("nm") && s.dropLast(2).allSatisfy(\.isNumber) {
                    return s.lowercased()
                }
                return s.prefix(1).uppercased() + s.dropFirst().lowercased()
            }
        return words.joined(separator: " ")
    }

    /// True when `url` lives inside Fieldglass's own auto-generated `_fieldglass_masks/` directory.
    nonisolated static func isFieldglassGeneratedMaskURL(_ url: URL) -> Bool {
        url.deletingLastPathComponent().lastPathComponent.lowercased() == "_fieldglass_masks"
    }

    /// Records a `_fieldglass_masks/` file path discovered, loaded, or written during the current session
    /// so auto-save orphan sweeping never touches unseen, unloaded, oversized, or truncated files.
    func recordKnownFGMaskURL(_ url: URL?) {
        guard let url, Self.isFieldglassGeneratedMaskURL(url) else { return }
        loadedOrWrittenFGMaskPaths.insert(url.standardizedFileURL.path)
    }

    /// True when the mask layer comes from an important upstream/external source (DIPS `_masks/`,
    /// Spatial bundle, standalone label mask, or user-imported file outside `_fieldglass_masks/`)
    /// that should never be silently moved to Trash without explicit user confirmation.
    func isProtectedMaskLayer(_ layer: SegmentationMaskLayer) -> Bool {
        if bundle?.isLabelMask == true { return true }
        if layer.source == .dips || layer.source == .spatial { return true }
        if let url = layer.url, !Self.isFieldglassGeneratedMaskURL(url) { return true }
        return false
    }

    /// Tiny JSON sidecar inside `<sourceDir>/_fieldglass_masks/` remembering dismissed mask file paths
    /// across image reopens so removed upstream masks do not silently resurrect next time the TIFF opens.
    nonisolated static func dismissedMasksSidecarURL(for b: ChannelBundle) -> URL {
        let first = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent(b.title)
        let stem = DIPSInspector.tiffStem(of: first)
        let safeStem = stem.isEmpty ? "fieldglass" : stem
        return b.sourceDirectory
            .appendingPathComponent("_fieldglass_masks", isDirectory: true)
            .appendingPathComponent("\(safeStem)_dismissed_masks.json")
    }

    nonisolated static func loadDismissedMaskPaths(from url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let arr = try? JSONDecoder().decode([String].self, from: data) else {
            return []
        }
        return Set(arr)
    }

    func persistDismissedMaskPaths() {
        guard let b = bundle, !isUnsavedCropWorkspace, !b.isLabelMask else { return }
        let sidecarURL = Self.dismissedMasksSidecarURL(for: b)
        let paths = Array(removedMaskLayerPaths).sorted()
        DismissedMasksSidecarWriter.enqueueWrite(paths: paths, to: sidecarURL)
    }

    /// True when the user has removed one or more disk-backed mask layers that can be restored from disk.
    var hasRemovedDiscoveredMaskLayers: Bool {
        guard !removedMaskLayerPaths.isEmpty else { return false }
        let loadedPaths = Self.expandedMaskPathSet(Set(maskLayers.compactMap { $0.url?.standardizedFileURL.path }))
        let fm = FileManager.default
        return removedMaskLayerPaths.contains { raw in
            let url = URL(fileURLWithPath: raw)
            let isLoaded = Self.normalizedMaskPathVariants(for: url).contains { loadedPaths.contains($0) }
            return !isLoaded && fm.fileExists(atPath: raw)
        }
    }

    /// Restores user-removed disk-backed mask layers cleanly (undoable).
    func restoreDiscoveredMaskLayers() {
        guard !removedMaskLayerPaths.isEmpty else { return }
        recordUndo("Restore Discovered Masks")
        let restoredPaths = removedMaskLayerPaths
        removedMaskLayerPaths.removeAll()
        restoredProjectMaskExternalPaths.subtract(restoredPaths)
        persistDismissedMaskPaths()
        bumpMaskLayerVersion()
        bumpDisplayRevision()
        requestRedraw()
        flashStatus("Restoring discovered mask layers…")
        discoverAdditionalMaskLayers(extraCandidatePaths: restoredPaths, isExplicitRestore: true)
    }

    /// Scans the active image's directory, `_masks/`, and sibling `_detect/` for additional same-dimension
    /// `*_mask.tif`, `*_masks.tif`, `*_cp_masks.tif`, and `chromasuite detect` `<stem>_labels_*.tif` masks off `@MainActor`.
    func discoverAdditionalMaskLayers() {
        discoverAdditionalMaskLayers(extraCandidatePaths: [], isExplicitRestore: false)
    }

    private func discoverAdditionalMaskLayers(extraCandidatePaths: Set<String>, isExplicitRestore: Bool) {
        guard let b = bundle, !b.isLabelMask else { return }
        let token = loadToken
        let width = b.width
        let height = b.height
        let dir = b.sourceDirectory
        let firstURL = b.sourceURLs.first ?? b.channels.first?.plane.url ?? dir
        let stem = DIPSInspector.tiffStem(of: firstURL).lowercased()
        let cleanStem = Self.cleanMaskStem(stem)
        let dismissedSidecarURL = Self.dismissedMasksSidecarURL(for: b)
        let initialAlreadyLoaded = Set(maskLayers.compactMap { $0.url?.standardizedFileURL.path })
            .union(restoredProjectMaskExternalPaths)
            .union(removedMaskLayerPaths)
        let spatialMaskDescriptorsByPath: [String: SpatialMaskDescriptor] = {
            guard let sb = spatialBundle else { return [:] }
            var map: [String: SpatialMaskDescriptor] = [:]
            for desc in sb.maskDescriptors {
                let resolved = sb.bundleURL.appendingPathComponent(desc.path).standardizedFileURL.path
                map[resolved] = desc
            }
            return map
        }()
        let spatialBundleURL = spatialBundle?.bundleURL

        Task { [weak self] in
            let (discovered, persistedDismissed) = await Task.detached(priority: .utility) { () -> ([(layer: SegmentationMaskLayer, mask32: MaskPlane?)], Set<String>) in
                let fm = FileManager.default
                let persistedDismissed: Set<String> = isExplicitRestore
                    ? []
                    : AppModel.loadDismissedMaskPaths(from: dismissedSidecarURL)
                let alreadyLoaded = AppModel.expandedMaskPathSet(initialAlreadyLoaded.union(persistedDismissed))
                let parentDir = dir.deletingLastPathComponent()
                let grandParentDir = parentDir.deletingLastPathComponent()
                var searchDirs = [
                    dir,
                    dir.appendingPathComponent("_fieldglass_masks", isDirectory: true),
                    parentDir.appendingPathComponent("_fieldglass_masks", isDirectory: true),
                    dir.appendingPathComponent("_masks", isDirectory: true),
                    parentDir.appendingPathComponent("_masks", isDirectory: true),
                    dir.appendingPathComponent("_detect", isDirectory: true),
                    parentDir.appendingPathComponent("_detect", isDirectory: true),
                    grandParentDir.appendingPathComponent("_detect", isDirectory: true),
                ]
                var seenDirs = Set<String>()
                searchDirs = searchDirs.filter { seenDirs.insert($0.standardizedFileURL.path).inserted }

                let matchStems = cleanStem != stem && !cleanStem.isEmpty ? [stem, cleanStem] : [stem]
                var candidateURLs: [(url: URL, isDetectLabels: Bool)] = []
                var seenFiles = Set<String>()
                if !stem.isEmpty {
                    for sd in searchDirs {
                        let isDetectDir = sd.lastPathComponent.lowercased() == "_detect"
                        guard let entries = try? fm.contentsOfDirectory(at: sd, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
                        for url in entries {
                            let lower = url.lastPathComponent.lowercased()
                            guard (lower.hasSuffix(".tif") || lower.hasSuffix(".tiff")), !lower.hasPrefix("._") else { continue }
                            let isMaskName = lower.contains("_mask") || lower.contains("_cp_masks") || lower.contains("_seg_mask")
                            let isDetectLabels = isDetectDir && (lower.contains("_labels_") || lower.hasSuffix("_labels.tif") || lower.hasSuffix("_labels.tiff"))
                            guard isMaskName || isDetectLabels else { continue }
                            let baseLower = url.deletingPathExtension().lastPathComponent.lowercased()
                            let matchesStem = matchStems.contains { s in
                                baseLower == s
                                    || baseLower.hasPrefix(s + "_")
                                    || baseLower.hasPrefix(s + "-")
                                    || baseLower.hasPrefix(s + ".")
                            }
                            guard matchesStem else { continue }
                            let variants = AppModel.normalizedMaskPathVariants(for: url)
                            let resolvedKey = url.resolvingSymlinksInPath().path
                            guard !variants.contains(where: { alreadyLoaded.contains($0) }),
                                  seenFiles.insert(resolvedKey).inserted else { continue }
                            // Skip huge (>80 MB) remote masks in automatic scan to keep load instant
                            let fsz = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                            if !isExplicitRestore && fsz > 80_000_000 { continue }
                            candidateURLs.append((url, isDetectLabels))
                        }
                    }
                }
                for rawPath in extraCandidatePaths.sorted() {
                    let url = URL(fileURLWithPath: rawPath)
                    let std = url.standardizedFileURL.path
                    let variants = AppModel.normalizedMaskPathVariants(for: url)
                    let resolvedKey = url.resolvingSymlinksInPath().path
                    guard !variants.contains(where: { alreadyLoaded.contains($0) }),
                          seenFiles.insert(resolvedKey).inserted else { continue }
                    guard fm.fileExists(atPath: std) else { continue }
                    let isDetectDir = url.deletingLastPathComponent().lastPathComponent.lowercased() == "_detect"
                    let lower = url.lastPathComponent.lowercased()
                    let isDetectLabels = isDetectDir && (lower.contains("_labels_") || lower.hasSuffix("_labels.tif") || lower.hasSuffix("_labels.tiff"))
                    candidateURLs.append((url, isDetectLabels))
                }
                candidateURLs.sort { $0.url.lastPathComponent.localizedStandardCompare($1.url.lastPathComponent) == .orderedAscending }
                var found: [(layer: SegmentationMaskLayer, mask32: MaskPlane?)] = []
                for (i, item) in candidateURLs.prefix(16).enumerated() {
                    let url = item.url
                    let stdURLPath = url.standardizedFileURL.path
                    let spatialDesc = spatialMaskDescriptorsByPath[stdURLPath]
                    let decoded: (plane: TIFFPlane, count: Int, mask32: MaskPlane?)? = {
                        if let desc = spatialDesc, let sbURL = spatialBundleURL,
                           let mask32 = try? SpatialCompanionLoader.loadMask(desc, bundleURL: sbURL, fallbackWidth: width, fallbackHeight: height),
                           mask32.width == width, mask32.height == height {
                            let plane16 = mask32.toUInt16TIFFPlane()
                            let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                            return (plane16, mask32.uniqueCellCount, preserved32)
                        }
                        if let mask32 = try? TIFFReader.readMaskUInt32(url: url),
                           mask32.width == width, mask32.height == height {
                            let plane16 = mask32.toUInt16TIFFPlane()
                            let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                            return (plane16, mask32.uniqueCellCount, preserved32)
                        }
                        if let p = try? TIFFReader.read(url: url),
                           p.width == width, p.height == height {
                            return (p, DIPSInspector.countUniqueLabels(in: p.pixels), nil)
                        }
                        if isExplicitRestore,
                           let mask32 = try? MaskReader.read(url: url, expectedWidth: width, expectedHeight: height),
                           mask32.width == width, mask32.height == height {
                            let plane16 = mask32.toUInt16TIFFPlane()
                            let preserved32: MaskPlane? = mask32.maxLabelID > UInt32(UInt16.max) ? mask32 : nil
                            return (plane16, mask32.uniqueCellCount, preserved32)
                        }
                        return nil
                    }()
                    guard let (plane, count, preserved32) = decoded else { continue }
                    let base = url.deletingPathExtension().lastPathComponent
                    let isSpatial = (spatialDesc != nil)
                    let label: String
                    if item.isDetectLabels {
                        label = Self.friendlyDetectMaskLabel(baseName: base, fallbackIndex: i)
                    } else if isSpatial {
                        label = "Spatial Mask A"
                    } else {
                        var raw = base
                        for s in matchStems where !s.isEmpty && raw.lowercased().hasPrefix(s + "_") {
                            raw = String(raw.dropFirst(s.count + 1))
                            break
                        }
                        if raw.lowercased().hasPrefix("fg_") {
                            raw = String(raw.dropFirst(3))
                        }
                        raw = raw
                            .replacingOccurrences(of: "_cp_masks", with: "")
                            .replacingOccurrences(of: "_mask", with: "")
                            .trimmingCharacters(in: CharacterSet(charactersIn: "_- "))
                        label = raw.isEmpty ? "Mask \(i + 1)" : raw
                    }
                    let src: MaskLayerSource = isSpatial ? .spatial
                        : (base.localizedCaseInsensitiveContains("cpsam") ? .cellposeSAM
                        : (base.localizedCaseInsensitiveContains("cyto") || base.localizedCaseInsensitiveContains("nuclei") ? .cellpose
                        : (base.localizedCaseInsensitiveContains("thresh") ? .threshold : .imported)))
                    let curation = AppModel.loadMaskCurationSidecar(forMaskURL: url)
                    let layer = SegmentationMaskLayer(
                        name: label,
                        source: src,
                        url: url,
                        plane: plane,
                        objectCount: count,
                        isVisible: false,
                        colorARGB: SegmentationMaskLayer.defaultPaletteARGB[(i + 1) % SegmentationMaskLayer.defaultPaletteARGB.count],
                        modelLabel: item.isDetectLabels ? "chromasuite" : nil,
                        excludedCellIDs: curation.excluded,
                        flaggedCellIDs: curation.flagged,
                        cellClasses: curation.cellClasses,
                        predictedCellIDs: curation.predictedCellIDs,
                        predictedCellConfidences: curation.predictedCellConfidences,
                        hasUnverifiedLegacyCellClasses: curation.hasUnverifiedLegacyCellClasses
                    )
                    found.append((layer, preserved32))
                }
                return (found, persistedDismissed)
            }.value

            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                if !isExplicitRestore && !persistedDismissed.isEmpty {
                    self.removedMaskLayerPaths.formUnion(persistedDismissed)
                    let persistedDismissedExpanded = Self.expandedMaskPathSet(persistedDismissed)
                    // Also honor persisted dismissals for any primary mask layer auto-attached at load time.
                    let dismissedLoadedIDs = self.maskLayers.compactMap { layer -> UUID? in
                        guard let url = layer.url,
                              Self.normalizedMaskPathVariants(for: url).contains(where: { persistedDismissedExpanded.contains($0) }) else { return nil }
                        return layer.id
                    }
                    if !dismissedLoadedIDs.isEmpty {
                        self.maskLayers.removeAll { dismissedLoadedIDs.contains($0.id) }
                        for id in dismissedLoadedIDs {
                            self.maskPlanes32ByID.removeValue(forKey: id)
                            self.customColoredMaskLayerIDs.remove(id)
                            self.dirtyMaskLayerIDs.remove(id)
                        }
                        if self.maskLayers.isEmpty {
                            self.activeMaskLayerID = nil
                            self.clearMaskPlane()
                        } else if let act = self.activeMaskLayerID, dismissedLoadedIDs.contains(act),
                                  let next = self.maskLayers.first(where: \.isVisible) ?? self.maskLayers.first {
                            self.activeMaskLayerID = next.id
                            let eff = self.effectiveMask32Plane(for: next)?.toUInt16TIFFPlane() ?? next.effectivePlane()
                            self.attachMaskPlane(eff, url: next.url, cellCount: next.activeObjectCount, sourceLayerID: next.id, forceShowMasks: false)
                        }
                        self.bumpMaskLayerVersion()
                        self.requestRedraw()
                    }
                }
                guard !discovered.isEmpty else {
                    if isExplicitRestore {
                        self.flashStatus("No discoverable mask files remain on disk")
                    }
                    return
                }
                let existingPaths = Self.expandedMaskPathSet(
                    Set(self.maskLayers.compactMap { $0.url?.standardizedFileURL.path })
                        .union(self.removedMaskLayerPaths)
                )
                let hadNoLayersBefore = self.maskLayers.isEmpty
                var added = 0
                for item in discovered {
                    let layer = item.layer
                    if let url = layer.url,
                       Self.normalizedMaskPathVariants(for: url).contains(where: { existingPaths.contains($0) }) { continue }
                    self.maskLayers.append(layer)
                    self.recordKnownFGMaskURL(layer.url)
                    if let m32 = item.mask32 {
                        self.maskPlanes32ByID[layer.id] = m32
                    }
                    added += 1
                }
                // Never auto-activate discovered secondary mask layers over an existing primary mask,
                // EXCEPT when `bundle.maskPlane == nil` and `_detect/` (`chromasuite`) discovers a
                // Compartments (or first `_detect/`) mask layer, OR on explicit user Restore when empty.
                if added > 0 {
                    var autoActivatedLabel: String? = nil
                    if self.bundle?.maskPlane == nil, self.spatialMaskA == nil {
                        let preferredIdx = self.maskLayers.firstIndex(where: {
                            $0.modelLabel == "chromasuite" && $0.name.localizedCaseInsensitiveContains("compartment")
                        }) ?? self.maskLayers.firstIndex(where: { $0.modelLabel == "chromasuite" })
                            ?? ((isExplicitRestore && hadNoLayersBefore) ? self.maskLayers.indices.first : nil)
                        if let idx = preferredIdx {
                            self.maskLayers[idx].isVisible = true
                            let layer = self.maskLayers[idx]
                            self.activeMaskLayerID = layer.id
                            let eff = self.effectiveMask32Plane(for: layer)?.toUInt16TIFFPlane() ?? layer.effectivePlane()
                            self.attachMaskPlane(
                                eff,
                                url: layer.url,
                                cellCount: layer.activeObjectCount,
                                sourceLayerID: layer.id,
                                forceShowMasks: true
                            )
                            self.rebindSpotCellIDsToActiveMask()
                            if self.showMaskManager {
                                self.extractActiveMaskStats()
                            }
                            autoActivatedLabel = layer.name
                        }
                    }
                    self.resolveWorkspaceModeIfAuto(allowDowngrade: false)
                    self.bumpMaskLayerVersion()
                    if self.cachedCompartmentAnalysis != nil || self.openWorkbenchWindows.contains(.exportStudio) {
                        self.refreshCompartmentAnalysis()
                    }
                    self.requestRedraw()
                    if isExplicitRestore {
                        self.flashStatus("Restored \(added) discovered mask layer\(added == 1 ? "" : "s")")
                    } else if let activeLabel = autoActivatedLabel {
                        self.flashStatus("Discovered \(added) mask layer\(added == 1 ? "" : "s") · active: \(activeLabel)")
                    } else {
                        self.flashStatus("Discovered \(added) additional mask layer\(added == 1 ? "" : "s")")
                    }
                } else if isExplicitRestore {
                    self.flashStatus("All discoverable mask layers are already loaded")
                }
            }
        }
    }

    // MARK: Canonical Mask Mutation Commit Pipeline & Shared 32-Bit Merge

    /// Canonical commit pipeline for every mask layer mutation (curation, erase, bake, rename,
    /// color, merge, replace, add, select, visibility, and removal) so cache invalidation, dirty
    /// tracking, overlay sync, spot rebinding, revision bumps, and auto-save never drift.
    func commitMaskLayerMutation(
        layerID: UUID? = nil,
        invalidateEffectiveCache: Bool = true,
        markDirty: Bool = false,
        clearStats: Bool = true,
        reattachActiveOverlay: Bool = false,
        rebindSpots: Bool = false,
        scheduleAutoSave: Bool = false,
        forceShowMasks: Bool? = nil,
        refreshStats: Bool = false
    ) {
        let targetID = layerID ?? activeMaskLayerID
        if invalidateEffectiveCache {
            if let id = targetID {
                effectiveMask32Cache.removeValue(forKey: id)
                effectiveMask16Cache.removeValue(forKey: id)
            } else {
                effectiveMask32Cache.removeAll()
                effectiveMask16Cache.removeAll()
            }
        }
        if markDirty, let id = targetID {
            if !dirtyMaskLayerIDs.insert(id).inserted {
                maskLayerEditGenerations[id, default: 0] &+= 1
            }
        } else if scheduleAutoSave, let id = targetID {
            maskLayerEditGenerations[id, default: 0] &+= 1
        }
        if clearStats {
            maskStatsRequestToken &+= 1
            isExtractingMaskStats = false
            lastMaskStats = nil
            lastMaskStatsFingerprint = nil
        }
        var didBumpVersion = false
        if reattachActiveOverlay, let active = activeMaskLayer {
            if let m32 = maskPlanes32ByID[active.id], m32.maxLabelID <= UInt32(UInt16.max) {
                maskPlanes32ByID.removeValue(forKey: active.id)
            }
            let eff = cachedEffectiveMask16Plane(for: active)
            attachMaskPlane(
                eff,
                url: active.url,
                cellCount: active.activeObjectCount,
                sourceLayerID: active.id,
                forceShowMasks: forceShowMasks ?? showMasks
            )
            didBumpVersion = true
        }
        if rebindSpots {
            rebindSpotCellIDsToActiveMask()
        }
        syncFlaggedCellHighlightIfActive()
        if !didBumpVersion {
            bumpMaskLayerVersion()
        }
        if refreshStats {
            extractActiveMaskStats()
        }
        if scheduleAutoSave {
            scheduleAutoSaveSidecarIfEnabled()
        }
        bumpDisplayRevision()
        requestRedraw()
    }

    /// Merges `incomingPlane` / `incomingMask32` into `maskLayers[idx]` using FieldglassCore's canonical
    /// 32-bit `MaskPlane.merged(with:)` (with collision-free label offsetting and overflow protection)
    /// and commits through `commitMaskLayerMutation(...)`.
    @discardableResult
    private func mergePlanesIntoActiveLayer(
        activeIndex idx: Int,
        incomingPlane: TIFFPlane,
        incomingMask32: MaskPlane?,
        undoActionName: String,
        forceShowMasks: Bool,
        statusMessage: (String, Int) -> String
    ) -> Bool {
        let activeID = maskLayers[idx].id
        let activeName = maskLayers[idx].name
        let base32 = effectiveMask32Plane(for: maskLayers[idx])
        let basePlane = maskLayers[idx].effectivePlane()
        let maxBase: UInt32 = base32?.maxLabelID ?? UInt32(basePlane.pixels.max() ?? 0)
        let maxInc: UInt32 = incomingMask32?.maxLabelID ?? UInt32(incomingPlane.pixels.max() ?? 0)

        let mergedPlane: TIFFPlane
        let totalCount: Int
        let merged32ToStore: MaskPlane?

        if base32 != nil || incomingMask32 != nil || UInt64(maxBase) + UInt64(maxInc) > UInt64(UInt16.max) {
            let resolvedBase32 = base32 ?? MaskPlane(
                url: basePlane.url,
                width: basePlane.width,
                height: basePlane.height,
                labels: basePlane.pixels.map(UInt32.init),
                sourceFormat: "tiff16"
            )
            let resolvedIncoming32 = incomingMask32 ?? MaskPlane(
                url: incomingPlane.url,
                width: incomingPlane.width,
                height: incomingPlane.height,
                labels: incomingPlane.pixels.map(UInt32.init),
                sourceFormat: "tiff16"
            )
            let outcome: MaskMergeOutcome
            do {
                outcome = try resolvedBase32.merged(with: resolvedIncoming32)
            } catch let mergeError as MaskMergeError {
                let msg = mergeError.localizedDescription
                errorMessage = msg
                flashStatus(msg)
                return false
            } catch {
                let msg = "Could not merge into “\(activeName)”: \(error.localizedDescription)"
                errorMessage = msg
                flashStatus(msg)
                return false
            }
            let merged32 = outcome.plane
            mergedPlane = merged32.toUInt16TIFFPlane()
            totalCount = merged32.uniqueCellCount
            merged32ToStore = merged32.maxLabelID > UInt32(UInt16.max) ? merged32 : nil
        } else {
            guard let merged = SegmentationMaskLayer.merge(base: basePlane, incoming: incomingPlane) else {
                flashStatus("Could not merge mask layers (dimension mismatch)")
                return false
            }
            mergedPlane = merged.plane
            totalCount = merged.objectCount
            merged32ToStore = nil
        }

        let excludedBeforeMerge = maskLayers[idx].excludedCellIDs
        let priorFlagged = maskLayers[idx].flaggedCellIDs.subtracting(excludedBeforeMerge)
        let priorClasses = maskLayers[idx].cellClasses.filter { !excludedBeforeMerge.contains($0.key) }
        let priorPredictedIDs = maskLayers[idx].predictedCellIDs.subtracting(excludedBeforeMerge)
        let trackedIDs = priorFlagged.union(priorClasses.keys).union(priorPredictedIDs)
        let survivingIDs: Set<UInt32>
        if trackedIDs.isEmpty {
            survivingIDs = []
        } else {
            var remaining = trackedIDs
            var found = Set<UInt32>()
            if let m32 = merged32ToStore {
                for label in m32.labels where label > 0 {
                    if remaining.remove(label) != nil {
                        found.insert(label)
                        if remaining.isEmpty { break }
                    }
                }
            } else {
                for px in mergedPlane.pixels where px > 0 {
                    let label = UInt32(px)
                    if remaining.remove(label) != nil {
                        found.insert(label)
                        if remaining.isEmpty { break }
                    }
                }
            }
            survivingIDs = found
        }
        let survivingFlagged = priorFlagged.intersection(survivingIDs)
        let survivingClasses = priorClasses.filter { survivingIDs.contains($0.key) }
        let survivingPredictedIDs = priorPredictedIDs.intersection(survivingIDs).filter { survivingClasses[$0] != nil }
        let survivingPredictedConfs = maskLayers[idx].predictedCellConfidences.filter { survivingPredictedIDs.contains($0.key) }
        let droppedPredictedIDs = maskLayers[idx].predictedCellIDs.subtracting(survivingPredictedIDs)

        recordUndo(undoActionName)
        recordKnownFGMaskURL(maskLayers[idx].url)
        maskLayers[idx].plane = mergedPlane
        maskLayers[idx].objectCount = totalCount
        maskLayers[idx].excludedCellIDs.removeAll()
        maskLayers[idx].flaggedCellIDs = survivingFlagged
        maskLayers[idx].cellClasses = survivingClasses
        maskLayers[idx].predictedCellIDs = survivingPredictedIDs
        maskLayers[idx].predictedCellConfidences = survivingPredictedConfs
        if !droppedPredictedIDs.isEmpty {
            prunePhenotypePredictions(forLayerID: activeID, cellIDs: droppedPredictedIDs)
        }
        maskLayers[idx].url = nil
        if let merged32ToStore {
            maskPlanes32ByID[activeID] = merged32ToStore
        } else {
            maskPlanes32ByID.removeValue(forKey: activeID)
        }
        if forceShowMasks && !maskLayers[idx].isVisible {
            maskLayers[idx].isVisible = true
        }
        activeMaskLayerID = activeID
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: forceShowMasks, refreshStats: showMaskManager
        )
        flashStatus(statusMessage(activeName, totalCount))
        return true
    }

    // MARK: Multi-Layer Manipulation

    func addMaskLayer(
        plane: TIFFPlane,
        name: String,
        source: MaskLayerSource,
        url: URL? = nil,
        objectCount: Int? = nil,
        roiScopeLabel: String? = nil,
        modelLabel: String? = nil,
        mode: CellposeOutputMode = .addNewLayer,
        mask32: MaskPlane? = nil,
        excludedCellIDs: Set<UInt32> = [],
        flaggedCellIDs: Set<UInt32> = [],
        cellClasses: [UInt32: Int] = [:],
        predictedCellIDs: Set<UInt32> = [],
        predictedCellConfidences: [UInt32: Double] = [:],
        hasUnverifiedLegacyCellClasses: Bool = false
    ) {
        guard let b = bundle, plane.width == b.width, plane.height == b.height else {
            flashStatus("Mask dimensions don't match active image")
            return
        }
        // Preserve any pre-existing primary mask plane in `maskLayers` before appending/merging
        // so ROI-cropped or follow-up segmentations NEVER wipe out the original mask layer!
        syncMaskLayersFromBundle()
        let preserved32: MaskPlane? = (mask32?.maxLabelID ?? 0) > UInt32(UInt16.max) ? mask32 : nil
        let count = objectCount ?? (preserved32?.uniqueCellCount ?? DIPSInspector.countUniqueLabels(in: plane.pixels))
        switch mode {
        case .mergeIntoActive:
            if let activeID = activeMaskLayer?.id,
               let idx = maskLayers.firstIndex(where: { $0.id == activeID }) {
                mergePlanesIntoActiveLayer(
                    activeIndex: idx,
                    incomingPlane: plane,
                    incomingMask32: preserved32,
                    undoActionName: "Merge into “\(maskLayers[idx].name)”",
                    forceShowMasks: true,
                    statusMessage: { activeName, totalCount in
                        "Merged into “\(activeName)” (\(Fmt.grouped(totalCount)) objects total)"
                    }
                )
                return
            }
            // Fall through to add new layer if no active layer exists
            fallthrough
        case .addNewLayer:
            let col = SegmentationMaskLayer.defaultPaletteARGB[maskLayers.count % SegmentationMaskLayer.defaultPaletteARGB.count]
            let rawBase = name.trimmingCharacters(in: .whitespacesAndNewlines)
            var baseName = rawBase.isEmpty ? "Mask \(maskLayers.count + 1)" : rawBase
            if let scope = roiScopeLabel?.trimmingCharacters(in: .whitespacesAndNewlines),
               !scope.isEmpty, scope != "Full Image",
               !baseName.localizedCaseInsensitiveContains(scope) {
                baseName = "\(baseName) (\(scope))"
            }
            let existingNames = Set(maskLayers.map(\.name))
            var uniqueName = baseName
            if existingNames.contains(uniqueName) {
                var n = 2
                while existingNames.contains("\(baseName) #\(n)") { n += 1 }
                uniqueName = "\(baseName) #\(n)"
            }
            let layer = SegmentationMaskLayer(
                name: uniqueName,
                source: source,
                url: url,
                plane: plane,
                objectCount: count,
                isVisible: true,
                colorARGB: col,
                roiScopeLabel: roiScopeLabel,
                modelLabel: modelLabel,
                excludedCellIDs: excludedCellIDs,
                flaggedCellIDs: flaggedCellIDs,
                cellClasses: cellClasses,
                predictedCellIDs: predictedCellIDs,
                predictedCellConfidences: predictedCellConfidences,
                hasUnverifiedLegacyCellClasses: hasUnverifiedLegacyCellClasses
            )
            recordUndo("Add Mask Layer")
            maskLayers.append(layer)
            recordKnownFGMaskURL(url)
            if let url, unDismissMaskURL(url) {
                persistDismissedMaskPaths()
            }
            if let preserved32 {
                maskPlanes32ByID[layer.id] = preserved32
            }
            activeMaskLayerID = layer.id
            commitMaskLayerMutation(
                layerID: layer.id, invalidateEffectiveCache: false, markDirty: url == nil,
                reattachActiveOverlay: true, rebindSpots: true, scheduleAutoSave: true,
                forceShowMasks: true, refreshStats: showMaskManager
            )
            flashStatus("Added mask layer “\(layer.name)” (\(Fmt.grouped(count)) object\(count == 1 ? "" : "s"))")
        case .replaceActive:
            if let activeID = activeMaskLayer?.id,
               let idx = maskLayers.firstIndex(where: { $0.id == activeID }) {
                recordUndo("Replace Mask Layer")
                recordKnownFGMaskURL(maskLayers[idx].url)
                maskLayers[idx].plane = plane
                maskLayers[idx].objectCount = count
                maskLayers[idx].url = url
                recordKnownFGMaskURL(url)
                if let url, unDismissMaskURL(url) {
                    persistDismissedMaskPaths()
                }
                clearPhenotypeState(forLayerID: activeID)
                maskLayers[idx].source = source
                maskLayers[idx].excludedCellIDs = excludedCellIDs
                maskLayers[idx].flaggedCellIDs = flaggedCellIDs
                maskLayers[idx].cellClasses = cellClasses
                maskLayers[idx].predictedCellIDs = predictedCellIDs
                maskLayers[idx].predictedCellConfidences = predictedCellConfidences
                maskLayers[idx].hasUnverifiedLegacyCellClasses = hasUnverifiedLegacyCellClasses
                if let preserved32 {
                    maskPlanes32ByID[activeID] = preserved32
                } else {
                    maskPlanes32ByID.removeValue(forKey: activeID)
                }
                if !name.isEmpty { maskLayers[idx].name = name }
                if !maskLayers[idx].isVisible { maskLayers[idx].isVisible = true }
                activeMaskLayerID = activeID
                commitMaskLayerMutation(
                    layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
                    scheduleAutoSave: true, forceShowMasks: true, refreshStats: showMaskManager
                )
                flashStatus("Replaced “\(maskLayers[idx].name)” (\(Fmt.grouped(count)) object\(count == 1 ? "" : "s"))")
            } else {
                addMaskLayer(plane: plane, name: name, source: source, url: url, objectCount: count,
                             roiScopeLabel: roiScopeLabel, modelLabel: modelLabel, mode: .addNewLayer, mask32: preserved32,
                             excludedCellIDs: excludedCellIDs, flaggedCellIDs: flaggedCellIDs, cellClasses: cellClasses,
                             predictedCellIDs: predictedCellIDs, predictedCellConfidences: predictedCellConfidences,
                             hasUnverifiedLegacyCellClasses: hasUnverifiedLegacyCellClasses)
            }
        }
    }

    func selectMaskLayer(_ id: UUID) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        activeMaskLayerID = id
        if (showMasks && !maskLayers[idx].isVisible) || !maskLayers.contains(where: \.isVisible) {
            maskLayers[idx].isVisible = true
        }
        setSelectedCell(id32: nil)
        if isHighlightingFlaggedCells {
            syncFlaggedCellHighlightIfActive()
        } else if gatedCellHighlightIDs != nil {
            setGatedCellHighlightIDs(nil)
        }
        commitMaskLayerMutation(
            layerID: id, invalidateEffectiveCache: false, reattachActiveOverlay: true,
            rebindSpots: true, forceShowMasks: false
        )
    }

    // MARK: Smart Mask Cell Curation (Non-Destructive Flag & Hide/Exclude + Undoable Erase)

    func isMaskCellFlagged(_ cellID: UInt32) -> Bool {
        activeMaskLayer?.flaggedCellIDs.contains(cellID) == true
    }

    func isMaskCellExcluded(_ cellID: UInt32) -> Bool {
        activeMaskLayer?.excludedCellIDs.contains(cellID) == true
    }

    var activeMaskFlaggedCount: Int {
        activeMaskLayer.map { $0.flaggedCellIDs.subtracting($0.excludedCellIDs).count } ?? 0
    }

    var activeMaskExcludedCount: Int {
        activeMaskLayer?.excludedCellIDs.count ?? 0
    }

    func toggleFlagMaskCell(_ cellID: UInt32) {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        let wasFlagged = maskLayers[idx].flaggedCellIDs.contains(cellID)
        recordUndo(wasFlagged ? "Unflag Cell #\(cellID)" : "Flag Cell #\(cellID)")
        let nowFlagged: Bool
        if wasFlagged {
            maskLayers[idx].flaggedCellIDs.remove(cellID)
            nowFlagged = false
        } else {
            maskLayers[idx].flaggedCellIDs.insert(cellID)
            nowFlagged = true
        }
        // Refresh in-memory stats flag immediately without full pixel rescan
        if let stats = lastMaskStats {
            let predictedSet = maskLayers[idx].predictedCellIDs
            let predConfs = maskLayers[idx].predictedCellConfidences
            let predsByID = cellPredictionsByLayer[activeID] ?? [:]
            let activeClasses = maskLayers[idx].cellClasses
            let updated = stats.objects.map { obj -> MaskObjectStat in
                let isFlag = (obj.id == cellID) ? nowFlagged : obj.isFlagged
                let resolvedClass = activeClasses[obj.id].map { counterClassName(for: $0) }
                let isPred = (resolvedClass != nil) && predictedSet.contains(obj.id)
                let conf: Double? = isPred ? (predsByID[obj.id]?.confidence ?? predConfs[obj.id]) : nil
                guard isFlag != obj.isFlagged
                    || resolvedClass != obj.cellClass
                    || isPred != obj.isPredictedClass
                    || conf != obj.cellClassConfidence else { return obj }
                return MaskObjectStat(
                    id: obj.id, layerName: obj.layerName, roiName: obj.roiName,
                    areaPx: obj.areaPx, areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX, centroidY: obj.centroidY,
                    bbox: obj.bbox, perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity, spotCount: obj.spotCount,
                    channels: obj.channels, isFlagged: isFlag,
                    perimeterUm: obj.perimeterUm,
                    cellClass: resolvedClass,
                    touchesBorder: obj.touchesBorder,
                    isPredictedClass: isPred,
                    cellClassConfidence: conf
                )
            }
            lastMaskStats = MaskStatsSummary(
                layerName: stats.layerName, scopeLabel: stats.scopeLabel,
                objectCount: stats.objectCount, totalAreaPx: stats.totalAreaPx,
                totalAreaUm2: stats.totalAreaUm2, objects: updated,
                channelLabels: stats.channelLabels, elapsedMs: stats.elapsedMs
            )
            if let b = bundle {
                let spotsForFP = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : []
                lastMaskStatsFingerprint = currentMaskStatsFingerprint(for: maskLayers[idx], bundle: b, spots: spotsForFP)
            }
        }
        commitMaskLayerMutation(layerID: activeID, invalidateEffectiveCache: false, clearStats: false, scheduleAutoSave: true)
        syncFlaggedCellHighlightIfActive()
        flashStatus(nowFlagged ? "Flagged Cell #\(cellID)" : "Unflagged Cell #\(cellID)")
    }

    func toggleExcludeMaskCell(_ cellID: UInt32) {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if maskPlanes32ByID[activeID] == nil, let raw32 = rawMask32Plane(for: maskLayers[idx]), raw32.maxLabelID > UInt32(UInt16.max) {
            maskPlanes32ByID[activeID] = raw32
        }
        let wasExcluded = maskLayers[idx].excludedCellIDs.contains(cellID)
        recordUndo(wasExcluded ? "Restore Cell #\(cellID)" : "Hide Cell #\(cellID)")
        let nowExcluded: Bool
        if wasExcluded {
            maskLayers[idx].excludedCellIDs.remove(cellID)
            nowExcluded = false
        } else {
            maskLayers[idx].excludedCellIDs.insert(cellID)
            nowExcluded = true
            if selectedCellID32 == cellID || selectedCellID.map(UInt32.init) == cellID {
                setSelectedCell(id32: nil)
            }
        }
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus(nowExcluded
            ? "Hidden Cell #\(cellID) (excluded from overlay, stats & exports — restore anytime)"
            : "Restored Cell #\(cellID)")
    }

    func hideFlaggedMaskCells() {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if maskPlanes32ByID[activeID] == nil, let raw32 = rawMask32Plane(for: maskLayers[idx]), raw32.maxLabelID > UInt32(UInt16.max) {
            maskPlanes32ByID[activeID] = raw32
        }
        let toHide = maskLayers[idx].flaggedCellIDs.subtracting(maskLayers[idx].excludedCellIDs)
        guard !toHide.isEmpty else {
            flashStatus("No visible flagged cells in active mask")
            return
        }
        recordUndo("Hide \(toHide.count) Flagged Cell\(toHide.count == 1 ? "" : "s")")
        maskLayers[idx].excludedCellIDs.formUnion(toHide)
        if let sel32 = selectedCellID32 ?? selectedCellID.map(UInt32.init), toHide.contains(sel32) {
            setSelectedCell(id32: nil)
        }
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Hidden \(toHide.count) flagged cell\(toHide.count == 1 ? "" : "s")")
    }

    func unhideAllMaskCells() {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if maskPlanes32ByID[activeID] == nil, let raw32 = rawMask32Plane(for: maskLayers[idx]), raw32.maxLabelID > UInt32(UInt16.max) {
            maskPlanes32ByID[activeID] = raw32
        }
        let count = maskLayers[idx].excludedCellIDs.count
        guard count > 0 else { return }
        recordUndo("Restore \(count) Hidden Cell\(count == 1 ? "" : "s")")
        maskLayers[idx].excludedCellIDs.removeAll()
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Restored \(count) hidden cell\(count == 1 ? "" : "s")")
    }

    func eraseMaskCellPermanently(_ cellID: UInt32) {
        syncMaskLayersFromBundle()
        guard cellID > 0,
              let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        if let raw32 = rawMask32Plane(for: maskLayers[idx]) {
            var labels = raw32.labels
            var erasedPx = 0
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<buf.count where ptr[i] == cellID {
                    ptr[i] = 0
                    erasedPx += 1
                }
            }
            guard erasedPx > 0 else { return }
            recordUndo("Erase Cell #\(cellID)")
            let updated32 = MaskPlane(
                url: raw32.url,
                width: raw32.width,
                height: raw32.height,
                labels: labels,
                sourceFormat: raw32.sourceFormat
            )
            let updated16 = updated32.toUInt16TIFFPlane()
            maskLayers[idx].plane = updated16
            maskLayers[idx].excludedCellIDs.remove(cellID)
            maskLayers[idx].flaggedCellIDs.remove(cellID)
            maskLayers[idx].cellClasses.removeValue(forKey: cellID)
            prunePhenotypePredictions(forLayerID: activeID, cellIDs: [cellID])
            pruneCellCounterMaskHistory { $0.layerID == activeID && $0.cellID == cellID }
            maskLayers[idx].objectCount = updated32.uniqueCellCount
            if updated32.maxLabelID > UInt32(UInt16.max) {
                maskPlanes32ByID[activeID] = updated32
            } else {
                maskPlanes32ByID.removeValue(forKey: activeID)
            }
            if selectedCellID32 == cellID || selectedCellID.map(UInt32.init) == cellID {
                setSelectedCell(id32: nil)
            }
            let shouldRefreshStats = (lastMaskStats != nil || showMaskManager)
            commitMaskLayerMutation(
                layerID: activeID,
                invalidateEffectiveCache: true,
                markDirty: true,
                clearStats: true,
                reattachActiveOverlay: true,
                rebindSpots: true,
                scheduleAutoSave: true,
                forceShowMasks: showMasks,
                refreshStats: shouldRefreshStats
            )
            flashStatus("Erased Cell #\(cellID) (\(Fmt.grouped(erasedPx)) px) from “\(maskLayers[idx].name)” (⌘Z to undo)")
            return
        }
        guard cellID <= UInt32(UInt16.max) else { return }
        let target = UInt16(cellID)
        var pixels = maskLayers[idx].plane.pixels
        var erasedPx = 0
        pixels.withUnsafeMutableBufferPointer { buf in
            guard let ptr = buf.baseAddress else { return }
            for i in 0..<buf.count where ptr[i] == target {
                ptr[i] = 0
                erasedPx += 1
            }
        }
        guard erasedPx > 0 else { return }
        recordUndo("Erase Cell #\(cellID)")
        let updatedPlane = TIFFPlane(url: maskLayers[idx].plane.url, metadata: maskLayers[idx].plane.metadata, pixels: pixels)
        maskLayers[idx].plane = updatedPlane
        maskLayers[idx].excludedCellIDs.remove(cellID)
        maskLayers[idx].flaggedCellIDs.remove(cellID)
        maskLayers[idx].cellClasses.removeValue(forKey: cellID)
        prunePhenotypePredictions(forLayerID: activeID, cellIDs: [cellID])
        pruneCellCounterMaskHistory { $0.layerID == activeID && $0.cellID == cellID }
        maskLayers[idx].objectCount = DIPSInspector.countUniqueLabels(in: pixels)
        maskPlanes32ByID.removeValue(forKey: activeID)
        if selectedCellID32 == cellID || selectedCellID.map(UInt32.init) == cellID {
            setSelectedCell(id32: nil)
        }
        commitMaskLayerMutation(
            layerID: activeID, markDirty: true, reattachActiveOverlay: true, rebindSpots: true,
            scheduleAutoSave: true, forceShowMasks: showMasks, refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Erased Cell #\(cellID) (\(Fmt.grouped(erasedPx)) px) from “\(maskLayers[idx].name)” (⌘Z to undo)")
    }

    func eraseHiddenMaskCells() {
        syncMaskLayersFromBundle()
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else { return }
        let toErase = maskLayers[idx].excludedCellIDs
        let count = toErase.count
        guard count > 0 else {
            flashStatus("No hidden cells to erase in active mask")
            return
        }
        let layerName = maskLayers[idx].name
        recordUndo("Erase \(count) Hidden Cell\(count == 1 ? "" : "s")")

        if let raw32 = rawMask32Plane(for: maskLayers[idx]) {
            var labels = raw32.labels
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<buf.count {
                    let v = ptr[i]
                    if v > 0 && toErase.contains(v) {
                        ptr[i] = 0
                    }
                }
            }
            let updated32 = MaskPlane(
                url: raw32.url,
                width: raw32.width,
                height: raw32.height,
                labels: labels,
                sourceFormat: raw32.sourceFormat
            )
            let updated16 = updated32.toUInt16TIFFPlane()
            maskLayers[idx].plane = updated16
            maskLayers[idx].excludedCellIDs.removeAll()
            maskLayers[idx].flaggedCellIDs.subtract(toErase)
            for cid in toErase { maskLayers[idx].cellClasses.removeValue(forKey: cid) }
            prunePhenotypePredictions(forLayerID: activeID, cellIDs: toErase)
            pruneCellCounterMaskHistory { $0.layerID == activeID && toErase.contains($0.cellID) }
            maskLayers[idx].objectCount = updated32.uniqueCellCount
            if updated32.maxLabelID > UInt32(UInt16.max) {
                maskPlanes32ByID[activeID] = updated32
            } else {
                maskPlanes32ByID.removeValue(forKey: activeID)
            }
        } else {
            let excluded16 = Set(toErase.compactMap { $0 <= UInt32(UInt16.max) ? UInt16($0) : nil })
            var pixels = maskLayers[idx].plane.pixels
            if !excluded16.isEmpty {
                pixels.withUnsafeMutableBufferPointer { buf in
                    guard let ptr = buf.baseAddress else { return }
                    for i in 0..<buf.count {
                        let v = ptr[i]
                        if v > 0 && excluded16.contains(v) {
                            ptr[i] = 0
                        }
                    }
                }
            }
            let updatedPlane = TIFFPlane(
                url: maskLayers[idx].plane.url,
                metadata: maskLayers[idx].plane.metadata,
                pixels: pixels
            )
            maskLayers[idx].plane = updatedPlane
            maskLayers[idx].excludedCellIDs.removeAll()
            maskLayers[idx].flaggedCellIDs.subtract(toErase)
            for cid in toErase { maskLayers[idx].cellClasses.removeValue(forKey: cid) }
            prunePhenotypePredictions(forLayerID: activeID, cellIDs: toErase)
            pruneCellCounterMaskHistory { $0.layerID == activeID && toErase.contains($0.cellID) }
            maskLayers[idx].objectCount = DIPSInspector.countUniqueLabels(in: pixels)
            maskPlanes32ByID.removeValue(forKey: activeID)
        }

        if let sel32 = selectedCellID32 ?? selectedCellID.map(UInt32.init), toErase.contains(sel32) {
            setSelectedCell(id32: nil)
        }
        commitMaskLayerMutation(
            layerID: activeID,
            invalidateEffectiveCache: true,
            markDirty: true,
            clearStats: true,
            reattachActiveOverlay: true,
            rebindSpots: true,
            scheduleAutoSave: true,
            forceShowMasks: showMasks,
            refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Erased \(count) hidden cell\(count == 1 ? "" : "s") from \"\(layerName)\" (⌘Z to undo)")
    }

    func bakeCleanMaskLayer() {
        syncMaskLayersFromBundle()
        guard let active = activeMaskLayer, !active.excludedCellIDs.isEmpty else {
            flashStatus("No hidden cells to bake into a clean mask layer")
            return
        }
        let survivingClasses = active.cellClasses.filter { !active.excludedCellIDs.contains($0.key) }
        let survivingPredictedIDs = active.predictedCellIDs.filter { survivingClasses[$0] != nil }
        let survivingPredictedConfs = active.predictedCellConfidences.filter { survivingPredictedIDs.contains($0.key) }
        if let eff32 = effectiveMask32Plane(for: active), eff32.maxLabelID > UInt32(UInt16.max) {
            let cleaned16 = eff32.toUInt16TIFFPlane()
            let count = eff32.uniqueCellCount
            addMaskLayer(
                plane: cleaned16,
                name: "\(active.name) (Cleaned)",
                source: active.source,
                url: nil,
                objectCount: count,
                roiScopeLabel: active.roiScopeLabel,
                modelLabel: active.modelLabel,
                mode: .addNewLayer,
                mask32: eff32,
                cellClasses: survivingClasses,
                predictedCellIDs: survivingPredictedIDs,
                predictedCellConfidences: survivingPredictedConfs
            )
            flashStatus("Created cleaned 32-bit mask layer “\(active.name) (Cleaned)” (\(Fmt.grouped(count)) objects)")
            return
        }
        let cleaned = active.effectivePlane()
        let count = DIPSInspector.countUniqueLabels(in: cleaned.pixels)
        addMaskLayer(
            plane: cleaned,
            name: "\(active.name) (Cleaned)",
            source: active.source,
            url: nil,
            objectCount: count,
            roiScopeLabel: active.roiScopeLabel,
            modelLabel: active.modelLabel,
            mode: .addNewLayer,
            cellClasses: survivingClasses,
            predictedCellIDs: survivingPredictedIDs,
            predictedCellConfidences: survivingPredictedConfs
        )
        flashStatus("Created cleaned mask layer “\(active.name) (Cleaned)” (\(Fmt.grouped(count)) objects)")
    }

    // MARK: Cellpose Curation Loop (ROI → Mask Rasterization, Merge Split Cells, Split Along Ruler)

    /// Rasterizes closed-area ROIs (`.rect`, `.oval`, `.polygon`, `.freehand`, `.traced`) into either
    /// a new segmentation mask layer (`.addNewLayer`) or new sequential cell IDs inside the active mask
    /// layer (`.mergeIntoActive`). Non-area ROIs (`.line`, `.point`, etc.) are skipped cleanly.
    func rasterizeROIsToMaskLayer(
        _ rois: [ImageJROI],
        mode: ROIRasterizeMode,
        layerName: String? = nil
    ) {
        guard let b = bundle, b.width > 0, b.height > 0 else {
            flashStatus("Open an image before rasterizing ROIs into a mask")
            return
        }
        if b.isLabelMask {
            flashStatus("Cannot create or merge mask layers on a standalone label mask file")
            return
        }
        let areaROIs = rois.filter(\.type.isClosedArea)
        let skippedNonArea = rois.count - areaROIs.count
        guard !areaROIs.isEmpty else {
            flashStatus("No closed area ROIs selected — draw a Rectangle, Oval, or Polygon ROI first (Lines & Points have 0 area)")
            return
        }

        syncMaskLayersFromBundle()
        let width = b.width
        let height = b.height
        let pixelCount = width * height

        switch mode {
        case .addNewLayer:
            var labels = [UInt32](repeating: 0, count: pixelCount)
            var nextID: UInt32 = 1
            var rasterizedROICount = 0
            for roi in areaROIs {
                let written = Self.rasterizeAreaROI(roi, labelID: nextID, width: width, height: height, into: &labels)
                if written > 0 {
                    rasterizedROICount += 1
                    nextID += 1
                }
            }
            guard rasterizedROICount > 0 else {
                flashStatus("Selected ROI(s) fell outside image bounds — no mask pixels rasterized")
                return
            }

            let syntheticURL = b.sourceDirectory.appendingPathComponent("rois_mask.tif")
            let maskPlane = MaskPlane(
                url: syntheticURL,
                width: width,
                height: height,
                labels: labels,
                sourceFormat: "roi_raster"
            )
            let plane16 = maskPlane.toUInt16TIFFPlane()
            let count = maskPlane.uniqueCellCount

            let requestedName = layerName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let baseName = (requestedName?.isEmpty == false) ? requestedName! : "ROIs Mask (\(count))"
            let existingNames = Set(maskLayers.map(\.name))
            var uniqueName = baseName
            if existingNames.contains(uniqueName) {
                var suffix = 2
                while existingNames.contains("\(baseName) #\(suffix)") { suffix += 1 }
                uniqueName = "\(baseName) #\(suffix)"
            }
            let col = SegmentationMaskLayer.defaultPaletteARGB[maskLayers.count % SegmentationMaskLayer.defaultPaletteARGB.count]
            let scopeLabel = areaROIs.count == 1 ? areaROIs[0].name : "\(areaROIs.count) ROIs"
            let layer = SegmentationMaskLayer(
                name: uniqueName,
                source: .imported,
                url: nil,
                plane: plane16,
                objectCount: count,
                isVisible: true,
                colorARGB: col,
                roiScopeLabel: scopeLabel
            )

            recordUndo("Rasterize ROIs to Mask")
            maskLayers.append(layer)
            maskPlanes32ByID[layer.id] = maskPlane
            activeMaskLayerID = layer.id
            commitMaskLayerMutation(
                layerID: layer.id,
                invalidateEffectiveCache: true,
                markDirty: true,
                clearStats: true,
                reattachActiveOverlay: true,
                rebindSpots: true,
                scheduleAutoSave: true,
                forceShowMasks: true,
                refreshStats: lastMaskStats != nil || showMaskManager
            )
            let skipNote = skippedNonArea > 0 ? " (skipped \(skippedNonArea) non-area ROI\(skippedNonArea == 1 ? "" : "s"))" : ""
            flashStatus("Created mask layer “\(layer.name)” (\(Fmt.grouped(count)) cell\(count == 1 ? "" : "s"))\(skipNote)")

        case .mergeIntoActive:
            if b.isLabelMask {
                flashStatus("Cannot add ROIs into a standalone label mask file")
                return
            }
            guard let activeID = activeMaskLayer?.id,
                  let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else {
                flashStatus("No active mask layer — use “Create Mask Layer from ROI(s)” first")
                return
            }

            let base32 = effectiveMask32Plane(for: maskLayers[idx])
            let basePlane = maskLayers[idx].effectivePlane()
            var labels: [UInt32]
            let baseURL: URL
            let sourceFormat: String
            let maxLabel: UInt32
            if let base32, base32.width == width, base32.height == height, base32.labels.count == pixelCount {
                labels = base32.labels
                baseURL = base32.url
                sourceFormat = base32.sourceFormat
                maxLabel = base32.maxLabelID
            } else {
                guard basePlane.width == width, basePlane.height == height, basePlane.pixels.count == pixelCount else {
                    flashStatus("Active mask dimensions don't match image")
                    return
                }
                labels = basePlane.pixels.map(UInt32.init)
                baseURL = basePlane.url
                sourceFormat = "tiff16"
                maxLabel = UInt32(basePlane.pixels.max() ?? 0)
            }

            guard UInt64(maxLabel) + UInt64(areaROIs.count) <= UInt64(UInt32.max) else {
                flashStatus("Active mask reached maximum 32-bit cell ID limit")
                return
            }

            var nextID = maxLabel + 1
            var addedIDs: [UInt32] = []
            addedIDs.reserveCapacity(areaROIs.count)
            for roi in areaROIs {
                let written = Self.rasterizeAreaROI(roi, labelID: nextID, width: width, height: height, into: &labels)
                if written > 0 {
                    addedIDs.append(nextID)
                    nextID += 1
                }
            }
            guard !addedIDs.isEmpty else {
                flashStatus("Selected ROI(s) fell outside image bounds — no mask pixels rasterized")
                return
            }

            let updated32 = MaskPlane(
                url: baseURL,
                width: width,
                height: height,
                labels: labels,
                sourceFormat: sourceFormat
            )
            let updated16 = updated32.toUInt16TIFFPlane()

            let excludedBeforeMerge = maskLayers[idx].excludedCellIDs
            let priorFlagged = maskLayers[idx].flaggedCellIDs.subtracting(excludedBeforeMerge)
            let priorClasses = maskLayers[idx].cellClasses.filter { !excludedBeforeMerge.contains($0.key) }
            let priorPredictedIDs = maskLayers[idx].predictedCellIDs.subtracting(excludedBeforeMerge)
            let trackedIDs = priorFlagged.union(priorClasses.keys).union(priorPredictedIDs)
            let survivingIDs: Set<UInt32>
            if trackedIDs.isEmpty {
                survivingIDs = []
            } else {
                var remaining = trackedIDs
                var found = Set<UInt32>()
                for lbl in updated32.labels where lbl > 0 {
                    if remaining.remove(lbl) != nil {
                        found.insert(lbl)
                        if remaining.isEmpty { break }
                    }
                }
                survivingIDs = found
            }
            let survivingFlagged = priorFlagged.intersection(survivingIDs)
            let survivingClasses = priorClasses.filter { survivingIDs.contains($0.key) }
            let survivingPredictedIDs = priorPredictedIDs.intersection(survivingIDs).filter { survivingClasses[$0] != nil }
            let survivingPredictedConfs = maskLayers[idx].predictedCellConfidences.filter { survivingPredictedIDs.contains($0.key) }
            let droppedPredictedIDs = maskLayers[idx].predictedCellIDs.subtracting(survivingPredictedIDs)

            let layerNameStr = maskLayers[idx].name
            recordUndo("Add ROI(s) to Mask")
            recordKnownFGMaskURL(maskLayers[idx].url)
            maskLayers[idx].plane = updated16
            maskLayers[idx].objectCount = updated32.uniqueCellCount
            maskLayers[idx].excludedCellIDs.removeAll()
            maskLayers[idx].flaggedCellIDs = survivingFlagged
            maskLayers[idx].cellClasses = survivingClasses
            maskLayers[idx].predictedCellIDs = survivingPredictedIDs
            maskLayers[idx].predictedCellConfidences = survivingPredictedConfs
            if !droppedPredictedIDs.isEmpty {
                prunePhenotypePredictions(forLayerID: activeID, cellIDs: droppedPredictedIDs)
            }
            maskLayers[idx].url = nil
            if updated32.maxLabelID > UInt32(UInt16.max) {
                maskPlanes32ByID[activeID] = updated32
            } else {
                maskPlanes32ByID.removeValue(forKey: activeID)
            }
            if !maskLayers[idx].isVisible {
                maskLayers[idx].isVisible = true
            }
            if addedIDs.count == 1 {
                setSelectedCell(id32: addedIDs[0])
            }
            commitMaskLayerMutation(
                layerID: activeID,
                invalidateEffectiveCache: true,
                markDirty: true,
                clearStats: true,
                reattachActiveOverlay: true,
                rebindSpots: true,
                scheduleAutoSave: true,
                forceShowMasks: true,
                refreshStats: lastMaskStats != nil || showMaskManager
            )
            let skipNote = skippedNonArea > 0 ? " (skipped \(skippedNonArea) non-area ROI\(skippedNonArea == 1 ? "" : "s"))" : ""
            if addedIDs.count == 1 {
                flashStatus("Added ROI as Cell #\(addedIDs[0]) in “\(layerNameStr)”\(skipNote)")
            } else {
                flashStatus("Added \(addedIDs.count) ROIs as Cells #\(addedIDs.first!)–#\(addedIDs.last!) in “\(layerNameStr)”\(skipNote)")
            }
        }
    }

    /// Exact pixel rasterization of a closed-area `ImageJROI` (`.rect`, `.oval`, `.polygon`, `.freehand`, `.traced`)
    /// directly into a flat row-major `UInt32` label buffer, returning the number of pixels written.
    private nonisolated static func rasterizeAreaROI(
        _ roi: ImageJROI,
        labelID: UInt32,
        width: Int,
        height: Int,
        into labels: inout [UInt32]
    ) -> Int {
        guard width > 0, height > 0, labels.count == width * height else { return 0 }

        func fillRect(_ rect: CGRect) -> Int {
            let r = rect.standardized
            let x0 = max(0, min(width, Int(floor(Double(r.minX)))))
            let y0 = max(0, min(height, Int(floor(Double(r.minY)))))
            let x1 = max(x0, min(width, Int(ceil(Double(r.maxX)))))
            let y1 = max(y0, min(height, Int(ceil(Double(r.maxY)))))
            guard x0 < x1, y0 < y1 else { return 0 }
            var written = 0
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for y in y0..<y1 {
                    let row = y * width
                    for x in x0..<x1 {
                        ptr[row + x] = labelID
                        written += 1
                    }
                }
            }
            return written
        }

        switch roi.type {
        case .rect:
            return fillRect(roi.bounds)

        case .oval:
            let r = roi.bounds.standardized
            let cx = Double(r.midX)
            let cy = Double(r.midY)
            let rx = max(0.5, Double(r.width) * 0.5)
            let ry = max(0.5, Double(r.height) * 0.5)
            let invRx2 = 1.0 / (rx * rx)
            let invRy2 = 1.0 / (ry * ry)
            let x0 = max(0, min(width, Int(floor(Double(r.minX)))))
            let y0 = max(0, min(height, Int(floor(Double(r.minY)))))
            let x1 = max(x0, min(width, Int(ceil(Double(r.maxX)))))
            let y1 = max(y0, min(height, Int(ceil(Double(r.maxY)))))
            guard x0 < x1, y0 < y1 else { return 0 }
            var written = 0
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for y in y0..<y1 {
                    let dy = (Double(y) + 0.5) - cy
                    let dy2 = dy * dy * invRy2
                    if dy2 > 1.0 { continue }
                    let row = y * width
                    for x in x0..<x1 {
                        let dx = (Double(x) + 0.5) - cx
                        if dx * dx * invRx2 + dy2 <= 1.0 {
                            ptr[row + x] = labelID
                            written += 1
                        }
                    }
                }
            }
            return written

        case .polygon, .freehand, .traced:
            var pts = roi.points
            while pts.count >= 2,
                  let first = pts.first,
                  let last = pts.last,
                  abs(first.x - last.x) <= 1e-6,
                  abs(first.y - last.y) <= 1e-6 {
                pts.removeLast()
            }
            guard pts.count >= 3 else {
                return fillRect(roi.bounds)
            }
            let bb = ImageJROI.boundingBox(of: pts)
            guard Double(bb.maxY) >= 0, Double(bb.minY) < Double(height),
                  Double(bb.maxX) >= 0, Double(bb.minX) < Double(width) else {
                return 0
            }
            let y0 = max(0, min(height - 1, Int(floor(Double(bb.minY)))))
            let y1 = max(y0, min(height - 1, Int(ceil(Double(bb.maxY)))))
            var intersections: [Double] = []
            intersections.reserveCapacity(pts.count)
            let n = pts.count
            var written = 0
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for y in y0...y1 {
                    let py = Double(y) + 0.5
                    intersections.removeAll(keepingCapacity: true)
                    var j = n - 1
                    for i in 0..<n {
                        let yi = Double(pts[i].y)
                        let yj = Double(pts[j].y)
                        if (yi > py) != (yj > py) {
                            let xi = Double(pts[i].x)
                            let xj = Double(pts[j].x)
                            let xInt = xi + (py - yi) * (xj - xi) / (yj - yi)
                            intersections.append(xInt)
                        }
                        j = i
                    }
                    if intersections.count < 2 { continue }
                    intersections.sort()
                    let row = y * width
                    var k = 0
                    while k + 1 < intersections.count {
                        let sx0 = max(0, Int(ceil(intersections[k] - 0.5)))
                        let sx1 = min(width - 1, Int(floor(intersections[k + 1] - 0.5)))
                        if sx0 <= sx1 {
                            for x in sx0...sx1 {
                                ptr[row + x] = labelID
                                written += 1
                            }
                        }
                        k += 2
                    }
                }
            }
            return written

        case .line, .polyline, .freeline, .angle, .point, .noRoi:
            return 0
        }
    }

    /// Merges two or more segmented cell IDs in the active mask layer into `cellIDs.min()!`,
    /// preserving any flag on the merged cell and recording full undo history.
    func mergeMaskCells(_ cellIDs: Set<UInt32>) {
        syncMaskLayersFromBundle()
        let validIDs = cellIDs.filter { $0 > 0 }
        guard validIDs.count >= 2, let targetID = validIDs.min() else {
            flashStatus("Flag at least 2 cells to merge")
            return
        }
        guard let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else {
            flashStatus("No active mask layer")
            return
        }
        let absorbedIDs = validIDs.subtracting([targetID])
        let anyWasFlagged = !maskLayers[idx].flaggedCellIDs.isDisjoint(with: validIDs)

        if let raw32 = rawMask32Plane(for: maskLayers[idx]) {
            var labels = raw32.labels
            var touched = Set<UInt32>()
            var relabeledPx = 0
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<buf.count {
                    let v = ptr[i]
                    if v > 0 && validIDs.contains(v) {
                        touched.insert(v)
                        if v != targetID {
                            ptr[i] = targetID
                            relabeledPx += 1
                        }
                    }
                }
            }
            guard touched.count >= 2, relabeledPx > 0 else {
                flashStatus("Need at least 2 present cells in active mask to merge")
                return
            }
            recordUndo("Merge \(validIDs.count) Cells")
            let updated32 = MaskPlane(
                url: raw32.url,
                width: raw32.width,
                height: raw32.height,
                labels: labels,
                sourceFormat: raw32.sourceFormat
            )
            maskLayers[idx].plane = updated32.toUInt16TIFFPlane()
            maskLayers[idx].objectCount = updated32.uniqueCellCount
            if updated32.maxLabelID > UInt32(UInt16.max) {
                maskPlanes32ByID[activeID] = updated32
            } else {
                maskPlanes32ByID.removeValue(forKey: activeID)
            }
        } else {
            guard targetID <= UInt32(UInt16.max) else {
                flashStatus("Cannot merge cell IDs exceeding 16-bit range without a 32-bit mask plane")
                return
            }
            let target16 = UInt16(targetID)
            let valid16 = Set(validIDs.compactMap { $0 <= UInt32(UInt16.max) ? UInt16($0) : nil })
            var pixels = maskLayers[idx].plane.pixels
            var touched16 = Set<UInt16>()
            var relabeledPx = 0
            pixels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for i in 0..<buf.count {
                    let v = ptr[i]
                    if v > 0 && valid16.contains(v) {
                        touched16.insert(v)
                        if v != target16 {
                            ptr[i] = target16
                            relabeledPx += 1
                        }
                    }
                }
            }
            guard touched16.count >= 2, relabeledPx > 0 else {
                flashStatus("Need at least 2 present cells in active mask to merge")
                return
            }
            recordUndo("Merge \(validIDs.count) Cells")
            let updatedPlane = TIFFPlane(
                url: maskLayers[idx].plane.url,
                metadata: maskLayers[idx].plane.metadata,
                pixels: pixels
            )
            maskLayers[idx].plane = updatedPlane
            maskLayers[idx].objectCount = DIPSInspector.countUniqueLabels(in: pixels)
            maskPlanes32ByID.removeValue(forKey: activeID)
        }

        maskLayers[idx].excludedCellIDs.subtract(validIDs)
        maskLayers[idx].flaggedCellIDs.subtract(absorbedIDs)
        if maskLayers[idx].cellClasses[targetID] == nil {
            for cid in absorbedIDs.sorted() {
                if let inherited = maskLayers[idx].cellClasses[cid] {
                    maskLayers[idx].cellClasses[targetID] = inherited
                    if maskLayers[idx].predictedCellIDs.contains(cid) {
                        maskLayers[idx].predictedCellIDs.insert(targetID)
                        if let conf = maskLayers[idx].predictedCellConfidences[cid] {
                            maskLayers[idx].predictedCellConfidences[targetID] = conf
                        }
                        if let pred = cellPredictionsByLayer[activeID]?[cid] {
                            cellPredictionsByLayer[activeID, default: [:]][targetID] = CellPhenotypePrediction(
                                cellID: targetID,
                                predictedClass: pred.predictedClass,
                                confidence: pred.confidence,
                                uncertainty: pred.uncertainty,
                                classProbabilities: pred.classProbabilities
                            )
                        }
                    }
                    break
                }
            }
        }
        for cid in absorbedIDs {
            maskLayers[idx].cellClasses.removeValue(forKey: cid)
        }
        prunePhenotypePredictions(forLayerID: activeID, cellIDs: absorbedIDs)
        pruneCellCounterMaskHistory { $0.layerID == activeID && absorbedIDs.contains($0.cellID) }
        if anyWasFlagged {
            maskLayers[idx].flaggedCellIDs.insert(targetID)
        }
        setSelectedCell(id32: targetID)
        commitMaskLayerMutation(
            layerID: activeID,
            invalidateEffectiveCache: true,
            markDirty: true,
            clearStats: true,
            reattachActiveOverlay: true,
            rebindSpots: true,
            scheduleAutoSave: true,
            forceShowMasks: showMasks,
            refreshStats: lastMaskStats != nil || showMaskManager
        )
        flashStatus("Merged \(validIDs.count) cells into Cell #\(targetID) (⌘Z to undo)")
    }

    /// True when an active Ruler line (`R`) exists and intersects (or passes within 2 px of) the
    /// tight bounding box of `cellID` in the active mask layer.
    func canSplitCellAlongRuler(_ cellID: UInt32) -> Bool {
        guard cellID > 0,
              let r = ruler,
              hypot(Double(r.end.x - r.start.x), Double(r.end.y - r.start.y)) >= 1.0,
              let bbox = tightBoundingBox(forCellID: cellID, allowStatsFastPath: true) else {
            return false
        }
        let expanded = CGRect(
            x: CGFloat(bbox.minX) - 2.0,
            y: CGFloat(bbox.minY) - 2.0,
            width: CGFloat(bbox.maxX - bbox.minX + 1) + 4.0,
            height: CGFloat(bbox.maxY - bbox.minY + 1) + 4.0
        )
        return Self.clipSegment(p0: r.start, p1: r.end, to: expanded) != nil
    }

    /// Splits a fused cell doublet `cellID` along the active Ruler line (`R`), sealing the cut across
    /// `cellID`'s tight bounding box, running 4-connected component BFS, keeping the largest piece as
    /// `cellID`, assigning new sequential IDs (`maxLabel + 1, ...`) to additional components (`>= 4 px`),
    /// and absorbing tiny `< 4 px` slivers into the nearest resulting component.
    func splitMaskCellAlongRuler(_ cellID: UInt32) {
        syncMaskLayersFromBundle()
        guard cellID > 0,
              let activeID = activeMaskLayer?.id,
              let idx = maskLayers.firstIndex(where: { $0.id == activeID }) else {
            flashStatus("No active mask layer")
            return
        }
        guard let r = ruler,
              hypot(Double(r.end.x - r.start.x), Double(r.end.y - r.start.y)) >= 1.0 else {
            flashStatus("Draw a Ruler line (R) across Cell #\(cellID) first")
            return
        }
        guard let bbox = tightBoundingBox(forCellID: cellID, allowStatsFastPath: false) else {
            flashStatus("Cell #\(cellID) not found in active mask")
            return
        }
        let expandedCheck = CGRect(
            x: CGFloat(bbox.minX) - 2.0,
            y: CGFloat(bbox.minY) - 2.0,
            width: CGFloat(bbox.maxX - bbox.minX + 1) + 4.0,
            height: CGFloat(bbox.maxY - bbox.minY + 1) + 4.0
        )
        guard Self.clipSegment(p0: r.start, p1: r.end, to: expandedCheck) != nil else {
            flashStatus("Draw a Ruler line (R) across Cell #\(cellID) first")
            return
        }

        let bw = bbox.maxX - bbox.minX + 1
        let bh = bbox.maxY - bbox.minY + 1
        guard bw > 0, bh > 0 else { return }

        let raw32 = rawMask32Plane(for: maskLayers[idx])
        let plane16 = maskLayers[idx].plane
        let fullW = raw32?.width ?? plane16.width
        let fullH = raw32?.height ?? plane16.height
        guard fullW > 0, fullH > 0 else { return }

        // Extract tight local binary mask of `cellID` (never touching neighboring cells!)
        var localMask = [UInt8](repeating: 0, count: bw * bh)
        if let raw32 {
            raw32.labels.withUnsafeBufferPointer { buf in
                guard let src = buf.baseAddress else { return }
                for ly in 0..<bh {
                    let srcRow = (bbox.minY + ly) * fullW + bbox.minX
                    let dstRow = ly * bw
                    for lx in 0..<bw where src[srcRow + lx] == cellID {
                        localMask[dstRow + lx] = 1
                    }
                }
            }
        } else if cellID <= UInt32(UInt16.max) {
            let target16 = UInt16(cellID)
            plane16.pixels.withUnsafeBufferPointer { buf in
                guard let src = buf.baseAddress else { return }
                for ly in 0..<bh {
                    let srcRow = (bbox.minY + ly) * fullW + bbox.minX
                    let dstRow = ly * bw
                    for lx in 0..<bw where src[srcRow + lx] == target16 {
                        localMask[dstRow + lx] = 1
                    }
                }
            }
        } else {
            return
        }

        // Extend ruler slightly past both endpoints so cuts stopping right at the membrane sever cleanly
        let rdx = Double(r.end.x - r.start.x)
        let rdy = Double(r.end.y - r.start.y)
        let rLen = hypot(rdx, rdy)
        let ux = rdx / rLen
        let uy = rdy / rLen
        let extendPx = max(3.0, min(8.0, hypot(Double(bw), Double(bh)) * 0.12))
        let extStart = CGPoint(
            x: CGFloat(Double(r.start.x) - ux * extendPx),
            y: CGFloat(Double(r.start.y) - uy * extendPx)
        )
        let extEnd = CGPoint(
            x: CGFloat(Double(r.end.x) + ux * extendPx),
            y: CGFloat(Double(r.end.y) + uy * extendPx)
        )
        let clipBox = CGRect(
            x: CGFloat(bbox.minX) - 2.0,
            y: CGFloat(bbox.minY) - 2.0,
            width: CGFloat(bw) + 4.0,
            height: CGFloat(bh) + 4.0
        )
        if let clipped = Self.clipSegment(p0: extStart, p1: extEnd, to: clipBox) {
            Self.rasterizeSealingCutLine(
                p0: clipped.start,
                p1: clipped.end,
                minX: bbox.minX,
                minY: bbox.minY,
                width: bw,
                height: bh,
                into: &localMask
            )
        }

        // 4-connected component BFS across remaining pixels of `cellID`
        var components: [[Int]] = []
        var queue: [Int] = []
        queue.reserveCapacity(min(bw * bh, 4096))
        for startIdx in 0..<(bw * bh) where localMask[startIdx] == 1 {
            localMask[startIdx] = 2
            queue.removeAll(keepingCapacity: true)
            queue.append(startIdx)
            var head = 0
            while head < queue.count {
                let cur = queue[head]
                head += 1
                let lx = cur % bw
                let ly = cur / bw
                if lx > 0, localMask[cur - 1] == 1 {
                    localMask[cur - 1] = 2
                    queue.append(cur - 1)
                }
                if lx + 1 < bw, localMask[cur + 1] == 1 {
                    localMask[cur + 1] = 2
                    queue.append(cur + 1)
                }
                if ly > 0, localMask[cur - bw] == 1 {
                    localMask[cur - bw] = 2
                    queue.append(cur - bw)
                }
                if ly + 1 < bh, localMask[cur + bw] == 1 {
                    localMask[cur + bw] = 2
                    queue.append(cur + bw)
                }
            }
            components.append(queue)
        }

        let majorComponents = components
            .filter { $0.count >= 4 }
            .sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return (a.first ?? 0) < (b.first ?? 0)
            }
        let sliverComponents = components.filter { $0.count < 4 }

        guard majorComponents.count >= 2 else {
            flashStatus("Draw the Ruler line (R) completely across Cell #\(cellID) to split it")
            return
        }

        let rawMaxLabel: UInt32 = raw32?.maxLabelID ?? UInt32(plane16.pixels.max() ?? 0)
        let reservedMax = max(rawMaxLabel, maskLayers[idx].excludedCellIDs.max() ?? 0)
        let extraNeeded = majorComponents.count - 1
        guard UInt64(reservedMax) + UInt64(extraNeeded) <= UInt64(UInt32.max) else {
            flashStatus("Active mask reached maximum 32-bit cell ID limit")
            return
        }

        var assignedIDs: [UInt32] = [cellID]
        var newIDs: [UInt32] = []
        newIDs.reserveCapacity(extraNeeded)
        for k in 1..<majorComponents.count {
            let nextID = reservedMax + UInt32(k)
            assignedIDs.append(nextID)
            newIDs.append(nextID)
        }

        var localAssigned = [UInt32](repeating: 0, count: bw * bh)
        var majorCentroids: [(x: Double, y: Double)] = []
        majorCentroids.reserveCapacity(majorComponents.count)
        for (k, comp) in majorComponents.enumerated() {
            let cid = assignedIDs[k]
            var sx = 0.0
            var sy = 0.0
            for idxLocal in comp {
                localAssigned[idxLocal] = cid
                sx += Double(idxLocal % bw)
                sy += Double(idxLocal / bw)
            }
            let inv = 1.0 / Double(max(1, comp.count))
            majorCentroids.append((sx * inv, sy * inv))
        }

        for sliver in sliverComponents where !sliver.isEmpty {
            var sx = 0.0
            var sy = 0.0
            for idxLocal in sliver {
                sx += Double(idxLocal % bw)
                sy += Double(idxLocal / bw)
            }
            let inv = 1.0 / Double(sliver.count)
            let cx = sx * inv
            let cy = sy * inv
            var bestK = 0
            var bestDist2 = Double.infinity
            for (k, mc) in majorCentroids.enumerated() {
                let ddx = mc.x - cx
                let ddy = mc.y - cy
                let d2 = ddx * ddx + ddy * ddy
                if d2 < bestDist2 {
                    bestDist2 = d2
                    bestK = k
                }
            }
            let targetCID = assignedIDs[bestK]
            for idxLocal in sliver {
                localAssigned[idxLocal] = targetCID
            }
        }

        let maxAssigned = newIDs.last ?? cellID
        recordUndo("Split Cell #\(cellID)")

        if raw32 != nil || maxAssigned > UInt32(UInt16.max) {
            var labels = raw32?.labels ?? plane16.pixels.map(UInt32.init)
            labels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for ly in 0..<bh {
                    let fullRow = (bbox.minY + ly) * fullW + bbox.minX
                    let localRow = ly * bw
                    for lx in 0..<bw where ptr[fullRow + lx] == cellID {
                        ptr[fullRow + lx] = localAssigned[localRow + lx]
                    }
                }
            }
            let updated32 = MaskPlane(
                url: raw32?.url ?? plane16.url,
                width: fullW,
                height: fullH,
                labels: labels,
                sourceFormat: raw32?.sourceFormat ?? "tiff16"
            )
            maskLayers[idx].plane = updated32.toUInt16TIFFPlane()
            maskLayers[idx].objectCount = updated32.uniqueCellCount
            if updated32.maxLabelID > UInt32(UInt16.max) {
                maskPlanes32ByID[activeID] = updated32
            } else {
                maskPlanes32ByID.removeValue(forKey: activeID)
            }
        } else {
            let target16 = UInt16(cellID)
            var pixels = plane16.pixels
            pixels.withUnsafeMutableBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for ly in 0..<bh {
                    let fullRow = (bbox.minY + ly) * fullW + bbox.minX
                    let localRow = ly * bw
                    for lx in 0..<bw where ptr[fullRow + lx] == target16 {
                        ptr[fullRow + lx] = UInt16(localAssigned[localRow + lx])
                    }
                }
            }
            let updatedPlane = TIFFPlane(
                url: plane16.url,
                metadata: plane16.metadata,
                pixels: pixels
            )
            maskLayers[idx].plane = updatedPlane
            maskLayers[idx].objectCount = DIPSInspector.countUniqueLabels(in: pixels)
            maskPlanes32ByID.removeValue(forKey: activeID)
        }

        maskLayers[idx].excludedCellIDs.remove(cellID)
        clearRuler(recordUndoHistory: false)
        setSelectedCell(id32: cellID)
        commitMaskLayerMutation(
            layerID: activeID,
            invalidateEffectiveCache: true,
            markDirty: true,
            clearStats: true,
            reattachActiveOverlay: true,
            rebindSpots: true,
            scheduleAutoSave: true,
            forceShowMasks: showMasks,
            refreshStats: lastMaskStats != nil || showMaskManager
        )
        let newDesc = newIDs.map { "#\($0)" }.joined(separator: " + ")
        flashStatus("Split Cell #\(cellID) into #\(cellID) + \(newDesc) (⌘Z to undo)")
    }

    private func tightBoundingBox(
        forCellID cellID: UInt32,
        allowStatsFastPath: Bool
    ) -> (minX: Int, minY: Int, maxX: Int, maxY: Int)? {
        guard cellID > 0 else { return nil }
        if allowStatsFastPath,
           let cached = lastMaskStats?.objects.first(where: { $0.id == cellID }) {
            let r = cached.bbox.standardized
            let minX = Int(floor(Double(r.minX)))
            let minY = Int(floor(Double(r.minY)))
            let maxX = max(minX, Int(ceil(Double(r.maxX))) - 1)
            let maxY = max(minY, Int(ceil(Double(r.maxY))) - 1)
            return (minX, minY, maxX, maxY)
        }
        guard let active = activeMaskLayer else { return nil }
        var minX = Int.max
        var minY = Int.max
        var maxX = Int.min
        var maxY = Int.min
        if let raw32 = rawMask32Plane(for: active) {
            let w = raw32.width
            let h = raw32.height
            raw32.labels.withUnsafeBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for y in 0..<h {
                    let row = y * w
                    for x in 0..<w where ptr[row + x] == cellID {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }
        } else if cellID <= UInt32(UInt16.max) {
            let target16 = UInt16(cellID)
            let w = active.plane.width
            let h = active.plane.height
            active.plane.pixels.withUnsafeBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for y in 0..<h {
                    let row = y * w
                    for x in 0..<w where ptr[row + x] == target16 {
                        if x < minX { minX = x }
                        if x > maxX { maxX = x }
                        if y < minY { minY = y }
                        if y > maxY { maxY = y }
                    }
                }
            }
        }
        guard minX <= maxX, minY <= maxY else { return nil }
        return (minX, minY, maxX, maxY)
    }

    private nonisolated static func clipSegment(
        p0: CGPoint,
        p1: CGPoint,
        to rect: CGRect
    ) -> (start: CGPoint, end: CGPoint)? {
        let dx = Double(p1.x - p0.x)
        let dy = Double(p1.y - p0.y)
        var t0 = 0.0
        var t1 = 1.0
        let p = [-dx, dx, -dy, dy]
        let q = [
            Double(p0.x - rect.minX),
            Double(rect.maxX - p0.x),
            Double(p0.y - rect.minY),
            Double(rect.maxY - p0.y),
        ]
        for i in 0..<4 {
            if abs(p[i]) < 1e-12 {
                if q[i] < 0 { return nil }
            } else {
                let t = q[i] / p[i]
                if p[i] < 0 {
                    if t > t1 { return nil }
                    if t > t0 { t0 = t }
                } else {
                    if t < t0 { return nil }
                    if t < t1 { t1 = t }
                }
            }
        }
        guard t0 <= t1 else { return nil }
        let cs = CGPoint(
            x: CGFloat(Double(p0.x) + t0 * dx),
            y: CGFloat(Double(p0.y) + t0 * dy)
        )
        let ce = CGPoint(
            x: CGFloat(Double(p0.x) + t1 * dx),
            y: CGFloat(Double(p0.y) + t1 * dy)
        )
        return (cs, ce)
    }

    private nonisolated static func rasterizeSealingCutLine(
        p0: CGPoint,
        p1: CGPoint,
        minX: Int,
        minY: Int,
        width bw: Int,
        height bh: Int,
        into localMask: inout [UInt8]
    ) {
        let x0 = Int(floor(Double(p0.x))) - minX
        let y0 = Int(floor(Double(p0.y))) - minY
        let x1 = Int(floor(Double(p1.x))) - minX
        let y1 = Int(floor(Double(p1.y))) - minY

        func clearPixel(_ lx: Int, _ ly: Int) {
            guard lx >= 0, lx < bw, ly >= 0, ly < bh else { return }
            localMask[ly * bw + lx] = 0
        }

        var x = x0
        var y = y0
        let dx = abs(x1 - x0)
        let sx = x0 < x1 ? 1 : -1
        let dy = -abs(y1 - y0)
        let sy = y0 < y1 ? 1 : -1
        var err = dx + dy

        clearPixel(x, y)
        var guardSteps = (dx - dy) * 2 + 8
        while (x != x1 || y != y1) && guardSteps > 0 {
            guardSteps -= 1
            let e2 = 2 * err
            let stepX = e2 >= dy
            let stepY = e2 <= dx
            if stepX && stepY {
                // Seal diagonal corner so neither 4- nor 8-connected paths can bridge the cut
                clearPixel(x + sx, y)
                err += dy + dx
                x += sx
                y += sy
            } else if stepX {
                err += dy
                x += sx
            } else if stepY {
                err += dx
                y += sy
            }
            clearPixel(x, y)
        }
    }

    func toggleMaskLayerVisibility(_ id: UUID) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        let effectivelyVisible = showMasks && maskLayers[idx].isVisible
        recordUndo(effectivelyVisible ? "Hide Mask Layer" : "Show Mask Layer")
        var needsReattach = false
        var activeChanged = false
        if !showMasks {
            // Global masks are off, so every layer appears hidden; clicking one layer's eye solo-reveals ONLY that layer.
            for i in maskLayers.indices {
                maskLayers[i].isVisible = (i == idx)
            }
            showMasks = true
            if activeMaskLayerID != id || bundle?.maskPlane == nil {
                activeChanged = (activeMaskLayerID != id)
                activeMaskLayerID = id
                needsReattach = true
            }
        } else {
            maskLayers[idx].isVisible.toggle()
            let anyVisible = maskLayers.contains(where: \.isVisible)
            if maskLayers[idx].isVisible {
                if bundle?.maskPlane == nil || activeMaskLayerID == nil {
                    activeChanged = (activeMaskLayerID != maskLayers[idx].id)
                    activeMaskLayerID = maskLayers[idx].id
                    needsReattach = true
                }
            } else if !anyVisible {
                showMasks = false
            }
        }
        commitMaskLayerMutation(
            layerID: id,
            invalidateEffectiveCache: false,
            clearStats: activeChanged,
            reattachActiveOverlay: needsReattach,
            rebindSpots: activeChanged,
            forceShowMasks: needsReattach ? true : nil,
            refreshStats: activeChanged && showMaskManager
        )
    }

    func renameMaskLayer(_ id: UUID, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        guard maskLayers[idx].name != trimmed else { return }
        recordUndo("Rename Mask Layer")
        maskLayers[idx].name = trimmed
        if activeMaskLayer?.id == id, let stats = lastMaskStats {
            let renamedObjects = stats.objects.map { obj in
                MaskObjectStat(
                    id: obj.id,
                    layerName: trimmed,
                    roiName: obj.roiName,
                    areaPx: obj.areaPx,
                    areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX,
                    centroidY: obj.centroidY,
                    bbox: obj.bbox,
                    perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity,
                    spotCount: obj.spotCount,
                    channels: obj.channels,
                    isFlagged: obj.isFlagged,
                    perimeterUm: obj.perimeterUm,
                    cellClass: obj.cellClass,
                    touchesBorder: obj.touchesBorder,
                    isPredictedClass: obj.isPredictedClass,
                    cellClassConfidence: obj.cellClassConfidence
                )
            }
            lastMaskStats = MaskStatsSummary(
                layerName: trimmed,
                scopeLabel: stats.scopeLabel,
                objectCount: stats.objectCount,
                totalAreaPx: stats.totalAreaPx,
                totalAreaUm2: stats.totalAreaUm2,
                objects: renamedObjects,
                channelLabels: stats.channelLabels,
                elapsedMs: stats.elapsedMs
            )
            if let b = bundle {
                let spotsForFP = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : []
                lastMaskStatsFingerprint = currentMaskStatsFingerprint(for: maskLayers[idx], bundle: b, spots: spotsForFP)
            }
        }
        commitMaskLayerMutation(layerID: id, invalidateEffectiveCache: false, clearStats: false, scheduleAutoSave: true)
    }

    func setMaskLayerColor(_ id: UUID, argb: UInt32) {
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        recordUndo("Change Mask Layer Color")
        maskLayers[idx].colorARGB = argb
        customColoredMaskLayerIDs.insert(id)
        if !maskLayers[idx].isVisible { maskLayers[idx].isVisible = true }
        if !showMasks { showMasks = true }
        commitMaskLayerMutation(layerID: id, invalidateEffectiveCache: false, clearStats: false, scheduleAutoSave: true)
    }

    func resetMaskLayerColorToPerCell(_ id: UUID) {
        guard maskLayers.contains(where: { $0.id == id }) else { return }
        guard customColoredMaskLayerIDs.contains(id) else {
            flashStatus("Already using per-cell rainbow colors")
            return
        }
        recordUndo("Reset Mask Layer Color")
        customColoredMaskLayerIDs.remove(id)
        commitMaskLayerMutation(layerID: id, invalidateEffectiveCache: false, clearStats: false)
        flashStatus("Restored per-cell rainbow colors")
    }

    func duplicateMaskLayer(_ id: UUID) {
        guard bundle?.isLabelMask != true,
              let layer = maskLayers.first(where: { $0.id == id }) else { return }
        let eff32 = effectiveMask32Plane(for: layer)
        let preserved32: MaskPlane? = (eff32?.maxLabelID ?? 0) > UInt32(UInt16.max) ? eff32 : nil
        let eff16 = eff32?.toUInt16TIFFPlane() ?? layer.effectivePlane()
        let count = eff32?.uniqueCellCount ?? layer.activeObjectCount
        let newName = layer.excludedCellIDs.isEmpty ? "\(layer.name) Copy" : "\(layer.name) (Cleaned)"
        let survivingClasses = layer.cellClasses.filter { !layer.excludedCellIDs.contains($0.key) }
        let survivingPredictedIDs = layer.predictedCellIDs.filter { survivingClasses[$0] != nil }
        let survivingPredictedConfs = layer.predictedCellConfidences.filter { survivingPredictedIDs.contains($0.key) }
        addMaskLayer(
            plane: eff16,
            name: newName,
            source: layer.source,
            url: nil,
            objectCount: count,
            roiScopeLabel: layer.roiScopeLabel,
            modelLabel: layer.modelLabel,
            mode: .addNewLayer,
            mask32: preserved32,
            cellClasses: survivingClasses,
            predictedCellIDs: survivingPredictedIDs,
            predictedCellConfidences: survivingPredictedConfs
        )
    }

    func removeMaskLayer(_ id: UUID, persistDismissedPaths: Bool = true, undoActionName: String = "Remove Mask Layer") {
        if bundle?.isLabelMask == true {
            flashStatus("Cannot remove the primary mask from a standalone label mask file")
            return
        }
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        let removedLayer = maskLayers[idx]
        let matchesSpatialA: Bool = {
            if removedLayer.source == .spatial || removedLayer.name == "Spatial Mask A" {
                return true
            }
            if let layerPath = removedLayer.url?.standardizedFileURL.path,
               let spatialPath = spatialMaskA?.url.standardizedFileURL.path,
               layerPath == spatialPath {
                return true
            }
            return false
        }()

        recordUndo(undoActionName)
        let wasActive = (activeMaskLayer?.id == id)
        if let stdPath = removedLayer.url?.standardizedFileURL.path {
            removedMaskLayerPaths.insert(stdPath)
        }
        if matchesSpatialA {
            if let spatialPath = spatialMaskA?.url.standardizedFileURL.path {
                removedMaskLayerPaths.insert(spatialPath)
            }
            spatialMaskA = nil
            spatialMaskAId = nil
            showDualMaskOverlay = false
            spatialMaskGeneration += 1
            refreshSpatialMaskDiffStaleState()
        }
        maskLayers.removeAll { $0.id == id }
        maskPlanes32ByID.removeValue(forKey: id)
        customColoredMaskLayerIDs.remove(id)
        dirtyMaskLayerIDs.remove(id)
        clearPhenotypeState(forLayerID: id)
        pruneCellCounterMaskHistory { $0.layerID == id }
        let switchedCounterToPoints = maskLayers.isEmpty && isCellCounterMode && cellCounterTarget == .masks
        if maskLayers.isEmpty {
            activeMaskLayerID = nil
            if switchedCounterToPoints {
                cellCounterTarget = .points
                showManagedROIs = true
            }
            clearMaskPlane()
            commitMaskLayerMutation(layerID: id, scheduleAutoSave: true)
        } else if wasActive, let next = maskLayers.first(where: \.isVisible) ?? maskLayers.first {
            activeMaskLayerID = next.id
            if !maskLayers.contains(where: \.isVisible) {
                showMasks = false
            }
            setSelectedCell(id32: nil)
            commitMaskLayerMutation(
                layerID: id, reattachActiveOverlay: true, rebindSpots: true,
                scheduleAutoSave: true, forceShowMasks: false, refreshStats: showMaskManager
            )
        } else {
            if !maskLayers.contains(where: \.isVisible) {
                showMasks = false
            }
            commitMaskLayerMutation(layerID: id, clearStats: false, scheduleAutoSave: true)
        }
        if persistDismissedPaths {
            persistDismissedMaskPaths()
        }
        let counterSuffix = switchedCounterToPoints ? " · Cell Counter switched to Points" : ""
        flashStatus("Removed \"\(removedLayer.name)\" from view\(counterSuffix) (⌘Z to undo)")
    }

    /// Removes a mask layer AND moves its underlying mask file on disk to the macOS Trash
    /// (recoverable from Finder Trash). Protected upstream files should be confirmed in the UI first.
    func trashMaskLayerFile(_ id: UUID) {
        if bundle?.isLabelMask == true {
            flashStatus("Cannot delete the primary mask from a standalone label mask file")
            return
        }
        guard let idx = maskLayers.firstIndex(where: { $0.id == id }) else { return }
        let layer = maskLayers[idx]
        let fileURL = layer.url
        removeMaskLayer(
            id,
            persistDismissedPaths: fileURL == nil,
            undoActionName: fileURL != nil ? "Trash Mask Layer" : "Remove Mask Layer"
        )

        guard let fileURL else { return }
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            unDismissMaskURL(fileURL)
            persistDismissedMaskPaths()
            return
        }
        do {
            _ = try trashMaskFileWithCurationAndRecord(fileURL)
            unDismissMaskURL(fileURL)
            persistDismissedMaskPaths()
            flashStatus("Moved \"\(layer.name)\" to Trash (⌘Z to undo)")
        } catch {
            persistDismissedMaskPaths()
            flashStatus("Removed from view, but could not trash file: \(error.localizedDescription)")
        }
    }

    /// Batch-removes multiple mask layers in ONE atomic undo step (`⌘Z` restores every removed layer
    /// and any trashed `_fieldglass_masks/` sidecars via `TrashedMaskFileLedger`).
    /// When `trashGeneratedFiles` is true, ONLY non-protected Fieldglass-generated sidecars in
    /// `_fieldglass_masks/` are moved to macOS Trash — protected upstream/external files are safely
    /// removed from view only and never touched on disk.
    func removeMaskLayers(_ ids: Set<UUID>, trashGeneratedFiles: Bool) {
        if bundle?.isLabelMask == true {
            flashStatus("Cannot remove the primary mask from a standalone label mask file")
            return
        }
        let targets = maskLayers.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return }
        if targets.count == 1, let single = targets.first {
            if trashGeneratedFiles && !isProtectedMaskLayer(single) && single.url != nil {
                trashMaskLayerFile(single.id)
            } else {
                removeMaskLayer(single.id)
            }
            return
        }

        let targetIDs = Set(targets.map(\.id))
        let hasGeneratedToTrash = trashGeneratedFiles && targets.contains { !isProtectedMaskLayer($0) && $0.url != nil }
        let undoTitle = hasGeneratedToTrash
            ? "Trash \(targets.count) Mask Layers"
            : "Remove \(targets.count) Mask Layers"
        recordUndo(undoTitle)

        let fm = FileManager.default
        let wasActiveRemoved = activeMaskLayer.map { targetIDs.contains($0.id) } ?? false
        var spatialRemoved = false
        var urlsToTrash: [URL] = []
        var protectedKeptPaths = Set<String>()

        for layer in targets {
            let matchesSpatialA: Bool = {
                if layer.source == .spatial || layer.name == "Spatial Mask A" { return true }
                if let layerPath = layer.url?.standardizedFileURL.path,
                   let spatialPath = spatialMaskA?.url.standardizedFileURL.path,
                   layerPath == spatialPath { return true }
                return false
            }()
            if matchesSpatialA {
                spatialRemoved = true
                if let spatialPath = spatialMaskA?.url.standardizedFileURL.path {
                    removedMaskLayerPaths.insert(spatialPath)
                }
            }
            if let url = layer.url {
                let isProtected = isProtectedMaskLayer(layer)
                let shouldTrash = trashGeneratedFiles && !isProtected
                if shouldTrash {
                    urlsToTrash.append(url)
                } else {
                    let stdPath = url.standardizedFileURL.path
                    removedMaskLayerPaths.insert(stdPath)
                    if trashGeneratedFiles && isProtected && fm.fileExists(atPath: url.path) {
                        protectedKeptPaths.insert(stdPath)
                    }
                }
            }
        }

        if spatialRemoved {
            spatialMaskA = nil
            spatialMaskAId = nil
            showDualMaskOverlay = false
            spatialMaskGeneration += 1
            refreshSpatialMaskDiffStaleState()
        }

        maskLayers.removeAll { targetIDs.contains($0.id) }
        for id in targetIDs {
            maskPlanes32ByID.removeValue(forKey: id)
            effectiveMask32Cache.removeValue(forKey: id)
            effectiveMask16Cache.removeValue(forKey: id)
            customColoredMaskLayerIDs.remove(id)
            dirtyMaskLayerIDs.remove(id)
            clearPhenotypeState(forLayerID: id)
        }
        pruneCellCounterMaskHistory { targetIDs.contains($0.layerID) }

        let switchedCounterToPoints = maskLayers.isEmpty && isCellCounterMode && cellCounterTarget == .masks
        if maskLayers.isEmpty {
            activeMaskLayerID = nil
            if switchedCounterToPoints {
                cellCounterTarget = .points
                showManagedROIs = true
            }
            clearMaskPlane()
            commitMaskLayerMutation(scheduleAutoSave: true)
        } else if wasActiveRemoved, let next = maskLayers.first(where: \.isVisible) ?? maskLayers.first {
            activeMaskLayerID = next.id
            if !maskLayers.contains(where: \.isVisible) {
                showMasks = false
            }
            setSelectedCell(id32: nil)
            commitMaskLayerMutation(
                layerID: next.id, reattachActiveOverlay: true, rebindSpots: true,
                scheduleAutoSave: true, forceShowMasks: false, refreshStats: showMaskManager
            )
        } else {
            if !maskLayers.contains(where: \.isVisible) {
                showMasks = false
            }
            commitMaskLayerMutation(clearStats: false, scheduleAutoSave: true)
        }

        var trashedCount = 0
        var failedTrashCount = 0
        for fileURL in urlsToTrash {
            guard fm.fileExists(atPath: fileURL.path) else {
                unDismissMaskURL(fileURL)
                continue
            }
            do {
                if try trashMaskFileWithCurationAndRecord(fileURL) {
                    trashedCount += 1
                }
                unDismissMaskURL(fileURL)
            } catch {
                failedTrashCount += 1
                removedMaskLayerPaths.insert(fileURL.standardizedFileURL.path)
            }
        }
        persistDismissedMaskPaths()

        let counterSuffix = switchedCounterToPoints ? " · Cell Counter switched to Points" : ""
        let protectedKeptCount = protectedKeptPaths.count
        if trashGeneratedFiles && (trashedCount > 0 || failedTrashCount > 0 || protectedKeptCount > 0) {
            if trashedCount == targets.count && failedTrashCount == 0 && protectedKeptCount == 0 {
                flashStatus("Moved \(trashedCount) mask file\(trashedCount == 1 ? "" : "s") to Trash\(counterSuffix) (⌘Z to undo)")
            } else {
                var details: [String] = []
                if trashedCount > 0 {
                    details.append("\(trashedCount) file\(trashedCount == 1 ? "" : "s") moved to Trash")
                }
                if protectedKeptCount > 0 {
                    details.append("\(protectedKeptCount) protected kept on disk")
                }
                if failedTrashCount > 0 {
                    details.append("\(failedTrashCount) could not be trashed")
                }
                flashStatus("Removed \(targets.count) masks (\(details.joined(separator: ", "))\(counterSuffix) · ⌘Z to undo)")
            }
        } else {
            flashStatus("Removed \(targets.count) mask layer\(targets.count == 1 ? "" : "s") from view\(counterSuffix) (⌘Z to undo)")
        }
    }

    func clearAllMaskLayers() {
        if bundle?.isLabelMask == true {
            flashStatus("Cannot clear the primary mask from a standalone label mask file")
            return
        }
        syncMaskLayersFromBundle()
        let count = maskLayers.count
        let hadSpatialA = (spatialMaskA != nil || spatialMaskAId != nil || showDualMaskOverlay)
        guard count > 0 || hadSpatialA || bundle?.hasMaskOverlay == true else { return }

        recordUndo("Clear All Masks")
        for layer in maskLayers {
            if let stdPath = layer.url?.standardizedFileURL.path {
                removedMaskLayerPaths.insert(stdPath)
            }
        }
        if let spatialPath = spatialMaskA?.url.standardizedFileURL.path {
            removedMaskLayerPaths.insert(spatialPath)
        }
        maskLayers.removeAll()
        maskPlanes32ByID.removeAll()
        effectiveMask32Cache.removeAll()
        effectiveMask16Cache.removeAll()
        customColoredMaskLayerIDs.removeAll()
        dirtyMaskLayerIDs.removeAll()
        clearAllPhenotypeState()
        clearCellCounterMaskHistory()
        activeMaskLayerID = nil
        let switchedCounterToPoints = isCellCounterMode && cellCounterTarget == .masks
        if switchedCounterToPoints {
            cellCounterTarget = .points
            showManagedROIs = true
        }
        if hadSpatialA {
            spatialMaskA = nil
            spatialMaskAId = nil
            showDualMaskOverlay = false
            spatialMaskGeneration += 1
            refreshSpatialMaskDiffStaleState()
        }
        clearMaskPlane()
        persistDismissedMaskPaths()
        commitMaskLayerMutation(scheduleAutoSave: true)
        let removedCount = max(count, 1)
        let counterSuffix = switchedCounterToPoints ? " · Cell Counter switched to Points" : ""
        flashStatus("Cleared \(removedCount) mask layer\(removedCount == 1 ? "" : "s") from view\(counterSuffix) (⌘Z to undo)")
    }

    func mergeMaskLayerIntoActive(_ layerID: UUID) {
        guard let incoming = maskLayers.first(where: { $0.id == layerID }) else { return }
        guard let activeID = activeMaskLayer?.id,
              activeID != layerID,
              let activeIdx = maskLayers.firstIndex(where: { $0.id == activeID }) else {
            flashStatus("Select a different active mask layer to merge into")
            return
        }
        mergePlanesIntoActiveLayer(
            activeIndex: activeIdx,
            incomingPlane: incoming.effectivePlane(),
            incomingMask32: effectiveMask32Plane(for: incoming),
            undoActionName: "Merge Mask Layer",
            forceShowMasks: showMasks,
            statusMessage: { activeName, totalCount in
                "Merged “\(incoming.name)” into “\(activeName)” (\(Fmt.grouped(totalCount)) objects total)"
            }
        )
    }

    func presentImportMaskLayerPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import Segmentation Mask Layer (*_mask.tif)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.tiff]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            attachMaskOverlay(from: url, mode: .addNewLayer, source: .imported)
        }
    }

    func saveMaskLayer(_ id: UUID) {
        guard let layer = maskLayers.first(where: { $0.id == id }) else { return }
        let effectiveMask32 = effectiveMask32Plane(for: layer)
        let needs32Bit = (effectiveMask32?.maxLabelID ?? 0) > UInt32(UInt16.max)
        if !needs32Bit && layer.activeObjectCount > Int(UInt16.max) {
            errorMessage = "Mask “\(layer.name)” has \(Fmt.grouped(layer.activeObjectCount)) objects (>65,535) and cannot be saved losslessly as 16-bit TIFF without merging labels."
            return
        }
        let panel = NSSavePanel()
        panel.title = needs32Bit ? "Save Segmentation Mask Layer (32-bit Label TIFF)" : "Save Segmentation Mask Layer (16-bit Label TIFF)"
        let safe = layer.name.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
        panel.nameFieldStringValue = "\(bundle?.title ?? "Fieldglass")_\(safe)_mask.tif"
        panel.allowedContentTypes = [.tiff]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try Self.writeEffectiveLabelTIFF(
                for: layer,
                mask32: rawMask32Plane(for: layer),
                physicalSizeXUm: bundle?.hasValidCalibration == true ? bundle?.physicalSizeXUm : nil,
                physicalSizeYUm: bundle?.hasValidCalibration == true ? bundle?.effectivePhysicalSizeYUm : nil,
                to: dest
            )
            if let idx = maskLayers.firstIndex(where: { $0.id == id }) {
                maskLayers[idx].url = dest
                recordKnownFGMaskURL(dest)
                dirtyMaskLayerIDs.remove(id)
            }
            if unDismissMaskURL(dest) {
                persistDismissedMaskPaths()
            }
            flashStatus("Saved \(needs32Bit ? "32-bit " : "")mask “\(layer.name)” → \(dest.lastPathComponent)")
        } catch {
            errorMessage = "Mask save failed: \(error.localizedDescription)"
        }
    }

    /// Writes a lossless 32-bit UInt32 TIFF when `mask32` (after applying `layer.excludedCellIDs`) has labels >65,535,
    /// otherwise writes a lossless 16-bit UInt16 label TIFF.
    nonisolated static func writeEffectiveLabelTIFF(
        for layer: SegmentationMaskLayer,
        mask32: MaskPlane?,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        if let raw32 = mask32 {
            let eff32 = effectiveMask32Plane(from: raw32, excludedCellIDs: layer.excludedCellIDs)
            if eff32.maxLabelID > UInt32(UInt16.max) {
                try FieldglassProjectSession.writeUInt32LabelTIFF(
                    labels: eff32.labels,
                    width: eff32.width,
                    height: eff32.height,
                    physicalSizeXUm: physicalSizeXUm,
                    physicalSizeYUm: physicalSizeYUm ?? physicalSizeXUm,
                    to: dest
                )
                return
            }
            try writeUint16LabelTIFF(
                plane: eff32.toUInt16TIFFPlane(),
                physicalSizeXUm: physicalSizeXUm,
                physicalSizeYUm: physicalSizeYUm,
                to: dest
            )
            return
        }
        try writeUint16LabelTIFF(
            plane: layer.effectivePlane(),
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            to: dest
        )
    }

    /// Writes raw (un-excluded) label pixels for auto-saved sidecars so non-destructive cell hides remain restorable.
    nonisolated static func writeRawLabelTIFF(
        for layer: SegmentationMaskLayer,
        mask32: MaskPlane?,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        if let raw32 = mask32 {
            try writeLabelTIFF(
                maskPlane: raw32,
                physicalSizeXUm: physicalSizeXUm,
                physicalSizeYUm: physicalSizeYUm,
                to: dest
            )
            return
        }
        try writeUint16LabelTIFF(
            plane: layer.plane,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            to: dest
        )
    }

    nonisolated static func writeLabelTIFF(
        maskPlane: MaskPlane,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        if maskPlane.maxLabelID > UInt32(UInt16.max) {
            try writeUint32LabelTIFF(
                labels: maskPlane.labels,
                width: maskPlane.width,
                height: maskPlane.height,
                physicalSizeXUm: physicalSizeXUm,
                physicalSizeYUm: physicalSizeYUm,
                to: dest
            )
            return
        }
        try writeUint16LabelTIFF(
            plane: maskPlane.toUInt16TIFFPlane(),
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            to: dest
        )
    }

    nonisolated static func writeUint16LabelTIFF(
        plane: TIFFPlane,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        let ch = LoadedChannel(
            index: 0, label: "Mask", wavelengthNm: nil, plane: plane,
            stats: HistogramMath.computeStats(pixels: plane.pixels),
            rawSiblingURL: nil, rawPlane: nil,
            display: ChannelDisplaySettings(blackPoint: 0, whitePoint: 65535, gamma: 1.0, tint: .gray, lut: .grayscale)
        )
        let b = ChannelBundle(
            title: dest.lastPathComponent,
            sourceDirectory: dest.deletingLastPathComponent(),
            width: plane.width, height: plane.height,
            channels: [ch],
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm ?? physicalSizeXUm,
            isLabelMask: true,
            maskCellCount: DIPSInspector.countUniqueLabels(in: plane.pixels)
        )
        try HeadlessExporter.writeRaw16BitTIFF(bundle: b, to: dest, showRaw: false, preserveAllChannels: true)
    }

    /// Writes a lossless uncompressed 32-bit unsigned integer (`UInt32`) classic TIFF for label masks exceeding 65,535 objects.
    nonisolated static func writeUint32LabelTIFF(
        labels: [UInt32],
        width: Int,
        height: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        to dest: URL
    ) throws {
        let pixelCount = width * height
        guard width > 0, height > 0, labels.count >= pixelCount else {
            throw FieldglassError.exportFailed("Invalid 32-bit mask dimensions (\(width)×\(height)).")
        }
        let stripByteCount = UInt64(pixelCount) * 4
        guard stripByteCount < 3_900_000_000 else {
            throw FieldglassError.exportFailed("32-bit label mask (\(width)×\(height)) exceeds the 4 GB classic TIFF limit.")
        }

        let hasCal = (physicalSizeXUm ?? 0) > 0
        let descStr: String? = hasCal ? "ImageJ=1.54f\nunit=um\n" : nil
        let descBytes: Data? = descStr.map { Data(($0 + "\0").utf8) }

        var entryCount: UInt16 = 11 // standard uncompressed uint32 TIFF tags
        if hasCal { entryCount += 3 } // XResolution, YResolution, ResolutionUnit
        if descBytes != nil { entryCount += 1 }

        let headerSize = 8
        let ifdOffset: UInt32 = UInt32(headerSize)
        let ifdSize = 2 + Int(entryCount) * 12 + 4
        var cursor = headerSize + ifdSize

        let xResOffset = UInt32(cursor)
        if hasCal { cursor += 8 }
        let yResOffset = UInt32(cursor)
        if hasCal { cursor += 8 }
        let descOffset = UInt32(cursor)
        if let descBytes { cursor += descBytes.count }
        if cursor % 4 != 0 { cursor += 4 - (cursor % 4) }
        let pixelDataOffset = UInt32(cursor)

        var out = Data(capacity: Int(pixelDataOffset) + Int(stripByteCount))
        func appendU16(_ v: UInt16) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 2)) }
        func appendU32(_ v: UInt32) { var le = v.littleEndian; out.append(Data(bytes: &le, count: 4)) }
        func appendTag(_ tag: UInt16, type: UInt16, count: UInt32, value: UInt32) {
            appendU16(tag); appendU16(type); appendU32(count); appendU32(value)
        }

        // Little-endian classic TIFF header
        out.append(contentsOf: [0x49, 0x49]) // "II"
        appendU16(42)
        appendU32(ifdOffset)

        // IFD entries MUST be strictly sorted by ascending tag ID.
        appendU16(entryCount)
        appendTag(256, type: 4, count: 1, value: UInt32(width))             // ImageWidth
        appendTag(257, type: 4, count: 1, value: UInt32(height))            // ImageLength
        appendTag(258, type: 3, count: 1, value: 32)                        // BitsPerSample = 32
        appendTag(259, type: 3, count: 1, value: 1)                         // Compression = None
        appendTag(262, type: 3, count: 1, value: 1)                         // Photometric = MinIsBlack
        if let descBytes {
            appendTag(270, type: 2, count: UInt32(descBytes.count), value: descOffset) // ImageDescription
        }
        appendTag(273, type: 4, count: 1, value: pixelDataOffset)           // StripOffsets
        appendTag(277, type: 3, count: 1, value: 1)                         // SamplesPerPixel = 1
        appendTag(278, type: 4, count: 1, value: UInt32(height))            // RowsPerStrip
        appendTag(279, type: 4, count: 1, value: UInt32(stripByteCount))    // StripByteCounts
        if hasCal {
            appendTag(282, type: 5, count: 1, value: xResOffset)            // XResolution
            appendTag(283, type: 5, count: 1, value: yResOffset)            // YResolution
        }
        appendTag(284, type: 3, count: 1, value: 1)                         // PlanarConfiguration = Chunky
        if hasCal {
            appendTag(296, type: 3, count: 1, value: 1)                     // ResolutionUnit = None (ImageJ µm)
        }
        appendTag(339, type: 3, count: 1, value: 1)                         // SampleFormat = Unsigned Integer
        appendU32(0)                                                        // Next IFD = 0

        if let um = physicalSizeXUm, um > 0 {
            let yUm = (physicalSizeYUm ?? 0) > 0 ? physicalSizeYUm! : um
            let denom: UInt32 = 1_000_000
            let xNumer = UInt32(min(Double(UInt32.max), max(1.0, ((1.0 / um) * Double(denom)).rounded())))
            let yNumer = UInt32(min(Double(UInt32.max), max(1.0, ((1.0 / yUm) * Double(denom)).rounded())))
            appendU32(xNumer); appendU32(denom)
            appendU32(yNumer); appendU32(denom)
        }
        if let descBytes { out.append(descBytes) }
        while out.count < Int(pixelDataOffset) { out.append(0) }

        labels.prefix(pixelCount).withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                out.append(contentsOf: UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: Int(stripByteCount)))
            }
        }
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try out.write(to: dest, options: .atomic)
    }

    // MARK: Direct Mask Object Quantification (NO ROI conversion required!)

    func resolveROIsForScope(_ scope: ROIRunScope) -> (rois: [ImageJROI], label: String) {
        switch scope {
        case .fullImage:
            return ([], "Full Image")
        case .activeRegion:
            if let ctx = activeRegionContext {
                if let rid = ctx.roiID, let roi = managedROIs.first(where: { $0.id == rid }) {
                    return ([roi], "ROI: \(roi.name)")
                }
                return ([ImageJROI.rectangle(name: ctx.title, rect: ctx.rect)], ctx.title)
            }
            return ([], "Full Image")
        case .selectedROIs:
            let sel = managedROIs.filter { $0.isVisible && (selectedROIIDs.contains($0.id) || $0.id == selectedROIID) }
            if !sel.isEmpty {
                return (sel, sel.count == 1 ? "ROI: \(sel[0].name)" : "\(sel.count) Selected ROIs")
            }
            return resolveROIsForScope(.activeRegion)
        case .allManagedROIs:
            let vis = managedROIs.filter(\.isVisible)
            let list = vis.isEmpty ? managedROIs : vis
            if !list.isEmpty {
                return (list, "All \(list.count) ROIs")
            }
            return ([], "Full Image")
        }
    }

    func resolveROIGeometries(for scope: ROIRunScope) -> [ROIScopeGeometry] {
        guard let b = bundle else { return [] }
        let resolved = resolveROIsForScope(scope)
        return resolved.rois.compactMap { ROIScopeGeometry.from(roi: $0, imageWidth: b.width, imageHeight: b.height) }
    }

    func extractActiveMaskStats(scope: ROIRunScope? = nil) {
        guard let b = bundle else { return }
        if isDepthColorProjectionActive {
            warnDepthColorQuantificationBlocked()
            lastMaskStats = nil
            return
        }
        syncMaskLayersFromBundle()
        let activeScope = scope ?? maskStatsScope
        maskStatsScope = activeScope
        let layer = activeMaskLayer
        let maskPlane32: MaskPlane? = layer.flatMap { rawMask32Plane(for: $0) }
            ?? (maskLayers.isEmpty ? activeMask32Plane(for: b) : nil)
        let maskPlane: TIFFPlane? = layer?.plane ?? (b.isLabelMask ? b.channels.first?.plane : b.maskPlane)
        guard maskPlane32 != nil || maskPlane != nil else {
            flashStatus("No segmentation mask loaded — run Cellpose/SAM or import a *_mask.tif first")
            return
        }
        let layerID = layer?.id
        let layerName = layer?.name ?? "Primary Mask"
        let excludedIDs = layer?.excludedCellIDs ?? []
        let flaggedIDs = layer?.flaggedCellIDs ?? []
        let activeCellClasses = layer?.cellClasses ?? [:]
        let activePredictedIDs = layer?.predictedCellIDs ?? []
        let activePredictedConfs = layer?.predictedCellConfidences ?? [:]
        let counterNamesSnap = counterClassNames
        let resolved = resolveROIsForScope(activeScope)
        let rawFlag = showRaw
        let spots = effectiveSpotiflow != nil ? filteredSpotiflowSpots(ignoringImageSync: true) : nil
        let startPixelGen = imagePixelGeneration
        let statsFingerprint: String? = layer.map {
            currentMaskStatsFingerprint(for: $0, bundle: b, spots: spots ?? [])
        }
        let token = loadToken
        maskStatsRequestToken += 1
        let reqToken = maskStatsRequestToken
        isExtractingMaskStats = true

        let bgMeans: [Int: Double]? = hasBackgroundROI ? backgroundMeanByChannel : nil

        Task { [weak self] in
            let summary = await Task.detached(priority: .userInitiated) {
                if let maskPlane32 {
                    return MaskStatsEngine.extract(
                        maskPlane32: maskPlane32,
                        layerName: layerName,
                        bundle: b,
                        showRaw: rawFlag,
                        scopeROIs: resolved.rois,
                        scopeLabel: resolved.label,
                        spots: spots,
                        excludedIDs: excludedIDs,
                        flaggedIDs: flaggedIDs,
                        backgroundMeanByChannel: bgMeans,
                        cellClasses: activeCellClasses,
                        counterClassNames: counterNamesSnap,
                        predictedCellIDs: activePredictedIDs,
                        predictedCellConfidences: activePredictedConfs
                    )
                }
                return MaskStatsEngine.extract(
                    maskPlane: maskPlane!,
                    layerName: layerName,
                    bundle: b,
                    showRaw: rawFlag,
                    scopeROIs: resolved.rois,
                    scopeLabel: resolved.label,
                    spots: spots,
                    excludedIDs: excludedIDs,
                    flaggedIDs: flaggedIDs,
                    backgroundMeanByChannel: bgMeans,
                    cellClasses: activeCellClasses,
                    counterClassNames: counterNamesSnap,
                    predictedCellIDs: activePredictedIDs,
                    predictedCellConfidences: activePredictedConfs
                )
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token, self.maskStatsRequestToken == reqToken else { return }
                self.isExtractingMaskStats = false
                guard self.imagePixelGeneration == startPixelGen else { return }
                let annotatedSummary: MaskStatsSummary = {
                    guard let layerID,
                          let currentLayer = self.maskLayers.first(where: { $0.id == layerID }) else {
                        return summary
                    }
                    return self.syncingPhenotypeAnnotations(in: summary, for: currentLayer)
                }()
                self.lastMaskStats = annotatedSummary
                self.lastMaskStatsFingerprint = statsFingerprint
                self.flashStatus(String(format: "Extracted stats for %@ objects (%.0f ms)", Fmt.grouped(annotatedSummary.objectCount), annotatedSummary.elapsedMs))
            }
        }
    }

    private func buildMaskStatsExportSummary(objects: [MaskObjectStat]?) -> MaskStatsSummary? {
        guard let stats = lastMaskStats else { return nil }
        let rawList = objects ?? stats.objects
        guard !rawList.isEmpty else { return nil }
        let activeLayer = activeMaskLayer
        let activeClasses = activeLayer?.cellClasses ?? [:]
        let predictedSet = activeLayer?.predictedCellIDs ?? []
        let predConfs = activeLayer?.predictedCellConfidences ?? [:]
        let predsByID = activeLayer.flatMap { cellPredictionsByLayer[$0.id] } ?? [:]
        let list: [MaskObjectStat] = {
            let needsClassSync = !activeClasses.isEmpty
                || !predictedSet.isEmpty
                || rawList.contains { $0.cellClass != nil || $0.isPredictedClass || $0.cellClassConfidence != nil }
            guard needsClassSync else { return rawList }
            return rawList.map { obj in
                let resolved = activeClasses[obj.id].map { counterClassName(for: $0) }
                let isPred = (resolved != nil) && predictedSet.contains(obj.id)
                let conf: Double? = isPred ? (predsByID[obj.id]?.confidence ?? predConfs[obj.id]) : nil
                guard resolved != obj.cellClass
                    || isPred != obj.isPredictedClass
                    || conf != obj.cellClassConfidence else { return obj }
                return MaskObjectStat(
                    id: obj.id,
                    layerName: obj.layerName,
                    roiName: obj.roiName,
                    areaPx: obj.areaPx,
                    areaUm2: obj.areaUm2,
                    centroidX: obj.centroidX,
                    centroidY: obj.centroidY,
                    bbox: obj.bbox,
                    perimeterPx: obj.perimeterPx,
                    circularity: obj.circularity,
                    spotCount: obj.spotCount,
                    channels: obj.channels,
                    isFlagged: obj.isFlagged,
                    perimeterUm: obj.perimeterUm,
                    cellClass: resolved,
                    touchesBorder: obj.touchesBorder,
                    isPredictedClass: isPred,
                    cellClassConfidence: conf
                )
            }
        }()
        if objects == nil && list == stats.objects { return stats }
        let totalPx = list.reduce(0) { $0 + $1.areaPx }
        let umAreas = list.compactMap(\.areaUm2)
        let totalUm2: Double? = umAreas.count == list.count ? umAreas.reduce(0, +) : nil
        return MaskStatsSummary(
            layerName: stats.layerName,
            scopeLabel: stats.scopeLabel,
            objectCount: list.count,
            totalAreaPx: totalPx,
            totalAreaUm2: totalUm2,
            objects: list,
            channelLabels: stats.channelLabels,
            elapsedMs: stats.elapsedMs
        )
    }

    func copyMaskStatsTSV(objects: [MaskObjectStat]? = nil) {
        guard let summary = buildMaskStatsExportSummary(objects: objects) else {
            flashStatus("No visible mask objects to copy")
            return
        }
        let tsv = MaskStatsEngine.formatTable(summary, delimiter: "\t")
        let isSubset = (lastMaskStats.map { summary.objectCount < $0.objectCount } ?? false)
        let prefix = isSubset ? "Copied \(Fmt.grouped(summary.objectCount)) filtered" : "Copied \(Fmt.grouped(summary.objectCount))"
        ClipboardAndSaveHelper.copyText(tsv, status: "\(prefix) mask object stats (TSV)", model: self)
    }

    func exportMaskStatsCSV(objects: [MaskObjectStat]? = nil) {
        guard let summary = buildMaskStatsExportSummary(objects: objects) else {
            flashStatus("No visible mask objects to export")
            return
        }
        let isSubset = (lastMaskStats.map { summary.objectCount < $0.objectCount } ?? false)
        let safeLayer = FilenameSlugifier.slug(from: summary.layerName, fallback: "mask")
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: isSubset ? "Export Filtered Mask Object Statistics (CSV)" : "Export Mask Object Statistics (CSV)",
            defaultFilename: "\(bundle?.title ?? "Fieldglass")_\(safeLayer)\(isSubset ? "_filtered" : "")_stats.csv",
            allowedContentTypes: [.commaSeparatedText],
            content: MaskStatsEngine.formatTable(summary, delimiter: ","),
            successStatus: { dest in
                "Exported \(Fmt.grouped(summary.objectCount)) objects to \(dest.lastPathComponent)"
            },
            model: self
        )
    }

    func zoomToMaskObject(_ obj: MaskObjectStat) {
        setSelectedCell(id32: obj.id)
        let pad = max(24.0, max(obj.bbox.width, obj.bbox.height) * 0.9)
        let targetW = max(48.0, obj.bbox.width + pad * 2)
        let targetH = max(48.0, obj.bbox.height + pad * 2)
        let vp = contentPixelSize
        if vp.width > 0 && vp.height > 0 {
            let newScale = min(16.0, max(0.5, min(Double(vp.width) / targetW, Double(vp.height) / targetH)))
            focus(onImage: CGPoint(x: obj.centroidX, y: obj.centroidY), atScale: newScale)
        } else {
            focus(onImage: CGPoint(x: obj.centroidX, y: obj.centroidY), atScale: max(scale, 2.0))
        }
        if !showMasks { showMasks = true }
        requestRedraw()
    }

    // MARK: Unified ROI + Mask Sidecar Saving & Optional Auto-Save Beside Image

    func sidecarROIArchiveURL(for bundle: ChannelBundle) -> URL {
        let first = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url ?? bundle.sourceDirectory.appendingPathComponent(bundle.title)
        let stem = DIPSInspector.tiffStem(of: first)
        return bundle.sourceDirectory.appendingPathComponent("\(stem).fieldglass_rois.zip")
    }

    func setAutoSaveROIsAndMasks(_ enabled: Bool) {
        autoSaveROIsAndMasks = enabled
        UserDefaults.standard.set(enabled, forKey: "FGAutoSaveROIsAndMasks")
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
        if enabled {
            saveSidecarROIsAndMasksNow(silent: false)
        } else {
            flashStatus("Auto-Save ROIs & Masks OFF")
        }
    }

    struct SidecarMaskEntrySnapshot: Sendable {
        let index: Int
        let layer: SegmentationMaskLayer
        let raw32: MaskPlane?
        let isDirty: Bool
        let editGeneration: Int
    }

    struct SidecarSaveSnapshot: Sendable {
        let bundleTitle: String
        let sourceDirectory: URL
        let sourceURLs: [URL]
        let rois: [ImageJROI]
        let roiURL: URL
        let roiSidecarLoadFailed: Bool
        let skipROISidecarWrite: Bool
        let stem: String
        let fgMasksDir: URL
        let physicalSizeXUm: Double?
        let physicalSizeYUm: Double?
        let maskEntries: [SidecarMaskEntrySnapshot]
        let removedMaskPaths: Set<String>
        let knownFGMaskPaths: Set<String>

        nonisolated func updatingSucceeded(from outcome: SidecarSaveOutcome) -> SidecarSaveSnapshot {
            let succeededByID = Dictionary(
                outcome.updatedMaskURLs.map { ($0.id, ($0.url, $0.editGeneration)) },
                uniquingKeysWith: { _, latest in latest }
            )
            let updatedEntries = maskEntries.map { entry -> SidecarMaskEntrySnapshot in
                guard let (url, gen) = succeededByID[entry.layer.id], gen == entry.editGeneration else {
                    return entry
                }
                var updatedLayer = entry.layer
                updatedLayer.url = url
                return SidecarMaskEntrySnapshot(
                    index: entry.index,
                    layer: updatedLayer,
                    raw32: entry.raw32,
                    isDirty: false,
                    editGeneration: entry.editGeneration
                )
            }
            var updatedKnown = knownFGMaskPaths
            for entry in outcome.updatedMaskURLs {
                updatedKnown.insert(entry.url.standardizedFileURL.path)
            }
            return SidecarSaveSnapshot(
                bundleTitle: bundleTitle,
                sourceDirectory: sourceDirectory,
                sourceURLs: sourceURLs,
                rois: rois,
                roiURL: roiURL,
                roiSidecarLoadFailed: outcome.roiWriteSucceeded ? false : roiSidecarLoadFailed,
                skipROISidecarWrite: skipROISidecarWrite,
                stem: stem,
                fgMasksDir: fgMasksDir,
                physicalSizeXUm: physicalSizeXUm,
                physicalSizeYUm: physicalSizeYUm,
                maskEntries: updatedEntries,
                removedMaskPaths: removedMaskPaths.subtracting(outcome.trashedPaths),
                knownFGMaskPaths: updatedKnown
            )
        }
    }

    func isAutoSaveDirectoryWritable(for bundle: ChannelBundle) -> Bool {
        let fm = FileManager.default
        let dir = bundle.sourceDirectory
        guard fm.isWritableFile(atPath: dir.path) else { return false }
        let fgMasksDir = dir.appendingPathComponent("_fieldglass_masks", isDirectory: true)
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: fgMasksDir.path, isDirectory: &isDir) {
            return isDir.boolValue && fm.isWritableFile(atPath: fgMasksDir.path)
        }
        return true
    }

    private func captureSidecarSaveSnapshot(for b: ChannelBundle) -> SidecarSaveSnapshot {
        let first = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent(b.title)
        let stem = DIPSInspector.tiffStem(of: first)
        let fgMasksDir = b.sourceDirectory.appendingPathComponent("_fieldglass_masks", isDirectory: true)
        var knownFGPaths = loadedOrWrittenFGMaskPaths
        for layer in maskLayers {
            if let url = layer.url, Self.isFieldglassGeneratedMaskURL(url) {
                knownFGPaths.insert(url.standardizedFileURL.path)
            }
        }
        let entries = maskLayers.enumerated().map { idx, layer in
            SidecarMaskEntrySnapshot(
                index: idx,
                layer: layer,
                raw32: rawMask32Plane(for: layer),
                isDirty: dirtyMaskLayerIDs.contains(layer.id),
                editGeneration: maskLayerEditGenerations[layer.id] ?? 0
            )
        }
        return SidecarSaveSnapshot(
            bundleTitle: b.title,
            sourceDirectory: b.sourceDirectory,
            sourceURLs: b.sourceURLs,
            rois: effectiveExportROIs(),
            roiURL: sidecarROIArchiveURL(for: b),
            roiSidecarLoadFailed: roiSidecarLoadFailed,
            skipROISidecarWrite: isRestoringSavedROIs,
            stem: stem,
            fgMasksDir: fgMasksDir,
            physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
            physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
            maskEntries: entries,
            removedMaskPaths: removedMaskLayerPaths,
            knownFGMaskPaths: knownFGPaths
        )
    }

    private nonisolated static func performSidecarSave(
        _ snap: SidecarSaveSnapshot,
        shouldContinue: () -> Bool = { true }
    ) -> SidecarSaveOutcome {
        guard shouldContinue() else {
            return SidecarSaveOutcome(
                savedParts: [],
                updatedMaskURLs: [],
                trashedPaths: [],
                roiWriteSucceeded: false,
                errors: [],
                wasCancelled: true
            )
        }
        let fm = FileManager.default
        var savedParts: [String] = []
        var errors: [String] = []
        var roiWriteSucceeded = false
        if !snap.skipROISidecarWrite {
            guard shouldContinue() else {
                return SidecarSaveOutcome(
                    savedParts: savedParts,
                    updatedMaskURLs: [],
                    trashedPaths: [],
                    roiWriteSucceeded: roiWriteSucceeded,
                    errors: [],
                    wasCancelled: true
                )
            }
            if !snap.rois.isEmpty {
                do {
                    try ImageJROICodec.save(snap.rois, to: snap.roiURL)
                    roiWriteSucceeded = true
                    savedParts.append("\(snap.rois.count) ROI\(snap.rois.count == 1 ? "" : "s")")
                } catch {
                    errors.append("ROIs (\(snap.roiURL.lastPathComponent)): \(error.localizedDescription)")
                }
            } else if !snap.roiSidecarLoadFailed && fm.fileExists(atPath: snap.roiURL.path) {
                do {
                    try fm.trashItem(at: snap.roiURL, resultingItemURL: nil)
                } catch {
                    errors.append("Trash empty ROI sidecar (\(snap.roiURL.lastPathComponent)): \(error.localizedDescription)")
                }
            }
        }

        let fgMasksDirStd = snap.fgMasksDir.standardizedFileURL.path
        var usedDestPaths = Set<String>()
        var updatedMaskURLs: [(id: UUID, url: URL, editGeneration: Int)] = []
        var maskSaves = 0
        for entry in snap.maskEntries {
            guard shouldContinue() else {
                return SidecarSaveOutcome(
                    savedParts: savedParts,
                    updatedMaskURLs: updatedMaskURLs,
                    trashedPaths: [],
                    roiWriteSucceeded: roiWriteSucceeded,
                    errors: [],
                    wasCancelled: true
                )
            }
            let layer = entry.layer
            let existingURL = layer.url
            let existsOnDisk = existingURL.map { fm.fileExists(atPath: $0.path) } ?? false
            let needsWrite = (existingURL == nil) || !existsOnDisk || entry.isDirty
            if !needsWrite {
                if let existingURL {
                    usedDestPaths.insert(existingURL.standardizedFileURL.path)
                    let curationURL = maskCurationSidecarURL(forMaskURL: existingURL)
                    if !layer.excludedCellIDs.isEmpty || !layer.flaggedCellIDs.isEmpty || !layer.cellClasses.isEmpty || !layer.predictedCellIDs.isEmpty || fm.fileExists(atPath: curationURL.path) {
                        do {
                            try writeMaskCurationSidecarThrowing(
                                excludedCellIDs: layer.excludedCellIDs,
                                flaggedCellIDs: layer.flaggedCellIDs,
                                cellClasses: layer.cellClasses,
                                predictedCellIDs: layer.predictedCellIDs,
                                predictedCellConfidences: layer.predictedCellConfidences,
                                hasUnverifiedLegacyCellClasses: layer.hasUnverifiedLegacyCellClasses,
                                forMaskURL: existingURL
                            )
                        } catch {
                            errors.append("Mask curation “\(layer.name)”: \(error.localizedDescription)")
                        }
                    }
                }
                continue
            }

            do {
                try fm.createDirectory(at: snap.fgMasksDir, withIntermediateDirectories: true)
            } catch {
                errors.append("Create _fieldglass_masks: \(error.localizedDescription)")
                continue
            }
            let dest: URL
            if let existingURL,
               existingURL.deletingLastPathComponent().standardizedFileURL.path == fgMasksDirStd,
               !usedDestPaths.contains(existingURL.standardizedFileURL.path) {
                // Safe to update Fieldglass's own sidecar file in `_fieldglass_masks/`
                dest = existingURL
            } else {
                let slug = FilenameSlugifier.slug(from: layer.name, fallback: "layer\(entry.index + 1)")
                var candidate = snap.fgMasksDir.appendingPathComponent("\(snap.stem)_fg_\(slug)_mask.tif")
                var n = 2
                while fm.fileExists(atPath: candidate.path) || usedDestPaths.contains(candidate.standardizedFileURL.path) {
                    candidate = snap.fgMasksDir.appendingPathComponent("\(snap.stem)_fg_\(slug)_\(n)_mask.tif")
                    n += 1
                }
                dest = candidate
            }
            usedDestPaths.insert(dest.standardizedFileURL.path)

            do {
                try writeRawLabelTIFF(
                    for: layer,
                    mask32: entry.raw32,
                    physicalSizeXUm: snap.physicalSizeXUm,
                    physicalSizeYUm: snap.physicalSizeYUm,
                    to: dest
                )
                try writeMaskCurationSidecarThrowing(
                    excludedCellIDs: layer.excludedCellIDs,
                    flaggedCellIDs: layer.flaggedCellIDs,
                    cellClasses: layer.cellClasses,
                    predictedCellIDs: layer.predictedCellIDs,
                    predictedCellConfidences: layer.predictedCellConfidences,
                    hasUnverifiedLegacyCellClasses: layer.hasUnverifiedLegacyCellClasses,
                    forMaskURL: dest
                )
                updatedMaskURLs.append((id: layer.id, url: dest, editGeneration: entry.editGeneration))
                maskSaves += 1
            } catch {
                errors.append("Mask “\(layer.name)”: \(error.localizedDescription)")
            }
        }

        // Trash stale Fieldglass-owned auto-saved sidecars inside `<sourceDir>/_fieldglass_masks/`
        // matching `<stem>_fg_*_mask.tif` that THIS session actually loaded or wrote (`snap.knownFGMaskPaths`),
        // are no longer present in `maskLayers`, AND were not explicitly kept on disk via
        // "Remove from View (Keep File)" (`snap.removedMaskPaths`).
        // NEVER touches unseen/unloaded/over-80MB/beyond-16 files, `_masks/`, `_detect/`, or external TIFFs.
        let activeLayerPaths = expandedMaskPathSet(
            Set(snap.maskEntries.compactMap { $0.layer.url?.standardizedFileURL.path }).union(usedDestPaths)
        )
        let keptRemovedPaths = expandedMaskPathSet(snap.removedMaskPaths)
        let knownFGPaths = expandedMaskPathSet(snap.knownFGMaskPaths)
        var trashedPaths: [String] = []
        var isFGMasksDir: ObjCBool = false
        if shouldContinue(),
           !snap.stem.isEmpty,
           !knownFGPaths.isEmpty,
           fm.fileExists(atPath: snap.fgMasksDir.path, isDirectory: &isFGMasksDir),
           isFGMasksDir.boolValue,
           let entries = try? fm.contentsOfDirectory(
               at: snap.fgMasksDir,
               includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
               options: [.skipsHiddenFiles]
           ) {
            let expectedPrefix = "\(snap.stem)_fg_".lowercased()
            let expectedSuffix = "_mask.tif"
            for candidate in entries {
                guard shouldContinue() else { break }
                guard candidate.deletingLastPathComponent().standardizedFileURL.path == fgMasksDirStd else { continue }
                let fname = candidate.lastPathComponent.lowercased()
                let isOrphanFGMask = fname.hasPrefix(expectedPrefix) && fname.hasSuffix(expectedSuffix)
                guard isOrphanFGMask else { continue }
                let vals = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard vals?.isRegularFile == true, vals?.isSymbolicLink != true else { continue }
                let variants = normalizedMaskPathVariants(for: candidate)
                guard variants.contains(where: { knownFGPaths.contains($0) }),
                      !variants.contains(where: { activeLayerPaths.contains($0) }),
                      !variants.contains(where: { keptRemovedPaths.contains($0) }) else { continue }
                try? fm.trashItem(at: candidate, resultingItemURL: nil)
                let curationURL = maskCurationSidecarURL(forMaskURL: candidate)
                if fm.fileExists(atPath: curationURL.path) {
                    try? fm.trashItem(at: curationURL, resultingItemURL: nil)
                }
                trashedPaths.append(candidate.standardizedFileURL.path)
            }
        }
        if maskSaves > 0 { savedParts.append("\(maskSaves) mask\(maskSaves == 1 ? "" : "s")") }
        return SidecarSaveOutcome(
            savedParts: savedParts,
            updatedMaskURLs: updatedMaskURLs,
            trashedPaths: trashedPaths,
            roiWriteSucceeded: roiWriteSucceeded,
            errors: errors
        )
    }

    private func applySidecarSaveOutcome(_ outcome: SidecarSaveOutcome, bundleTitle: String, silent: Bool) {
        var removedModified = false
        if !outcome.updatedMaskURLs.isEmpty {
            for entry in outcome.updatedMaskURLs {
                recordKnownFGMaskURL(entry.url)
                if unDismissMaskURL(entry.url) {
                    removedModified = true
                }
            }
            let byID = Dictionary(
                outcome.updatedMaskURLs.map { ($0.id, ($0.url, $0.editGeneration)) },
                uniquingKeysWith: { _, latest in latest }
            )
            for i in maskLayers.indices {
                let lid = maskLayers[i].id
                if let (url, snapGen) = byID[lid] {
                    let currentGen = maskLayerEditGenerations[lid] ?? 0
                    if currentGen == snapGen {
                        maskLayers[i].url = url
                        dirtyMaskLayerIDs.remove(lid)
                    } else if dirtyMaskLayerIDs.contains(lid) || maskLayers[i].url == nil {
                        maskLayers[i].url = url
                    }
                }
            }
        }
        if outcome.roiWriteSucceeded {
            roiSidecarLoadFailed = false
        }
        for path in outcome.trashedPaths {
            if removedMaskLayerPaths.remove(path) != nil {
                removedModified = true
            }
        }
        if removedModified {
            persistDismissedMaskPaths()
        }
        if !outcome.errors.isEmpty {
            let summary = outcome.errors.joined(separator: "; ")
            lastAutoSaveFailed = true
            lastAutoSaveFailedLoadToken = loadToken
            lastAutoSaveErrorMessage = summary
            flashStatus("Auto-save failed: \(summary)")
            return
        }
        if lastAutoSaveFailedLoadToken == loadToken {
            lastAutoSaveFailedLoadToken = nil
        }
        if failedAutoSaveSnapshots.isEmpty {
            lastAutoSaveFailed = false
            lastAutoSaveErrorMessage = nil
        }
        if !silent {
            if outcome.savedParts.isEmpty {
                flashStatus("ROIs & Masks already up to date beside \(bundleTitle)")
            } else {
                flashStatus("Saved \(outcome.savedParts.joined(separator: " + ")) beside \(bundleTitle)")
            }
        }
    }

    private nonisolated static func nonCollidingDestinationURL(
        in destDir: URL,
        preferredFileName: String,
        fm: FileManager = .default
    ) -> URL {
        let initial = destDir.appendingPathComponent(preferredFileName)
        guard fm.fileExists(atPath: initial.path) else { return initial }
        let compoundSuffixes = [".fieldglass_rois.zip", "_RoiSet.zip"]
        for suffix in compoundSuffixes where preferredFileName.lowercased().hasSuffix(suffix.lowercased()) {
            let stem = String(preferredFileName.dropLast(suffix.count))
            let exactSuffix = String(preferredFileName.suffix(suffix.count))
            var n = 2
            while true {
                let candidate = destDir.appendingPathComponent("\(stem)_\(n)\(exactSuffix)")
                if !fm.fileExists(atPath: candidate.path) { return candidate }
                n += 1
            }
        }
        let ext = initial.pathExtension
        let stem = ext.isEmpty ? preferredFileName : String(preferredFileName.dropLast(ext.count + 1))
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(stem)_\(n)" : "\(stem)_\(n).\(ext)"
            let candidate = destDir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    private nonisolated static func saveSidecarSnapshotToDirectory(
        _ snap: SidecarSaveSnapshot,
        directory destDir: URL
    ) -> SidecarSaveOutcome {
        let fm = FileManager.default
        var savedParts: [String] = []
        var errors: [String] = []
        var roiWriteSucceeded = false
        var omittedROICount = 0
        var updatedMaskURLs: [(id: UUID, url: URL, editGeneration: Int)] = []

        do {
            try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        } catch {
            return SidecarSaveOutcome(
                savedParts: [],
                updatedMaskURLs: [],
                trashedPaths: [],
                roiWriteSucceeded: false,
                errors: ["Create destination folder: \(error.localizedDescription)"]
            )
        }

        if snap.skipROISidecarWrite {
            if !snap.rois.isEmpty {
                omittedROICount = snap.rois.count
            }
        } else if !snap.rois.isEmpty {
            let roiDest = nonCollidingDestinationURL(
                in: destDir,
                preferredFileName: snap.roiURL.lastPathComponent,
                fm: fm
            )
            do {
                try ImageJROICodec.save(snap.rois, to: roiDest)
                roiWriteSucceeded = true
                savedParts.append("\(snap.rois.count) ROI\(snap.rois.count == 1 ? "" : "s")")
            } catch {
                errors.append("ROIs (\(roiDest.lastPathComponent)): \(error.localizedDescription)")
            }
        }

        let masksDir = destDir.appendingPathComponent("_fieldglass_masks", isDirectory: true)
        var usedDestPaths = Set<String>()
        var maskSaves = 0
        for entry in snap.maskEntries {
            let layer = entry.layer
            let existsOnDisk = layer.url.map { fm.fileExists(atPath: $0.path) } ?? false
            let needsWrite = entry.isDirty
                || layer.url == nil
                || !existsOnDisk
                || !layer.excludedCellIDs.isEmpty
                || !layer.flaggedCellIDs.isEmpty
                || !layer.cellClasses.isEmpty
                || !layer.predictedCellIDs.isEmpty
            guard needsWrite else { continue }
            do {
                try fm.createDirectory(at: masksDir, withIntermediateDirectories: true)
            } catch {
                errors.append("Create _fieldglass_masks: \(error.localizedDescription)")
                continue
            }
            let slug = FilenameSlugifier.slug(from: layer.name, fallback: "layer\(entry.index + 1)")
            let stemPrefix = snap.stem.isEmpty ? FilenameSlugifier.slug(from: snap.bundleTitle, fallback: "image") : snap.stem
            var candidate = masksDir.appendingPathComponent("\(stemPrefix)_fg_\(slug)_mask.tif")
            var n = 2
            while fm.fileExists(atPath: candidate.path) || usedDestPaths.contains(candidate.standardizedFileURL.path) {
                candidate = masksDir.appendingPathComponent("\(stemPrefix)_fg_\(slug)_\(n)_mask.tif")
                n += 1
            }
            usedDestPaths.insert(candidate.standardizedFileURL.path)
            do {
                try writeRawLabelTIFF(
                    for: layer,
                    mask32: entry.raw32,
                    physicalSizeXUm: snap.physicalSizeXUm,
                    physicalSizeYUm: snap.physicalSizeYUm,
                    to: candidate
                )
                try writeMaskCurationSidecarThrowing(
                    excludedCellIDs: layer.excludedCellIDs,
                    flaggedCellIDs: layer.flaggedCellIDs,
                    cellClasses: layer.cellClasses,
                    predictedCellIDs: layer.predictedCellIDs,
                    predictedCellConfidences: layer.predictedCellConfidences,
                    forMaskURL: candidate
                )
                updatedMaskURLs.append((id: layer.id, url: candidate, editGeneration: entry.editGeneration))
                maskSaves += 1
            } catch {
                errors.append("Mask “\(layer.name)”: \(error.localizedDescription)")
            }
        }
        if maskSaves > 0 {
            savedParts.append("\(maskSaves) mask\(maskSaves == 1 ? "" : "s")")
        }
        return SidecarSaveOutcome(
            savedParts: savedParts,
            updatedMaskURLs: updatedMaskURLs,
            trashedPaths: [],
            roiWriteSucceeded: roiWriteSucceeded,
            errors: errors,
            omittedROICount: omittedROICount
        )
    }

    private func formatRecoverySummaryMessage(
        outcome: SidecarSaveOutcome,
        bundleTitle: String,
        destDir: URL
    ) -> String {
        if outcome.savedParts.isEmpty && outcome.omittedROICount > 0 {
            return "Skipped \(outcome.omittedROICount) ROI\(outcome.omittedROICount == 1 ? "" : "s") for \(bundleTitle) (ROI restore still in progress)"
        }
        let summary = outcome.savedParts.isEmpty ? "sidecars" : outcome.savedParts.joined(separator: " + ")
        let omittedNote = outcome.omittedROICount > 0
            ? " (\(outcome.omittedROICount) ROI\(outcome.omittedROICount == 1 ? "" : "s") omitted while ROI restore was pending)"
            : ""
        return "Saved recovered \(summary) for \(bundleTitle) to \(destDir.lastPathComponent)\(omittedNote)"
    }

    /// Cancels and invalidates any queued or in-flight background auto-save writes for `targetToken`
    /// so discarding edits after a save timeout never writes stale files behind the user's back.
    private func discardPendingAutoSaveEdits(forSnapToken targetToken: Int) {
        autoSaveGenerationGate.invalidate(snapToken: targetToken)
        queuedDetachedAutoSaveSnapshots.removeAll { $0.snapToken == targetToken }
        failedAutoSaveSnapshots.removeAll { $0.snapToken == targetToken }
        if targetToken == loadToken {
            autoSaveTask?.cancel()
            autoSaveTask = nil
            pendingAutoSaveAfterCurrentWrite = false
            if lastAutoSaveFailedLoadToken == targetToken || lastAutoSaveFailedLoadToken == nil {
                lastAutoSaveFailedLoadToken = nil
                if failedAutoSaveSnapshots.isEmpty {
                    lastAutoSaveFailed = false
                    lastAutoSaveErrorMessage = nil
                }
            }
        }
        if activeAutoSaveInFlight?.snapToken == targetToken {
            activeAutoSaveWriteTask?.cancel()
        }
    }

    private func chooseAutoSaveRecoveryDirectory(defaultDirectory: URL, bundleTitle: String) -> URL? {
        guard NSApp != nil else { return nil }
        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Save Unsaved ROIs & Masks for “\(bundleTitle)”"
        panel.prompt = "Save Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if FileManager.default.fileExists(atPath: defaultDirectory.path) {
            panel.directoryURL = defaultDirectory
        }
        NSApp.activate()
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func retainFailedAutoSaveSnapshot(_ pending: PendingSidecarWriteSnapshot, scheduleAlert: Bool = true) {
        if let idx = failedAutoSaveSnapshots.lastIndex(where: {
            $0.snapToken == pending.snapToken && $0.snapshot.roiURL == pending.snapshot.roiURL
        }) {
            failedAutoSaveSnapshots[idx] = pending
        } else {
            failedAutoSaveSnapshots.append(pending)
        }
        if scheduleAlert {
            DispatchQueue.main.async { [weak self] in
                self?.presentPendingAutoSaveFailureAlertsIfNeeded()
            }
        }
    }

    func presentPendingAutoSaveFailureAlertsIfNeeded() {
        guard !isPresentingFailedAutoSaveAlert,
              !failedAutoSaveSnapshots.isEmpty,
              NSApp != nil,
              !CommandLine.arguments.contains("--gui-self-test"),
              !CommandLine.arguments.contains("--capture-design-audit") else {
            return
        }
        Task { @MainActor [weak self] in
            await self?.presentPendingAutoSaveFailureAlertsAsync()
        }
    }

    func presentPendingAutoSaveFailureAlertsAsync() async {
        guard !isPresentingFailedAutoSaveAlert,
              !failedAutoSaveSnapshots.isEmpty,
              NSApp != nil,
              !CommandLine.arguments.contains("--gui-self-test"),
              !CommandLine.arguments.contains("--capture-design-audit") else {
            return
        }
        isPresentingFailedAutoSaveAlert = true
        defer {
            isPresentingFailedAutoSaveAlert = false
            if !failedAutoSaveSnapshots.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    self?.presentPendingAutoSaveFailureAlertsIfNeeded()
                }
            }
        }
        while let pending = failedAutoSaveSnapshots.first {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Auto-Save Failed"
            let dirtyCount = pending.dirtyMaskEntries.count
            let roiCount = pending.snapshot.rois.count
            var itemParts: [String] = []
            if dirtyCount > 0 {
                itemParts.append("\(dirtyCount) edited mask layer\(dirtyCount == 1 ? "" : "s")")
            }
            if roiCount > 0 {
                itemParts.append("\(roiCount) ROI\(roiCount == 1 ? "" : "s")")
            }
            let payloadDesc = itemParts.isEmpty ? "sidecar edits" : itemParts.joined(separator: " and ")
            let errText = pending.errors.joined(separator: "\n")
            alert.informativeText = "Could not auto-save \(payloadDesc) for “\(pending.bundleTitle)” beside its source image.\n\n\(errText)\n\nYour edits are retained in memory. Choose Save As… to write them to another folder, Retry to try again, or Discard to drop them."
            alert.addButton(withTitle: "Save As…")
            alert.addButton(withTitle: "Retry")
            alert.addButton(withTitle: "Discard")
            NSApp.activate()
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                if let destDir = chooseAutoSaveRecoveryDirectory(
                    defaultDirectory: pending.sourceDirectory,
                    bundleTitle: pending.bundleTitle
                ) {
                    let snap = pending.snapshot
                    let outcome = await Task.detached(priority: .userInitiated) {
                        AppModel.saveSidecarSnapshotToDirectory(snap, directory: destDir)
                    }.value
                    if outcome.errors.isEmpty {
                        failedAutoSaveSnapshots.removeAll { $0.id == pending.id }
                        if loadToken == pending.snapToken {
                            applySidecarSaveOutcome(outcome, bundleTitle: pending.bundleTitle, silent: true)
                        } else if failedAutoSaveSnapshots.isEmpty {
                            lastAutoSaveFailed = false
                            lastAutoSaveFailedLoadToken = nil
                            lastAutoSaveErrorMessage = nil
                        }
                        flashStatus(formatRecoverySummaryMessage(outcome: outcome, bundleTitle: pending.bundleTitle, destDir: destDir))
                    } else if let idx = failedAutoSaveSnapshots.firstIndex(where: { $0.id == pending.id }) {
                        failedAutoSaveSnapshots[idx] = PendingSidecarWriteSnapshot(
                            id: pending.id,
                            snapToken: pending.snapToken,
                            snapshot: snap.updatingSucceeded(from: outcome),
                            errors: outcome.errors,
                            failedAt: Date()
                        )
                    }
                }
            case .alertSecondButtonReturn:
                let snap = pending.snapshot
                let outcome = await Task.detached(priority: .userInitiated) {
                    AppModel.performSidecarSave(snap)
                }.value
                if outcome.errors.isEmpty {
                    failedAutoSaveSnapshots.removeAll { $0.id == pending.id }
                    if loadToken == pending.snapToken {
                        applySidecarSaveOutcome(outcome, bundleTitle: pending.bundleTitle, silent: true)
                    } else if failedAutoSaveSnapshots.isEmpty {
                        lastAutoSaveFailed = false
                        lastAutoSaveFailedLoadToken = nil
                        lastAutoSaveErrorMessage = nil
                    }
                    flashStatus("Auto-save retry succeeded for \(pending.bundleTitle)")
                } else {
                    lastAutoSaveFailed = true
                    lastAutoSaveErrorMessage = outcome.errors.joined(separator: "; ")
                    if let idx = failedAutoSaveSnapshots.firstIndex(where: { $0.id == pending.id }) {
                        failedAutoSaveSnapshots[idx] = PendingSidecarWriteSnapshot(
                            id: pending.id,
                            snapToken: pending.snapToken,
                            snapshot: snap.updatingSucceeded(from: outcome),
                            errors: outcome.errors,
                            failedAt: Date()
                        )
                    }
                }
            default:
                discardPendingAutoSaveEdits(forSnapToken: pending.snapToken)
                flashStatus("Discarded unsaved auto-save edits for \(pending.bundleTitle)")
            }
        }
    }

    /// Presents recovery UI when a synchronous pre-switch auto-save flush fails BEFORE clearing
    /// the current image's state. Aborts the image switch unless recovery succeeds or the user
    /// explicitly chooses Discard.
    func presentSyncAutoSaveFailureRecoveryIfInteractive(
        for currentBundle: ChannelBundle,
        onProceed: @escaping @MainActor () -> Void
    ) {
        guard NSApp != nil,
              !CommandLine.arguments.contains("--gui-self-test"),
              !CommandLine.arguments.contains("--capture-design-audit") else {
            pendingTwoUpPartnerAfterLoad = nil
            return
        }
        let wasPresenting = isPresentingFailedAutoSaveAlert
        isPresentingFailedAutoSaveAlert = true
        defer {
            isPresentingFailedAutoSaveAlert = wasPresenting
            if !wasPresenting && !failedAutoSaveSnapshots.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    self?.presentPendingAutoSaveFailureAlertsIfNeeded()
                }
            }
        }
        while true {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "Auto-Save Failed"
            let dirtyCount = dirtyMaskLayerIDs.count
            let roiCount = effectiveExportROIs().count
            var itemParts: [String] = []
            if dirtyCount > 0 {
                itemParts.append("\(dirtyCount) edited mask layer\(dirtyCount == 1 ? "" : "s")")
            }
            if roiCount > 0 {
                itemParts.append("\(roiCount) ROI\(roiCount == 1 ? "" : "s")")
            }
            let payloadDesc = itemParts.isEmpty ? "sidecar edits" : itemParts.joined(separator: " and ")
            let detail = lastAutoSaveErrorMessage ?? "Target folder “\(currentBundle.sourceDirectory.lastPathComponent)” is not writable."
            alert.informativeText = "Could not auto-save \(payloadDesc) for “\(currentBundle.title)” before switching images.\n\n\(detail)\n\nChoose Save As… to save to another folder, Retry to try again, Discard to switch without saving, or Cancel to stay on this image."
            alert.addButton(withTitle: "Save As…")
            alert.addButton(withTitle: "Retry")
            alert.addButton(withTitle: "Discard")
            let cancelBtn = alert.addButton(withTitle: "Cancel")
            cancelBtn.keyEquivalent = "\u{1b}"
            NSApp.activate()
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                guard let destDir = chooseAutoSaveRecoveryDirectory(
                    defaultDirectory: currentBundle.sourceDirectory,
                    bundleTitle: currentBundle.title
                ) else {
                    pendingTwoUpPartnerAfterLoad = nil
                    return
                }
                let snap = captureSidecarSaveSnapshot(for: currentBundle)
                let outcome = Self.saveSidecarSnapshotToDirectory(snap, directory: destDir)
                if outcome.errors.isEmpty {
                    applySidecarSaveOutcome(outcome, bundleTitle: currentBundle.title, silent: true)
                    flashStatus(formatRecoverySummaryMessage(outcome: outcome, bundleTitle: currentBundle.title, destDir: destDir))
                    onProceed()
                    return
                } else {
                    lastAutoSaveFailed = true
                    lastAutoSaveFailedLoadToken = loadToken
                    lastAutoSaveErrorMessage = outcome.errors.joined(separator: "; ")
                }
            case .alertSecondButtonReturn:
                let flushedCleanly = flushPendingAutoSaveSidecarIfNeeded(
                    synchronous: true,
                    forceWriteIfPreviouslyFailed: true
                )
                if flushedCleanly && dirtyMaskLayerIDs.isEmpty {
                    onProceed()
                    return
                }
            case .alertThirdButtonReturn:
                discardPendingAutoSaveEdits(forSnapToken: loadToken)
                onProceed()
                return
            default:
                pendingTwoUpPartnerAfterLoad = nil
                return
            }
        }
    }

    var hasUnsavedAutoSaveEditsForCurrentBundle: Bool {
        guard autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace else { return false }
        if autoSaveTask != nil || pendingAutoSaveAfterCurrentWrite || !dirtyMaskLayerIDs.isEmpty {
            return true
        }
        if activeAutoSaveInFlight?.snapToken == loadToken {
            return true
        }
        if queuedDetachedAutoSaveSnapshots.contains(where: { $0.snapToken == loadToken }) {
            return true
        }
        if lastAutoSaveFailed && (lastAutoSaveFailedLoadToken == nil || lastAutoSaveFailedLoadToken == loadToken) {
            return !managedROIs.isEmpty || maskLayers.contains(where: { $0.url == nil })
        }
        return false
    }

    var hasPendingOrActiveAutoSaveWork: Bool {
        autoSaveTask != nil
            || activeAutoSaveWriteTask != nil
            || pendingAutoSaveAfterCurrentWrite
            || !queuedDetachedAutoSaveSnapshots.isEmpty
            || !failedAutoSaveSnapshots.isEmpty
            || (autoSaveROIsAndMasks && bundle != nil && !isUnsavedCropWorkspace && !dirtyMaskLayerIDs.isEmpty)
    }

    /// True when any in-flight or queued background auto-save write targets the same sidecar ROI/mask stem
    /// as `urls` (pure path comparison, zero disk I/O), so rapid step-back to the same image stays consistent.
    func hasPendingAutoSaveTargeting(urls: [URL]) -> Bool {
        guard activeAutoSaveInFlight != nil || !queuedDetachedAutoSaveSnapshots.isEmpty else { return false }
        var pendingROIPaths = Set<String>()
        if let inFlight = activeAutoSaveInFlight {
            pendingROIPaths.insert(inFlight.roiURL.standardizedFileURL.path)
        }
        for queued in queuedDetachedAutoSaveSnapshots {
            pendingROIPaths.insert(queued.snapshot.roiURL.standardizedFileURL.path)
        }
        guard !pendingROIPaths.isEmpty else { return false }
        for url in urls {
            let std = url.standardizedFileURL
            let stem = DIPSInspector.tiffStem(of: std)
            let dir = std.deletingLastPathComponent()
            let candidate = dir.appendingPathComponent("\(stem).fieldglass_rois.zip").standardizedFileURL.path
            if pendingROIPaths.contains(candidate) {
                return true
            }
        }
        return false
    }

    private var hasUncoveredDirtyMasksForAutoSave: Bool {
        guard !dirtyMaskLayerIDs.isEmpty else { return false }
        var coveredGens: [UUID: Int] = [:]
        if let inFlight = activeAutoSaveInFlight, inFlight.snapToken == loadToken {
            for (id, gen) in inFlight.coveredMaskGenerations {
                coveredGens[id] = gen
            }
        }
        for queued in queuedDetachedAutoSaveSnapshots where queued.snapToken == loadToken {
            for entry in queued.snapshot.maskEntries where entry.isDirty {
                coveredGens[entry.layer.id] = entry.editGeneration
            }
        }
        for id in dirtyMaskLayerIDs {
            let currentGen = maskLayerEditGenerations[id] ?? 0
            if coveredGens[id] != currentGen {
                return true
            }
        }
        return false
    }

    private func handleCompletedSidecarSave(
        snapshot: SidecarSaveSnapshot,
        snapToken: Int,
        saveGeneration: UInt64,
        outcome: SidecarSaveOutcome,
        silent: Bool
    ) {
        if outcome.wasCancelled || !autoSaveGenerationGate.isValid(snapToken: snapToken, generation: saveGeneration) {
            return
        }
        if loadToken == snapToken {
            applySidecarSaveOutcome(outcome, bundleTitle: snapshot.bundleTitle, silent: silent)
            return
        }
        if !outcome.errors.isEmpty {
            let summary = outcome.errors.joined(separator: "; ")
            lastAutoSaveFailed = true
            lastAutoSaveFailedLoadToken = snapToken
            lastAutoSaveErrorMessage = summary
            flashStatus("Auto-save failed (\(snapshot.bundleTitle)): \(summary)")
            let retained = PendingSidecarWriteSnapshot(
                id: UUID(),
                snapToken: snapToken,
                snapshot: snapshot.updatingSucceeded(from: outcome),
                errors: outcome.errors,
                failedAt: Date()
            )
            retainFailedAutoSaveSnapshot(retained, scheduleAlert: true)
        } else if failedAutoSaveSnapshots.isEmpty {
            lastAutoSaveFailed = false
            lastAutoSaveFailedLoadToken = nil
            lastAutoSaveErrorMessage = nil
        }
    }

    private func applyCompletedInFlightAutoSaveIfCurrent(
        _ inFlight: SidecarInFlightWrite,
        outcome: SidecarSaveOutcome
    ) {
        guard activeAutoSaveInFlight === inFlight else { return }
        activeAutoSaveInFlight = nil
        activeAutoSaveWriteTask = nil
        handleCompletedSidecarSave(
            snapshot: inFlight.snapshot,
            snapToken: inFlight.snapToken,
            saveGeneration: inFlight.saveGeneration,
            outcome: outcome,
            silent: inFlight.silent
        )
    }

    private func enqueueDetachedAutoSaveSnapshotIfPossible() {
        guard autoSaveROIsAndMasks, let b = bundle, !isUnsavedCropWorkspace else { return }
        let snap = captureSidecarSaveSnapshot(for: b)
        let snapToken = loadToken
        let saveGen = autoSaveGenerationGate.currentGeneration(for: snapToken)
        if let idx = queuedDetachedAutoSaveSnapshots.lastIndex(where: {
            $0.snapToken == snapToken && $0.snapshot.roiURL == snap.roiURL
        }) {
            queuedDetachedAutoSaveSnapshots[idx] = (snapToken: snapToken, saveGeneration: saveGen, snapshot: snap)
        } else {
            queuedDetachedAutoSaveSnapshots.append((snapToken: snapToken, saveGeneration: saveGen, snapshot: snap))
        }
    }

    private func startAutoSaveWrite(
        snapshot snap: SidecarSaveSnapshot,
        snapToken: Int,
        saveGeneration: UInt64? = nil,
        silent: Bool
    ) {
        let saveGen = saveGeneration ?? autoSaveGenerationGate.currentGeneration(for: snapToken)
        guard autoSaveGenerationGate.isValid(snapToken: snapToken, generation: saveGen) else {
            drainNextAutoSaveIfNeeded()
            return
        }
        let coveredMaskGenerations = Dictionary(
            uniqueKeysWithValues: snap.maskEntries.filter(\.isDirty).map { ($0.layer.id, $0.editGeneration) }
        )
        let inFlight = SidecarInFlightWrite(
            snapToken: snapToken,
            saveGeneration: saveGen,
            bundleTitle: snap.bundleTitle,
            silent: silent,
            roiURL: snap.roiURL,
            coveredMaskGenerations: coveredMaskGenerations,
            snapshot: snap
        )
        let gate = autoSaveGenerationGate
        activeAutoSaveInFlight = inFlight
        let writeTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) {
                let result: SidecarSaveOutcome
                if gate.isValid(snapToken: snapToken, generation: saveGen) {
                    result = AppModel.performSidecarSave(snap) {
                        gate.isValid(snapToken: snapToken, generation: saveGen)
                    }
                } else {
                    result = SidecarSaveOutcome(
                        savedParts: [],
                        updatedMaskURLs: [],
                        trashedPaths: [],
                        roiWriteSucceeded: false,
                        errors: [],
                        wasCancelled: true
                    )
                }
                inFlight.complete(with: result)
                return result
            }.value
            guard let self else { return }
            self.applyCompletedInFlightAutoSaveIfCurrent(inFlight, outcome: outcome)
            self.drainNextAutoSaveIfNeeded()
        }
        activeAutoSaveWriteTask = writeTask
    }

    private func drainNextAutoSaveIfNeeded() {
        guard activeAutoSaveWriteTask == nil else { return }
        while !queuedDetachedAutoSaveSnapshots.isEmpty {
            let next = queuedDetachedAutoSaveSnapshots.removeFirst()
            guard autoSaveGenerationGate.isValid(snapToken: next.snapToken, generation: next.saveGeneration) else {
                continue
            }
            startAutoSaveWrite(
                snapshot: next.snapshot,
                snapToken: next.snapToken,
                saveGeneration: next.saveGeneration,
                silent: true
            )
            return
        }
        if pendingAutoSaveAfterCurrentWrite {
            pendingAutoSaveAfterCurrentWrite = false
            if autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace {
                saveSidecarROIsAndMasksAsync(silent: true)
            }
        }
    }

    func scheduleAutoSaveSidecarIfEnabled() {
        guard !isQuickView, autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace else { return }
        if activeAutoSaveWriteTask != nil {
            pendingAutoSaveAfterCurrentWrite = true
            autoSaveTask?.cancel()
            autoSaveTask = nil
            return
        }
        autoSaveTask?.cancel()
        autoSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            self?.autoSaveTask = nil
            self?.saveSidecarROIsAndMasksAsync(silent: true)
        }
    }

    /// Flushes any pending debounce timer, queued follow-up save, or active background auto-save write.
    /// When `synchronous: true`, waits (bounded to a responsive 2.5 s cap) for any in-flight write to complete on disk.
    /// If the in-flight write exceeds the cap, captures an immutable snapshot of the outgoing image's ROIs & masks
    /// BEFORE the caller switches/clears `bundle` and queues it to run immediately when the active write finishes.
    /// Returns `true` when all flushed writes succeeded (or nothing required writing), and `false` if a synchronous
    /// write failed or timed out.
    @discardableResult
    func flushPendingAutoSaveSidecarIfNeeded(
        synchronous: Bool = false,
        forceWriteIfPreviouslyFailed: Bool = false
    ) -> Bool {
        let hadPendingDebounce = (autoSaveTask != nil)
        autoSaveTask?.cancel()
        autoSaveTask = nil

        if synchronous {
            var allSucceeded = true
            var timedOutWaitingForInFlight = false
            if let inFlight = activeAutoSaveInFlight {
                if let outcome = inFlight.waitSynchronously(timeoutSeconds: 2.5) {
                    applyCompletedInFlightAutoSaveIfCurrent(inFlight, outcome: outcome)
                    if inFlight.snapToken == loadToken && !outcome.errors.isEmpty {
                        allSucceeded = false
                    }
                } else {
                    timedOutWaitingForInFlight = true
                    allSucceeded = false
                }
            }
            let hadQueuedFollowUp = pendingAutoSaveAfterCurrentWrite
            let hasUnsavedWork = hadPendingDebounce
                || hadQueuedFollowUp
                || !dirtyMaskLayerIDs.isEmpty
                || (forceWriteIfPreviouslyFailed && (!managedROIs.isEmpty || maskLayers.contains(where: { $0.url == nil })))
            if timedOutWaitingForInFlight || activeAutoSaveInFlight != nil {
                if hasUnsavedWork || timedOutWaitingForInFlight {
                    enqueueDetachedAutoSaveSnapshotIfPossible()
                    pendingAutoSaveAfterCurrentWrite = false
                }
                if autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace {
                    lastAutoSaveFailed = true
                    lastAutoSaveFailedLoadToken = loadToken
                    lastAutoSaveErrorMessage = "Timed out waiting for active auto-save disk write."
                    flashStatus("Auto-save still writing — snapshotted pending edits to finish in background")
                }
                return false
            }
            pendingAutoSaveAfterCurrentWrite = false
            while !queuedDetachedAutoSaveSnapshots.isEmpty {
                let queued = queuedDetachedAutoSaveSnapshots.removeFirst()
                guard autoSaveGenerationGate.isValid(snapToken: queued.snapToken, generation: queued.saveGeneration) else {
                    continue
                }
                let gate = autoSaveGenerationGate
                let outcome = Self.performSidecarSave(queued.snapshot) {
                    gate.isValid(snapToken: queued.snapToken, generation: queued.saveGeneration)
                }
                handleCompletedSidecarSave(
                    snapshot: queued.snapshot,
                    snapToken: queued.snapToken,
                    saveGeneration: queued.saveGeneration,
                    outcome: outcome,
                    silent: true
                )
                if queued.snapToken == loadToken && !outcome.wasCancelled && !outcome.errors.isEmpty {
                    allSucceeded = false
                }
            }
            guard autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace else { return allSucceeded }
            if hasUnsavedWork {
                let savedCurrent = saveSidecarROIsAndMasksNow(silent: true)
                if !savedCurrent {
                    allSucceeded = false
                }
            }
            return allSucceeded
        }

        let hadQueuedFollowUp = pendingAutoSaveAfterCurrentWrite
        let hasUncoveredDirtyMasks = hasUncoveredDirtyMasksForAutoSave
        guard hadPendingDebounce || hadQueuedFollowUp || hasUncoveredDirtyMasks else { return true }
        guard autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace else {
            pendingAutoSaveAfterCurrentWrite = false
            return true
        }
        pendingAutoSaveAfterCurrentWrite = false
        if activeAutoSaveWriteTask != nil {
            enqueueDetachedAutoSaveSnapshotIfPossible()
        } else {
            saveSidecarROIsAndMasksAsync(silent: true)
        }
        return true
    }

    /// Asynchronously awaits any currently running auto-save write and flushes any pending/queued
    /// follow-up edits within `timeoutSeconds` without blocking `@MainActor` (used by `.terminateLater` on ⌘Q).
    func flushAutoSaveAsync(timeoutSeconds: Double = 10.0) async {
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        let hadPendingDebounce = (autoSaveTask != nil)
        autoSaveTask?.cancel()
        autoSaveTask = nil

        var needsFollowUp = hadPendingDebounce || pendingAutoSaveAfterCurrentWrite
        pendingAutoSaveAfterCurrentWrite = false

        while let inFlight = activeAutoSaveInFlight {
            let remaining = max(0.2, deadline - CFAbsoluteTimeGetCurrent())
            if let outcome = await inFlight.waitAsync(timeoutSeconds: remaining) {
                applyCompletedInFlightAutoSaveIfCurrent(inFlight, outcome: outcome)
                if pendingAutoSaveAfterCurrentWrite {
                    needsFollowUp = true
                    pendingAutoSaveAfterCurrentWrite = false
                }
                if !queuedDetachedAutoSaveSnapshots.isEmpty && CFAbsoluteTimeGetCurrent() < deadline {
                    drainNextAutoSaveIfNeeded()
                } else {
                    break
                }
            } else {
                if needsFollowUp || !dirtyMaskLayerIDs.isEmpty {
                    enqueueDetachedAutoSaveSnapshotIfPossible()
                }
                if autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace {
                    flashStatus("Auto-save timed out waiting for disk write — pending edits remain queued")
                }
                return
            }
        }

        while activeAutoSaveInFlight == nil, !queuedDetachedAutoSaveSnapshots.isEmpty, CFAbsoluteTimeGetCurrent() < deadline {
            drainNextAutoSaveIfNeeded()
            if let inFlight = activeAutoSaveInFlight {
                let remaining = max(0.2, deadline - CFAbsoluteTimeGetCurrent())
                if let outcome = await inFlight.waitAsync(timeoutSeconds: remaining) {
                    applyCompletedInFlightAutoSaveIfCurrent(inFlight, outcome: outcome)
                } else {
                    if autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace {
                        flashStatus("Auto-save timed out waiting for disk write — pending edits remain queued")
                    }
                    return
                }
            }
        }

        guard autoSaveROIsAndMasks, bundle != nil, !isUnsavedCropWorkspace else {
            if !failedAutoSaveSnapshots.isEmpty {
                await presentPendingAutoSaveFailureAlertsAsync()
            }
            return
        }
        if activeAutoSaveInFlight == nil, (needsFollowUp || !dirtyMaskLayerIDs.isEmpty) {
            saveSidecarROIsAndMasksAsync(silent: true)
        } else if activeAutoSaveInFlight != nil, (needsFollowUp || !dirtyMaskLayerIDs.isEmpty) {
            enqueueDetachedAutoSaveSnapshotIfPossible()
        }
        if let inFlight = activeAutoSaveInFlight {
            let remaining = max(0.2, deadline - CFAbsoluteTimeGetCurrent())
            if let outcome = await inFlight.waitAsync(timeoutSeconds: remaining) {
                applyCompletedInFlightAutoSaveIfCurrent(inFlight, outcome: outcome)
            } else {
                enqueueDetachedAutoSaveSnapshotIfPossible()
                flashStatus("Auto-save timed out waiting for disk write — pending edits remain queued")
            }
        }
        if !failedAutoSaveSnapshots.isEmpty {
            await presentPendingAutoSaveFailureAlertsAsync()
        }
    }

    private func saveSidecarROIsAndMasksAsync(silent: Bool = true) {
        guard !isQuickView, let b = bundle, !isUnsavedCropWorkspace else { return }
        if activeAutoSaveWriteTask != nil {
            pendingAutoSaveAfterCurrentWrite = true
            return
        }
        let snap = captureSidecarSaveSnapshot(for: b)
        startAutoSaveWrite(snapshot: snap, snapToken: loadToken, silent: silent)
    }

    @discardableResult
    func saveSidecarROIsAndMasksNow(silent: Bool = false) -> Bool {
        guard !isQuickView else { return true }
        guard let b = bundle else { return true }
        if isUnsavedCropWorkspace {
            if !silent {
                presentSaveDatasetPanel()
            }
            return false
        }
        autoSaveTask?.cancel()
        autoSaveTask = nil
        pendingAutoSaveAfterCurrentWrite = false
        var allSucceeded = true
        if let inFlight = activeAutoSaveInFlight {
            if let outcome = inFlight.waitSynchronously(timeoutSeconds: 2.5) {
                applyCompletedInFlightAutoSaveIfCurrent(inFlight, outcome: outcome)
                if inFlight.snapToken == loadToken && !outcome.errors.isEmpty {
                    allSucceeded = false
                }
            } else {
                allSucceeded = false
            }
        }
        if activeAutoSaveInFlight != nil {
            enqueueDetachedAutoSaveSnapshotIfPossible()
            if !silent {
                flashStatus("Auto-save still writing — queued follow-up save")
            }
            return false
        }
        while !queuedDetachedAutoSaveSnapshots.isEmpty {
            let queued = queuedDetachedAutoSaveSnapshots.removeFirst()
            guard autoSaveGenerationGate.isValid(snapToken: queued.snapToken, generation: queued.saveGeneration) else {
                continue
            }
            let gate = autoSaveGenerationGate
            let outcome = Self.performSidecarSave(queued.snapshot) {
                gate.isValid(snapToken: queued.snapToken, generation: queued.saveGeneration)
            }
            handleCompletedSidecarSave(
                snapshot: queued.snapshot,
                snapToken: queued.snapToken,
                saveGeneration: queued.saveGeneration,
                outcome: outcome,
                silent: true
            )
            if queued.snapToken == loadToken && !outcome.wasCancelled && !outcome.errors.isEmpty {
                allSucceeded = false
            }
        }
        let snap = captureSidecarSaveSnapshot(for: b)
        let outcome = Self.performSidecarSave(snap)
        applySidecarSaveOutcome(outcome, bundleTitle: snap.bundleTitle, silent: silent)
        return allSucceeded && outcome.errors.isEmpty
    }

    /// Exports a complete folder or sidecar package containing `RoiSet.zip`, every mask layer `*_mask.tif`,
    /// ROI measurements CSV, and Mask Object Stats CSV in one click!
    func presentSaveROIsAndMasksPackagePanel() {
        guard let b = bundle else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Folder to Save ROIs + Mask Layers + Stats"
        panel.prompt = "Save Here"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = b.sourceDirectory
        guard panel.runModal() == .OK, let dir = panel.url else { return }

        let first = b.sourceURLs.first ?? b.channels.first?.plane.url ?? b.sourceDirectory.appendingPathComponent(b.title)
        let stem = DIPSInspector.tiffStem(of: first)
        var saved: [String] = []
        do {
            let rois = effectiveExportROIs()
            if !rois.isEmpty {
                let roiZip = dir.appendingPathComponent("\(stem)_RoiSet.zip")
                try ImageJROICodec.save(rois, to: roiZip)
                saved.append("RoiSet.zip (\(rois.count))")
            }
            if !roiMeasurements.isEmpty {
                let measURL = dir.appendingPathComponent("\(stem)_roi_measurements.csv")
                try ROIMeasurementEngine.formatTable(roiMeasurements, delimiter: ",").write(to: measURL, atomically: true, encoding: .utf8)
                saved.append("ROI CSV")
            }
            syncMaskLayersFromBundle()
            var usedSlugs = Set<String>()
            for (idx, layer) in maskLayers.enumerated() {
                let slug = FilenameSlugifier.uniqueSlug(from: layer.name, fallback: "layer\(idx + 1)", used: &usedSlugs)
                let maskURL = dir.appendingPathComponent("\(stem)_\(slug)_mask.tif")
                try Self.writeEffectiveLabelTIFF(
                    for: layer,
                    mask32: rawMask32Plane(for: layer),
                    physicalSizeXUm: b.hasValidCalibration ? b.physicalSizeXUm : nil,
                    physicalSizeYUm: b.hasValidCalibration ? b.effectivePhysicalSizeYUm : nil,
                    to: maskURL
                )
                saved.append(maskURL.lastPathComponent)
            }
            if let stats = lastMaskStats, !stats.objects.isEmpty {
                let statsURL = dir.appendingPathComponent("\(stem)_mask_object_stats.csv")
                try MaskStatsEngine.formatTable(stats, delimiter: ",").write(to: statsURL, atomically: true, encoding: .utf8)
                saved.append("Mask Stats CSV")
            }
            if saved.isEmpty {
                flashStatus("Nothing to save yet — draw an ROI or generate a mask first")
            } else {
                flashStatus("Saved \(saved.joined(separator: " · "))")
            }
        } catch {
            errorMessage = "Save ROIs + Masks failed: \(error.localizedDescription)"
        }
    }

    /// Restores `<stem>.fieldglass_rois.zip` sidecar asynchronously off `@MainActor` ONLY if it exists right beside the newly loaded image!
    func restoreSavedSidecarROIsIfPresent() {
        guard let b = bundle, managedROIs.isEmpty else { return }
        let token = loadToken
        let url = sidecarROIArchiveURL(for: b)
        isRestoringSavedROIs = true
        enum SidecarROILoadResult: Sendable {
            case absent
            case loaded([ImageJROI])
            case failed(String)
        }
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { () -> SidecarROILoadResult in
                guard FileManager.default.fileExists(atPath: url.path) else { return .absent }
                do {
                    let rois = try ImageJROICodec.load(from: url)
                    return .loaded(rois)
                } catch {
                    return .failed(error.localizedDescription)
                }
            }.value
            await MainActor.run {
                guard let self, self.loadToken == token else { return }
                self.isRestoringSavedROIs = false
                let hadUserROIsDuringRestore = !self.managedROIs.isEmpty
                switch result {
                case .absent:
                    self.roiSidecarLoadFailed = false
                case .failed(let message):
                    self.roiSidecarLoadFailed = true
                    self.flashStatus("Could not read ROI sidecar \(url.lastPathComponent): \(message)")
                case .loaded(let loaded):
                    self.roiSidecarLoadFailed = false
                    guard self.managedROIs.isEmpty, !loaded.isEmpty else {
                        if hadUserROIsDuringRestore {
                            self.scheduleAutoSaveSidecarIfEnabled()
                        }
                        return
                    }
                    self.managedROIs = loaded
                    self.selectedROIID = loaded.first?.id
                    self.selectedROIIDs = loaded.first.map { [$0.id] } ?? []
                    self.showManagedROIs = true
                    self.bumpROIGeometryRevision()
                    self.measureManagedROIs()
                    self.flashStatus("Restored \(loaded.count) saved ROI\(loaded.count == 1 ? "" : "s") from sidecar")
                    return
                }
                if hadUserROIsDuringRestore {
                    self.scheduleAutoSaveSidecarIfEnabled()
                }
            }
        }
    }
}
