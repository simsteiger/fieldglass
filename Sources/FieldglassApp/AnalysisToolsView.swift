import AppKit
import CoreGraphics
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Analysis Studio (Threshold & Particles + 2D Colocalization + Batch & Conditions)

enum AnalysisStudioTab: String, CaseIterable, Identifiable {
    case threshold = "Threshold & Particles"
    case colocalization = "2D Colocalization"
    case batchQC = "Batch & Conditions"
    var id: String { rawValue }
}

@MainActor
private final class ThresholdHistogramMemoBox {
    var key: String? = nil
    var stats: ChannelStats? = nil
    nonisolated init() {}
}

struct AnalysisToolsView: View {
    let model: AppModel

    // Threshold & Particle controls
    @ViewState private var minParticleAreaPx: Int = 8
    @ViewState private var maxParticleAreaText: String = ""
    @ViewState private var lastCommittedMaxParticleAreaText: String = ""
    @ViewState private var excludeEdgeParticles: Bool = false
    @ViewState private var liveAutoCount: Bool = true
    @ViewState private var didInitLiveAutoCount: Bool = false
    @ViewState private var lowerText: String = "500"
    @ViewState private var upperText: String = "65535"
    @ViewState private var particleSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "area", direction: .descending)
    @ViewState private var summarySortSpec: ScientificSortSpec? = nil
    @ViewState private var showParticleSummaryTable: Bool = false
    @ViewState private var selectedParticleID: Int? = nil
    @ViewState private var isCountingParticles: Bool = false
    @ViewState private var activeParticleRunToken: Int = 0
    @ViewState private var liveCountTask: Task<Void, Never>? = nil
    @ViewState private var lastCountedParticleSignature: String = ""
    @ViewState private var thresholdStatsCache: (key: String, stats: ChannelStats)? = nil
    @ViewState private var thresholdStatsTask: Task<Void, Never>? = nil
    @ViewState private var thresholdStatsMemo = ThresholdHistogramMemoBox()
    @ViewState private var thresholdFullDomain: Bool = false
    @ViewState private var suspendedThresholdForTab: Bool = false
    @ViewState private var lastScopedROIGeometrySignature: String = ""

    // 2D Colocalization controls
    @ViewState private var colocChannelA: Int = 0
    @ViewState private var colocChannelB: Int = 1
    @ViewState private var colocUsePartnerB: Bool = false
    @ViewState private var didInitColocDefaults: Bool = false
    @ViewState private var colocManualThresholds: Bool = false
    @ViewState private var manualThreshAText: String = ""
    @ViewState private var manualThreshBText: String = ""
    @ViewState private var lastCommittedColocManualThresholds: (a: UInt16, b: UInt16)? = nil
    @ViewState private var isComputingColoc: Bool = false
    @ViewState private var activeColocRunToken: Int = 0
    @ViewState private var suppressColocChangeTriggers: Bool = false

    private enum FocusedNumericField: Hashable {
        case thresholdLower
        case thresholdUpper
        case maxParticleArea
        case colocManualA
        case colocManualB
    }
    @FocusState private var focusedField: FocusedNumericField?

    // Chrome popovers
    @ViewState private var showROIScopePopover: Bool = false
    @ViewState private var showToolsPopover: Bool = false
    @ViewState private var showColocCopyPopover: Bool = false
    @ViewState private var showColocExportPopover: Bool = false

    private static let liveCountPixelLimit = 4_500_000

    private static func parseClampedUInt16(_ raw: String) -> UInt16? {
        guard let value = LocaleSafeNumberParser.parseDouble(raw) else { return nil }
        if value.isInfinite {
            return value > 0 ? UInt16.max : 0
        }
        if value <= 0 { return 0 }
        if value >= Double(UInt16.max) { return UInt16.max }
        return UInt16(clamping: Int(value.rounded()))
    }

    private static func parsePositiveAreaPx(_ raw: String) -> Int? {
        guard let value = LocaleSafeNumberParser.parseDouble(raw) else { return nil }
        if value.isInfinite {
            return value > 0 ? Int.max : nil
        }
        guard value > 0 else { return nil }
        let rounded = value.rounded()
        if rounded >= Double(Int.max / 2) { return Int.max }
        return max(1, Int(rounded))
    }

    private var effectiveMaxAreaPx: Int {
        guard let parsed = Self.parsePositiveAreaPx(maxParticleAreaText) else { return Int.max }
        return max(minParticleAreaPx, parsed)
    }

    private func scopedROIGeometrySignature(for id: UUID) -> String {
        guard let roi = model.managedROIs.first(where: { $0.id == id }) else {
            return "missing:\(id.uuidString)"
        }
        let b = roi.bounds
        let boundsSig = String(format: "%.3f,%.3f,%.3f,%.3f", b.origin.x, b.origin.y, b.size.width, b.size.height)
        let lineSig: String = {
            if let s = roi.lineStart, let e = roi.lineEnd {
                return String(format: "%.3f,%.3f-%.3f,%.3f", s.x, s.y, e.x, e.y)
            }
            return ""
        }()
        let ptsSig = roi.points.map { String(format: "%.3f,%.3f", $0.x, $0.y) }.joined(separator: ";")
        return "\(roi.id.uuidString)|\(roi.type.rawValue)|\(boundsSig)|\(lineSig)|\(ptsSig)"
    }

    private var activeScopePixelCount: Int {
        guard let b = model.bundle else { return 0 }
        if let r = model.resolvedAnalysisROIRect {
            return max(1, Int(r.width.rounded()) * Int(r.height.rounded()))
        }
        return b.width * b.height
    }

    private var activeScopeSummaryText: String {
        guard let b = model.bundle else { return "" }
        if let r = model.resolvedAnalysisROIRect {
            let w = Int(r.width.rounded()), h = Int(r.height.rounded())
            return "\(model.analysisScopeDisplayLabel) · \(w) × \(h) px"
        }
        return "\(b.width) × \(b.height) px · \(b.channels.count) ch"
    }

    private var calibrationSignature: String {
        let x = model.bundle?.physicalSizeXUm.map { String(format: "%.6g", $0) } ?? "none"
        let y = model.bundle?.physicalSizeYUm.map { String(format: "%.6g", $0) } ?? "none"
        return "\(x)|\(y)"
    }

    private var currentParticleInputSignature: String {
        let scopeTag: String = {
            switch model.analysisScope {
            case .fullImage:
                return "full"
            case .quickCrop:
                let r = model.spotROIRect.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" } ?? "none"
                return "crop:\(r)"
            case .roi(let id):
                return "roi:\(scopedROIGeometrySignature(for: id))"
            }
        }()
        return "\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(calibrationSignature)|\(model.thresholdChannelIndex)|\(model.thresholdLower)|\(model.thresholdUpper)|\(minParticleAreaPx)|\(effectiveMaxAreaPx)|\(excludeEdgeParticles ? 1 : 0)|\(scopeTag)"
    }

    private var isParticleCountStale: Bool {
        !liveAutoCount
            && !isCountingParticles
            && model.lastParticleSummary != nil
            && !lastCountedParticleSignature.isEmpty
            && lastCountedParticleSignature != currentParticleInputSignature
    }

    private var thresholdScopeCacheKey: String {
        switch model.analysisScope {
        case .fullImage:
            return "full"
        case .quickCrop:
            if let r = model.spotROIRect {
                let s = r.standardized
                return String(format: "crop:%.2f,%.2f,%.2f,%.2f", s.minX, s.minY, s.width, s.height)
            }
            return "full"
        case .roi(let id):
            return "roi:\(model.roiGeometryRevision):\(scopedROIGeometrySignature(for: id))"
        }
    }

    private func thresholdHistogramCacheKey(for ch: LoadedChannel) -> String {
        "\(model.loadToken):\(model.textureGeneration):\(model.imagePixelGeneration):\(ch.index):\(model.showRaw ? 1 : 0):\(thresholdScopeCacheKey)"
    }

    private nonisolated static func computeScopedThresholdStats(
        plane: TIFFPlane,
        roi: ImageJROI?
    ) -> ChannelStats? {
        guard plane.width > 0, plane.height > 0, !plane.pixels.isEmpty else { return nil }
        if let roi {
            let w = plane.width
            let h = plane.height
            if roi.type == .rect {
                let b = roi.bounds.standardized
                let x0 = max(0, min(w, Int(ceil(b.minX - 0.5))))
                let y0 = max(0, min(h, Int(ceil(b.minY - 0.5))))
                let x1 = max(x0, min(w, Int(ceil(b.maxX - 0.5))))
                let y1 = max(y0, min(h, Int(ceil(b.maxY - 0.5))))
                let rw = x1 - x0
                let rh = y1 - y0
                guard rw > 0, rh > 0 else { return nil }
                var scoped: [UInt16] = []
                scoped.reserveCapacity(rw * rh)
                plane.pixels.withUnsafeBufferPointer { buf in
                    guard let base = buf.baseAddress else { return }
                    for y in y0..<y1 {
                        let rowStart = y * w + x0
                        scoped.append(contentsOf: UnsafeBufferPointer(start: base.advanced(by: rowStart), count: rw))
                    }
                }
                guard !scoped.isEmpty else { return nil }
                return HistogramMath.computeStats(pixels: scoped, parallel: scoped.count >= 4_194_304)
            } else {
                let indices = ROIMeasurementEngine.samplePixelIndices(for: roi, width: w, height: h)
                guard !indices.isEmpty else { return nil }
                var scoped = [UInt16](repeating: 0, count: indices.count)
                plane.pixels.withUnsafeBufferPointer { src in
                    guard let sBase = src.baseAddress else { return }
                    scoped.withUnsafeMutableBufferPointer { dst in
                        guard let dBase = dst.baseAddress else { return }
                        for i in 0..<indices.count {
                            dBase[i] = sBase[indices[i]]
                        }
                    }
                }
                return HistogramMath.computeStats(pixels: scoped, parallel: scoped.count >= 4_194_304)
            }
        }
        return HistogramMath.computeStats(pixels: plane.pixels)
    }

    private func activeThresholdStats(for activeCh: LoadedChannel?) -> ChannelStats? {
        guard let ch = activeCh else { return nil }
        let roi = model.resolvedAnalysisROI
        let useRawPlane = model.showRaw && ch.rawPlane != nil
        guard useRawPlane || roi != nil else { return ch.stats }
        let key = thresholdHistogramCacheKey(for: ch)
        if let cached = thresholdStatsCache, cached.key == key {
            return cached.stats
        }
        if thresholdStatsMemo.key == key, let memoStats = thresholdStatsMemo.stats {
            return memoStats
        }
        let plane = (useRawPlane ? ch.rawPlane : nil) ?? ch.plane
        let estimatedPx: Int = {
            if let roi {
                let b = roi.bounds.standardized
                return max(0, Int(ceil(b.width))) * max(0, Int(ceil(b.height)))
            }
            return plane.pixels.count
        }()
        if estimatedPx <= 2_000_000, let computed = Self.computeScopedThresholdStats(plane: plane, roi: roi) {
            thresholdStatsMemo.key = key
            thresholdStatsMemo.stats = computed
            return computed
        }
        return ch.stats
    }

    private func activeThresholdDomain(for stats: ChannelStats?) -> (lo: UInt16, hi: UInt16) {
        if thresholdFullDomain {
            return (0, UInt16.max)
        }
        guard let stats else { return (0, UInt16.max) }
        let adaptiveLo = stats.adaptiveDomainMin
        let adaptiveHi = UInt16(min(Int(UInt16.max), max(Int(stats.adaptiveDomainMax), Int(adaptiveLo) + 1)))
        var lo = min(adaptiveLo, model.thresholdLower)
        var hi = adaptiveHi
        if model.thresholdUpper < UInt16.max {
            hi = max(hi, model.thresholdUpper)
        }
        if model.thresholdLower >= hi {
            hi = UInt16(min(Int(UInt16.max), Int(model.thresholdLower) + 1))
        }
        if hi <= lo {
            if lo == UInt16.max {
                lo = UInt16.max - 1
                hi = UInt16.max
            } else {
                hi = lo + 1
            }
        }
        return (lo, hi)
    }

    private var isLabelMaskBundle: Bool {
        model.bundle?.isLabelMask == true
    }

    private var areaScopedROIs: [ImageJROI] {
        model.managedROIs.filter { $0.type.isClosedArea }
    }

    private func refreshThresholdStatsIfNeeded() {
        thresholdStatsTask?.cancel()
        thresholdStatsTask = nil
        guard !isLabelMaskBundle,
              let b = model.bundle,
              !b.channels.isEmpty else {
            return
        }
        let safeIdx = b.channels.indices.contains(model.thresholdChannelIndex) ? model.thresholdChannelIndex : 0
        let ch = b.channels[safeIdx]
        let roi = model.resolvedAnalysisROI
        let useRawPlane = model.showRaw && ch.rawPlane != nil
        guard useRawPlane || roi != nil else { return }
        let key = thresholdHistogramCacheKey(for: ch)
        if thresholdStatsCache?.key == key { return }
        if thresholdStatsMemo.key == key, let memoStats = thresholdStatsMemo.stats {
            thresholdStatsCache = (key: key, stats: memoStats)
            return
        }
        let plane = (useRawPlane ? ch.rawPlane : nil) ?? ch.plane
        thresholdStatsTask = Task {
            let computed = await Task.detached(priority: .userInitiated) {
                Self.computeScopedThresholdStats(plane: plane, roi: roi)
            }.value
            await MainActor.run {
                guard !Task.isCancelled, let computed else { return }
                thresholdStatsMemo.key = key
                thresholdStatsMemo.stats = computed
                thresholdStatsCache = (key: key, stats: computed)
            }
        }
    }

    var body: some View {
        attachTertiaryObservers(attachSecondaryObservers(attachPrimaryObservers(rootContent)))
    }

    private var rootContent: some View {
        VStack(spacing: 0) {
            topTabBar
            Divider().overlay(Darkroom.hairline)
            if model.analysisStudioTab == .batchQC {
                BatchQCConditionsPane(model: model)
            } else if model.bundle == nil {
                emptyState
            } else if isLabelMaskBundle {
                labelMaskEmptyState
            } else {
                unifiedScopeBar
                if model.isDepthColorProjectionActive {
                    Divider().overlay(Darkroom.hairline)
                    depthColorGuardBanner
                }
                Divider().overlay(Darkroom.hairline)
                if model.analysisStudioTab == .threshold {
                    thresholdPane
                } else {
                    colocalizationPane
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .preferredColorScheme(.dark)
        .onAppear {
            if model.pendingOpenBatchQC {
                model.pendingOpenBatchQC = false
                model.analysisStudioTab = .batchQC
            }
            syncThresholdTextFields()
            initializeSmartDefaults()
            reconcileChannelIndices()
            reconcileScopedROI()
            if case .roi(let id) = model.analysisScope {
                lastScopedROIGeometrySignature = scopedROIGeometrySignature(for: id)
            } else {
                lastScopedROIGeometrySignature = ""
            }
            if isLabelMaskBundle {
                if model.thresholdEnabled {
                    model.thresholdEnabled = false
                    model.requestRedraw()
                }
                return
            }
            refreshThresholdStatsIfNeeded()
            if model.lastParticleSummary != nil && lastCountedParticleSignature.isEmpty {
                lastCountedParticleSignature = currentParticleInputSignature
            }
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            } else if model.analysisStudioTab == .threshold && liveAutoCount && model.lastParticleSummary == nil && activeScopePixelCount <= Self.liveCountPixelLimit && !model.isDepthColorProjectionActive {
                scheduleLiveParticleCount(immediate: true)
            }
        }
        .onDisappear {
            liveCountTask?.cancel()
            liveCountTask = nil
            thresholdStatsTask?.cancel()
            thresholdStatsTask = nil
            isCountingParticles = false
            isComputingColoc = false
            suspendedThresholdForTab = false
        }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.analysisStudioTab) { oldTab, tab in
                if oldTab == .threshold && tab != .threshold {
                    if model.thresholdEnabled {
                        suspendedThresholdForTab = true
                        model.thresholdEnabled = false
                        model.requestRedraw()
                    }
                } else if tab == .threshold && oldTab != .threshold {
                    if suspendedThresholdForTab {
                        suspendedThresholdForTab = false
                        if !model.isDepthColorProjectionActive && !isLabelMaskBundle {
                            model.thresholdEnabled = true
                            model.requestRedraw()
                        }
                    }
                }
                guard !isLabelMaskBundle else { return }
                if tab == .colocalization {
                    initializeSmartDefaults()
                    recomputeColocalization()
                } else if tab == .threshold && liveAutoCount && model.lastParticleSummary == nil && activeScopePixelCount <= Self.liveCountPixelLimit && !model.isDepthColorProjectionActive {
                    scheduleLiveParticleCount(immediate: true)
                }
            }
            .onChange(of: focusedField) { prev, next in
                guard prev != next else { return }
                switch prev {
                case .thresholdLower:
                    commitLowerField()
                case .thresholdUpper:
                    commitUpperField()
                case .maxParticleArea:
                    commitMaxParticleAreaField(immediate: true)
                case .colocManualA, .colocManualB:
                    commitColocManualFieldsIfNeeded(force: false)
                case nil:
                    break
                }
            }
            .onChange(of: model.thresholdLower) { _, _ in
                syncThresholdTextFields()
                if model.analysisStudioTab == .threshold {
                    scheduleLiveParticleCount(immediate: false)
                }
            }
            .onChange(of: model.thresholdUpper) { _, _ in
                syncThresholdTextFields()
                if model.analysisStudioTab == .threshold {
                    scheduleLiveParticleCount(immediate: false)
                }
            }
            .onChange(of: model.analysisScope) { _, scope in
                if case .roi(let id) = scope {
                    lastScopedROIGeometrySignature = scopedROIGeometrySignature(for: id)
                } else {
                    lastScopedROIGeometrySignature = ""
                }
                refreshAfterDataChange()
            }
            .onChange(of: model.imagePixelGeneration) { _, _ in
                invalidateThresholdCache(clearSummaryWhenManual: true)
                if isLabelMaskBundle {
                    liveCountTask?.cancel()
                    liveCountTask = nil
                    thresholdStatsTask?.cancel()
                    thresholdStatsTask = nil
                    isCountingParticles = false
                    isComputingColoc = false
                    suspendedThresholdForTab = false
                    if model.thresholdEnabled {
                        model.thresholdEnabled = false
                        model.requestRedraw()
                    }
                    return
                }
                initializeSmartDefaults()
                reconcileChannelIndices()
                reconcileScopedROI()
                refreshThresholdStatsIfNeeded()
                if activeScopePixelCount > Self.liveCountPixelLimit {
                    liveAutoCount = false
                }
                if model.analysisStudioTab == .colocalization {
                    recomputeColocalization()
                } else if model.analysisStudioTab == .threshold {
                    scheduleLiveParticleCount(immediate: true)
                }
            }
    }

    private func attachSecondaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.roiGeometryRevision) { _, _ in
                guard case .roi(let id) = model.analysisScope else { return }
                let nextSig = scopedROIGeometrySignature(for: id)
                guard nextSig != lastScopedROIGeometrySignature else { return }
                lastScopedROIGeometrySignature = nextSig
                refreshAfterDataChange()
            }
            .onChange(of: model.showRaw) { _, _ in
                refreshThresholdStatsIfNeeded()
                refreshAfterDataChange()
            }
            .onChange(of: model.compareGeneration) { _, _ in
                reconcilePartnerChannelIndices()
                if model.analysisStudioTab == .colocalization {
                    recomputeColocalization()
                }
            }
            .onChange(of: model.thresholdChannelIndex) { _, _ in
                invalidateThresholdCache()
                refreshThresholdStatsIfNeeded()
                if model.analysisStudioTab == .threshold {
                    scheduleLiveParticleCount(immediate: true)
                }
            }
            .onChange(of: model.managedROIs.map(\.id)) { _, _ in
                reconcileScopedROI()
            }
            .onChange(of: model.spotROIRect) { _, _ in
                guard model.analysisScope == .quickCrop else { return }
                if model.spotROIRect == nil {
                    model.setAnalysisScope(.fullImage)
                } else {
                    refreshAfterDataChange()
                }
            }
    }

    private func attachTertiaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: calibrationSignature) { _, _ in
                lastCountedParticleSignature = ""
                if liveAutoCount && model.analysisStudioTab == .threshold
                    && activeScopePixelCount <= Self.liveCountPixelLimit
                    && !model.isDepthColorProjectionActive
                    && !isLabelMaskBundle {
                    scheduleLiveParticleCount(immediate: true)
                }
            }
            .onChange(of: model.activePartnerSamplingTransform) { _, _ in
                if colocUsePartnerB && model.analysisStudioTab == .colocalization && !isLabelMaskBundle {
                    recomputeColocalization()
                }
            }
            .onChange(of: model.pendingOpenBatchQC) { _, pending in
                if pending {
                    model.pendingOpenBatchQC = false
                    model.analysisStudioTab = .batchQC
                }
            }
            .onChange(of: model.loadToken) { _, _ in
                suspendedThresholdForTab = false
                didInitColocDefaults = false
                colocManualThresholds = false
                lastCommittedColocManualThresholds = nil
                manualThreshAText = ""
                manualThreshBText = ""
                thresholdStatsCache = nil
                thresholdStatsMemo.key = nil
                thresholdStatsMemo.stats = nil
                thresholdStatsTask?.cancel()
                thresholdStatsTask = nil
                if isLabelMaskBundle {
                    liveCountTask?.cancel()
                    liveCountTask = nil
                    isCountingParticles = false
                    isComputingColoc = false
                    if model.thresholdEnabled {
                        model.thresholdEnabled = false
                        model.requestRedraw()
                    }
                    return
                }
                refreshThresholdStatsIfNeeded()
                if !model.isLoading && model.analysisStudioTab == .colocalization {
                    initializeSmartDefaults()
                    recomputeColocalization()
                }
            }
            .onChange(of: model.textureGeneration) { _, _ in
                refreshThresholdStatsIfNeeded()
            }
    }

    private func refreshAfterDataChange() {
        invalidateThresholdCache()
        guard !isLabelMaskBundle else { return }
        refreshThresholdStatsIfNeeded()
        if model.analysisStudioTab == .colocalization {
            recomputeColocalization()
        } else if model.analysisStudioTab == .threshold {
            scheduleLiveParticleCount(immediate: true)
        }
    }

    // MARK: State Synchronization & Async Compute

    private func syncThresholdTextFields() {
        let lo = "\(model.thresholdLower)"
        let hi = "\(model.thresholdUpper)"
        if lowerText != lo { lowerText = lo }
        if upperText != hi { upperText = hi }
    }

    private func commitLowerField() {
        guard !isLabelMaskBundle else {
            syncThresholdTextFields()
            return
        }
        if let clamped = Self.parseClampedUInt16(lowerText) {
            let nextUpper = max(clamped, model.thresholdUpper)
            if clamped != model.thresholdLower || nextUpper != model.thresholdUpper {
                model.setManualThreshold(lower: clamped, upper: nextUpper)
            }
        }
        syncThresholdTextFields()
    }

    private func commitUpperField() {
        guard !isLabelMaskBundle else {
            syncThresholdTextFields()
            return
        }
        if let clamped = Self.parseClampedUInt16(upperText) {
            let nextLower = min(clamped, model.thresholdLower)
            if nextLower != model.thresholdLower || clamped != model.thresholdUpper {
                model.setManualThreshold(lower: nextLower, upper: clamped)
            }
        }
        syncThresholdTextFields()
    }

    private func reconcileScopedROI() {
        if case .roi(let id) = model.analysisScope,
           !model.managedROIs.contains(where: { $0.id == id && $0.type.isClosedArea }) {
            model.setAnalysisScope(.fullImage)
        }
    }

    private func commitMaxParticleAreaField(immediate: Bool) {
        let trimmed = maxParticleAreaText.trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitized: String
        if trimmed.isEmpty {
            sanitized = ""
        } else if let parsed = Self.parsePositiveAreaPx(trimmed), parsed != Int.max {
            sanitized = "\(max(minParticleAreaPx, parsed))"
        } else {
            sanitized = ""
        }
        lastCommittedMaxParticleAreaText = sanitized
        if maxParticleAreaText != sanitized {
            maxParticleAreaText = sanitized
        }
        if lastCountedParticleSignature != currentParticleInputSignature {
            scheduleLiveParticleCount(immediate: immediate)
        }
    }

    private func invalidateThresholdCache(clearSummaryWhenManual: Bool = false) {
        model.thresholdPrefixCache = nil
        selectedParticleID = nil
        if clearSummaryWhenManual && !liveAutoCount {
            model.lastParticleSummary = nil
            lastCountedParticleSignature = ""
        }
        model.activeAutoThresholdMethod = nil
    }

    private static func isNuclearOrBrightfieldChannel(_ ch: LoadedChannel) -> Bool {
        if let nm = ch.wavelengthNm, nm > 0 { return nm < 450 }
        let lower = ch.label.lowercased()
        let tokens = Set(lower.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        if lower.contains("dapi") || lower.contains("hoechst") || lower.contains("405") {
            return true
        }
        if lower.contains("brightfield") || lower.contains("transmitted")
            || tokens.contains("bf") || tokens.contains("dic") || tokens.contains("phase") {
            return true
        }
        return false
    }

    private static func preferredColocChannelPair(in bundle: ChannelBundle) -> (Int, Int)? {
        guard bundle.channels.count >= 2 else { return nil }
        let visibleNonNuclear = bundle.channels.indices.filter { idx in
            let ch = bundle.channels[idx]
            return ch.display.isVisible && !isNuclearOrBrightfieldChannel(ch)
        }
        if visibleNonNuclear.count >= 2 {
            return (visibleNonNuclear[0], visibleNonNuclear[1])
        }
        let visibleAll = bundle.channels.indices.filter { bundle.channels[$0].display.isVisible }
        if visibleAll.count >= 2 {
            return (visibleAll[0], visibleAll[1])
        }
        let nonNuclearAll = bundle.channels.indices.filter { !isNuclearOrBrightfieldChannel(bundle.channels[$0]) }
        if nonNuclearAll.count >= 2 {
            return (nonNuclearAll[0], nonNuclearAll[1])
        }
        return (0, 1)
    }

    private func initializeSmartDefaults() {
        guard let b = model.bundle else { return }
        if !didInitLiveAutoCount {
            didInitLiveAutoCount = true
            liveAutoCount = activeScopePixelCount <= Self.liveCountPixelLimit
        }
        if model.analysisStudioTab == .colocalization && !didInitColocDefaults {
            didInitColocDefaults = true
            if let pair = Self.preferredColocChannelPair(in: b) {
                colocUsePartnerB = false
                colocChannelA = pair.0
                colocChannelB = pair.1
            } else if let p = model.compareBundle, !p.channels.isEmpty {
                colocChannelA = 0
                colocUsePartnerB = true
                colocChannelB = 0
            } else {
                colocChannelA = 0
                colocUsePartnerB = false
                colocChannelB = 0
            }
        }
    }

    private func reconcileChannelIndices() {
        let hasPartner = !(model.compareBundle?.channels.isEmpty ?? true)
        if colocUsePartnerB && !hasPartner {
            colocUsePartnerB = false
        }
        if let b = model.bundle, !b.channels.isEmpty {
            if !b.channels.indices.contains(model.thresholdChannelIndex) {
                model.thresholdChannelIndex = 0
            }
            if colocChannelA >= b.channels.count { colocChannelA = 0 }
            if !colocUsePartnerB {
                if b.channels.count >= 2 {
                    if colocChannelB >= b.channels.count || colocChannelB == colocChannelA {
                        colocChannelB = (colocChannelA == 0 ? 1 : 0)
                    }
                } else if hasPartner {
                    colocUsePartnerB = true
                    colocChannelB = 0
                } else {
                    colocChannelB = 0
                }
            } else if let p = model.compareBundle, colocChannelB >= p.channels.count {
                colocChannelB = 0
            }
        }
    }

    private func reconcilePartnerChannelIndices() {
        let pCount = model.compareBundle?.channels.count ?? 0
        if pCount > 0 {
            if (model.bundle?.channels.count ?? 0) < 2 && !colocUsePartnerB {
                suppressColocChangeTriggers = true
                colocUsePartnerB = true
                colocChannelB = 0
                DispatchQueue.main.async { suppressColocChangeTriggers = false }
            } else if colocUsePartnerB && colocChannelB >= pCount {
                colocChannelB = 0
            }
        } else if colocUsePartnerB {
            suppressColocChangeTriggers = true
            colocUsePartnerB = false
            let chCount = model.bundle?.channels.count ?? 0
            colocChannelB = chCount >= 2 ? (colocChannelA == 0 ? 1 : 0) : 0
            DispatchQueue.main.async { suppressColocChangeTriggers = false }
        }
    }

    private func scheduleLiveParticleCount(immediate: Bool) {
        liveCountTask?.cancel()
        guard liveAutoCount, model.bundle != nil, !isLabelMaskBundle, !model.isDepthColorProjectionActive else { return }
        let minPx = max(1, minParticleAreaPx)
        let maxPx = effectiveMaxAreaPx
        let excl = excludeEdgeParticles
        liveCountTask = Task {
            if !immediate {
                try? await Task.sleep(for: .milliseconds(140))
            }
            guard !Task.isCancelled else { return }
            let runSignature = currentParticleInputSignature
            activeParticleRunToken &+= 1
            let myToken = activeParticleRunToken
            isCountingParticles = true
            model.runParticleAnalysisAsync(
                minAreaPx: minPx,
                maxAreaPx: maxPx,
                excludeEdges: excl,
                silent: true
            ) { wasSuperseded in
                guard activeParticleRunToken == myToken else { return }
                isCountingParticles = false
                if !wasSuperseded {
                    lastCountedParticleSignature = runSignature
                }
            }
        }
    }

    private func runManualParticleCount() {
        guard !isLabelMaskBundle, !model.isDepthColorProjectionActive else { return }
        liveCountTask?.cancel()
        let runSignature = currentParticleInputSignature
        activeParticleRunToken &+= 1
        let myToken = activeParticleRunToken
        isCountingParticles = true
        model.runParticleAnalysisAsync(
            minAreaPx: max(1, minParticleAreaPx),
            maxAreaPx: effectiveMaxAreaPx,
            excludeEdges: excludeEdgeParticles,
            silent: false
        ) { wasSuperseded in
            guard activeParticleRunToken == myToken else { return }
            isCountingParticles = false
            if !wasSuperseded {
                lastCountedParticleSignature = runSignature
            }
        }
    }

    private func addCurrentParticlesToROIManager() {
        guard !isLabelMaskBundle, !model.isDepthColorProjectionActive else { return }
        let needsRecompute = isParticleCountStale
            || model.lastParticleSummary == nil
            || (!lastCountedParticleSignature.isEmpty && lastCountedParticleSignature != currentParticleInputSignature)
        if needsRecompute {
            liveCountTask?.cancel()
            let runSignature = currentParticleInputSignature
            activeParticleRunToken &+= 1
            let myToken = activeParticleRunToken
            isCountingParticles = true
            model.runParticleAnalysisAsync(
                minAreaPx: max(1, minParticleAreaPx),
                maxAreaPx: effectiveMaxAreaPx,
                excludeEdges: excludeEdgeParticles,
                silent: true
            ) { wasSuperseded in
                guard activeParticleRunToken == myToken else { return }
                isCountingParticles = false
                guard !wasSuperseded else { return }
                lastCountedParticleSignature = runSignature
                if let summary = model.lastParticleSummary, !summary.particles.isEmpty {
                    model.addDetectedParticlesToROIManager()
                } else {
                    model.flashStatus("0 objects match current threshold & size filters")
                }
            }
        } else {
            model.addDetectedParticlesToROIManager()
        }
    }

    private func parseClampedManualThreshold(_ raw: String, fallback: UInt16) -> (value: UInt16, text: String) {
        guard let clamped = Self.parseClampedUInt16(raw) else {
            return (fallback, "\(fallback)")
        }
        return (clamped, "\(clamped)")
    }

    private func commitColocManualFieldsIfNeeded(force: Bool) {
        guard colocManualThresholds else { return }
        let fallbackA = lastCommittedColocManualThresholds?.a ?? model.lastColocalization?.thresholdA ?? 0
        let fallbackB = lastCommittedColocManualThresholds?.b ?? model.lastColocalization?.thresholdB ?? 0
        let parsedA = parseClampedManualThreshold(manualThreshAText, fallback: fallbackA)
        let parsedB = parseClampedManualThreshold(manualThreshBText, fallback: fallbackB)
        if manualThreshAText != parsedA.text { manualThreshAText = parsedA.text }
        if manualThreshBText != parsedB.text { manualThreshBText = parsedB.text }
        if force || lastCommittedColocManualThresholds?.a != parsedA.value || lastCommittedColocManualThresholds?.b != parsedB.value {
            recomputeColocalization()
        }
    }

    private func recomputeColocalization() {
        guard model.analysisStudioTab == .colocalization else { return }
        guard let b = model.bundle, !b.isLabelMask, !b.channels.isEmpty else {
            isComputingColoc = false
            return
        }
        let hasPartner = !(model.compareBundle?.channels.isEmpty ?? true)
        guard b.channels.count >= 2 || hasPartner else {
            model.lastColocalization = nil
            return
        }
        let safeA = min(colocChannelA, b.channels.count - 1)
        let maxB = colocUsePartnerB
            ? max(0, (model.compareBundle?.channels.count ?? 1) - 1)
            : max(0, b.channels.count - 1)
        let safeB = min(colocChannelB, maxB)

        let manualA: UInt16?
        let manualB: UInt16?
        if colocManualThresholds {
            let fallbackA = lastCommittedColocManualThresholds?.a ?? model.lastColocalization?.thresholdA ?? 0
            let fallbackB = lastCommittedColocManualThresholds?.b ?? model.lastColocalization?.thresholdB ?? 0
            let parsedA = parseClampedManualThreshold(manualThreshAText, fallback: fallbackA)
            let parsedB = parseClampedManualThreshold(manualThreshBText, fallback: fallbackB)
            if manualThreshAText != parsedA.text { manualThreshAText = parsedA.text }
            if manualThreshBText != parsedB.text { manualThreshBText = parsedB.text }
            manualA = parsedA.value
            manualB = parsedB.value
            lastCommittedColocManualThresholds = (parsedA.value, parsedB.value)
        } else {
            manualA = nil
            manualB = nil
            lastCommittedColocManualThresholds = nil
        }

        activeColocRunToken &+= 1
        let myToken = activeColocRunToken
        isComputingColoc = true
        model.runColocalizationAsync(
            channelA: safeA,
            channelB: safeB,
            usePartnerB: colocUsePartnerB,
            roiID: nil,
            manualThresholdA: manualA,
            manualThresholdB: manualB
        ) { res, wasSuperseded in
            guard activeColocRunToken == myToken else { return }
            isComputingColoc = false
            guard !wasSuperseded else { return }
            if let res, !colocManualThresholds {
                manualThreshAText = "\(res.thresholdA)"
                manualThreshBText = "\(res.thresholdB)"
            }
        }
    }

    // MARK: Empty State, Header & Scope Bar

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg.rectangle")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("No image open")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("Open a fluorescence image or stack to measure thresholds, objects, or 2D colocalization.")
                .font(.system(size: 12))
                .foregroundStyle(Darkroom.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var labelMaskEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "circle.hexagongrid")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(Darkroom.tertiary)
            Text("Standalone Label Mask")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Darkroom.secondary)
            Text("Threshold and Colocalization require a fluorescence image — standalone label masks contain integer cell IDs.")
                .font(.system(size: 12))
                .foregroundStyle(Darkroom.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var topTabBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Text("Analysis Studio")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
            }

            DarkroomSegmentedSwitch(
                options: AnalysisStudioTab.allCases.map { (value: $0, title: $0.rawValue) },
                selection: Binding(
                    get: { model.analysisStudioTab },
                    set: { model.analysisStudioTab = $0 }
                ),
                compact: true
            )
            .fixedSize()

            Spacer(minLength: 8)

            Button {
                showToolsPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("Tools")
                    Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showToolsPopover || model.showPixelMatrix))
            .popover(isPresented: $showToolsPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    popoverToolRow(title: "Masks Manager", shortcut: "⇧⌘M", symbol: "circle.hexagongrid", active: model.showMaskManager) {
                        showToolsPopover = false
                        model.openMaskManager()
                    }
                    popoverToolRow(
                        title: "Cellpose Segmentation…",
                        shortcut: "⌥⌘C",
                        symbol: "brain.head.profile",
                        active: false,
                        disabled: model.bundle == nil || isLabelMaskBundle
                    ) {
                        showToolsPopover = false
                        if case .roi(let id) = model.analysisScope {
                            model.openCellposeForROI(id)
                        } else {
                            model.openCellposeForActiveRegion(restrictToROI: model.analysisScope != .fullImage)
                        }
                    }
                    popoverToolRow(title: "9×9 Pixel Matrix", shortcut: "", symbol: "grid", active: model.showPixelMatrix) {
                        showToolsPopover = false
                        model.togglePixelMatrix()
                    }
                }
                .padding(8)
                .frame(width: 220)
                .background(Darkroom.card)
                .preferredColorScheme(.dark)
            }

            WorkbenchWindowTrailingControls(model: model, kind: .analysisStudio, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func popoverToolRow(
        title: String,
        shortcut: String,
        symbol: String,
        active: Bool,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(active ? WorkbenchPalette.emerald : Darkroom.secondary)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(.system(size: 12))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if !shortcut.isEmpty {
                    Text(verbatim: shortcut)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 5).fill(active ? Color.white.opacity(0.08) : Color.clear))
            .contentShape(Rectangle())
            .opacity(disabled ? 0.45 : 1.0)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var unifiedScopeBar: some View {
        let hasCrop: Bool = {
            guard let r = model.spotROIRect else { return false }
            return r.width >= AppModel.minROISizePx && r.height >= AppModel.minROISizePx
        }()
        return HStack(spacing: 8) {
            Text("Scope")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Darkroom.secondary)

            Button("Full Image") {
                model.setAnalysisScope(.fullImage)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: model.analysisScope == .fullImage))

            if hasCrop {
                Button("Active Crop") {
                    model.setAnalysisScope(.quickCrop)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: model.analysisScope == .quickCrop))
            }

            if !areaScopedROIs.isEmpty {
                roiScopePickerButton
            }

            Spacer(minLength: 8)

            Text(verbatim: activeScopeSummaryText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(model.analysisScope == .fullImage ? Darkroom.tertiary : WorkbenchPalette.emerald)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(Darkroom.sidebar.opacity(0.42))
    }

    private var depthColorGuardBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.amber)
            Text("Depth-Color Z-projection is visual-only — RGB depth-coded pixel values are not quantitative fluorescence intensities.")
                .font(.system(size: 11.5))
                .foregroundStyle(Darkroom.text)
                .lineLimit(2)
            Spacer(minLength: 6)
            Button("Max Intensity (MIP)") {
                model.setZProjectionMode(.max)
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
            .fixedSize()
            .help("Switch Z-projection from Depth-Color to quantitative Max Intensity Projection")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Darkroom.amber.opacity(0.11))
    }

    private var roiScopePickerButton: some View {
        let areaROIs = areaScopedROIs
        let isROIScope: Bool = {
            if case .roi = model.analysisScope { return true }
            return false
        }()
        return Button {
            showROIScopePopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "selection.pin.in.out").font(.system(size: 10))
                Text(verbatim: isROIScope ? model.analysisScopeDisplayLabel : "ROI (\(areaROIs.count))")
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
            }
        }
        .buttonStyle(DarkroomButtonStyle(compact: true, active: isROIScope || showROIScopePopover))
        .popover(isPresented: $showROIScopePopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Select ROI")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.secondary)
                    .padding(.bottom, 2)
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(areaROIs) { roi in
                            let isSelected: Bool = {
                                if case .roi(let cur) = model.analysisScope { return cur == roi.id }
                                return false
                            }()
                            Button {
                                model.setAnalysisScope(.roi(roi.id))
                                showROIScopePopover = false
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(isSelected ? WorkbenchPalette.emerald : Darkroom.tertiary)
                                    Text(verbatim: roi.name)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(Darkroom.text)
                                        .lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(verbatim: roi.type.displayName)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(Darkroom.tertiary)
                                }
                                .padding(.horizontal, 7).padding(.vertical, 4)
                                .background(RoundedRectangle(cornerRadius: 5).fill(isSelected ? Color.white.opacity(0.09) : Color.clear))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
            .padding(10)
            .frame(width: 248)
            .background(Darkroom.card)
        }
    }

    // MARK: Tab 1 — Threshold & Particles

    private var thresholdPane: some View {
        let channels = model.bundle?.channels ?? []
        let safeIdx = channels.indices.contains(model.thresholdChannelIndex) ? model.thresholdChannelIndex : 0
        let activeCh = channels.indices.contains(safeIdx) ? channels[safeIdx] : nil
        let cov = model.liveThresholdCoverage()
        let depthBlocked = model.isDepthColorProjectionActive

        return HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    thresholdOverlayCard(channels: channels)
                    thresholdRangeCard(activeCh: activeCh, cov: cov)
                    particleFilterCard
                    if let s = model.lastParticleSummary, !s.particles.isEmpty {
                        particleOutputActions(count: s.particles.count)
                    }
                }
                .padding(14)
            }
            .disabled(depthBlocked)
            .opacity(depthBlocked ? 0.55 : 1.0)
            .frame(width: 380)
            .clipped()

            Divider().overlay(Darkroom.hairline)

            particleResultsColumn(cov: cov)
                .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
        }
    }

    private func thresholdOverlayCard(channels: [LoadedChannel]) -> some View {
        let safeIdx = channels.indices.contains(model.thresholdChannelIndex) ? model.thresholdChannelIndex : 0
        let isChannelHidden = channels.indices.contains(safeIdx) && !channels[safeIdx].display.isVisible

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                DarkroomEyeToggle(
                    isVisible: model.thresholdEnabled,
                    label: "Overlay",
                    helpText: "Show or hide live threshold overlay on the canvas"
                ) {
                    model.toggleThresholdOverlay()
                }

                DarkroomPopUp(
                    options: channels.map { (value: $0.index, title: "Ch \($0.index + 1) · \($0.label)") },
                    selection: model.thresholdChannelIndex,
                    compact: true,
                    fill: true
                ) { next in
                    model.thresholdChannelIndex = next
                    model.thresholdPrefixCache = nil
                    model.requestRedraw()
                }
            }

            if isChannelHidden {
                HStack(spacing: 6) {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.amber)
                    Text("Channel hidden")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Darkroom.amber)
                    Spacer(minLength: 4)
                    Button("Show Channel") {
                        model.unhideChannelsSilently([safeIdx])
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.amber.opacity(0.10)))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.amber.opacity(0.28)))
            }

            HStack(spacing: 8) {
                Text("Style")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 48, alignment: .leading)
                DarkroomSegmentedSwitch(
                    options: [(value: 0, title: "Red Fill"), (value: 1, title: "Over/Under"), (value: 2, title: "Outline")],
                    selection: model.thresholdOverlayMode,
                    compact: true,
                    fill: true
                ) { code in
                    model.thresholdOverlayMode = code
                    model.requestRedraw()
                }
            }

            HStack(spacing: 8) {
                Text("Opacity")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 48, alignment: .leading)
                Slider(value: Binding(
                    get: { Double(model.thresholdOpacity) },
                    set: { model.thresholdOpacity = Float($0); model.requestRedraw() }
                ), in: 0.1...0.95)
                .controlSize(.mini)
                Text(verbatim: "\(Int((model.thresholdOpacity * 100).rounded()))%")
                    .font(Darkroom.mono)
                    .foregroundStyle(Darkroom.secondary)
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func thresholdRangeCard(activeCh: LoadedChannel?, cov: (foreground: Int, total: Int, percent: Double)) -> some View {
        let displayStats = activeThresholdStats(for: activeCh)
        let showingRawHistogram = model.showRaw && activeCh?.rawPlane != nil
        let domain = activeThresholdDomain(for: displayStats)
        let histDomainMin: UInt16 = domain.lo
        let histDomainMax: UInt16 = domain.hi
        let sliderMin = Double(histDomainMin)
        let sliderMax = Double(max(Int(histDomainMax), Int(histDomainMin) + 1))
        let isNoUpperCut: Bool = (model.thresholdUpper == UInt16.max)
            || (!thresholdFullDomain
                && displayStats != nil
                && model.thresholdUpper >= histDomainMax
                && model.thresholdUpper >= (displayStats?.maxValue ?? UInt16.max))

        return VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(showingRawHistogram ? "Threshold (16-bit · Raw)" : "Threshold (16-bit)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                Text(verbatim: model.activeAutoThresholdMethod?.rawValue ?? "Manual")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(model.activeAutoThresholdMethod != nil ? WorkbenchPalette.emerald : Darkroom.secondary)
                Button("Reset") {
                    model.applyAutoThreshold(.otsu)
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .help("Reset to Otsu auto-threshold")
            }

            HStack(spacing: 4) {
                ForEach(AutoThresholdMethod.allCases) { method in
                    Button(method.rawValue) {
                        model.applyAutoThreshold(method)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.activeAutoThresholdMethod == method))
                    .help(method.summary)
                }
            }

            if let stats = displayStats {
                HStack(spacing: 6) {
                    if model.resolvedAnalysisROI != nil {
                        HStack(spacing: 4) {
                            Image(systemName: "viewfinder")
                                .font(.system(size: 10))
                            Text(verbatim: "\(model.analysisScopeDisplayLabel) histogram")
                                .font(.system(size: 10, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .help("Histogram distribution, auto-thresholds, area coverage, and object counts all evaluate the active \(model.analysisScopeDisplayLabel) pixel population")
                    }
                    Spacer(minLength: 4)
                    DarkroomSegmentedSwitch(
                        options: [(value: false, title: "Data"), (value: true, title: "Full")],
                        selection: $thresholdFullDomain,
                        compact: true,
                        helpText: "Switch histogram and sliders between active data range and full 16-bit (0–65,535)"
                    )
                    .fixedSize()
                }

                ThresholdHistogramView(
                    stats: stats,
                    domainLo: histDomainMin,
                    domainHi: histDomainMax,
                    lower: model.thresholdLower,
                    upper: model.thresholdUpper,
                    overlayMode: model.thresholdOverlayMode,
                    useFullDomain: thresholdFullDomain,
                    onDragRange: { lo, hi in model.setManualThreshold(lower: lo, upper: hi) }
                )
                .frame(height: 92)

                HStack {
                    Text(verbatim: Fmt.grouped(histDomainMin))
                    Spacer()
                    let mid = (Int(histDomainMin) + Int(histDomainMax)) / 2
                    Text(verbatim: Fmt.grouped(mid))
                    Spacer()
                    Text(verbatim: Fmt.grouped(histDomainMax))
                }
                .font(.system(size: 10, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(Darkroom.tertiary)
            }

            // Lower slider + exact uint16 numeric field (unified domain with histogram & Upper slider)
            HStack(spacing: 8) {
                Text("Lower")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 42, alignment: .leading)
                Slider(value: Binding(
                    get: { min(max(Double(model.thresholdLower), sliderMin), sliderMax) },
                    set: {
                        let lo = UInt16(clamping: Int($0.rounded()))
                        model.setManualThreshold(lower: lo, upper: max(lo, model.thresholdUpper))
                    }
                ), in: sliderMin...sliderMax)
                .controlSize(.mini)
                TextField("0", text: $lowerText)
                    .font(Darkroom.mono)
                    .foregroundStyle(Darkroom.text)
                    .multilineTextAlignment(.trailing)
                    .darkroomField(height: 24)
                    .frame(width: 68)
                    .focused($focusedField, equals: .thresholdLower)
                    .onSubmit {
                        commitLowerField()
                        focusedField = nil
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
                    .onExitCommand {
                        syncThresholdTextFields()
                        focusedField = nil
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
            }

            // Upper slider + exact uint16 numeric field (unified domain with histogram & Lower slider)
            VStack(alignment: .trailing, spacing: 3) {
                HStack(spacing: 8) {
                    Text("Upper")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                        .frame(width: 42, alignment: .leading)
                    Slider(value: Binding(
                        get: { min(max(Double(model.thresholdUpper), sliderMin), sliderMax) },
                        set: {
                            let rounded = Int($0.rounded())
                            if Int(model.thresholdUpper) == rounded { return }
                            let hi: UInt16 = (!thresholdFullDomain && histDomainMax < UInt16.max && rounded >= Int(histDomainMax))
                                ? UInt16.max
                                : UInt16(clamping: rounded)
                            model.setManualThreshold(lower: min(hi, model.thresholdLower), upper: hi)
                        }
                    ), in: sliderMin...sliderMax)
                    .controlSize(.mini)
                    TextField("65535", text: $upperText)
                        .font(Darkroom.mono)
                        .foregroundStyle(Darkroom.text)
                        .multilineTextAlignment(.trailing)
                        .darkroomField(height: 24)
                        .frame(width: 68)
                        .focused($focusedField, equals: .thresholdUpper)
                        .onSubmit {
                            commitUpperField()
                            focusedField = nil
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                        .onExitCommand {
                            syncThresholdTextFields()
                            focusedField = nil
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                }
            }

            HStack(spacing: 6) {
                Text(verbatim: String(format: "Area %.2f%%", cov.percent))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.secondary)
                Text(verbatim: "· \(Fmt.grouped(cov.foreground)) / \(Fmt.grouped(cov.total)) px")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                Spacer(minLength: 4)
                if isNoUpperCut && (focusedField != .thresholdUpper || !thresholdFullDomain) {
                    Text("No upper cut")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule().fill(Color.white.opacity(0.06))
                        )
                        .fixedSize()
                        .help(model.thresholdUpper == UInt16.max
                              ? "Upper threshold is open (65,535) — all pixels ≥ Lower are included"
                              : "Upper threshold (\(Fmt.grouped(model.thresholdUpper))) covers the maximum intensity in the active scope")
                }
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private var particleFilterCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Object Filters")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if isCountingParticles {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                }
            }

            HStack(spacing: 10) {
                HStack(spacing: 5) {
                    Text("Min px")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                    HStack(spacing: 0) {
                        Button {
                            minParticleAreaPx = max(1, minParticleAreaPx - 2)
                        } label: {
                            Image(systemName: "minus")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .disabled(minParticleAreaPx <= 1)
                        .accessibilityLabel("Decrease minimum particle area")

                        Rectangle()
                            .fill(Darkroom.hairline)
                            .frame(width: 1, height: 14)

                        Text(verbatim: "\(minParticleAreaPx)")
                            .font(Darkroom.mono)
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.text)
                            .frame(minWidth: 34, alignment: .center)
                            .padding(.horizontal, 4)

                        Rectangle()
                            .fill(Darkroom.hairline)
                            .frame(width: 1, height: 14)

                        Button {
                            minParticleAreaPx = min(50_000, minParticleAreaPx + 2)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                        .disabled(minParticleAreaPx >= 50_000)
                        .accessibilityLabel("Increase minimum particle area")
                    }
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .fill(Darkroom.well)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                            .strokeBorder(Darkroom.hairline, lineWidth: 1)
                    )
                    .onChange(of: minParticleAreaPx) { _, _ in
                        scheduleLiveParticleCount(immediate: false)
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    Text("Max px")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.secondary)
                    TextField("∞", text: $maxParticleAreaText)
                        .font(Darkroom.mono)
                        .foregroundStyle(Darkroom.text)
                        .multilineTextAlignment(.trailing)
                        .darkroomField(height: 24)
                        .frame(width: 68)
                        .focused($focusedField, equals: .maxParticleArea)
                        .onChange(of: maxParticleAreaText) { _, next in
                            let trimmed = next.trimmingCharacters(in: .whitespacesAndNewlines)
                            if trimmed.isEmpty {
                                scheduleLiveParticleCount(immediate: false)
                            } else if let parsed = Self.parsePositiveAreaPx(trimmed), parsed >= minParticleAreaPx {
                                scheduleLiveParticleCount(immediate: false)
                            }
                        }
                        .onSubmit {
                            commitMaxParticleAreaField(immediate: true)
                            focusedField = nil
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                        .onExitCommand {
                            let didRevert = maxParticleAreaText != lastCommittedMaxParticleAreaText
                            maxParticleAreaText = lastCommittedMaxParticleAreaText
                            focusedField = nil
                            NSApp.keyWindow?.makeFirstResponder(nil)
                            if didRevert || lastCountedParticleSignature != currentParticleInputSignature {
                                scheduleLiveParticleCount(immediate: true)
                            }
                        }
                }
            }

            HStack(spacing: 6) {
                DarkroomSwitchToggle(
                    "Exclude border",
                    isOn: $excludeEdgeParticles,
                    compact: true,
                    helpText: "Skip objects touching the image or ROI border"
                )
                .onChange(of: excludeEdgeParticles) { _, _ in
                    scheduleLiveParticleCount(immediate: true)
                }

                DarkroomSwitchToggle(
                    "Live count",
                    isOn: $liveAutoCount,
                    compact: true,
                    helpText: "Automatically recount objects as you adjust threshold or filters"
                )
                .onChange(of: liveAutoCount) { _, on in
                    if on { scheduleLiveParticleCount(immediate: true) }
                }

                Spacer(minLength: 4)

                Button {
                    runManualParticleCount()
                } label: {
                    Label("Count", systemImage: "sparkle.magnifyingglass")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func particleOutputActions(count: Int) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    model.convertThresholdToMaskOverlay(
                        minAreaPx: minParticleAreaPx,
                        maxAreaPx: effectiveMaxAreaPx,
                        excludeEdges: excludeEdgeParticles
                    )
                } label: {
                    Label("Create Mask Layer", systemImage: "hexagon.fill")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: !model.isDepthColorProjectionActive, fill: true))
                .help("Convert these filtered objects into a segmentation mask layer")

                Button {
                    model.saveThresholdMaskTIFF(
                        minAreaPx: minParticleAreaPx,
                        maxAreaPx: effectiveMaxAreaPx,
                        excludeEdges: excludeEdgeParticles
                    )
                } label: {
                    Label("Save Mask…", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
                .help("Save filtered objects as a 16-bit label TIFF")
            }

            Button {
                addCurrentParticlesToROIManager()
            } label: {
                Label(
                    isParticleCountStale
                        ? "Recount & Add Objects to ROI Manager"
                        : "Add \(min(200, count)) Objects to ROI Manager",
                    systemImage: "plus.rectangle.on.rectangle"
                )
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, fill: true))
            .disabled(model.isDepthColorProjectionActive)
        }
    }

    private static func estimatedCircularity(for p: DetectedParticle) -> Double {
        let major = max(1.0, Double(max(p.bounds.width, p.bounds.height)))
        return min(1.0, max(0.0, (4.0 * Double(p.pixelCount)) / (Double.pi * major * major)))
    }

    private func formatSortedParticlesTable(
        _ particles: [DetectedParticle],
        delimiter: String
    ) -> String {
        let header = ["ID", "Area_px", "Area_um2", "Mean", "Max", "Circularity", "Centroid_X", "Centroid_Y"]
        var lines = [header.joined(separator: delimiter)]
        lines.reserveCapacity(particles.count + 1)
        for p in particles {
            let areaUm2Str = p.areaUm2.map { String(format: "%.4f", $0) } ?? ""
            let circ = Self.estimatedCircularity(for: p)
            let cols: [String] = [
                "\(p.id)",
                "\(p.pixelCount)",
                areaUm2Str,
                String(format: "%.2f", p.meanIntensity),
                "\(p.maxIntensity)",
                String(format: "%.4f", circ),
                String(format: "%.2f", p.centroid.x),
                String(format: "%.2f", p.centroid.y),
            ]
            lines.append(cols.joined(separator: delimiter))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func buildParticleTableModel(
        from summary: ParticleAnalysisSummary
    ) -> (
        columns: [ScientificTableColumn],
        rows: [ScientificTableRow],
        particleByRowID: [String: DetectedParticle]
    ) {
        let hasCalibratedArea = summary.particles.contains { $0.areaUm2 != nil }
        let columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "id", title: "#", width: .fixed(54), alignment: .leading),
            ScientificTableColumn(
                id: "area",
                title: hasCalibratedArea ? "Area (µm²)" : "Area (px)",
                width: .fixed(84),
                alignment: .trailing
            ),
            ScientificTableColumn(id: "mean", title: "Mean", width: .fixed(68), alignment: .trailing),
            ScientificTableColumn(id: "max", title: "Max", width: .fixed(60), alignment: .trailing),
            ScientificTableColumn(
                id: "circ",
                title: "Circ",
                width: .fixed(54),
                alignment: .trailing,
                help: "Estimated roundness / circularity from area and bounding extent"
            ),
            ScientificTableColumn(id: "x", title: "X", width: .fixed(58), alignment: .trailing),
            ScientificTableColumn(id: "y", title: "Y", width: .fixed(58), alignment: .trailing),
        ]

        var rows: [ScientificTableRow] = []
        rows.reserveCapacity(summary.particles.count)
        var particleByRowID: [String: DetectedParticle] = [:]
        particleByRowID.reserveCapacity(summary.particles.count)

        for p in summary.particles {
            let rowID = "\(p.id)"
            let isSel = selectedParticleID == p.id
            let circ = Self.estimatedCircularity(for: p)
            let areaText = hasCalibratedArea
                ? (p.areaUm2.map { String(format: "%.2f", $0) } ?? "\(p.pixelCount)")
                : "\(p.pixelCount)"
            let areaSort = p.areaUm2 ?? Double(p.pixelCount)

            let cells: [String: ScientificCellContent] = [
                "id": ScientificCellContent(
                    "#\(p.id)",
                    textColor: isSel ? WorkbenchPalette.emerald : Darkroom.tertiary,
                    isMonospaced: true,
                    isBold: isSel,
                    sortNumber: Double(p.id)
                ),
                "area": ScientificCellContent(
                    areaText,
                    textColor: Darkroom.text,
                    isMonospaced: true,
                    sortNumber: areaSort
                ),
                "mean": ScientificCellContent(
                    String(format: "%.1f", p.meanIntensity),
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: p.meanIntensity
                ),
                "max": ScientificCellContent(
                    "\(p.maxIntensity)",
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: Double(p.maxIntensity)
                ),
                "circ": ScientificCellContent(
                    String(format: "%.2f", circ),
                    textColor: Darkroom.secondary,
                    isMonospaced: true,
                    sortNumber: circ
                ),
                "x": ScientificCellContent(
                    String(format: "%.1f", p.centroid.x),
                    textColor: Darkroom.tertiary,
                    isMonospaced: true,
                    sortNumber: Double(p.centroid.x)
                ),
                "y": ScientificCellContent(
                    String(format: "%.1f", p.centroid.y),
                    textColor: Darkroom.tertiary,
                    isMonospaced: true,
                    sortNumber: Double(p.centroid.y)
                ),
            ]
            particleByRowID[rowID] = p
            rows.append(ScientificTableRow(id: rowID, cells: cells))
        }
        return (columns, rows, particleByRowID)
    }

    private func particleResultsColumn(cov: (foreground: Int, total: Int, percent: Double)) -> some View {
        let summary = model.lastParticleSummary
        let meanAreaStr: String = {
            guard let s = summary, s.particleCount > 0 else { return "—" }
            return s.meanParticleAreaUm2.map { String(format: "%.2f µm²", $0) }
                ?? String(format: "%.1f px", s.meanParticleAreaPx)
        }()
        // [P1 4.4]: Use exact population mean intensity across all detected particles (even when > maxReportedParticles)
        let meanIntensityStr: String = {
            guard let s = summary, s.particleCount > 0 else { return "—" }
            let fallback: Double? = s.particles.isEmpty
                ? nil
                : (s.particles.reduce(0.0) { $0 + $1.meanIntensity } / Double(s.particles.count))
            guard let popMean = model.lastParticlePopulationMeanIntensity ?? fallback else { return "—" }
            return Fmt.grouped(Int(popMean.rounded()))
        }()

        let tableModel = summary.map { buildParticleTableModel(from: $0) }
        let sortedRows = tableModel.map { ScientificDataTableSorter.sort($0.rows, by: particleSortSpec) } ?? []
        let sortedParticles: [DetectedParticle] = tableModel.map { tm in
            sortedRows.compactMap { tm.particleByRowID[$0.id] }
        } ?? []
        let summaryResult = summary.map {
            SummaryTableEngine.summarizeParticles(
                $0.particles,
                totalParticleCount: $0.particleCount,
                config: model.sharedSummaryConfig
            )
        }
        let stem = model.bundle?.title.replacingOccurrences(of: " ", with: "_") ?? "fieldglass"
        let showingSummary = showParticleSummaryTable && (summaryResult != nil) && !sortedRows.isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Objects")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                if let s = summary, s.excludedEdgeCount > 0 {
                    Text(verbatim: "(\(Fmt.grouped(s.excludedEdgeCount)) edge excluded)")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                }
                if isParticleCountStale {
                    Button {
                        runManualParticleCount()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                            Text("Stale — click Count")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Darkroom.amber.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.35), lineWidth: 0.7))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(model.isDepthColorProjectionActive)
                    .help("Threshold bounds, channel, scope, or size filters changed since the last count — click to recount")
                }
                Spacer()
                if tableModel != nil, !sortedRows.isEmpty {
                    TableExportToolbarButtons(
                        showSummary: showingSummary,
                        isDisabled: showingSummary ? (summaryResult?.rows.isEmpty ?? true) : sortedParticles.isEmpty,
                        copyHelp: showingSummary
                            ? "Copy the displayed particle summary table as tab-separated values"
                            : "Copy all detected objects numerically in current sort order as tab-separated values",
                        csvHelp: showingSummary
                            ? "Save the displayed particle summary table as CSV"
                            : "Save all detected objects numerically in current sort order as CSV",
                        prominentCopy: false,
                        onCopyTSV: {
                            ClipboardAndSaveHelper.exportSummaryOrDetailTSV(
                                showSummary: showingSummary,
                                summary: summaryResult,
                                summarySortSpec: summarySortSpec,
                                detailTSV: { formatSortedParticlesTable(sortedParticles, delimiter: "\t") },
                                summaryStatus: summaryResult.map { "Copied particle summary TSV (\($0.rows.count) rows)" },
                                detailStatus: "Copied \(Fmt.grouped(sortedParticles.count)) objects (TSV)",
                                model: model
                            )
                        },
                        onExportCSV: {
                            ClipboardAndSaveHelper.exportSummaryOrDetailCSV(
                                showSummary: showingSummary,
                                summary: summaryResult,
                                summarySortSpec: summarySortSpec,
                                detailCSV: { formatSortedParticlesTable(sortedParticles, delimiter: ",") },
                                summaryFilename: "\(stem)_particles_summary.csv",
                                detailFilename: "\(stem)_objects.csv",
                                summaryTitle: "Export Particle Summary (CSV)",
                                detailTitle: "Export Threshold Objects (CSV)",
                                summarySuccessStatus: { url, count in
                                    "Exported particle summary (\(count) rows) to \(url.lastPathComponent)"
                                },
                                detailSuccessStatus: { url in
                                    "Exported \(Fmt.grouped(sortedParticles.count)) objects to \(url.lastPathComponent)"
                                },
                                model: model
                            )
                        }
                    )
                }
            }

            HStack(spacing: 8) {
                tonalMetricWell("Area", value: String(format: "%.2f%%", cov.percent))
                tonalMetricWell("Objects", value: summary.map { Fmt.grouped($0.particleCount) } ?? "—")
                tonalMetricWell("Mean Area", value: meanAreaStr)
                tonalMetricWell("Mean Int.", value: meanIntensityStr)
            }

            if let s = summary, let tm = tableModel {
                if s.particles.isEmpty {
                    VStack(spacing: 6) {
                        Text("No objects match the current threshold and size filters.")
                            .font(.system(size: 12))
                            .foregroundStyle(Darkroom.secondary)
                        Text("Lower the threshold, decrease Min px, or disable Exclude border.")
                            .font(.system(size: 11))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 0) {
                        if let summaryResult {
                            ScientificSummaryBar(
                                summary: summaryResult,
                                config: Binding(
                                    get: { model.sharedSummaryConfig },
                                    set: { model.sharedSummaryConfig = $0 }
                                ),
                                availableGroupings: [.overall],
                                effectiveGrouping: summaryResult.effectiveGrouping,
                                showCategoryToggles: true,
                                showSpotsCategoryToggle: false,
                                showHighlightPills: false,
                                showSummaryTable: $showParticleSummaryTable,
                                summarySortSpec: summarySortSpec,
                                hideDuplicateTSVCSV: showParticleSummaryTable,
                                suggestedCSVFilename: "\(stem)_particles_summary.csv",
                                exportDirectoryURL: model.bundle?.sourceDirectory,
                                onFeedback: { model.flashStatus($0) }
                            )
                            Divider().overlay(Darkroom.hairline)
                        }

                        if showParticleSummaryTable, let summaryResult {
                            ScientificSummaryTableView(result: summaryResult, sortSpec: $summarySortSpec)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else {
                            ScientificDataTable(
                                columns: tm.columns,
                                rows: sortedRows,
                                sortSpec: $particleSortSpec,
                                selectedRowID: selectedParticleID.map { "\($0)" },
                                onSelectRow: { row in
                                    if let p = tm.particleByRowID[row.id] {
                                        selectedParticleID = p.id
                                        model.focus(onImage: p.centroid, atScale: max(model.scale, 4.0))
                                    }
                                },
                                onDoubleClickRow: { row in
                                    if let p = tm.particleByRowID[row.id] {
                                        selectedParticleID = p.id
                                        model.bringMainWindowToFront()
                                        model.focus(onImage: p.centroid, atScale: max(model.scale, 8.0))
                                    }
                                },
                                emptyTitle: "No objects match the current threshold and size filters.",
                                preSorted: true
                            )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))

                    HStack {
                        if s.particleCount > s.particles.count {
                            Text(verbatim: "Reporting \(Fmt.grouped(s.particles.count)) of \(Fmt.grouped(s.particleCount)) objects · population mean reflects all \(Fmt.grouped(s.particleCount)) objects.")
                        } else {
                            Text("Click any column header to sort · Click any row to center and zoom on that object.")
                        }
                        Spacer()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.tertiary)
                }
            } else {
                VStack(spacing: 10) {
                    Text("Pick an auto-threshold method or drag the histogram markers.")
                        .font(.system(size: 12))
                        .foregroundStyle(Darkroom.secondary)
                    Text(activeScopePixelCount > Self.liveCountPixelLimit
                         ? "Large image — click Count Objects when ready to segment individual objects."
                         : "Enable Live count or click Count Objects to inspect individual objects.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
                    Button {
                        runManualParticleCount()
                    } label: {
                        HStack(spacing: 5) {
                            if isCountingParticles {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "viewfinder")
                            }
                            Text(isCountingParticles ? "Counting Objects…" : "Count Objects")
                        }
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: !model.isDepthColorProjectionActive))
                    .disabled(isCountingParticles || model.isDepthColorProjectionActive)
                    .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: Tab 2 — 2D Colocalization & Publication Cytofluorogram

    private var colocalizationPane: some View {
        let channels = model.bundle?.channels ?? []
        let partnerChannels = model.compareBundle?.channels ?? []
        let depthBlocked = model.isDepthColorProjectionActive

        return Group {
            if channels.count < 2 && partnerChannels.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "circle.lefthalf.filled.righthalf.striped.horizontal")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(Darkroom.tertiary)
                    Text("Colocalization requires at least two channels")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Text("Open a multi-channel stack, load sibling channel files (⌘L), or compare with a partner image (⌃⌘D).")
                        .font(.system(size: 12))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    Button {
                        model.presentComparePartnerPanel()
                    } label: {
                        Label("Compare with… (⌃⌘D)", systemImage: "doc.badge.plus")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: false, active: true))
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HStack(spacing: 0) {
                    colocControlsColumn(channels: channels, partnerChannels: partnerChannels)
                        .disabled(depthBlocked)
                        .opacity(depthBlocked ? 0.55 : 1.0)
                        .clipped()
                    Divider().overlay(Darkroom.hairline)
                    colocPlotColumn(channels: channels, partnerChannels: partnerChannels)
                        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                        .clipped()
                }
            }
        }
    }

    private func channelDotColor(for ch: LoadedChannel?) -> Color {
        guard let ch else { return Darkroom.secondary }
        let rgb = ch.display.representativeRGB()
        return Color(red: Double(rgb.r), green: Double(rgb.g), blue: Double(rgb.b))
    }

    private func colocControlsColumn(channels: [LoadedChannel], partnerChannels: [LoadedChannel]) -> some View {
        let isSameChannel = !colocUsePartnerB && colocChannelA == colocChannelB
        let chA = channels.indices.contains(colocChannelA) ? channels[colocChannelA] : nil
        let chB: LoadedChannel? = colocUsePartnerB
            ? (partnerChannels.indices.contains(colocChannelB) ? partnerChannels[colocChannelB] : nil)
            : (channels.indices.contains(colocChannelB) ? channels[colocChannelB] : nil)

        return ScrollView {
            VStack(alignment: .leading, spacing: 11) {
                // Channel selectors + Swap button
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Channels")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Spacer()
                        if isComputingColoc {
                            ProgressView().controlSize(.small).scaleEffect(0.68)
                        }
                        if !colocUsePartnerB && channels.count >= 2 {
                            Button {
                                suppressColocChangeTriggers = true
                                let tmp = colocChannelA
                                colocChannelA = colocChannelB
                                colocChannelB = tmp
                                if colocManualThresholds {
                                    let tmpT = manualThreshAText
                                    manualThreshAText = manualThreshBText
                                    manualThreshBText = tmpT
                                }
                                recomputeColocalization()
                                DispatchQueue.main.async { suppressColocChangeTriggers = false }
                            } label: {
                                Label("Swap", systemImage: "arrow.up.arrow.down")
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true))
                            .help("Swap X and Y channels")
                        }
                        Button {
                            recomputeColocalization()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .help("Recompute colocalization")
                    }

                    HStack(spacing: 7) {
                        Circle().fill(channelDotColor(for: chA)).frame(width: 8, height: 8)
                        Text("X (A)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 36, alignment: .leading)
                        DarkroomPopUp(
                            options: channels.map { (value: $0.index, title: "Ch \($0.index + 1) · \($0.label)") },
                            selection: colocChannelA,
                            compact: true,
                            fill: true
                        ) { next in
                            colocChannelA = next
                            guard !suppressColocChangeTriggers else { return }
                            recomputeColocalization()
                        }
                    }

                    HStack(spacing: 7) {
                        Circle().fill(channelDotColor(for: chB)).frame(width: 8, height: 8)
                        Text("Y (B)")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(Darkroom.secondary)
                            .frame(width: 36, alignment: .leading)
                        DarkroomPopUp(
                            options: (colocUsePartnerB && !partnerChannels.isEmpty)
                                ? partnerChannels.map { (value: $0.index, title: "Partner \($0.index + 1) · \($0.label)") }
                                : channels.map { (value: $0.index, title: "Ch \($0.index + 1) · \($0.label)") },
                            selection: colocChannelB,
                            compact: true,
                            fill: true
                        ) { next in
                            colocChannelB = next
                            guard !suppressColocChangeTriggers else { return }
                            recomputeColocalization()
                        }
                    }

                    if !partnerChannels.isEmpty {
                        DarkroomSwitchToggle(
                            "Use partner channel for Y",
                            isOn: $colocUsePartnerB,
                            compact: true,
                            fill: true
                        )
                        .onChange(of: colocUsePartnerB) { _, usePartner in
                            guard !suppressColocChangeTriggers else { return }
                            suppressColocChangeTriggers = true
                            if usePartner {
                                colocChannelB = 0
                            } else {
                                colocChannelB = channels.count >= 2 ? (colocChannelA == 0 ? 1 : 0) : 0
                            }
                            recomputeColocalization()
                            DispatchQueue.main.async { suppressColocChangeTriggers = false }
                        }
                    }

                    if isSameChannel {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.amber)
                            Text("Select two different channels — self-comparison is always r = 1.000.")
                                .font(.system(size: 11))
                                .foregroundStyle(Darkroom.amber)
                        }
                        .padding(7)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Darkroom.amber.opacity(0.10)))
                    }
                }
                .padding(11)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))

                // Costes vs Manual threshold selector
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Thresholds")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Spacer()
                        DarkroomSegmentedSwitch(
                            options: [(value: false, title: "Costes Auto"), (value: true, title: "Manual")],
                            selection: colocManualThresholds,
                            compact: true
                        ) { isManual in
                            if isManual, let r = model.lastColocalization {
                                manualThreshAText = "\(r.thresholdA)"
                                manualThreshBText = "\(r.thresholdB)"
                            }
                            colocManualThresholds = isManual
                            recomputeColocalization()
                        }
                        .fixedSize()
                    }

                    if colocManualThresholds {
                        HStack(spacing: 10) {
                            HStack(spacing: 5) {
                                Text("tA").font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                                TextField("0", text: $manualThreshAText)
                                    .font(Darkroom.mono)
                                    .foregroundStyle(Darkroom.text)
                                    .multilineTextAlignment(.trailing)
                                    .darkroomField(height: 24)
                                    .focused($focusedField, equals: .colocManualA)
                                    .onSubmit {
                                        commitColocManualFieldsIfNeeded(force: true)
                                        focusedField = nil
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                                    .onExitCommand {
                                        let revert = lastCommittedColocManualThresholds?.a ?? model.lastColocalization?.thresholdA ?? 0
                                        manualThreshAText = "\(revert)"
                                        focusedField = nil
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                            }
                            HStack(spacing: 5) {
                                Text("tB").font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                                TextField("0", text: $manualThreshBText)
                                    .font(Darkroom.mono)
                                    .foregroundStyle(Darkroom.text)
                                    .multilineTextAlignment(.trailing)
                                    .darkroomField(height: 24)
                                    .focused($focusedField, equals: .colocManualB)
                                    .onSubmit {
                                        commitColocManualFieldsIfNeeded(force: true)
                                        focusedField = nil
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                                    .onExitCommand {
                                        let revert = lastCommittedColocManualThresholds?.b ?? model.lastColocalization?.thresholdB ?? 0
                                        manualThreshBText = "\(revert)"
                                        focusedField = nil
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                            }
                            Button("Apply") { commitColocManualFieldsIfNeeded(force: true) }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    } else if let r = model.lastColocalization {
                        HStack {
                            Text(verbatim: "\(r.thresholdMethodUsed)  tA = \(Fmt.grouped(r.thresholdA))   ·   tB = \(Fmt.grouped(r.thresholdB))")
                                .font(Darkroom.mono)
                                .foregroundStyle(Darkroom.secondary)
                                .lineLimit(2)
                            Spacer()
                        }
                    }
                }
                .padding(11)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))

                // Metrics
                if let r = model.lastColocalization {
                    HStack(spacing: 7) {
                        Text(verbatim: colocalizationSummary(r))
                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).strokeBorder(Darkroom.hairline))

                    // Unified borderless 2-column hairline-divided instrument readout panel
                    VStack(spacing: 0) {
                        HStack(spacing: 0) {
                            instrumentKPICell("Pearson r", value: String(format: "%.3f", r.pearsonR))
                            Rectangle().fill(Darkroom.hairline).frame(width: 1)
                            instrumentKPICell("Pearson (>Thr)", value: String(format: "%.3f", r.pearsonAboveThreshold))
                        }
                        Rectangle().fill(Darkroom.hairline).frame(height: 1)
                        HStack(spacing: 0) {
                            instrumentKPICell("Manders M1 (A in B)", value: String(format: "%.3f", r.mandersM1), dotColor: channelDotColor(for: chA))
                            Rectangle().fill(Darkroom.hairline).frame(width: 1)
                            instrumentKPICell("Manders M2 (B in A)", value: String(format: "%.3f", r.mandersM2), dotColor: channelDotColor(for: chB))
                        }
                        Rectangle().fill(Darkroom.hairline).frame(height: 1)
                        HStack(spacing: 0) {
                            instrumentKPICell("Li's ICQ", value: String(format: "%+.3f", r.liICQ))
                            Rectangle().fill(Darkroom.hairline).frame(width: 1)
                            instrumentKPICell(
                                "A+B+ Overlap",
                                value: String(format: "%.1f%%", r.doublePositivePercent),
                                detail: String(format: "Jaccard %.1f%%", r.jaccardOverlapPercent)
                            )
                            .help(String(format: "Double-positive pixels: %.2f%% of total · %.1f%% pixel overlap (Jaccard) among above-threshold pixels",
                                         r.doublePositivePercent, r.jaccardOverlapPercent))
                        }
                    }
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard)
                            .fill(Darkroom.card)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))

                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: String(format: "Single-positive · A+B− %.1f%% · A−B+ %.1f%%",
                                              r.aOnlyPercent, r.bOnlyPercent))
                        Text(verbatim: "Sampled · \(Fmt.grouped(r.pixelCount)) px")
                        Text(verbatim: String(format: "Regression · B = %.3f·A %@ %.1f",
                                              r.regressionSlope,
                                              r.regressionIntercept >= 0 ? "+" : "−",
                                              abs(r.regressionIntercept)))
                    }
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                }
            }
            .padding(14)
        }
        .frame(width: 380)
    }

    private func colocPlotColumn(channels: [LoadedChannel], partnerChannels: [LoadedChannel]) -> some View {
        let chA = channels.indices.contains(colocChannelA) ? channels[colocChannelA] : nil
        let chB: LoadedChannel? = colocUsePartnerB
            ? (partnerChannels.indices.contains(colocChannelB) ? partnerChannels[colocChannelB] : nil)
            : (channels.indices.contains(colocChannelB) ? channels[colocChannelB] : nil)

        let legend = HStack(spacing: 10) {
            Text("— Regression").foregroundStyle(Darkroom.amber)
            Text("┄ Threshold").foregroundStyle(Color(hex: 0x56B4D3))
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .fixedSize()

        let showPlotReady = !model.isDepthColorProjectionActive && (model.lastColocalization != nil)

        return VStack(alignment: .leading, spacing: 9) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("2D Cytofluorogram")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                        .fixedSize()
                    Spacer(minLength: 4)
                    if showPlotReady {
                        legend
                        colocPlotExportButtons
                    }
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("2D Cytofluorogram")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .fixedSize()
                        Spacer(minLength: 4)
                        if showPlotReady {
                            colocPlotExportButtons
                        }
                    }
                    if showPlotReady {
                        legend
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text("2D Cytofluorogram")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .fixedSize()
                        Spacer(minLength: 4)
                        if showPlotReady {
                            legend
                        }
                    }
                    if showPlotReady {
                        colocPlotExportButtons
                    }
                }
            }

            if model.isDepthColorProjectionActive {
                VStack(spacing: 10) {
                    Image(systemName: "square.stack.3d.down.right")
                        .font(.system(size: 24, weight: .light))
                        .foregroundStyle(Darkroom.amber)
                    Text("Switch Z-projection out of Depth Color to compute 2D colocalization")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                    Button("Switch to Max (MIP)") {
                        model.setZProjectionMode(.max)
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.well))
            } else if let r = model.lastColocalization {
                CytofluorogramCanvas(
                    result: r,
                    colorA: channelDotColor(for: chA),
                    colorB: channelDotColor(for: chB)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.well))
                .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard))
            } else if isComputingColoc {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Computing 2D cytofluorogram…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.well))
            } else {
                Text("Open a multi-channel image or partner image to compute 2D colocalization.")
                    .font(.system(size: 12))
                    .foregroundStyle(Darkroom.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Formatting, Export & Helpers

    private func colocalizationSummary(_ r: ColocalizationResult) -> String {
        "Pearson r \(String(format: "%.3f", r.pearsonR)) · A+B+ \(String(format: "%.1f%%", r.doublePositivePercent))"
    }

    private func csvEscape(_ raw: String) -> String {
        if raw.contains(",") || raw.contains("\"") || raw.contains("\n") {
            return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return raw
    }

    private func copyColocalizationTSV(_ r: ColocalizationResult) {
        let header = "Scope\tChA\tChB\tPixels\tPearson_r\tPearson_thr\tManders_M1\tManders_M2\tLi_ICQ\tThreshold_Method\tThreshold_A\tThreshold_B\tOverlap_Pct\tJaccard_IoU_Pct\tSlope\tIntercept"
        let row = [
            model.analysisScopeDisplayLabel,
            r.channelALabel,
            r.channelBLabel,
            "\(r.pixelCount)",
            String(format: "%.4f", r.pearsonR),
            String(format: "%.4f", r.pearsonAboveThreshold),
            String(format: "%.4f", r.mandersM1),
            String(format: "%.4f", r.mandersM2),
            String(format: "%.4f", r.liICQ),
            r.thresholdMethodUsed,
            "\(r.thresholdA)",
            "\(r.thresholdB)",
            String(format: "%.2f", r.doublePositivePercent),
            String(format: "%.2f", r.jaccardOverlapPercent),
            String(format: "%.4f", r.regressionSlope),
            String(format: "%.2f", r.regressionIntercept),
        ]
        .map { $0.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ") }
        .joined(separator: "\t")
        ClipboardAndSaveHelper.copyText(
            header + "\n" + row + "\n",
            status: "Copied colocalization metrics (TSV)",
            model: model
        )
    }

    private func exportColocalizationCSV(_ r: ColocalizationResult) {
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
        let header = "Scope,ChA,ChB,Pixels,Pearson_r,Pearson_thr,Manders_M1,Manders_M2,Li_ICQ,Threshold_Method,Threshold_A,Threshold_B,Overlap_Pct,Jaccard_IoU_Pct,Slope,Intercept"
        let row = [
            csvEscape(model.analysisScopeDisplayLabel),
            csvEscape(r.channelALabel),
            csvEscape(r.channelBLabel),
            "\(r.pixelCount)",
            String(format: "%.4f", r.pearsonR),
            String(format: "%.4f", r.pearsonAboveThreshold),
            String(format: "%.4f", r.mandersM1),
            String(format: "%.4f", r.mandersM2),
            String(format: "%.4f", r.liICQ),
            csvEscape(r.thresholdMethodUsed),
            "\(r.thresholdA)",
            "\(r.thresholdB)",
            String(format: "%.2f", r.doublePositivePercent),
            String(format: "%.2f", r.jaccardOverlapPercent),
            String(format: "%.4f", r.regressionSlope),
            String(format: "%.2f", r.regressionIntercept),
        ].joined(separator: ",")
        ClipboardAndSaveHelper.presentTextSavePanel(
            title: "Export 2D Colocalization (CSV)",
            defaultFilename: "\(stem)_colocalization.csv",
            allowedContentTypes: [.commaSeparatedText],
            content: header + "\n" + row + "\n",
            successStatus: { url in "Exported colocalization metrics to \(url.lastPathComponent)" },
            model: model
        )
    }

    private func copyCytofluorogramPNG(_ r: ColocalizationResult) {
        guard let png = CytofluorogramPNGExporter.renderPNGData(result: r, scopeLabel: model.analysisScopeDisplayLabel) else {
            model.errorMessage = "Could not render cytofluorogram PNG."
            return
        }
        ClipboardAndSaveHelper.copyData(
            png,
            type: .png,
            status: "Copied cytofluorogram PNG to clipboard",
            model: model
        )
    }

    private func exportCytofluorogramPNG(_ r: ColocalizationResult) {
        guard let png = CytofluorogramPNGExporter.renderPNGData(result: r, scopeLabel: model.analysisScopeDisplayLabel) else {
            model.errorMessage = "Could not render cytofluorogram PNG."
            return
        }
        let panel = NSSavePanel()
        panel.title = "Save 2D Cytofluorogram (PNG)"
        panel.allowedContentTypes = [.png]
        panel.directoryURL = model.bundle?.sourceDirectory
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
        panel.nameFieldStringValue = "\(stem)_cytofluorogram.png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try png.write(to: url, options: .atomic)
            model.flashStatus("Saved cytofluorogram to \(url.lastPathComponent)")
        } catch {
            model.errorMessage = "Failed to save PNG: \(error.localizedDescription)"
        }
    }

    @ViewBuilder
    private var colocPlotExportButtons: some View {
        if let r = model.lastColocalization {
            HStack(spacing: 6) {
                Button {
                    showColocCopyPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10.5))
                        Text("Copy")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showColocCopyPopover))
                .fixedSize()
                .help("Copy 2D colocalization metrics (TSV) or cytofluorogram plot (PNG)")
                .popover(isPresented: $showColocCopyPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        popoverToolRow(title: "Copy Stats TSV", shortcut: "", symbol: "tablecells", active: false) {
                            showColocCopyPopover = false
                            copyColocalizationTSV(r)
                        }
                        popoverToolRow(title: "Copy Plot PNG", shortcut: "", symbol: "photo", active: false) {
                            showColocCopyPopover = false
                            copyCytofluorogramPNG(r)
                        }
                    }
                    .padding(6)
                    .frame(width: 184)
                    .background(Darkroom.card)
                    .preferredColorScheme(.dark)
                }

                Button {
                    showColocExportPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 10.5))
                        Text("Export")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Darkroom.tertiary)
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showColocExportPopover))
                .fixedSize()
                .help("Save 2D colocalization metrics (CSV) or publication cytofluorogram (PNG)")
                .popover(isPresented: $showColocExportPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 3) {
                        popoverToolRow(title: "Save Stats CSV…", shortcut: "", symbol: "doc.text", active: false) {
                            showColocExportPopover = false
                            exportColocalizationCSV(r)
                        }
                        popoverToolRow(title: "Save Plot PNG…", shortcut: "", symbol: "photo.on.rectangle", active: false) {
                            showColocExportPopover = false
                            exportCytofluorogramPNG(r)
                        }
                    }
                    .padding(6)
                    .frame(width: 184)
                    .background(Darkroom.card)
                    .preferredColorScheme(.dark)
                }
            }
        }
    }

    private func instrumentKPICell(
        _ title: String,
        value: String,
        detail: String? = nil,
        dotColor: Color? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
                Text(verbatim: title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(verbatim: value)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Darkroom.text)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                if let detail {
                    Text(verbatim: detail)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Darkroom.tertiary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
    }

    private func tonalMetricWell(_ title: String, value: String, dotColor: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                }
                Text(verbatim: title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                    .lineLimit(1)
            }
            Text(verbatim: value)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundStyle(Darkroom.text)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.82)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Darkroom.card))
    }
}

// MARK: - Interactive 16-bit Threshold Histogram

private struct ThresholdHistogramView: View {
    let stats: ChannelStats
    let domainLo: UInt16
    let domainHi: UInt16
    let lower: UInt16
    let upper: UInt16
    let overlayMode: Int
    let useFullDomain: Bool
    let onDragRange: (UInt16, UInt16) -> Void
    @ViewState private var draggingLower: Bool? = nil
    @ViewState private var hoverX: CGFloat? = nil

    var body: some View {
        let domLo = Double(domainLo)
        let domHi = Double(max(Int(domainHi), Int(domainLo) + 1))
        let adaptiveHi = Double(max(Int(stats.adaptiveDomainMax), Int(stats.adaptiveDomainMin) + 1))
        let bins = useFullDomain ? stats.displayBins : stats.adaptiveBins
        let linBins = useFullDomain ? stats.displayLinearBins : stats.adaptiveLinearBins
        let isOverUnder = (overlayMode == 1)
        let isOpenUpperInDataMode = !useFullDomain && upper == UInt16.max && domainHi < UInt16.max
        let underBlue = Color(red: 0.14, green: 0.44, blue: 1.0)
        let overRed = Color(red: 1.0, green: 0.22, blue: 0.18)
        let accent: Color = overlayMode == 2
            ? Color(hex: 0x56B4D3)
            : Color(red: 1.0, green: 0.30, blue: 0.28)
        let loColor = isOverUnder ? underBlue : accent
        let hiColor = isOverUnder ? overRed : Color.white.opacity(0.85)

        GeometryReader { geo in
            let w = max(CGFloat(1), geo.size.width)
            let loFrac = min(1.0, max(0.0, (Double(lower) - domLo) / (domHi - domLo)))
            let hiFrac = min(1.0, max(0.0, (Double(upper) - domLo) / (domHi - domLo)))
            let xLo = CGFloat(loFrac) * w
            let xHi = CGFloat(hiFrac) * w

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Darkroom.well)

                Canvas { ctx, size in
                    let n = bins.count
                    guard n > 0 else { return }
                    let binLo = useFullDomain ? 0.0 : Double(stats.adaptiveDomainMin)
                    let binHi = useFullDomain ? 65535.0 : adaptiveHi
                    let span = max(1.0, domHi - domLo)
                    let x0 = CGFloat((binLo - domLo) / span) * size.width
                    let x1 = CGFloat((binHi - domLo) / span) * size.width
                    let bw = max(CGFloat(0.5), (x1 - x0) / CGFloat(n))
                    let topReserve: CGFloat = 16
                    let barMaxH = max(CGFloat(8), size.height - topReserve)

                    // Region shading matched 1:1 to MetalCompositorView (Over/Under: < xLo blue, > xHi red; Fill/Outline: inside accented)
                    if isOverUnder {
                        if xLo > 0.5 {
                            ctx.fill(Path(CGRect(x: 0, y: 0, width: xLo, height: size.height)),
                                     with: .color(underBlue.opacity(0.18)))
                        }
                        if size.width - xHi > 0.5 {
                            ctx.fill(Path(CGRect(x: xHi, y: 0, width: size.width - xHi, height: size.height)),
                                     with: .color(overRed.opacity(0.18)))
                        }
                    } else if xHi > xLo {
                        ctx.fill(Path(CGRect(x: xLo, y: 0, width: xHi - xLo, height: size.height)),
                                 with: .color(accent.opacity(0.14)))
                    }

                    for i in 0..<n {
                        let x = x0 + CGFloat(i) * bw
                        let bx = x + bw * 0.5
                        let logH = CGFloat(bins[i]) * barMaxH
                        if logH > 0.5 {
                            ctx.fill(Path(CGRect(x: x, y: size.height - logH, width: ceil(bw), height: logH)),
                                     with: .color(Color.white.opacity(0.14)))
                        }
                        let linH = CGFloat(i < linBins.count ? linBins[i] : 0) * barMaxH
                        if linH > 0.5 {
                            let barColor: Color
                            if isOverUnder {
                                if bx < xLo {
                                    barColor = underBlue.opacity(0.78)
                                } else if bx > xHi {
                                    barColor = overRed.opacity(0.84)
                                } else {
                                    barColor = Color.white.opacity(0.32)
                                }
                            } else {
                                let inside = (bx >= xLo && bx <= xHi)
                                barColor = inside ? accent.opacity(0.72) : Color.white.opacity(0.30)
                            }
                            ctx.fill(Path(CGRect(x: x, y: size.height - linH, width: ceil(bw), height: linH)),
                                     with: .color(barColor))
                        }
                    }

                    // Hover crosshair + intensity readout pill
                    if let hx = hoverX, hx >= 0, hx <= size.width {
                        var hLine = Path()
                        hLine.move(to: CGPoint(x: hx, y: 0))
                        hLine.addLine(to: CGPoint(x: hx, y: size.height))
                        ctx.stroke(hLine, with: .color(Color.white.opacity(0.35)),
                                   style: StrokeStyle(lineWidth: 1.0, dash: [3, 2]))

                        let hoverVal = UInt16(clamping: Int((domLo + Double(hx / max(CGFloat(1), size.width)) * (domHi - domLo)).rounded()))
                        let label = ctx.resolve(
                            Text(verbatim: "I \(Fmt.grouped(hoverVal))")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundColor(Color.white.opacity(0.92))
                        )
                        let ls = label.measure(in: size)
                        let pw = ls.width + 10
                        let ph = ls.height + 4
                        let placeLeft = hx > size.width * 0.55
                        let px: CGFloat = placeLeft ? 6 : max(CGFloat(6), size.width - pw - 6)
                        let py: CGFloat = 18
                        let pillRect = CGRect(x: px, y: py, width: pw, height: ph)
                        let pillPath = Path(roundedRect: pillRect, cornerRadius: 4)
                        ctx.fill(pillPath, with: .color(Color.black.opacity(0.78)))
                        ctx.stroke(pillPath, with: .color(Color.white.opacity(0.20)), lineWidth: 0.7)
                        ctx.draw(label, at: CGPoint(x: pillRect.midX, y: pillRect.midY), anchor: .center)
                    }

                    var loLine = Path()
                    loLine.move(to: CGPoint(x: xLo, y: 0))
                    loLine.addLine(to: CGPoint(x: xLo, y: size.height))
                    ctx.stroke(loLine, with: .color(loColor), lineWidth: 1.8)

                    var hiLine = Path()
                    hiLine.move(to: CGPoint(x: xHi, y: 0))
                    hiLine.addLine(to: CGPoint(x: xHi, y: size.height))
                    if isOpenUpperInDataMode {
                        ctx.stroke(
                            hiLine,
                            with: .color(hiColor.opacity(0.55)),
                            style: StrokeStyle(lineWidth: 1.5, dash: [3, 3])
                        )
                    } else {
                        ctx.stroke(hiLine, with: .color(hiColor), lineWidth: 1.5)
                    }

                    // Top handle grips + non-colliding L / U micro-labels (10 pt)
                    let loGripX = max(CGFloat(1), min(size.width - 9, xLo - 4))
                    let hiGripX = max(CGFloat(1), min(size.width - 9, xHi - 4))
                    let loGrip = CGRect(x: loGripX, y: 2, width: 8, height: 10)
                    ctx.fill(Path(roundedRect: loGrip, cornerRadius: 2), with: .color(loColor))
                    let hiGrip = CGRect(x: hiGripX, y: 2, width: 8, height: 10)
                    ctx.fill(Path(roundedRect: hiGrip, cornerRadius: 2), with: .color(isOpenUpperInDataMode ? hiColor.opacity(0.60) : hiColor))

                    var labelLX: CGFloat
                    var labelUX: CGFloat
                    let minSep: CGFloat = 16
                    if xHi - xLo >= 36 {
                        labelLX = min(size.width - 14, max(loGrip.maxX + 6, xLo + 12))
                        labelUX = max(CGFloat(14), min(hiGrip.minX - 6, xHi - 12))
                    } else if xLo > 24 && xHi < size.width - 24 {
                        labelLX = loGrip.minX - 6
                        labelUX = hiGrip.maxX + 6
                    } else if xLo <= 24 {
                        labelLX = max(CGFloat(14), loGrip.maxX + 6)
                        labelUX = min(size.width - 10, labelLX + minSep)
                    } else {
                        labelUX = min(size.width - 14, hiGrip.minX - 6)
                        labelLX = max(CGFloat(10), labelUX - minSep)
                    }
                    if labelUX - labelLX < minSep {
                        let mid = (labelLX + labelUX) * 0.5
                        labelLX = max(CGFloat(10), min(size.width - 10 - minSep, mid - minSep * 0.5))
                        labelUX = min(size.width - 10, labelLX + minSep)
                    }
                    ctx.draw(
                        Text("L").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(loColor),
                        at: CGPoint(x: labelLX, y: 7),
                        anchor: .center
                    )
                    ctx.draw(
                        Text("U").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(hiColor),
                        at: CGPoint(x: labelUX, y: 7),
                        anchor: .center
                    )
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Darkroom.hairline))
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    hoverX = min(max(CGFloat(0), pt.x), w)
                case .ended:
                    hoverX = nil
                }
            }
            .onDisappear {
                draggingLower = nil
                hoverX = nil
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let x = min(max(CGFloat(0), val.location.x), w)
                        if draggingLower == nil {
                            let distLo = abs(x - xLo)
                            let distHi = abs(x - xHi)
                            let grabUpper = (upper < UInt16.max && distHi < distLo)
                                || (distHi <= 6 && distHi <= distLo)
                            draggingLower = !grabUpper
                        }
                        let rawVal = UInt16(clamping: Int((domLo + Double(x / w) * (domHi - domLo)).rounded()))
                        if draggingLower == true {
                            onDragRange(min(rawVal, upper), upper)
                        } else {
                            let nextHi: UInt16 = (!useFullDomain && domainHi < UInt16.max && x >= w - 1.5)
                                ? UInt16.max
                                : max(rawVal, lower)
                            onDragRange(lower, max(nextHi, lower))
                        }
                    }
                    .onEnded { _ in
                        draggingLower = nil
                    }
            )
        }
    }
}

// MARK: - Interactive Publication-Grade 2D Cytofluorogram

private struct CytofluorogramCanvas: View {
    let result: ColocalizationResult
    let colorA: Color
    let colorB: Color
    @ViewState private var hoverNorm: CGPoint? = nil
    @ViewState private var cachedLogDenom: Double = 0

    private let leftPad: CGFloat = 62
    private let rightPad: CGFloat = 58
    private let topPad: CGFloat = 24
    private let bottomPad: CGFloat = 46

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let side = max(48, min(geo.size.width - leftPad - rightPad, geo.size.height - topPad - bottomPad))
                let totalW = leftPad + side + rightPad
                let totalH = topPad + side + bottomPad
                let plotRect = CGRect(
                    x: floor((geo.size.width - totalW) * 0.5) + leftPad,
                    y: floor((geo.size.height - totalH) * 0.5) + topPad,
                    width: side,
                    height: side
                )
                Canvas { ctx, size in
                    drawPlot(ctx: ctx, size: size, plotRect: plotRect)
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let pt):
                        if plotRect.contains(pt) {
                            let nx = (pt.x - plotRect.minX) / max(1, plotRect.width)
                            let ny = 1.0 - (pt.y - plotRect.minY) / max(1, plotRect.height)
                            hoverNorm = CGPoint(x: min(1, max(0, nx)), y: min(1, max(0, ny)))
                        } else {
                            hoverNorm = nil
                        }
                    case .ended:
                        hoverNorm = nil
                    }
                }
            }

            Divider().overlay(Darkroom.hairline)

            HStack(spacing: 10) {
                if let h = hoverNorm {
                    let spanA = Double(max(1, Int(result.axisAMax) - Int(result.axisAMin)))
                    let spanB = Double(max(1, Int(result.axisBMax) - Int(result.axisBMin)))
                    let valA = Int((Double(result.axisAMin) + Double(h.x) * spanA).rounded())
                    let valB = Int((Double(result.axisBMin) + Double(h.y) * spanB).rounded())
                    let gx = min(result.gridSize - 1, max(0, Int((Double(h.x) * Double(result.gridSize - 1)).rounded())))
                    let gy = min(result.gridSize - 1, max(0, Int((Double(h.y) * Double(result.gridSize - 1)).rounded())))
                    let dens = result.cytofluorogram[gy * result.gridSize + gx]
                    let binPx: Int = dens > 0 && cachedLogDenom > 0
                        ? max(1, Int((exp(cachedLogDenom * Double(dens)) - 1.0).rounded()))
                        : 0
                    Text(verbatim: "\(result.channelALabel): \(Fmt.grouped(valA))  ·  \(result.channelBLabel): \(Fmt.grouped(valB))  ·  \(Fmt.grouped(binPx)) px (log \(String(format: "%.2f", dens)))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    HStack(spacing: 5) {
                        Circle().fill(colorA).frame(width: 6, height: 6)
                        Text(verbatim: "X: \(result.channelALabel) [\(Fmt.grouped(result.axisAMin))–\(Fmt.grouped(result.axisAMax))]")
                            .lineLimit(1)
                    }
                    Spacer()
                    HStack(spacing: 5) {
                        Circle().fill(colorB).frame(width: 6, height: 6)
                        Text(verbatim: "Y: \(result.channelBLabel) [\(Fmt.grouped(result.axisBMin))–\(Fmt.grouped(result.axisBMax))]")
                            .lineLimit(1)
                    }
                }
            }
            .font(.system(size: 10.5, design: .monospaced))
            .foregroundStyle(Darkroom.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Darkroom.sidebar)
        }
        .onAppear {
            cachedLogDenom = Self.solveLogDenom(cyto: result.cytofluorogram, totalPixels: result.pixelCount)
        }
        .onChange(of: result) { _, next in
            cachedLogDenom = Self.solveLogDenom(cyto: next.cytofluorogram, totalPixels: next.pixelCount)
        }
    }

    /// Exact inversion of `ColocalizationEngine`'s `v_i = log(c_i + 1) / log(M + 1)` under `sum(c_i) == totalPixels`
    /// so bin pixel counts recover accurately without altering the core struct.
    private static func solveLogDenom(cyto: [Float], totalPixels: Int) -> Double {
        guard totalPixels > 0 else { return 0 }
        let nonZero = cyto.filter { $0 > 0 }.map(Double.init)
        guard !nonZero.isEmpty else { return 0 }
        let target = Double(totalPixels)
        if nonZero.allSatisfy({ abs($0 - 1.0) < 1e-6 }) {
            let perBin = max(1.0, target / Double(nonZero.count))
            return log(perBin + 1.0)
        }
        var lo = log(2.0)
        var hi = log(target + 1.0)
        for _ in 0..<48 {
            let mid = 0.5 * (lo + hi)
            var sum = 0.0
            for v in nonZero {
                sum += exp(mid * v) - 1.0
                if sum > target * 2.0 { break }
            }
            if sum < target {
                lo = mid
            } else {
                hi = mid
            }
        }
        return 0.5 * (lo + hi)
    }

    private func drawPlot(ctx: GraphicsContext, size: CGSize, plotRect: CGRect) {
        let n = result.gridSize
        let cw = plotRect.width / CGFloat(n)
        let ch = plotRect.height / CGFloat(n)
        let threshCyan = Color(hex: 0x56B4D3)

        // Plot frame background & subtle gridlines
        ctx.fill(Path(plotRect), with: .color(Darkroom.canvas))
        var grid = Path()
        for frac in [0.25, 0.5, 0.75] {
            let x = plotRect.minX + plotRect.width * frac
            let y = plotRect.minY + plotRect.height * frac
            grid.move(to: CGPoint(x: x, y: plotRect.minY))
            grid.addLine(to: CGPoint(x: x, y: plotRect.maxY))
            grid.move(to: CGPoint(x: plotRect.minX, y: y))
            grid.addLine(to: CGPoint(x: plotRect.maxX, y: y))
        }
        ctx.stroke(grid, with: .color(Color.white.opacity(0.07)), lineWidth: 0.75)

        // Fire log-density heatmap
        for gy in 0..<n {
            let row = gy * n
            let y = plotRect.maxY - CGFloat(gy + 1) * ch
            for gx in 0..<n {
                let v = result.cytofluorogram[row + gx]
                if v <= 0.001 { continue }
                let rgb = ChannelLUT.evaluateFire(v)
                let rect = CGRect(x: plotRect.minX + CGFloat(gx) * cw, y: y, width: ceil(cw + 0.5), height: ceil(ch + 0.5))
                ctx.fill(Path(rect), with: .color(Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))))
            }
        }

        let spanA = max(1.0, Double(Int(result.axisAMax) - Int(result.axisAMin)))
        let spanB = max(1.0, Double(Int(result.axisBMax) - Int(result.axisBMin)))
        let physSpanA = max(1e-12, result.axisAPhysicalMax - result.axisAPhysicalMin)
        let physSpanB = max(1e-12, result.axisBPhysicalMax - result.axisBPhysicalMin)

        // Linear regression line (amber) — exact Liang–Barsky line-box clipping in physical intensity space
        var regressionPlotSegment: (CGPoint, CGPoint)? = nil
        if let (p0, p1) = clipRegressionLine(
            slope: result.regressionSlope,
            intercept: result.regressionIntercept,
            minX: result.axisAPhysicalMin,
            maxX: result.axisAPhysicalMax,
            minY: result.axisBPhysicalMin,
            maxY: result.axisBPhysicalMax
        ) {
            let x0 = plotRect.minX + CGFloat((p0.x - result.axisAPhysicalMin) / physSpanA) * plotRect.width
            let y0 = plotRect.maxY - CGFloat((p0.y - result.axisBPhysicalMin) / physSpanB) * plotRect.height
            let x1 = plotRect.minX + CGFloat((p1.x - result.axisAPhysicalMin) / physSpanA) * plotRect.width
            let y1 = plotRect.maxY - CGFloat((p1.y - result.axisBPhysicalMin) / physSpanB) * plotRect.height
            regressionPlotSegment = (CGPoint(x: x0, y: y0), CGPoint(x: x1, y: y1))
            var regPath = Path()
            regPath.move(to: CGPoint(x: x0, y: y0))
            regPath.addLine(to: CGPoint(x: x1, y: y1))
            ctx.stroke(regPath, with: .color(Darkroom.amber.opacity(0.92)), lineWidth: 1.6)
        }

        // Costes / Manual threshold crosshairs (cyan dashed) + intersection dot
        let tx = plotRect.minX + CGFloat(min(1, max(0, Double(Int(result.thresholdA) - Int(result.axisAMin)) / spanA))) * plotRect.width
        let ty = plotRect.maxY - CGFloat(min(1, max(0, Double(Int(result.thresholdB) - Int(result.axisBMin)) / spanB))) * plotRect.height
        var cross = Path()
        cross.move(to: CGPoint(x: tx, y: plotRect.minY))
        cross.addLine(to: CGPoint(x: tx, y: plotRect.maxY))
        cross.move(to: CGPoint(x: plotRect.minX, y: ty))
        cross.addLine(to: CGPoint(x: plotRect.maxX, y: ty))
        ctx.stroke(cross, with: .color(threshCyan.opacity(0.85)),
                   style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
        ctx.fill(Path(ellipseIn: CGRect(x: tx - 3, y: ty - 3, width: 6, height: 6)), with: .color(threshCyan))

        // Quadrant A+B+ badge in upper-right corner of plot with dark semi-transparent pill background
        let resolvedBadge = ctx.resolve(
            Text(verbatim: String(format: "A+B+ %.1f%%", result.doublePositivePercent))
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(Color.white.opacity(0.92))
        )
        let badgeSize = resolvedBadge.measure(in: plotRect.size)
        let pillW = badgeSize.width + 12
        let pillH = badgeSize.height + 6
        let apbpRect = CGRect(
            x: plotRect.maxX - pillW - 6,
            y: plotRect.minY + 6,
            width: pillW,
            height: pillH
        )
        let apbpPath = Path(roundedRect: apbpRect, cornerRadius: pillH * 0.5)
        ctx.fill(apbpPath, with: .color(Color.black.opacity(0.76)))
        ctx.stroke(apbpPath, with: .color(Color.white.opacity(0.18)), lineWidth: 0.75)
        ctx.draw(resolvedBadge, at: CGPoint(x: apbpRect.midX, y: apbpRect.midY), anchor: .center)

        // Threshold intersection badges (tA & tB), placed clear of the bottom-left regression band
        let tAText = ctx.resolve(
            Text(verbatim: "tA \(compactTick(Int(result.thresholdA)))")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(threshCyan)
        )
        let tASz = tAText.measure(in: plotRect.size)
        let tAW = tASz.width + 8
        let tAH = tASz.height + 4
        let tACandidates: [CGRect] = [
            CGRect(x: min(max(plotRect.minX + 6, tx + 5), plotRect.maxX - tAW - 6), y: plotRect.minY + 6, width: tAW, height: tAH),
            CGRect(x: min(max(plotRect.minX + 6, tx - tAW - 5), plotRect.maxX - tAW - 6), y: plotRect.minY + 6, width: tAW, height: tAH),
            CGRect(x: min(max(plotRect.minX + 6, tx + 6), plotRect.maxX - tAW - 6), y: plotRect.maxY - tAH - 6, width: tAW, height: tAH),
            CGRect(x: min(max(plotRect.minX + 6, tx - tAW - 6), plotRect.maxX - tAW - 6), y: plotRect.maxY - tAH - 6, width: tAW, height: tAH),
        ]
        let tARect = tACandidates.first { cand in
            !cand.intersects(apbpRect.insetBy(dx: -4, dy: -4))
                && !Self.segmentIntersectsRect(regressionPlotSegment, rect: cand.insetBy(dx: -4, dy: -4))
        } ?? tACandidates.first { cand in
            !cand.intersects(apbpRect.insetBy(dx: -4, dy: -4))
        } ?? tACandidates[0]
        let tAPath = Path(roundedRect: tARect, cornerRadius: 4)
        ctx.fill(tAPath, with: .color(Color.black.opacity(0.78)))
        ctx.stroke(tAPath, with: .color(threshCyan.opacity(0.45)), lineWidth: 0.75)
        ctx.draw(tAText, at: CGPoint(x: tARect.midX, y: tARect.midY), anchor: .center)

        let tBText = ctx.resolve(
            Text(verbatim: "tB \(compactTick(Int(result.thresholdB)))")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(threshCyan)
        )
        let tBSz = tBText.measure(in: plotRect.size)
        let tBW = tBSz.width + 8
        let tBH = tBSz.height + 4
        let tBMinY = plotRect.minY + 6
        let tBMaxY = plotRect.maxY - tBH - 6
        let tBRightX = plotRect.maxX - tBW - 6
        let tBMidRightX = min(tBRightX, max(plotRect.midX + 6, tx + 8))
        let tBLeftClearX = min(tBRightX, plotRect.minX + 14)
        func clampY(_ y: CGFloat) -> CGFloat { min(max(tBMinY, y), tBMaxY) }
        // Prefer right-side & mid-right anchors first so tB stays cleanly away from left Y-axis ticks (e.g. min tick) and the regression line
        let tBCandidates: [CGRect] = [
            CGRect(x: tBRightX, y: clampY(ty - tBH - 5), width: tBW, height: tBH),
            CGRect(x: tBRightX, y: clampY(ty + 5), width: tBW, height: tBH),
            CGRect(x: tBRightX, y: clampY(ty - tBH - 18), width: tBW, height: tBH),
            CGRect(x: tBMidRightX, y: clampY(ty - tBH - 5), width: tBW, height: tBH),
            CGRect(x: tBMidRightX, y: clampY(ty + 5), width: tBW, height: tBH),
            CGRect(x: tBRightX, y: tBMaxY, width: tBW, height: tBH),
            CGRect(x: tBRightX, y: clampY(max(apbpRect.maxY + 6, ty - tBH - 30)), width: tBW, height: tBH),
            CGRect(x: tBLeftClearX, y: clampY(ty - tBH - 8), width: tBW, height: tBH),
            CGRect(x: tBLeftClearX, y: clampY(ty + 8), width: tBW, height: tBH),
        ]
        let tBRect = tBCandidates.first { cand in
            !cand.intersects(apbpRect.insetBy(dx: -4, dy: -4))
                && !cand.intersects(tARect.insetBy(dx: -4, dy: -4))
                && !Self.segmentIntersectsRect(regressionPlotSegment, rect: cand.insetBy(dx: -4, dy: -4))
        } ?? tBCandidates.first { cand in
            !cand.intersects(apbpRect.insetBy(dx: -4, dy: -4))
                && !cand.intersects(tARect.insetBy(dx: -4, dy: -4))
        } ?? tBCandidates[0]
        let tBPath = Path(roundedRect: tBRect, cornerRadius: 4)
        ctx.fill(tBPath, with: .color(Color.black.opacity(0.78)))
        ctx.stroke(tBPath, with: .color(threshCyan.opacity(0.45)), lineWidth: 0.75)
        ctx.draw(tBText, at: CGPoint(x: tBRect.midX, y: tBRect.midY), anchor: .center)

        // Plot border
        ctx.stroke(Path(plotRect), with: .color(Color.white.opacity(0.24)), lineWidth: 1)

        // Crisp 4-px outward ticks at 0 / 25 / 50 / 75 / 100% + axis value labels
        let tickFont = Font.system(size: 10, design: .monospaced)
        let fracs: [CGFloat] = [0.0, 0.25, 0.5, 0.75, 1.0]
        let showQuarterLabels = plotRect.width >= 210
        var tickMarks = Path()

        for frac in fracs {
            let x = plotRect.minX + plotRect.width * frac
            tickMarks.move(to: CGPoint(x: x, y: plotRect.maxY))
            tickMarks.addLine(to: CGPoint(x: x, y: plotRect.maxY + 4))
            if showQuarterLabels || frac == 0.0 || frac == 0.5 || frac == 1.0 {
                let valA = Int((Double(result.axisAMin) + Double(frac) * spanA).rounded())
                let anchor: UnitPoint = frac == 0 ? .topLeading : (frac == 1 ? .topTrailing : .top)
                ctx.draw(Text(verbatim: compactTick(valA)).font(tickFont).foregroundColor(Darkroom.tertiary),
                         at: CGPoint(x: x, y: plotRect.maxY + 6), anchor: anchor)
            }

            let y = plotRect.maxY - plotRect.height * frac
            tickMarks.move(to: CGPoint(x: plotRect.minX - 4, y: y))
            tickMarks.addLine(to: CGPoint(x: plotRect.minX, y: y))
            if showQuarterLabels || frac == 0.0 || frac == 0.5 || frac == 1.0 {
                let valB = Int((Double(result.axisBMin) + Double(frac) * spanB).rounded())
                let anchor: UnitPoint = frac == 0 ? .bottomTrailing : (frac == 1 ? .topTrailing : .trailing)
                ctx.draw(Text(verbatim: compactTick(valB)).font(tickFont).foregroundColor(Darkroom.tertiary),
                         at: CGPoint(x: plotRect.minX - 7, y: y), anchor: anchor)
            }
        }
        ctx.stroke(tickMarks, with: .color(Color.white.opacity(0.38)), lineWidth: 1)

        // Channel axis titles directly along X & Y edges
        let axisFont = Font.system(size: 10.5, weight: .semibold)
        let xTitleResolved = ctx.resolve(
            Text(verbatim: result.channelALabel).font(axisFont).foregroundColor(Darkroom.secondary)
        )
        let xTitleSz = xTitleResolved.measure(in: CGSize(width: plotRect.width, height: 18))
        let xTitleY = plotRect.maxY + 30
        let xDotX = plotRect.midX - xTitleSz.width * 0.5 - 9
        ctx.fill(Path(ellipseIn: CGRect(x: xDotX - 3, y: xTitleY - 3, width: 6, height: 6)), with: .color(colorA))
        ctx.draw(xTitleResolved, at: CGPoint(x: plotRect.midX + 3, y: xTitleY), anchor: .center)

        let yTitleResolved = ctx.resolve(
            Text(verbatim: result.channelBLabel).font(axisFont).foregroundColor(Darkroom.secondary)
        )
        let yTitleSz = yTitleResolved.measure(in: CGSize(width: plotRect.height, height: 18))
        ctx.drawLayer { layer in
            layer.translateBy(x: plotRect.minX - 48, y: plotRect.midY)
            layer.rotate(by: .degrees(-90))
            let yDotX = -yTitleSz.width * 0.5 - 9
            layer.fill(Path(ellipseIn: CGRect(x: yDotX - 3, y: -3, width: 6, height: 6)), with: .color(colorB))
            layer.draw(yTitleResolved, at: CGPoint(x: 3, y: 0), anchor: .center)
        }

        // Right-edge compact Fire log-density colorbar with "Density (log)" header
        let barCenterX = plotRect.maxX + 26
        let barRect = CGRect(x: barCenterX - 5, y: plotRect.minY + 18, width: 10, height: max(24, plotRect.height - 36))
        let steps = 48
        let stepH = barRect.height / CGFloat(steps)
        for i in 0..<steps {
            let t = Float(steps - 1 - i) / Float(max(1, steps - 1))
            let rgb = ChannelLUT.evaluateFire(t)
            let r = CGRect(x: barRect.minX, y: barRect.minY + CGFloat(i) * stepH, width: barRect.width, height: ceil(stepH + 0.5))
            ctx.fill(Path(r), with: .color(Color(red: Double(rgb.x), green: Double(rgb.y), blue: Double(rgb.z))))
        }
        ctx.stroke(Path(barRect), with: .color(Color.white.opacity(0.24)), lineWidth: 0.8)
        ctx.draw(
            Text("Density (log)").font(.system(size: 10, weight: .semibold)).foregroundColor(Darkroom.secondary),
            at: CGPoint(x: size.width - CGFloat(4), y: plotRect.minY - CGFloat(4)),
            anchor: .bottomTrailing
        )
        ctx.draw(Text("Hi").font(.system(size: 10, design: .monospaced)).foregroundColor(Darkroom.tertiary),
                 at: CGPoint(x: barRect.midX, y: barRect.minY - 3), anchor: .bottom)
        ctx.draw(Text("Lo").font(.system(size: 10, design: .monospaced)).foregroundColor(Darkroom.tertiary),
                 at: CGPoint(x: barRect.midX, y: barRect.maxY + 3), anchor: .top)

        // Interactive hover crosshair
        if let h = hoverNorm {
            let hx = plotRect.minX + h.x * plotRect.width
            let hy = plotRect.maxY - h.y * plotRect.height
            var hc = Path()
            hc.move(to: CGPoint(x: hx, y: plotRect.minY))
            hc.addLine(to: CGPoint(x: hx, y: plotRect.maxY))
            hc.move(to: CGPoint(x: plotRect.minX, y: hy))
            hc.addLine(to: CGPoint(x: plotRect.maxX, y: hy))
            ctx.stroke(hc, with: .color(Color.white.opacity(0.35)), lineWidth: 0.9)
        }
    }

    private func compactTick(_ value: Int) -> String {
        if value >= 1_000 { return String(format: "%.1fk", Double(value) / 1000.0) }
        return "\(value)"
    }

    private static func segmentIntersectsRect(_ seg: (CGPoint, CGPoint)?, rect: CGRect) -> Bool {
        guard let (a, b) = seg else { return false }
        let dx = b.x - a.x
        let dy = b.y - a.y
        let p = [-dx, dx, -dy, dy]
        let q = [a.x - rect.minX, rect.maxX - a.x, a.y - rect.minY, rect.maxY - a.y]
        var t0: CGFloat = 0
        var t1: CGFloat = 1
        for i in 0..<4 {
            if abs(p[i]) < 1e-9 {
                if q[i] < 0 { return false }
            } else {
                let r = q[i] / p[i]
                if p[i] < 0 {
                    if r > t1 { return false }
                    if r > t0 { t0 = r }
                } else {
                    if r < t0 { return false }
                    if r < t1 { t1 = r }
                }
            }
        }
        return t0 <= t1
    }
}

// MARK: - Publication-Grade PNG Renderer for Cytofluorogram

private enum CytofluorogramPNGExporter {
    @MainActor
    static func renderPNGData(result: ColocalizationResult, scopeLabel: String) -> Data? {
        let width = 920
        let height = 860
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        // Darkroom background
        ctx.setFillColor(red: 0.043, green: 0.055, blue: 0.075, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Strict 1:1 square 640×640 plot rect so visual y = x slope is undistorted
        let plot = CGRect(x: 124, y: 102, width: 640, height: 640)

        // Draw heatmap (CoreGraphics y=0 is bottom, so gy=0 maps directly to plot.minY!)
        let n = result.gridSize
        let cw = plot.width / CGFloat(n)
        let ch = plot.height / CGFloat(n)
        ctx.setFillColor(red: 0.02, green: 0.025, blue: 0.035, alpha: 1)
        ctx.fill(plot)

        // Subtle gridlines at 25 / 50 / 75%
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.08)
        ctx.setLineWidth(1)
        for frac in [0.25, 0.5, 0.75] {
            let x = plot.minX + plot.width * frac
            let y = plot.minY + plot.height * frac
            ctx.move(to: CGPoint(x: x, y: plot.minY)); ctx.addLine(to: CGPoint(x: x, y: plot.maxY))
            ctx.move(to: CGPoint(x: plot.minX, y: y)); ctx.addLine(to: CGPoint(x: plot.maxX, y: y))
        }
        ctx.strokePath()

        for gy in 0..<n {
            let row = gy * n
            let y = plot.minY + CGFloat(gy) * ch
            for gx in 0..<n {
                let v = result.cytofluorogram[row + gx]
                if v <= 0.001 { continue }
                let rgb = ChannelLUT.evaluateFire(v)
                ctx.setFillColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
                ctx.fill(CGRect(x: plot.minX + CGFloat(gx) * cw, y: y, width: ceil(cw + 0.5), height: ceil(ch + 0.5)))
            }
        }

        let spanA = max(1.0, Double(Int(result.axisAMax) - Int(result.axisAMin)))
        let spanB = max(1.0, Double(Int(result.axisBMax) - Int(result.axisBMin)))
        let physSpanA = max(1e-12, result.axisAPhysicalMax - result.axisAPhysicalMin)
        let physSpanB = max(1e-12, result.axisBPhysicalMax - result.axisBPhysicalMin)

        // Regression line — exact Liang–Barsky clipping in physical intensity space
        if let (p0, p1) = clipRegressionLine(
            slope: result.regressionSlope,
            intercept: result.regressionIntercept,
            minX: result.axisAPhysicalMin,
            maxX: result.axisAPhysicalMax,
            minY: result.axisBPhysicalMin,
            maxY: result.axisBPhysicalMax
        ) {
            let x0 = plot.minX + CGFloat((p0.x - result.axisAPhysicalMin) / physSpanA) * plot.width
            let y0 = plot.minY + CGFloat((p0.y - result.axisBPhysicalMin) / physSpanB) * plot.height
            let x1 = plot.minX + CGFloat((p1.x - result.axisAPhysicalMin) / physSpanA) * plot.width
            let y1 = plot.minY + CGFloat((p1.y - result.axisBPhysicalMin) / physSpanB) * plot.height
            ctx.setStrokeColor(red: 1.0, green: 0.71, blue: 0.20, alpha: 0.92)
            ctx.setLineWidth(2.4)
            ctx.move(to: CGPoint(x: x0, y: y0))
            ctx.addLine(to: CGPoint(x: x1, y: y1))
            ctx.strokePath()
        }

        // Threshold crosshairs + intersection dot
        let tx = plot.minX + CGFloat(min(1, max(0, Double(Int(result.thresholdA) - Int(result.axisAMin)) / spanA))) * plot.width
        let ty = plot.minY + CGFloat(min(1, max(0, Double(Int(result.thresholdB) - Int(result.axisBMin)) / spanB))) * plot.height
        ctx.saveGState()
        ctx.setStrokeColor(red: 86.0 / 255.0, green: 180.0 / 255.0, blue: 211.0 / 255.0, alpha: 0.9)
        ctx.setLineWidth(1.8)
        ctx.setLineDash(phase: 0, lengths: [8, 6])
        ctx.move(to: CGPoint(x: tx, y: plot.minY)); ctx.addLine(to: CGPoint(x: tx, y: plot.maxY))
        ctx.move(to: CGPoint(x: plot.minX, y: ty)); ctx.addLine(to: CGPoint(x: plot.maxX, y: ty))
        ctx.strokePath()
        ctx.restoreGState()
        ctx.setFillColor(red: 86.0 / 255.0, green: 180.0 / 255.0, blue: 211.0 / 255.0, alpha: 0.95)
        ctx.fillEllipse(in: CGRect(x: tx - 4, y: ty - 4, width: 8, height: 8))

        // Plot border + crisp 4-px (6-px export) outward axis ticks at 0 / 25 / 50 / 75 / 100%
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.34)
        ctx.setLineWidth(1.5)
        ctx.stroke(plot)
        for frac in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let x = plot.minX + plot.width * frac
            ctx.move(to: CGPoint(x: x, y: plot.minY))
            ctx.addLine(to: CGPoint(x: x, y: plot.minY - 6))
            let y = plot.minY + plot.height * frac
            ctx.move(to: CGPoint(x: plot.minX - 6, y: y))
            ctx.addLine(to: CGPoint(x: plot.minX, y: y))
        }
        ctx.strokePath()

        // Colorbar
        let bar = CGRect(x: plot.maxX + 46, y: plot.minY + 34, width: 22, height: plot.height - 84)
        let steps = 64
        let sh = bar.height / CGFloat(steps)
        for i in 0..<steps {
            let t = Float(i) / Float(max(1, steps - 1))
            let rgb = ChannelLUT.evaluateFire(t)
            ctx.setFillColor(red: CGFloat(rgb.x), green: CGFloat(rgb.y), blue: CGFloat(rgb.z), alpha: 1)
            ctx.fill(CGRect(x: bar.minX, y: bar.minY + CGFloat(i) * sh, width: bar.width, height: ceil(sh + 0.5)))
        }
        ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.3)
        ctx.stroke(bar)

        // Draw crisp AppKit text labels
        let prevGfx = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        defer { NSGraphicsContext.current = prevGfx }

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 21, weight: .semibold),
            .foregroundColor: NSColor(white: 0.94, alpha: 1),
        ]
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 14, weight: .regular),
            .foregroundColor: NSColor(white: 0.72, alpha: 1),
        ]
        let tickAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .regular),
            .foregroundColor: NSColor(white: 0.68, alpha: 1),
        ]
        let axisAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 16, weight: .medium),
            .foregroundColor: NSColor(white: 0.88, alpha: 1),
        ]
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor(red: 86.0 / 255.0, green: 180.0 / 255.0, blue: 211.0 / 255.0, alpha: 1),
        ]
        let whiteBadgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor(white: 0.94, alpha: 1),
        ]

        func drawTruncated(_ text: String, at origin: NSPoint, maxWidth: CGFloat, attrs: [NSAttributedString.Key: Any]) {
            let full = text as NSString
            if full.size(withAttributes: attrs).width <= maxWidth {
                full.draw(at: origin, withAttributes: attrs)
                return
            }
            var lo = 0
            var hi = text.count
            while lo < hi {
                let mid = (lo + hi + 1) / 2
                let cand = (String(text.prefix(mid)) + "…") as NSString
                if cand.size(withAttributes: attrs).width <= maxWidth {
                    lo = mid
                } else {
                    hi = mid - 1
                }
            }
            ((String(text.prefix(lo)) + "…") as NSString).draw(at: origin, withAttributes: attrs)
        }

        // Clamped title & metrics so long dataset/scope names NEVER clip off right edge
        let maxHeaderW = CGFloat(width) - plot.minX - 24
        let titleStr = "2D Colocalization — \(result.channelALabel) vs \(result.channelBLabel) (\(scopeLabel))"
        drawTruncated(titleStr, at: NSPoint(x: plot.minX, y: CGFloat(height) - 48), maxWidth: maxHeaderW, attrs: titleAttrs)

        let metricsStr = String(
            format: "r = %.3f   r(>thr) = %.3f   M1 = %.3f   M2 = %.3f   ICQ = %+.3f   A+B+ = %.1f%%",
            result.pearsonR, result.pearsonAboveThreshold, result.mandersM1, result.mandersM2, result.liICQ, result.doublePositivePercent
        )
        drawTruncated(metricsStr, at: NSPoint(x: plot.minX, y: CGFloat(height) - 76), maxWidth: maxHeaderW, attrs: subAttrs)

        // Plot corner & threshold pills (A+B+, tA, tB)
        func drawExportPill(_ text: String, attrs: [NSAttributedString.Key: Any], border: (CGFloat, CGFloat, CGFloat, CGFloat), rect: CGRect) {
            let p = CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil)
            ctx.setFillColor(red: 0.03, green: 0.04, blue: 0.06, alpha: 0.82)
            ctx.addPath(p); ctx.fillPath()
            ctx.setStrokeColor(red: border.0, green: border.1, blue: border.2, alpha: border.3)
            ctx.setLineWidth(1.0)
            ctx.addPath(p); ctx.strokePath()
            let ns = text as NSString
            let sz = ns.size(withAttributes: attrs)
            ns.draw(at: NSPoint(x: rect.midX - sz.width * 0.5, y: rect.midY - sz.height * 0.5), withAttributes: attrs)
        }

        let apbpText = String(format: "A+B+ %.1f%%", result.doublePositivePercent)
        let apbpSz = (apbpText as NSString).size(withAttributes: whiteBadgeAttrs)
        let apbpRect = CGRect(x: plot.maxX - apbpSz.width - 26, y: plot.maxY - apbpSz.height - 20, width: apbpSz.width + 16, height: apbpSz.height + 10)
        drawExportPill(apbpText, attrs: whiteBadgeAttrs, border: (1, 1, 1, 0.24), rect: apbpRect)

        let tealBorder: (CGFloat, CGFloat, CGFloat, CGFloat) = (
            CGFloat(86.0 / 255.0),
            CGFloat(180.0 / 255.0),
            CGFloat(211.0 / 255.0),
            CGFloat(0.5)
        )

        let tALabel = "tA \(result.thresholdA)"
        let tASz = (tALabel as NSString).size(withAttributes: badgeAttrs)
        let tAW = tASz.width + 14
        let tAH = tASz.height + 8
        let tARect = CGRect(x: min(max(plot.minX + 8, tx - tAW * 0.5), plot.maxX - tAW - 8), y: plot.minY + 10, width: tAW, height: tAH)
        drawExportPill(tALabel, attrs: badgeAttrs, border: tealBorder, rect: tARect)

        let tBLabel = "tB \(result.thresholdB)"
        let tBSz = (tBLabel as NSString).size(withAttributes: badgeAttrs)
        let tBW = tBSz.width + 14
        let tBH = tBSz.height + 8
        var tBRect = CGRect(x: plot.minX + 10, y: min(max(plot.minY + 10, ty - tBH * 0.5), plot.maxY - tBH - 10), width: tBW, height: tBH)
        if tBRect.intersects(tARect) {
            tBRect.origin.y = min(plot.maxY - tBH - 10, tARect.maxY + 8)
        }
        drawExportPill(tBLabel, attrs: badgeAttrs, border: tealBorder, rect: tBRect)

        // X ticks (0 / 25 / 50 / 75 / 100%) & axis title
        for frac in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let valA = Int((Double(result.axisAMin) + frac * spanA).rounded())
            let s = "\(valA)" as NSString
            let sz = s.size(withAttributes: tickAttrs)
            let x = plot.minX + plot.width * frac - sz.width * (frac == 0 ? 0.0 : (frac == 1 ? 1.0 : 0.5))
            s.draw(at: NSPoint(x: x, y: plot.minY - 28), withAttributes: tickAttrs)
        }
        let xTitle = "\(result.channelALabel) (uint16)" as NSString
        let xSz = xTitle.size(withAttributes: axisAttrs)
        xTitle.draw(at: NSPoint(x: plot.midX - xSz.width * 0.5, y: 26), withAttributes: axisAttrs)

        // Y ticks (0 / 25 / 50 / 75 / 100%) & rotated Y title
        for frac in [0.0, 0.25, 0.5, 0.75, 1.0] {
            let valB = Int((Double(result.axisBMin) + frac * spanB).rounded())
            let s = "\(valB)" as NSString
            let sz = s.size(withAttributes: tickAttrs)
            let y = plot.minY + plot.height * frac - sz.height * 0.5
            s.draw(at: NSPoint(x: plot.minX - sz.width - 12, y: y), withAttributes: tickAttrs)
        }
        ctx.saveGState()
        ctx.translateBy(x: 34, y: plot.midY)
        ctx.rotate(by: .pi / 2)
        let yTitle = "\(result.channelBLabel) (uint16)" as NSString
        let ySz = yTitle.size(withAttributes: axisAttrs)
        yTitle.draw(at: NSPoint(x: -ySz.width * 0.5, y: -ySz.height * 0.5), withAttributes: axisAttrs)
        ctx.restoreGState()

        // Colorbar "Density (log)" header + High/Low labels
        let densHeader = "Density (log)" as NSString
        let dhAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
            .foregroundColor: NSColor(white: 0.80, alpha: 1),
        ]
        let dhSz = densHeader.size(withAttributes: dhAttrs)
        let dhX = min(CGFloat(width) - dhSz.width - 12, max(plot.maxX + 12, bar.midX - dhSz.width * 0.5))
        densHeader.draw(at: NSPoint(x: dhX, y: plot.maxY - 14), withAttributes: dhAttrs)
        let hiStr = "High" as NSString
        let hiSz = hiStr.size(withAttributes: tickAttrs)
        hiStr.draw(at: NSPoint(x: bar.midX - hiSz.width * 0.5, y: bar.maxY + 6), withAttributes: tickAttrs)
        let loStr = "Low" as NSString
        let loSz = loStr.size(withAttributes: tickAttrs)
        loStr.draw(at: NSPoint(x: bar.midX - loSz.width * 0.5, y: bar.minY - 22), withAttributes: tickAttrs)

        guard let cgImg = ctx.makeImage() else { return nil }
        return HeadlessExporter.encodePNGData(cgImg, dpi: 300)
    }
}

/// Exact Liang–Barsky clipping of `y = slope * x + intercept` against `[minX, maxX] × [minY, maxY]`.
private func clipRegressionLine(
    slope: Double,
    intercept: Double,
    minX: Double,
    maxX: Double,
    minY: Double,
    maxY: Double
) -> (CGPoint, CGPoint)? {
    guard slope.isFinite, intercept.isFinite, maxX > minX, maxY > minY else { return nil }
    let x0 = minX
    let y0 = slope * minX + intercept
    let dx = maxX - minX
    let dy = slope * dx
    let p = [-dx, dx, -dy, dy]
    let q = [x0 - minX, maxX - x0, y0 - minY, maxY - y0]
    var t0 = 0.0
    var t1 = 1.0
    for i in 0..<4 {
        if abs(p[i]) < 1e-12 {
            if q[i] < 0 { return nil }
        } else {
            let r = q[i] / p[i]
            if p[i] < 0 {
                if r > t1 { return nil }
                if r > t0 { t0 = r }
            } else {
                if r < t0 { return nil }
                if r < t1 { t1 = r }
            }
        }
    }
    guard t0 <= t1 else { return nil }
    return (
        CGPoint(x: x0 + t0 * dx, y: y0 + t0 * dy),
        CGPoint(x: x0 + t1 * dx, y: y0 + t1 * dy)
    )
}


// MARK: - Tab 3: Batch QC & Condition Statistics

private enum BatchQCScope: String, CaseIterable, Hashable {
    case all = "All FOVs"
    case picked = "Picked Only"
    case nonRejected = "Non-Rejected"
}

private enum BatchQCStatMethod: String, CaseIterable, Hashable {
    case welch = "Welch's t"
    case mannWhitney = "Mann-Whitney U"
}

private struct BatchPlotFOVPoint: Identifiable, Equatable {
    let id: String          // canonical standardized path (`record.uniqueKey`)
    let filename: String
    let displayName: String // disambiguated label when duplicate filenames exist
    let condition: String
    let replicate: String?
    let value: Double
    let qualityFlag: String
}

@MainActor
@Observable
private final class BatchQCScanRelay {
    var activeToken: Int = 0
    var completed: Int = 0
    var total: Int = 0
    var currentFilename: String = ""
    nonisolated init() {}
}

private struct BatchQCConditionsPane: View {
    let model: AppModel

    @ViewState private var scope: BatchQCScope = .all
    @ViewState private var scannedScope: BatchQCScope = .all
    @ViewState private var userSelectedScope: Bool = false
    @ViewState private var selectedChannelIndex: Int = 0
    @ViewState private var selectedMetric: BatchQCMetricKind = .mean
    @ViewState private var statMethod: BatchQCStatMethod = .welch
    @ViewState private var statUnit: BatchStatUnit = .biologicalReplicate
    @ViewState private var userSelectedStatUnit: Bool = false

    @ViewState private var scanResult: BatchQCResult? = nil
    @ViewState private var isScanning: Bool = false
    @ViewState private var scanRelay = BatchQCScanRelay()
    @ViewState private var scanTask: Task<Void, Never>? = nil
    @ViewState private var batchTriageSaveTask: Task<Void, Never>? = nil

    @ViewState private var selectedFOVKey: String? = nil
    @ViewState private var hoveredFOVKey: String? = nil
    @ViewState private var tableSortSpec: ScientificSortSpec? = ScientificSortSpec(columnID: "fov", direction: .ascending)

    @ViewState private var showExportPopover: Bool = false
    @ViewState private var showConditionPopover: Bool = false
    @ViewState private var conditionEditKey: String? = nil
    @ViewState private var conditionDraft: String = ""
    @FocusState private var isConditionDraftFocused: Bool
    @ViewState private var showReplicatePopover: Bool = false
    @ViewState private var replicateEditKey: String? = nil
    @ViewState private var replicateDraft: String = ""
    @FocusState private var isReplicateDraftFocused: Bool

    // MARK: Derived Folder & Live Triage State

    private var allFolderURLs: [URL] {
        if !model.folderTIFFs.isEmpty {
            return model.folderTIFFs
        }
        if let first = model.bundle?.sourceURLs.first ?? model.bundle?.channels.first?.plane.url {
            return [first]
        }
        return []
    }

    private var activeFolderURL: URL? {
        model.activeFolderURL ?? allFolderURLs.first?.deletingLastPathComponent()
    }

    private var folderDisplayName: String {
        if let name = activeFolderURL?.lastPathComponent, !name.isEmpty {
            return name
        }
        return model.bundle?.title ?? "Current Folder"
    }

    private var activeDarkroomStdPath: String? {
        guard let url = model.bundle?.sourceURLs.first ?? model.bundle?.channels.first?.plane.url else {
            return nil
        }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private var duplicateFilenameSet: Set<String> {
        var pathsByName: [String: Set<String>] = [:]
        for url in allFolderURLs {
            pathsByName[url.lastPathComponent, default: []].insert(FolderTriageStore.standardizedPath(for: url))
        }
        if let raw = scanResult {
            for rec in raw.records {
                pathsByName[rec.filename, default: []].insert(rec.uniqueKey)
            }
        }
        return Set(pathsByName.compactMap { $0.value.count > 1 ? $0.key : nil })
    }

    private func displayLabel(for url: URL, in records: [BatchFOVRecord]? = nil) -> String {
        if let records {
            let labels = BatchQCEngine.disambiguatedDisplayLabels(for: records, relativeTo: activeFolderURL)
            let key = FolderTriageStore.standardizedPath(for: url)
            if let hit = labels[key] { return hit }
        }
        if duplicateFilenameSet.contains(url.lastPathComponent) {
            let parent = url.deletingLastPathComponent().lastPathComponent
            if !parent.isEmpty && parent != "/" {
                return "\(parent)/\(url.lastPathComponent)"
            }
        }
        return url.lastPathComponent
    }

    private func resolvedCondition(for url: URL) -> String {
        let explicit = model.folderTriageManifest.entry(for: url, relativeTo: activeFolderURL).condition?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return FolderTriageStore.inferCondition(for: url, relativeTo: activeFolderURL)
    }

    private func resolvedReplicate(for url: URL) -> String? {
        let explicit = model.folderTriageManifest.entry(for: url, relativeTo: activeFolderURL).replicate?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicit, !explicit.isEmpty {
            return explicit
        }
        return FolderTriageStore.inferReplicate(for: url, relativeTo: activeFolderURL)
    }

    private func effectiveStatUnit(for result: BatchQCResult?) -> BatchStatUnit {
        if userSelectedStatUnit {
            return statUnit
        }
        guard let result else { return statUnit }
        return BatchQCEngine.hasSufficientBiologicalReplicates(in: result.records)
            ? .biologicalReplicate
            : .fov
    }

    private var scopedURLs: [URL] {
        let manifest = model.folderTriageManifest
        let folder = activeFolderURL
        return allFolderURLs.filter { url in
            let flag = manifest.entry(for: url, relativeTo: folder).flag
            switch scope {
            case .all:
                return true
            case .picked:
                return flag == .picked
            case .nonRejected:
                return flag != .rejected
            }
        }
    }

    private var triageCounts: (picked: Int, rejected: Int) {
        let manifest = model.folderTriageManifest
        let folder = activeFolderURL
        var picked = 0
        var rejected = 0
        for url in allFolderURLs {
            switch manifest.entry(for: url, relativeTo: folder).flag {
            case .picked: picked += 1
            case .rejected: rejected += 1
            case .none: break
            }
        }
        return (picked, rejected)
    }

    private var unscannedFOVCountInScope: Int {
        guard let raw = scanResult else { return 0 }
        var scannedPaths = Set<String>()
        scannedPaths.reserveCapacity(raw.records.count)
        for rec in raw.records {
            scannedPaths.insert(rec.url.standardizedFileURL.resolvingSymlinksInPath().path)
        }
        var failedNames = Set<String>()
        failedNames.reserveCapacity(raw.failedFiles.count)
        for failed in raw.failedFiles {
            failedNames.insert(failed.filename)
        }
        var missing = 0
        for url in scopedURLs {
            let std = url.standardizedFileURL.resolvingSymlinksInPath().path
            if !scannedPaths.contains(std) && !failedNames.contains(url.lastPathComponent) {
                missing += 1
            }
        }
        return missing
    }

    private var needsRescanForWidenedScope: Bool {
        !isScanning && scanResult != nil && unscannedFOVCountInScope > 0
    }

    /// Overlay live `.fieldglass_triage.json` triage flags and condition assignments onto scanned records so
    /// rejecting an FOV, switching scope, or reassigning a condition updates plots, p-values, table, and exports instantly!
    private var liveResult: BatchQCResult? {
        guard let raw = scanResult else { return nil }
        let manifest = model.folderTriageManifest
        let folder = raw.folderURL
        let updatedRecords: [BatchFOVRecord] = raw.records.compactMap { rec in
            let entry = manifest.entry(for: rec.url, relativeTo: folder)
            switch scope {
            case .all:
                break
            case .picked:
                guard entry.flag == .picked else { return nil }
            case .nonRejected:
                guard entry.flag != .rejected else { return nil }
            }
            var copy = rec
            let explicit = entry.condition?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let explicit, !explicit.isEmpty {
                copy.condition = explicit
            } else {
                copy.condition = FolderTriageStore.inferCondition(for: rec.url, relativeTo: folder)
            }
            let explicitRep = entry.replicate?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let explicitRep, !explicitRep.isEmpty {
                copy.replicate = explicitRep
            } else {
                copy.replicate = FolderTriageStore.inferReplicate(for: rec.url, relativeTo: folder)
            }
            return copy
        }
        return BatchQCResult(
            folderURL: raw.folderURL,
            records: updatedRecords,
            channelLabels: raw.channelLabels,
            failedFiles: raw.failedFiles,
            scannedAt: raw.scannedAt,
            channelDescriptors: raw.channelDescriptors
        )
    }

    private var availableChannelLabels: [String] {
        if let res = liveResult, !res.channelLabels.isEmpty {
            return res.channelLabels
        }
        if let b = model.bundle, !b.channels.isEmpty {
            return b.channels.map(\.label)
        }
        return ["Channel 1"]
    }

    private var safeChannelIndex: Int {
        let count = availableChannelLabels.count
        guard count > 0 else { return 0 }
        return min(max(0, selectedChannelIndex), count - 1)
    }

    private var activeChannelLabel: String {
        let labels = availableChannelLabels
        guard labels.indices.contains(safeChannelIndex) else { return "Channel 1" }
        return labels[safeChannelIndex]
    }

    private var activeChannelDescriptors: [BatchQCChannelDescriptor] {
        if let raw = scanResult, !raw.channelDescriptors.isEmpty {
            return raw.channelDescriptors
        }
        if let res = liveResult, !res.channelDescriptors.isEmpty {
            return res.channelDescriptors
        }
        return []
    }

    private var activeChannelKey: String? {
        let descriptors = activeChannelDescriptors
        guard descriptors.indices.contains(safeChannelIndex) else { return nil }
        return descriptors[safeChannelIndex].id
    }

    private func matchingChannel(
        in record: BatchFOVRecord,
        canonicalKey: String?,
        fallbackIndex: Int
    ) -> BatchFOVChannelMetrics? {
        if let targetKey = canonicalKey, !targetKey.isEmpty {
            var seenInRecord: [String: Int] = [:]
            for ch in record.channels {
                let baseKey = BatchQCEngine.canonicalChannelKey(for: ch)
                let occ = seenInRecord[baseKey, default: 0]
                seenInRecord[baseKey] = occ + 1
                let key = occ == 0 ? baseKey : "\(baseKey)#\(occ + 1)"
                if key == targetKey {
                    return ch
                }
            }
            return nil
        }
        return record.channels.first(where: { $0.channelIndex == fallbackIndex })
    }

    private var allFolderConditions: [String] {
        var names = Set<String>()
        for url in allFolderURLs {
            names.insert(resolvedCondition(for: url))
        }
        if let res = liveResult {
            for rec in res.records {
                let c = rec.condition.trimmingCharacters(in: .whitespacesAndNewlines)
                if !c.isEmpty { names.insert(c) }
            }
        }
        return ConditionAccentPalette.sortedConditions(names)
    }

    private var allFolderReplicates: [String] {
        var names = Set<String>()
        for url in allFolderURLs {
            if let rep = resolvedReplicate(for: url), !rep.isEmpty {
                names.insert(rep)
            }
        }
        if let res = liveResult {
            for rec in res.records {
                if let rep = rec.replicate?.trimmingCharacters(in: .whitespacesAndNewlines), !rep.isEmpty {
                    names.insert(rep)
                }
            }
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: Body

    var body: some View {
        let effectiveRes = liveResult
        let chIdx = safeChannelIndex
        let descriptors = activeChannelDescriptors
        let chKey = activeChannelKey
        let activeStatUnit = effectiveStatUnit(for: effectiveRes)
        let summary: (groups: [ConditionGroupSummary], tests: [PairwiseConditionStatTest]) = {
            guard let res = effectiveRes else { return ([], []) }
            return BatchQCEngine.summarizeByCondition(
                records: res.records,
                channelIndex: chIdx,
                metric: selectedMetric,
                channelKey: chKey,
                channelDescriptors: descriptors.isEmpty ? nil : descriptors,
                statUnit: activeStatUnit
            )
        }()

        VStack(spacing: 0) {
            topControlStrip(
                result: effectiveRes,
                groups: summary.groups,
                tests: summary.tests,
                activeStatUnit: activeStatUnit
            )
            Divider().overlay(Darkroom.hairline)

            if let res = effectiveRes {
                resultsSplitContent(
                    result: res,
                    groups: summary.groups,
                    tests: summary.tests,
                    activeStatUnit: activeStatUnit
                )
            } else {
                preScanEmptyView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Darkroom.canvas)
        .onAppear {
            model.reloadFolderTriage()
            if scanResult == nil && !isScanning && !userSelectedScope {
                initializeSmartScopeIfNeeded()
            }
        }
        .onDisappear {
            cancelScan()
        }
        .onChange(of: model.activeFolderURL) { _, _ in
            cancelScan()
            scanResult = nil
            scannedScope = .all
            selectedFOVKey = nil
            hoveredFOVKey = nil
            conditionEditKey = nil
            replicateEditKey = nil
            showConditionPopover = false
            showReplicatePopover = false
            userSelectedScope = false
            userSelectedStatUnit = false
            statUnit = .biologicalReplicate
            model.lastBatchQCUnassignedFOVCount = 0
            model.lastBatchQCWellOnlyWarning = false
            model.reloadFolderTriage()
            initializeSmartScopeIfNeeded()
        }
        .onChange(of: model.folderTriageManifest) { _, _ in
            if scanResult == nil && !isScanning && !userSelectedScope {
                initializeSmartScopeIfNeeded()
            }
            if scanResult != nil {
                syncBatchQCQualityWarnings(for: liveResult)
            }
        }
        .onChange(of: scope) { _, _ in
            if scanResult != nil {
                syncBatchQCQualityWarnings(for: liveResult)
            }
        }
    }

    // MARK: Top Control Strip

    private func topControlStrip(
        result: BatchQCResult?,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        activeStatUnit: BatchStatUnit
    ) -> some View {
        let chLabels = availableChannelLabels
        let channelOptions: [(value: Int, title: String)] = chLabels.enumerated().map { idx, lbl in
            (value: idx, title: lbl)
        }
        let metricOptions: [(value: BatchQCMetricKind, title: String)] = BatchQCMetricKind.allCases.map {
            (value: $0, title: $0.rawValue)
        }
        let statUnitOptions: [(value: BatchStatUnit, title: String)] = [
            (value: .biologicalReplicate, title: "Replicates"),
            (value: .fov, title: "FOV (Exploratory)")
        ]
        let flaggedCount = result?.records.filter { $0.qualityFlag != "OK" }.count ?? 0
        let unscannedCount = unscannedFOVCountInScope
        let showWidenedNotice = needsRescanForWidenedScope

        return VStack(spacing: 7) {
            HStack(spacing: 8) {
                DarkroomSegmentedSwitch(
                    options: BatchQCScope.allCases.map { (value: $0, title: $0.rawValue) },
                    selection: Binding(
                        get: { scope },
                        set: { next in
                            userSelectedScope = true
                            scope = next
                        }
                    ),
                    compact: true,
                    helpText: "Scope folder batch QC to All, Picked Only, or Non-Rejected FOVs"
                )
                .fixedSize()
                .disabled(isScanning)

                if isScanning {
                    HStack(spacing: 8) {
                        ProgressView(value: Double(scanRelay.completed), total: Double(max(1, scanRelay.total)))
                            .progressViewStyle(.linear)
                            .tint(WorkbenchPalette.emerald)
                            .frame(width: 96)

                        Text(verbatim: "Scanning \(scanRelay.completed) / \(scanRelay.total)\(scanRelay.currentFilename.isEmpty ? "" : " · \(scanRelay.currentFilename)")")
                            .font(.system(size: 11, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 260, alignment: .leading)

                        Button("Cancel") {
                            cancelScan()
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true))
                        .fixedSize()
                    }
                } else {
                    Button {
                        startScan()
                    } label: {
                        Label("Scan Folder (\(scopedURLs.count))", systemImage: "waveform.path.ecg")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: !showWidenedNotice))
                    .fixedSize()
                    .disabled(scopedURLs.isEmpty)
                    .help("Scan \(scopedURLs.count) FOV\(scopedURLs.count == 1 ? "" : "s") for calibrated intensity, SNR, focus, saturation, and condition statistics")
                }

                Spacer(minLength: 6)

                Button {
                    showExportPopover.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 10.5, weight: .medium))
                        Text("Export")
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showExportPopover))
                .fixedSize()
                .disabled(result == nil || result?.records.isEmpty == true)
                .popover(isPresented: $showExportPopover, arrowEdge: .bottom) {
                    if let res = result {
                        exportPopoverContent(
                            result: res,
                            groups: groups,
                            tests: tests,
                            activeStatUnit: activeStatUnit
                        )
                    }
                }
            }

            if showWidenedNotice {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.amber)
                        Text(verbatim: "Showing \(result?.records.count ?? 0) of \(scopedURLs.count) FOVs (scanned \(scannedScope.rawValue); \(unscannedCount) unscanned in \(scope.rawValue))")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Darkroom.amber)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                            .fill(Darkroom.amber.opacity(0.14))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                            .strokeBorder(Darkroom.amber.opacity(0.35), lineWidth: 0.75)
                    )

                    Spacer(minLength: 4)

                    Button {
                        startScan()
                    } label: {
                        Label("Rescan (\(scopedURLs.count))", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                    .fixedSize()
                    .disabled(scopedURLs.isEmpty)
                    .help("Rescan all \(scopedURLs.count) FOVs in \(scope.rawValue) scope")
                }
            }

            HStack(spacing: 8) {
                DarkroomPopUp(
                    options: channelOptions,
                    selection: Binding(
                        get: { safeChannelIndex },
                        set: { selectedChannelIndex = $0 }
                    ),
                    prefix: "Channel",
                    compact: true,
                    helpText: "Select channel to plot and compare across conditions"
                )
                .frame(maxWidth: 168)

                DarkroomPopUp(
                    options: metricOptions,
                    selection: $selectedMetric,
                    prefix: "Metric",
                    compact: true,
                    helpText: "Quantitative FOV metric to plot and compare"
                )
                .frame(maxWidth: 188)

                DarkroomSegmentedSwitch(
                    options: BatchQCStatMethod.allCases.map { (value: $0, title: $0.rawValue) },
                    selection: $statMethod,
                    compact: true,
                    helpText: "Statistical test shown on significance brackets"
                )
                .fixedSize()

                DarkroomSegmentedSwitch(
                    options: statUnitOptions,
                    selection: Binding(
                        get: { activeStatUnit },
                        set: { next in
                            userSelectedStatUnit = true
                            statUnit = next
                        }
                    ),
                    compact: true,
                    helpText: "Statistical unit: Biological Replicates (SuperPlot aggregation, avoids pseudoreplication) or FOV (Exploratory)"
                )
                .fixedSize()

                Spacer(minLength: 6)

                if let res = result {
                    let fovCountLabel = showWidenedNotice
                        ? "\(res.records.count)/\(scopedURLs.count) FOVs (\(scannedScope.rawValue))"
                        : "\(res.records.count) FOV\(res.records.count == 1 ? "" : "s")"
                    HStack(spacing: 6) {
                        Text(verbatim: "\(fovCountLabel) · \(groups.count) cond")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(showWidenedNotice ? Darkroom.amber : Darkroom.secondary)
                            .fixedSize()

                        if flaggedCount > 0 {
                            Text(verbatim: "\(flaggedCount) QC flag\(flaggedCount == 1 ? "" : "s")")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Darkroom.amber)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                        .fill(Darkroom.amber.opacity(0.14))
                                )
                                .fixedSize()
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(Darkroom.sidebar.opacity(0.45))
    }

    private func exportPopoverContent(
        result: BatchQCResult,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        activeStatUnit: BatchStatUnit
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            exportPopoverRow(title: "Copy TSV (Excel / Prism / R)", symbol: "doc.on.clipboard") {
                showExportPopover = false
                let tsv = BatchQCEngine.formatCSV(result: result, delimiter: "\t", statUnit: activeStatUnit)
                ClipboardAndSaveHelper.copyText(
                    tsv,
                    status: "Copied Batch QC TSV (\(result.records.count) FOVs)",
                    model: model
                )
            }
            exportPopoverRow(title: "Export CSV…", symbol: "tablecells") {
                showExportPopover = false
                let csv = BatchQCEngine.formatCSV(result: result, delimiter: ",", statUnit: activeStatUnit)
                ClipboardAndSaveHelper.presentTextSavePanel(
                    title: "Export Batch QC & Condition Statistics CSV",
                    defaultFilename: "\(folderDisplayName)_batch_qc.csv",
                    allowedContentTypes: [.commaSeparatedText],
                    content: csv,
                    directoryURL: activeFolderURL,
                    successStatus: { url in "Exported Batch QC CSV to \(url.lastPathComponent)" },
                    model: model
                )
            }

            Divider().overlay(Darkroom.hairline).padding(.vertical, 2)

            exportPopoverRow(title: "Export Plot PNG (Dark 2×)…", symbol: "photo") {
                showExportPopover = false
                exportPlotPNG(
                    result: result,
                    groups: groups,
                    tests: tests,
                    activeStatUnit: activeStatUnit,
                    printTheme: false
                )
            }
            exportPopoverRow(title: "Export Plot PNG (White / Print 2×)…", symbol: "doc.richtext") {
                showExportPopover = false
                exportPlotPNG(
                    result: result,
                    groups: groups,
                    tests: tests,
                    activeStatUnit: activeStatUnit,
                    printTheme: true
                )
            }
            exportPopoverRow(title: "Copy Plot PNG (Dark 2×)", symbol: "photo.on.rectangle") {
                showExportPopover = false
                copyPlotPNG(
                    result: result,
                    groups: groups,
                    tests: tests,
                    activeStatUnit: activeStatUnit,
                    printTheme: false
                )
            }
        }
        .padding(8)
        .frame(width: 248)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
    }

    private func exportPopoverRow(title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 16)
                Text(verbatim: title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.04)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Pre-Scan Empty State

    private var preScanEmptyView: some View {
        let counts = triageCounts
        let conds = allFolderConditions
        return VStack(spacing: 14) {
            VStack(spacing: 10) {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(Darkroom.secondary)

                Text(verbatim: allFolderURLs.isEmpty ? "No Folder Loaded" : "Batch QC & Condition Statistics")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Darkroom.text)

                if allFolderURLs.isEmpty {
                    Text("Open a folder of microscopy images to scan per-FOV intensity, SNR, focus sharpness, saturation, and pairwise condition statistics.")
                        .font(.system(size: 12))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                } else {
                    Text(verbatim: "\(folderDisplayName) · \(allFolderURLs.count) FOV\(allFolderURLs.count == 1 ? "" : "s") (\(counts.picked) picked · \(counts.rejected) rejected) · \(conds.count) condition\(conds.count == 1 ? "" : "s")")
                        .font(.system(size: 11.5, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.secondary)

                    Text("Scans calibrated per-channel Mean, BG-Subtracted Mean, Median, P99, SNR, Tenengrad focus sharpness, and Saturation %, then builds live Box + Beeswarm plots with Welch's t and Mann-Whitney U tests.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 460)

                    HStack(spacing: 10) {
                        Button {
                            startScan()
                        } label: {
                            Label("Scan Folder (\(scopedURLs.count))", systemImage: "play.fill")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: false, active: true))
                        .disabled(scopedURLs.isEmpty || isScanning)

                        Button {
                            model.openFolderLightbox()
                        } label: {
                            Label("Open Folder Lightbox", systemImage: "square.grid.2x2")
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: false))
                    }
                    .padding(.top, 4)
                }
            }
            .padding(24)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Scanned Results Split View (Plot + Stats Top · Sortable Table Bottom)

    private func resultsSplitContent(
        result: BatchQCResult,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        activeStatUnit: BatchStatUnit
    ) -> some View {
        let orderedConds = groups.map(\.condition)
        let chIdx = safeChannelIndex
        let chKey = activeChannelKey
        let displayLabels = BatchQCEngine.disambiguatedDisplayLabels(for: result.records, relativeTo: result.folderURL)
        let plotPoints: [BatchPlotFOVPoint] = result.records.compactMap { rec in
            guard let ch = matchingChannel(in: rec, canonicalKey: chKey, fallbackIndex: chIdx) else { return nil }
            let val = BatchQCEngine.metricValue(for: ch, metric: selectedMetric)
            guard val.isFinite else { return nil }
            return BatchPlotFOVPoint(
                id: rec.uniqueKey,
                filename: rec.filename,
                displayName: displayLabels[rec.uniqueKey] ?? rec.filename,
                condition: rec.condition,
                replicate: rec.replicate,
                value: val,
                qualityFlag: rec.qualityFlag
            )
        }

        return GeometryReader { geo in
            let topHeight = min(max(264, geo.size.height * 0.48), max(264, geo.size.height - 200))
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    plotCard(
                        result: result,
                        groups: groups,
                        tests: tests,
                        points: plotPoints,
                        orderedConditions: orderedConds,
                        activeStatUnit: activeStatUnit
                    )
                    .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)

                    statsSummaryCard(
                        result: result,
                        groups: groups,
                        tests: tests,
                        orderedConditions: orderedConds,
                        activeStatUnit: activeStatUnit
                    )
                    .frame(width: min(344, max(276, geo.size.width * 0.34)))
                    .frame(maxHeight: .infinity)
                }
                .padding(12)
                .frame(height: topHeight)

                Divider().overlay(Darkroom.hairline)

                fovTableSection(
                    result: result,
                    orderedConditions: orderedConds
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func plotCard(
        result: BatchQCResult,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        points: [BatchPlotFOVPoint],
        orderedConditions: [String],
        activeStatUnit: BatchStatUnit
    ) -> some View {
        let hoveredPoint = hoveredFOVKey.flatMap { key in
            points.first(where: { $0.id == key })
        }
        let isSuperPlotActive = activeStatUnit == .biologicalReplicate
            && groups.contains(where: { $0.statisticalUnit == .biologicalReplicate && !$0.replicateMeans.isEmpty })
        let replicateWarning = tests.compactMap(\.pseudoreplicationWarning).first

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(verbatim: "\(activeChannelLabel) · \(selectedMetric.rawValue)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                    .lineLimit(1)

                if isSuperPlotActive && replicateWarning == nil {
                    Text("n = biological replicates (SuperPlot)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(WorkbenchPalette.emerald)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                .fill(WorkbenchPalette.emerald.opacity(0.14))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                .strokeBorder(WorkbenchPalette.emerald.opacity(0.32), lineWidth: 0.75)
                        )
                        .fixedSize()
                }

                if needsRescanForWidenedScope {
                    Text(verbatim: "\(result.records.count)/\(scopedURLs.count) scanned · \(scannedScope.rawValue)")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                .fill(Darkroom.amber.opacity(0.14))
                        )
                        .fixedSize()
                }

                Spacer(minLength: 4)

                if let hp = hoveredPoint {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(ConditionAccentPalette.color(forCondition: hp.condition, in: orderedConditions))
                            .frame(width: 6, height: 6)
                        let repTag = hp.replicate.map { " [\($0)]" } ?? ""
                        Text(verbatim: "\(hp.displayName)\(repTag) · \(BatchPlotFormatter.metricValue(hp.value, metric: selectedMetric))")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Darkroom.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                            .fill(Darkroom.well)
                    )
                }

                Button {
                    exportPlotPNG(
                        result: result,
                        groups: groups,
                        tests: tests,
                        activeStatUnit: activeStatUnit,
                        printTheme: false
                    )
                } label: {
                    Label("PNG…", systemImage: "photo")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                .fixedSize()
                .help("Export Box + Beeswarm plot as 2× Retina PNG")
            }

            if activeStatUnit == .fov {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.amber)
                    Text("FOV-level (exploratory) · assign replicates to avoid pseudoreplication")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.amber)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .fill(Darkroom.amber.opacity(0.11))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .strokeBorder(Darkroom.amber.opacity(0.30), lineWidth: 0.75)
                )
                .help(replicateWarning ?? "FOV-level statistics treat each field of view as independent; assign biological replicate labels (Rep/Exp/Well) for publication inference.")
            } else if let warning = replicateWarning {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.amber)
                    Text(verbatim: warning)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.amber)
                        .lineLimit(2)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .fill(Darkroom.amber.opacity(0.11))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .strokeBorder(Darkroom.amber.opacity(0.30), lineWidth: 0.75)
                )
            }

            if !result.channelWarnings.isEmpty {
                let summaryWarning = result.channelWarnings.count == 1
                    ? result.channelWarnings[0]
                    : "\(result.channelWarnings[0]) (+\(result.channelWarnings.count - 1) more)"
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                    Text(verbatim: summaryWarning)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Darkroom.secondary)
                        .lineLimit(2)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl)
                        .fill(Darkroom.well)
                )
                .help(result.channelWarnings.joined(separator: "\n"))
            }

            ConditionBoxBeeswarmPlotView(
                groups: groups,
                tests: tests,
                points: points,
                orderedConditions: orderedConditions,
                metric: selectedMetric,
                statMethod: statMethod,
                selectedPointID: selectedFOVKey,
                hoveredPointID: hoveredFOVKey,
                printTheme: false,
                onHoverFOV: { hoveredFOVKey = $0 },
                onSelectFOV: { selectedFOVKey = $0 },
                onDoubleClickFOV: { key in
                    if let rec = result.records.first(where: { $0.uniqueKey == key }) {
                        openFOVInDarkroom(url: rec.url)
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Darkroom.well))
            .clipShape(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl))
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    private func statsSummaryCard(
        result: BatchQCResult,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        orderedConditions: [String],
        activeStatUnit: BatchStatUnit
    ) -> some View {
        let uniqueWarnings: [String] = {
            var seen = Set<String>()
            var ordered: [String] = []
            for w in tests.compactMap(\.pseudoreplicationWarning) where seen.insert(w).inserted {
                ordered.append(w)
            }
            return ordered
        }()

        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text("Condition Summary")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Spacer(minLength: 4)
                    Text(activeStatUnit == .biologicalReplicate ? "N = reps" : "n = FOVs")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(activeStatUnit == .biologicalReplicate ? WorkbenchPalette.emerald : Darkroom.amber)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(
                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                .fill((activeStatUnit == .biologicalReplicate ? WorkbenchPalette.emerald : Darkroom.amber).opacity(0.14))
                        )
                }

                if groups.isEmpty {
                    Text("No valid measurements for this channel.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                } else {
                    VStack(spacing: 4) {
                        HStack(spacing: 6) {
                            Text("Condition")
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(activeStatUnit == .biologicalReplicate ? "N" : "n")
                                .frame(width: 24, alignment: .trailing)
                            Text("Mean ± SD")
                                .frame(width: 96, alignment: .trailing)
                            Text("Median [IQR]")
                                .frame(width: 104, alignment: .trailing)
                        }
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Darkroom.tertiary)
                        .padding(.horizontal, 6)

                        ForEach(groups) { group in
                            let accent = ConditionAccentPalette.color(forCondition: group.condition, in: orderedConditions)
                            HStack(spacing: 6) {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(accent)
                                        .frame(width: 6, height: 6)
                                    Text(verbatim: group.condition)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Darkroom.text)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                Text(verbatim: "\(group.n)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.secondary)
                                    .frame(width: 24, alignment: .trailing)

                                Text(verbatim: "\(BatchPlotFormatter.compact(group.mean)) ± \(BatchPlotFormatter.compact(group.sd))")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                    .frame(width: 96, alignment: .trailing)

                                Text(verbatim: "\(BatchPlotFormatter.compact(group.median)) [\(BatchPlotFormatter.compact(group.q75 - group.q25))]")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(Darkroom.secondary)
                                    .lineLimit(1)
                                    .frame(width: 104, alignment: .trailing)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(Darkroom.well.opacity(0.65))
                            )
                            .help(
                                group.statisticalUnit == .biologicalReplicate
                                    ? "\(group.condition): \(group.n) biological replicate\(group.n == 1 ? "" : "s") across \(group.fovCount) FOV\(group.fovCount == 1 ? "" : "s")"
                                    : "\(group.condition): \(group.fovCount) FOV\(group.fovCount == 1 ? "" : "s") (exploratory FOV-level)"
                            )
                        }
                    }
                }

                Rectangle().fill(Darkroom.hairline).frame(height: 1)

                HStack(spacing: 6) {
                    Text("Pairwise Comparisons")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Darkroom.text)
                    Spacer(minLength: 4)
                    if !tests.isEmpty {
                        Text("Holm-adj p")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(Darkroom.secondary)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                    .fill(Color.white.opacity(0.05))
                            )
                            .help("Holm-Bonferroni step-down adjusted p-values across all \(tests.count) pairwise condition comparison\(tests.count == 1 ? "" : "s")")
                    }
                }

                if !uniqueWarnings.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(uniqueWarnings, id: \.self) { warning in
                            HStack(alignment: .top, spacing: 5) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.amber)
                                    .padding(.top, 1)
                                Text(verbatim: warning)
                                    .font(.system(size: 10))
                                    .foregroundStyle(Darkroom.amber)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(7)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Darkroom.amber.opacity(0.10))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(Darkroom.amber.opacity(0.28), lineWidth: 0.75)
                    )
                }

                if tests.isEmpty {
                    Text("At least 2 conditions are required for pairwise Welch's t and Mann-Whitney U tests. Reassign conditions in the table below or Folder Lightbox.")
                        .font(.system(size: 11))
                        .foregroundStyle(Darkroom.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    VStack(spacing: 6) {
                        ForEach(tests) { test in
                            let activeP = (statMethod == .welch) ? test.welchPValue : test.mannWhitneyPValue
                            let validActiveP = activeP.flatMap { $0.isFinite ? $0 : nil }
                            let activeStars = validActiveP.map { BatchQCEngine.significanceStars(for: $0) } ?? "—"
                            let isSig = (validActiveP ?? 1.0) < 0.05

                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(verbatim: "\(test.groupA) vs \(test.groupB)")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(Darkroom.text)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 4)
                                    Text(verbatim: activeStars)
                                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                                        .foregroundStyle(isSig ? WorkbenchPalette.emerald : Darkroom.tertiary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1.5)
                                        .background(
                                            RoundedRectangle(cornerRadius: DarkroomMetrics.radiusBadge)
                                                .fill(isSig ? WorkbenchPalette.emerald.opacity(0.14) : Color.white.opacity(0.05))
                                        )
                                }

                                HStack(spacing: 10) {
                                    let fcText = test.foldChange.map { String(format: "%.2f×", $0) } ?? "—"
                                    Text(verbatim: "FC \(fcText)")
                                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(Darkroom.secondary)

                                    Text(verbatim: "Welch \(BatchPlotFormatter.pValueShort(test.welchPValue))")
                                        .font(.system(size: 10.5, weight: statMethod == .welch ? .semibold : .regular, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(statMethod == .welch ? Darkroom.text : Darkroom.tertiary)
                                        .help("Welch's t · Holm-adj p = \(BatchPlotFormatter.pValueShort(test.welchPValue)) (raw p = \(BatchPlotFormatter.pValueShort(test.welchRawPValue)))")

                                    Text(verbatim: "MWU \(BatchPlotFormatter.pValueShort(test.mannWhitneyPValue))")
                                        .font(.system(size: 10.5, weight: statMethod == .mannWhitney ? .semibold : .regular, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(statMethod == .mannWhitney ? Darkroom.text : Darkroom.tertiary)
                                        .help("Mann-Whitney U · Holm-adj p = \(BatchPlotFormatter.pValueShort(test.mannWhitneyPValue)) (raw p = \(BatchPlotFormatter.pValueShort(test.mannWhitneyRawPValue)))")
                                }
                                .lineLimit(1)

                                if test.statisticalUnit == .biologicalReplicate {
                                    Text(verbatim: "N = \(test.nA) vs \(test.nB) reps (\(test.fovCountA) + \(test.fovCountB) FOVs)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(Darkroom.tertiary)
                                        .lineLimit(1)
                                }
                            }
                            .padding(7)
                            .background(
                                RoundedRectangle(cornerRadius: 5)
                                    .fill(Darkroom.well.opacity(0.65))
                            )
                        }
                    }
                }

                if !result.failedFiles.isEmpty {
                    Rectangle().fill(Darkroom.hairline).frame(height: 1)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: "\(result.failedFiles.count) file\(result.failedFiles.count == 1 ? "" : "s") skipped")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Darkroom.amber)
                        ForEach(Array(result.failedFiles.prefix(4).enumerated()), id: \.offset) { _, item in
                            Text(verbatim: "\(item.filename): \(item.error)")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(Darkroom.tertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }
            .padding(10)
        }
        .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusCard).fill(Darkroom.card))
    }

    // MARK: Sortable Per-FOV Table Section

    private func fovTableSection(
        result: BatchQCResult,
        orderedConditions: [String]
    ) -> some View {
        let chIdx = safeChannelIndex
        let chKey = activeChannelKey
        let activeStd = activeDarkroomStdPath
        let displayLabels = BatchQCEngine.disambiguatedDisplayLabels(for: result.records, relativeTo: result.folderURL)
        let recordByKey = Dictionary(
            result.records.map { ($0.uniqueKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let selectedRec = selectedFOVKey.flatMap { recordByKey[$0] }
        let targetEditRec: BatchFOVRecord? = {
            if let key = conditionEditKey, let r = recordByKey[key] {
                return r
            }
            return selectedRec
        }()
        let targetReplicateRec: BatchFOVRecord? = {
            if let key = replicateEditKey, let r = recordByKey[key] {
                return r
            }
            return selectedRec
        }()
        let existingReplicates = allFolderReplicates
        let replicateMenuChoices: [String] = {
            var merged = existingReplicates
            for preset in ["Rep1", "Rep2", "Rep3", "Exp1", "Exp2", "Exp3"] where !merged.contains(preset) {
                merged.append(preset)
            }
            return merged
        }()

        let columns: [ScientificTableColumn] = [
            ScientificTableColumn(id: "fov", title: "FOV", width: .flexible(min: 144, ideal: 200), alignment: .leading),
            ScientificTableColumn(id: "condition", title: "Condition", width: .fixed(106), alignment: .leading),
            ScientificTableColumn(id: "replicate", title: "Replicate", width: .fixed(92), alignment: .leading),
            ScientificTableColumn(id: "mean", title: "Mean", width: .fixed(72), alignment: .trailing),
            ScientificTableColumn(id: "bgSub", title: "BG-Sub", width: .fixed(72), alignment: .trailing),
            ScientificTableColumn(id: "median", title: "Median", width: .fixed(72), alignment: .trailing),
            ScientificTableColumn(id: "p99", title: "P99", width: .fixed(72), alignment: .trailing),
            ScientificTableColumn(id: "snr", title: "SNR", width: .fixed(58), alignment: .trailing),
            ScientificTableColumn(id: "focus", title: "Focus", width: .fixed(76), alignment: .trailing),
            ScientificTableColumn(id: "sat", title: "Sat %", width: .fixed(60), alignment: .trailing),
            ScientificTableColumn(id: "qc", title: "QC Status", width: .fixed(90), alignment: .center),
        ]

        let rows: [ScientificTableRow] = result.records.map { rec in
            let ch = matchingChannel(in: rec, canonicalKey: chKey, fallbackIndex: chIdx)
            let condColor = ConditionAccentPalette.color(forCondition: rec.condition, in: orderedConditions)
            let isOpenNow = rec.uniqueKey == activeStd
            let fovDisplayLabel = displayLabels[rec.uniqueKey] ?? rec.filename
            let satVal = ch?.saturatedPercent ?? rec.maxSaturatedPercent
            let satColor: Color? = satVal > 0.5 ? WorkbenchPalette.red : (satVal > 0.1 ? Darkroom.amber : nil)
            let qcBadgeColor: Color = {
                switch rec.qualityFlag {
                case "OK": return WorkbenchPalette.emerald
                case "Saturated": return WorkbenchPalette.red
                default: return Darkroom.amber
                }
            }()
            let qcRank: Double = {
                switch rec.qualityFlag {
                case "Saturated": return 3
                case "Low Focus": return 2
                case "Low SNR": return 1
                default: return 0
                }
            }()

            var cells: [String: ScientificCellContent] = [
                "fov": ScientificCellContent(
                    fovDisplayLabel,
                    dotColor: isOpenNow ? WorkbenchPalette.emerald : nil,
                    textColor: isOpenNow ? Color.white.opacity(0.98) : Darkroom.text,
                    isBold: isOpenNow,
                    sortText: fovDisplayLabel,
                    help: isOpenNow ? "Currently open in Darkroom (\(fovDisplayLabel))" : "Double-click to open \(fovDisplayLabel) in Darkroom"
                ),
                "condition": ScientificCellContent(
                    rec.condition,
                    dotColor: condColor,
                    textColor: Darkroom.text,
                    sortText: rec.condition
                ),
                "replicate": ScientificCellContent(
                    rec.replicate ?? "—",
                    textColor: rec.replicate != nil ? Darkroom.text : Darkroom.tertiary,
                    isMonospaced: rec.replicate != nil,
                    sortText: rec.replicate ?? "",
                    help: rec.replicate.map { "Biological replicate: \($0)" } ?? "No biological replicate assigned (click Set Replicate…)"
                ),
                "qc": ScientificCellContent(
                    "",
                    badge: ScientificCellBadge(rec.qualityFlag, color: qcBadgeColor),
                    sortNumber: qcRank,
                    sortText: rec.qualityFlag
                ),
            ]

            if let ch {
                cells["mean"] = ScientificCellContent(BatchPlotFormatter.compact(ch.mean), isMonospaced: true, sortNumber: ch.mean)
                cells["bgSub"] = ScientificCellContent(BatchPlotFormatter.compact(ch.correctedMean), isMonospaced: true, sortNumber: ch.correctedMean)
                cells["median"] = ScientificCellContent(BatchPlotFormatter.compact(ch.median), isMonospaced: true, sortNumber: ch.median)
                cells["p99"] = ScientificCellContent(BatchPlotFormatter.compact(ch.p99), isMonospaced: true, sortNumber: ch.p99)
                cells["snr"] = ScientificCellContent(String(format: "%.1f", ch.estimatedSNR), isMonospaced: true, sortNumber: ch.estimatedSNR)
                cells["focus"] = ScientificCellContent(BatchPlotFormatter.compact(ch.focusSharpness), isMonospaced: true, sortNumber: ch.focusSharpness)
                cells["sat"] = ScientificCellContent(String(format: "%.2f%%", ch.saturatedPercent), textColor: satColor, isMonospaced: true, sortNumber: ch.saturatedPercent)
            } else {
                cells["mean"] = .dash
                cells["bgSub"] = .dash
                cells["median"] = .dash
                cells["p99"] = .dash
                cells["snr"] = .dash
                cells["focus"] = .dash
                cells["sat"] = ScientificCellContent(String(format: "%.2f%%", rec.maxSaturatedPercent), textColor: satColor, isMonospaced: true, sortNumber: rec.maxSaturatedPercent)
            }

            return ScientificTableRow(
                id: rec.uniqueKey,
                cells: cells,
                isFlagged: rec.qualityFlag != "OK"
            )
        }

        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                let tableCountTitle = needsRescanForWidenedScope
                    ? "Per-FOV QC Table (\(result.records.count) of \(scopedURLs.count) — \(scannedScope.rawValue) scan)"
                    : "Per-FOV QC Table (\(result.records.count))"
                Text(verbatim: tableCountTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Darkroom.text)

                Text("Double-click row to open in Darkroom")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Darkroom.tertiary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if let rec = selectedRec {
                    Button {
                        openFOVInDarkroom(url: rec.url)
                    } label: {
                        Label("Open FOV", systemImage: "arrow.up.forward.square")
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true))
                    .fixedSize()
                }

                Button {
                    if let rec = selectedRec ?? result.records.first {
                        selectedFOVKey = rec.uniqueKey
                        replicateEditKey = rec.uniqueKey
                        replicateDraft = rec.replicate ?? ""
                        showReplicatePopover = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 10))
                        if let rec = selectedRec {
                            Text(verbatim: "Replicate: \(rec.replicate ?? "None")")
                                .lineLimit(1)
                        } else {
                            Text("Set Replicate…")
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showReplicatePopover))
                .fixedSize()
                .disabled(result.records.isEmpty)
                .help(selectedRec.map { "Assign biological replicate (e.g. Rep1, Exp1, Well A01) for \(displayLabels[$0.uniqueKey] ?? $0.filename)" } ?? "Select a row to assign its biological replicate")
                .popover(isPresented: $showReplicatePopover, arrowEdge: .top) {
                    if let editRec = targetReplicateRec {
                        replicateEditPopover(
                            record: editRec,
                            displayName: displayLabels[editRec.uniqueKey] ?? editRec.filename,
                            existingReplicates: existingReplicates
                        )
                    }
                }

                Button {
                    if let rec = selectedRec ?? result.records.first {
                        selectedFOVKey = rec.uniqueKey
                        conditionEditKey = rec.uniqueKey
                        conditionDraft = rec.condition
                        showConditionPopover = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        if let rec = selectedRec {
                            Circle()
                                .fill(ConditionAccentPalette.color(forCondition: rec.condition, in: orderedConditions))
                                .frame(width: 6, height: 6)
                            Text(verbatim: "Condition: \(rec.condition)")
                                .lineLimit(1)
                        } else {
                            Image(systemName: "tag")
                                .font(.system(size: 10))
                            Text("Set Condition…")
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, active: showConditionPopover))
                .fixedSize()
                .disabled(result.records.isEmpty)
                .help(selectedRec.map { "Reassign condition for \(displayLabels[$0.uniqueKey] ?? $0.filename) (saved to folder triage)" } ?? "Select a row to reassign its condition")
                .popover(isPresented: $showConditionPopover, arrowEdge: .top) {
                    if let editRec = targetEditRec {
                        conditionEditPopover(
                            record: editRec,
                            displayName: displayLabels[editRec.uniqueKey] ?? editRec.filename,
                            orderedConditions: orderedConditions
                        )
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Darkroom.sidebar.opacity(0.60))

            Divider().overlay(Darkroom.hairline)

            ScientificDataTable(
                columns: columns,
                rows: rows,
                sortSpec: $tableSortSpec,
                selectedRowID: selectedFOVKey,
                onSelectRow: { row in
                    selectedFOVKey = row.id
                },
                onDoubleClickRow: { row in
                    if let rec = recordByKey[row.id] {
                        openFOVInDarkroom(url: rec.url)
                    }
                },
                emptyTitle: "No FOV measurements",
                emptySubtitle: "Click Scan Folder above to measure every FOV in the selected scope."
            ) { row in
                if let rec = recordByKey[row.id] {
                    Button("Open in Darkroom") {
                        openFOVInDarkroom(url: rec.url)
                    }
                    Button("Compare 2-Up with Current") {
                        model.openFolderTwoUpCompare(partnerURL: rec.url, lockContrast: true)
                        model.bringMainWindowToFront()
                    }
                    .disabled(model.bundle == nil || rec.uniqueKey == activeStd)
                    Divider()
                    Button("Set Condition…") {
                        selectedFOVKey = rec.uniqueKey
                        conditionEditKey = rec.uniqueKey
                        conditionDraft = rec.condition
                        showConditionPopover = true
                    }
                    Menu("Assign Condition") {
                        ForEach(orderedConditions, id: \.self) { cond in
                            Button(cond) {
                                reassignCondition(cond, for: rec.url)
                            }
                        }
                        if !orderedConditions.isEmpty {
                            Divider()
                        }
                        Button("Reset to Auto-Inferred") {
                            reassignCondition(nil, for: rec.url)
                        }
                    }
                    Button("Set Replicate…") {
                        selectedFOVKey = rec.uniqueKey
                        replicateEditKey = rec.uniqueKey
                        replicateDraft = rec.replicate ?? ""
                        showReplicatePopover = true
                    }
                    Menu("Assign Replicate") {
                        ForEach(replicateMenuChoices, id: \.self) { rep in
                            Button(rep) {
                                reassignReplicate(rep, for: rec.url)
                            }
                        }
                        Divider()
                        Button("Reset to Auto-Inferred") {
                            reassignReplicate(nil, for: rec.url)
                        }
                    }
                    Divider()
                    Button("Pick FOV") {
                        updateBatchTriageEntry(for: rec.url) { $0.flag = .picked }
                    }
                    Button("Reject FOV") {
                        updateBatchTriageEntry(for: rec.url) { $0.flag = .rejected }
                    }
                    Button("Unflag FOV") {
                        updateBatchTriageEntry(for: rec.url) { $0.flag = .none }
                    }
                    Divider()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([rec.url])
                    }
                }
            }
        }
    }

    private func conditionEditPopover(
        record: BatchFOVRecord,
        displayName: String,
        orderedConditions: [String]
    ) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: "Condition for \(displayName)")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 6) {
                TextField("Condition name…", text: $conditionDraft)
                    .darkroomField(height: 26)
                    .font(.system(size: 12))
                    .foregroundStyle(Darkroom.text)
                    .focused($isConditionDraftFocused)
                    .onSubmit {
                        let trimmed = conditionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            reassignCondition(trimmed, for: record.url)
                            isConditionDraftFocused = false
                            showConditionPopover = false
                        }
                    }
                    .onExitCommand {
                        isConditionDraftFocused = false
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        showConditionPopover = false
                    }
                Button("Apply") {
                    let trimmed = conditionDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        reassignCondition(trimmed, for: record.url)
                        isConditionDraftFocused = false
                        showConditionPopover = false
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(conditionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !orderedConditions.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Existing conditions")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)
                    ForEach(orderedConditions, id: \.self) { cond in
                        let accent = ConditionAccentPalette.color(forCondition: cond, in: orderedConditions)
                        Button {
                            reassignCondition(cond, for: record.url)
                            isConditionDraftFocused = false
                            showConditionPopover = false
                        } label: {
                            HStack(spacing: 7) {
                                Circle()
                                    .fill(accent)
                                    .frame(width: 6.5, height: 6.5)
                                Text(verbatim: cond)
                                    .font(.system(size: 11.5, weight: cond == record.condition ? .semibold : .regular))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if cond == record.condition {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(cond == record.condition ? 0.09 : 0.04)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider().overlay(Darkroom.hairline)

            HStack {
                Button("Reset to Auto") {
                    reassignCondition(nil, for: record.url)
                    isConditionDraftFocused = false
                    showConditionPopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                Spacer()
                Button("Cancel") {
                    isConditionDraftFocused = false
                    showConditionPopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            }
        }
        .padding(12)
        .frame(width: 268)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
        .onExitCommand {
            isConditionDraftFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            showConditionPopover = false
        }
    }

    private func replicateEditPopover(
        record: BatchFOVRecord,
        displayName: String,
        existingReplicates: [String]
    ) -> some View {
        let quickTags: [String] = {
            var tags = existingReplicates
            for preset in ["Rep1", "Rep2", "Rep3", "Exp1"] where !tags.contains(preset) {
                tags.append(preset)
            }
            return tags
        }()

        return VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: "Replicate for \(displayName)")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Darkroom.text)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 6) {
                TextField("e.g. Rep1, Exp1, Well A01…", text: $replicateDraft)
                    .darkroomField(height: 26)
                    .font(.system(size: 12))
                    .foregroundStyle(Darkroom.text)
                    .focused($isReplicateDraftFocused)
                    .onSubmit {
                        let trimmed = replicateDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            reassignReplicate(trimmed, for: record.url)
                            isReplicateDraftFocused = false
                            showReplicatePopover = false
                        }
                    }
                    .onExitCommand {
                        isReplicateDraftFocused = false
                        NSApp.keyWindow?.makeFirstResponder(nil)
                        showReplicatePopover = false
                    }
                Button("Apply") {
                    let trimmed = replicateDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        reassignReplicate(trimmed, for: record.url)
                        isReplicateDraftFocused = false
                        showReplicatePopover = false
                    }
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                .fixedSize()
                .disabled(replicateDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !quickTags.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Quick replicate labels")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Darkroom.tertiary)
                    ForEach(quickTags.prefix(8), id: \.self) { rep in
                        let isCurrent = (rep == record.replicate)
                        Button {
                            reassignReplicate(rep, for: record.url)
                            isReplicateDraftFocused = false
                            showReplicatePopover = false
                        } label: {
                            HStack(spacing: 7) {
                                Text(verbatim: rep)
                                    .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(Darkroom.text)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if isCurrent {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(WorkbenchPalette.emerald)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(isCurrent ? 0.09 : 0.04)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider().overlay(Darkroom.hairline)

            HStack {
                Button("Reset to Auto") {
                    reassignReplicate(nil, for: record.url)
                    isReplicateDraftFocused = false
                    showReplicatePopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
                Spacer()
                Button("Cancel") {
                    isReplicateDraftFocused = false
                    showReplicatePopover = false
                }
                .buttonStyle(DarkroomButtonStyle(compact: true, ghost: true))
            }
        }
        .padding(12)
        .frame(width: 268)
        .background(Darkroom.card)
        .preferredColorScheme(.dark)
        .onExitCommand {
            isReplicateDraftFocused = false
            NSApp.keyWindow?.makeFirstResponder(nil)
            showReplicatePopover = false
        }
    }

    // MARK: Actions

    private func initializeSmartScopeIfNeeded() {
        guard !userSelectedScope else { return }
        let counts = triageCounts
        if counts.picked > 0 {
            scope = .picked
        } else if counts.rejected > 0 {
            scope = .nonRejected
        } else {
            scope = .all
        }
    }

    private func startScan() {
        let urls = scopedURLs
        let scanScope = scope
        guard !urls.isEmpty, let folderURL = activeFolderURL else { return }

        cancelScan()
        let relay = scanRelay
        relay.activeToken &+= 1
        let myToken = relay.activeToken
        isScanning = true
        relay.completed = 0
        relay.total = urls.count
        relay.currentFilename = urls.first?.lastPathComponent ?? ""

        var conditionsByPath: [String: String] = [:]
        var replicatesByPath: [String: String] = [:]
        for url in urls {
            let entry = model.folderTriageManifest.entry(for: url, relativeTo: folderURL)
            let stdPath = FolderTriageStore.standardizedPath(for: url)
            let explicit = entry.condition?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let explicit, !explicit.isEmpty {
                conditionsByPath[stdPath] = explicit
            }
            let explicitRep = entry.replicate?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let explicitRep, !explicitRep.isEmpty {
                replicatesByPath[stdPath] = explicitRep
            }
        }
        let frozenConditionsByPath = conditionsByPath
        let frozenReplicatesByPath = replicatesByPath

        scanTask = Task {
            let result = await BatchQCEngine.scan(
                urls: urls,
                folderURL: folderURL,
                conditionsByPath: frozenConditionsByPath,
                replicatesByPath: frozenReplicatesByPath,
                maxConcurrency: 4
            ) { completed, total, filename in
                Task { @MainActor in
                    guard relay.activeToken == myToken else { return }
                    relay.completed = completed
                    relay.total = total
                    relay.currentFilename = filename
                }
            }
            guard !Task.isCancelled else { return }
            guard relay.activeToken == myToken else { return }
            isScanning = false
            scanResult = result
            scannedScope = scanScope
            if !userSelectedStatUnit {
                statUnit = BatchQCEngine.hasSufficientBiologicalReplicates(in: result.records)
                    ? .biologicalReplicate
                    : .fov
            }
            if selectedChannelIndex >= max(1, result.channelLabels.count) {
                selectedChannelIndex = 0
            }
            if let first = result.records.first, selectedFOVKey == nil {
                selectedFOVKey = first.uniqueKey
            }
            syncBatchQCQualityWarnings(for: liveResult ?? result)
            model.flashStatus("Batch QC scanned \(result.records.count) FOV\(result.records.count == 1 ? "" : "s")")
        }
    }

    private func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        scanRelay.activeToken &+= 1
        isScanning = false
    }

    private func openFOVInDarkroom(url: URL) {
        let std = url.standardizedFileURL.resolvingSymlinksInPath().path
        if let idx = model.folderTIFFs.firstIndex(where: {
            $0.standardizedFileURL.resolvingSymlinksInPath().path == std
        }) {
            model.openFolderImage(at: idx)
            model.bringMainWindowToFront()
        } else {
            let appModel = model
            model.confirmDiscardUnsavedWorkIfNeeded {
                appModel.open(urls: [url], isFolderStep: true)
                appModel.bringMainWindowToFront()
            }
        }
    }

    private func updateBatchTriageEntry(for url: URL, _ mutate: (inout FOVTriageEntry) -> Void) {
        let rootFolder = activeFolderURL
        let entryKey = FolderTriageStore.entryKey(for: url, relativeTo: rootFolder)
        let isDuplicateName = duplicateFilenameSet.contains(url.lastPathComponent)

        // Single-folder, non-colliding direct child: delegate to AppModel's canonical save queue.
        if !isDuplicateName && entryKey == url.lastPathComponent {
            model.updateTriageEntry(for: url, mutate)
            return
        }

        // Duplicate filename or subfolder/multi-folder queue: key uniquely by standardized/relative path
        // so triage flags and condition assignments never collide across files sharing a filename.
        var entry = model.folderTriageManifest.entry(for: url, relativeTo: rootFolder)
        mutate(&entry)
        let stdPath = FolderTriageStore.standardizedPath(for: url)
        let memKey = isDuplicateName ? stdPath : entryKey
        let entryIsEmpty = entry.isEmpty

        if entryIsEmpty {
            model.folderTriageManifest.entries.removeValue(forKey: memKey)
            if entryKey != memKey && entryKey != url.lastPathComponent {
                model.folderTriageManifest.entries.removeValue(forKey: entryKey)
            }
            if let rootFolder,
               FolderTriageStore.relativePath(for: url, relativeTo: rootFolder) == url.lastPathComponent {
                model.folderTriageManifest.entries.removeValue(forKey: url.lastPathComponent)
            }
        } else {
            model.folderTriageManifest.entries[memKey] = entry
        }

        let isMultiFolderQueue = (model.customBrowseURLs?.isEmpty == false)
        let targetFolder: URL
        let diskKey: String
        if !isMultiFolderQueue,
           let rootFolder,
           let rel = FolderTriageStore.relativePath(for: url, relativeTo: rootFolder) {
            targetFolder = rootFolder
            diskKey = rel
        } else {
            targetFolder = url.deletingLastPathComponent()
            diskKey = url.lastPathComponent
        }

        let frozenEntry = entry
        let prevSave = batchTriageSaveTask
        batchTriageSaveTask = Task {
            _ = await prevSave?.value
            let saveError: String? = await Task.detached(priority: .utility) {
                do {
                    var disk = FolderTriageStore.load(forFolder: targetFolder)
                    if entryIsEmpty {
                        disk.entries.removeValue(forKey: diskKey)
                    } else {
                        disk.entries[diskKey] = frozenEntry
                    }
                    try FolderTriageStore.save(disk.pruningEmptyEntries(), forFolder: targetFolder)
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            if let saveError {
                model.flashStatus("Could not save triage metadata: \(saveError)")
            }
        }
    }

    /// Computes live unassigned-FOV count and well-only replicate independence warning matching
    /// `BatchQCEngine.summarizeByCondition` / `wellLevelIndependenceWarning` replicate hierarchy rules.
    private static func computeReplicateQualityMetrics(
        for records: [BatchFOVRecord]
    ) -> (unassignedCount: Int, wellOnlyWarning: Bool) {
        guard !records.isEmpty else { return (0, false) }

        var unassigned = 0
        var repsByCondition: [String: Set<String>] = [:]
        for rec in records {
            let condKey = rec.condition.trimmingCharacters(in: .whitespacesAndNewlines)
            let cond = condKey.isEmpty ? "Default" : condKey
            let trimmedRep = rec.replicate?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let rep = trimmedRep, !rep.isEmpty {
                repsByCondition[cond, default: []].insert(rep)
            } else {
                unassigned += 1
            }
        }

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

        func usesAmbiguousWellReplicates(_ labels: Set<String>) -> Bool {
            guard labels.count >= 2 else { return false }
            var sawWellLabel = false
            var parentBuckets = Set<String>()
            for label in labels {
                let parts = label.components(separatedBy: "·")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                if parts.count == 1, isWellCodeToken(parts[0]) {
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
            return sawWellLabel && parentBuckets.count < labels.count
        }

        let wellWarning = repsByCondition.values.contains(where: usesAmbiguousWellReplicates)
        return (unassigned, wellWarning)
    }

    private func syncBatchQCQualityWarnings(for result: BatchQCResult?) {
        let metrics = Self.computeReplicateQualityMetrics(for: result?.records ?? [])
        if model.lastBatchQCUnassignedFOVCount != metrics.unassignedCount {
            model.lastBatchQCUnassignedFOVCount = metrics.unassignedCount
        }
        if model.lastBatchQCWellOnlyWarning != metrics.wellOnlyWarning {
            model.lastBatchQCWellOnlyWarning = metrics.wellOnlyWarning
        }
    }

    private func reassignCondition(_ newCondition: String?, for url: URL) {
        let cleaned = newCondition?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = (cleaned?.isEmpty == false) ? cleaned : nil
        let label = displayLabel(for: url, in: scanResult?.records)
        updateBatchTriageEntry(for: url) { entry in
            entry.condition = stored
        }
        if scanResult != nil {
            syncBatchQCQualityWarnings(for: liveResult)
        }
        if let stored {
            model.flashStatus("\(label) → “\(stored)”")
        } else {
            model.flashStatus("\(label) → auto-inferred condition")
        }
    }

    private func reassignReplicate(_ newReplicate: String?, for url: URL) {
        let cleaned = newReplicate?.trimmingCharacters(in: .whitespacesAndNewlines)
        let stored = (cleaned?.isEmpty == false) ? cleaned : nil
        let label = displayLabel(for: url, in: scanResult?.records)
        updateBatchTriageEntry(for: url) { entry in
            entry.replicate = stored
        }
        if scanResult != nil {
            syncBatchQCQualityWarnings(for: liveResult)
        }
        if let stored {
            model.flashStatus("\(label) → replicate “\(stored)”")
        } else {
            model.flashStatus("\(label) → auto-inferred replicate")
        }
    }

    private func renderPlotPNGData(
        result: BatchQCResult,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        activeStatUnit: BatchStatUnit,
        printTheme: Bool
    ) -> Data? {
        let chIdx = safeChannelIndex
        let chKey = activeChannelKey
        let orderedConds = groups.map(\.condition)
        let displayLabels = BatchQCEngine.disambiguatedDisplayLabels(for: result.records, relativeTo: result.folderURL)
        let points: [BatchPlotFOVPoint] = result.records.compactMap { rec in
            guard let ch = matchingChannel(in: rec, canonicalKey: chKey, fallbackIndex: chIdx) else { return nil }
            let val = BatchQCEngine.metricValue(for: ch, metric: selectedMetric)
            guard val.isFinite else { return nil }
            return BatchPlotFOVPoint(
                id: rec.uniqueKey,
                filename: rec.filename,
                displayName: displayLabels[rec.uniqueKey] ?? rec.filename,
                condition: rec.condition,
                replicate: rec.replicate,
                value: val,
                qualityFlag: rec.qualityFlag
            )
        }
        let effectiveScopeLabel: String = needsRescanForWidenedScope
            ? "\(scannedScope.rawValue) subset (\(points.count)/\(scopedURLs.count) in \(scope.rawValue))"
            : scope.rawValue
        let statSuffix = tests.isEmpty ? statMethod.rawValue : "\(statMethod.rawValue) (Holm-adj p)"
        let unitDescriptor: String = activeStatUnit == .biologicalReplicate
            ? "N = biological replicates (SuperPlot, \(points.count) FOV\(points.count == 1 ? "" : "s"))"
            : "FOV-level exploratory (n = \(points.count) FOV\(points.count == 1 ? "" : "s"))"
        let exportView = BatchPlotExportCard(
            title: "\(activeChannelLabel) — \(selectedMetric.rawValue)",
            subtitle: "\(folderDisplayName) · \(effectiveScopeLabel) · \(unitDescriptor) · \(statSuffix)",
            groups: groups,
            tests: tests,
            points: points,
            orderedConditions: orderedConds,
            metric: selectedMetric,
            statMethod: statMethod,
            printTheme: printTheme
        )
        let renderer = ImageRenderer(content: exportView)
        renderer.scale = 2.0
        guard let cgImage = renderer.cgImage else { return nil }
        return HeadlessExporter.encodePNGData(cgImage, dpi: 300.0)
    }

    private func exportPlotPNG(
        result: BatchQCResult,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        activeStatUnit: BatchStatUnit,
        printTheme: Bool
    ) {
        guard let pngData = renderPlotPNGData(
            result: result,
            groups: groups,
            tests: tests,
            activeStatUnit: activeStatUnit,
            printTheme: printTheme
        ) else {
            model.flashStatus("Could not render plot PNG")
            return
        }
        let themeSuffix = printTheme ? "print" : "dark"
        let metricSlug = selectedMetric.rawValue
            .lowercased()
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "%", with: "pct")
        let panel = NSSavePanel()
        panel.title = "Export Batch Condition Plot PNG"
        panel.nameFieldStringValue = "\(folderDisplayName)_\(metricSlug)_\(themeSuffix).png"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.directoryURL = activeFolderURL
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try pngData.write(to: url, options: .atomic)
            model.flashStatus("Exported plot PNG to \(url.lastPathComponent)")
        } catch {
            model.flashStatus("Export failed: \(error.localizedDescription)")
        }
    }

    private func copyPlotPNG(
        result: BatchQCResult,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        activeStatUnit: BatchStatUnit,
        printTheme: Bool
    ) {
        guard let pngData = renderPlotPNGData(
            result: result,
            groups: groups,
            tests: tests,
            activeStatUnit: activeStatUnit,
            printTheme: printTheme
        ) else {
            model.flashStatus("Could not render plot PNG")
            return
        }
        ClipboardAndSaveHelper.copyData(
            pngData,
            type: .png,
            status: "Copied 2× Retina Condition Plot PNG",
            model: model
        )
    }
}

// MARK: - Formatting & Deterministic Beeswarm Geometry Engine

private enum BatchPlotFormatter {
    static func compact(_ v: Double) -> String {
        guard v.isFinite else { return "—" }
        let a = abs(v)
        if a == 0 { return "0" }
        if a >= 100_000 || a < 0.01 { return String(format: "%.2e", v) }
        if a >= 1000 { return String(format: "%.0f", v) }
        if a >= 100 { return String(format: "%.1f", v) }
        return String(format: "%.2f", v)
    }

    static func metricValue(_ v: Double, metric: BatchQCMetricKind) -> String {
        switch metric {
        case .saturatedPct:
            return String(format: "%.2f%%", v)
        case .snr:
            return String(format: "%.2f", v)
        default:
            return compact(v)
        }
    }

    static func pValueLabel(_ p: Double?, adjusted: Bool = false) -> String {
        let prefix = adjusted ? "p_adj" : "p"
        guard let p, p.isFinite else { return "\(prefix) = —" }
        if p < 0.0001 { return "\(prefix) < 0.0001" }
        if p < 0.01 { return String(format: "%@ = %.4f", prefix, p) }
        return String(format: "%@ = %.3f", prefix, p)
    }

    static func pValueShort(_ p: Double?) -> String {
        guard let p, p.isFinite else { return "—" }
        if p < 0.0001 { return "<1e-4" }
        if p < 0.01 { return String(format: "%.4f", p) }
        return String(format: "%.3f", p)
    }

    static func niceTicks(minVal: Double, maxVal: Double, targetCount: Int = 5) -> [Double] {
        guard minVal.isFinite, maxVal.isFinite else { return [0, 1] }
        let span = maxVal - minVal
        guard span > 1e-12 else {
            let base = minVal
            return [base - 1, base, base + 1]
        }
        let rawStep = span / Double(max(2, targetCount - 1))
        let mag = pow(10.0, floor(log10(rawStep)))
        let norm = rawStep / mag
        let niceNorm: Double
        if norm <= 1.2 { niceNorm = 1.0 }
        else if norm <= 2.2 { niceNorm = 2.0 }
        else if norm <= 3.0 { niceNorm = 2.5 }
        else if norm <= 6.0 { niceNorm = 5.0 }
        else { niceNorm = 10.0 }
        let step = niceNorm * mag
        let start = floor(minVal / step) * step
        var ticks: [Double] = []
        var cur = start
        var safety = 0
        while cur <= maxVal + step * 0.5 && safety < 24 {
            if cur >= minVal - step * 0.001 && cur <= maxVal + step * 0.001 {
                ticks.append(abs(cur) < step * 1e-9 ? 0.0 : cur)
            }
            cur += step
            safety += 1
        }
        return ticks.isEmpty ? [minVal, maxVal] : ticks
    }
}

private struct PlacedBeeswarmDot: Identifiable {
    let id: String
    let point: BatchPlotFOVPoint
    let center: CGPoint
    let accent: Color
}

private struct PlacedReplicateMarker: Identifiable {
    let id: String
    let condition: String
    let replicate: String
    let fovCount: Int
    let mean: Double
    let center: CGPoint
    let accent: Color
}

private struct PlacedSignificanceBracket {
    let xA: CGFloat
    let xB: CGFloat
    let y: CGFloat
    let stars: String
    let pText: String
    let isSignificant: Bool
}

private struct BatchPlotGeometry {
    let plotRect: CGRect
    let dataMin: Double
    let dataMax: Double
    let yAxisMax: Double
    let ticks: [Double]
    let groupCentersX: [CGFloat]
    let boxWidth: CGFloat
    let dots: [PlacedBeeswarmDot]
    let replicateMarkers: [PlacedReplicateMarker]
    let brackets: [PlacedSignificanceBracket]

    func yPosition(for value: Double) -> CGFloat {
        let span = max(1e-9, yAxisMax - dataMin)
        let frac = min(1.0, max(0.0, (value - dataMin) / span))
        return plotRect.maxY - CGFloat(frac) * plotRect.height
    }
}

private enum BatchBeeswarmLayout {
    static func compute(
        size: CGSize,
        groups: [ConditionGroupSummary],
        tests: [PairwiseConditionStatTest],
        points: [BatchPlotFOVPoint],
        orderedConditions: [String],
        statMethod: BatchQCStatMethod
    ) -> BatchPlotGeometry {
        let leftPad: CGFloat = 58
        let rightPad: CGFloat = 18
        let topPad: CGFloat = 16
        let bottomPad: CGFloat = 34
        let plotW = max(40, size.width - leftPad - rightPad)
        let plotH = max(40, size.height - topPad - bottomPad)
        let plotRect = CGRect(x: leftPad, y: topPad, width: plotW, height: plotH)

        var values = points.map(\.value).filter(\.isFinite)
        for group in groups {
            for rm in group.replicateMeans where rm.mean.isFinite {
                values.append(rm.mean)
            }
        }
        let rawMin = values.min() ?? 0.0
        let rawMax = values.max() ?? 1.0
        let dataMin: Double
        let dataMax: Double
        if values.isEmpty || (rawMax - rawMin) <= 1e-12 {
            if abs(rawMin) <= 1e-12 {
                dataMin = 0.0
                dataMax = 1.0
            } else {
                let pad = max(1.0, abs(rawMin) * 0.1)
                dataMin = rawMin - pad
                dataMax = rawMin + pad
            }
        } else {
            let rawSpan = rawMax - rawMin
            dataMin = rawMin >= 0 ? max(0.0, rawMin - rawSpan * 0.08) : (rawMin - rawSpan * 0.08)
            dataMax = rawMax + rawSpan * 0.10
        }

        // Select cleanly stacked brackets capped to available vertical headroom (preferring significant pairs, then shortest spans first)
        let groupIndexByName = Dictionary(
            groups.enumerated().map { ($0.element.condition, $0.offset) },
            uniquingKeysWith: { first, _ in first }
        )
        struct BracketCandidate {
            let idxA: Int
            let idxB: Int
            let pValue: Double
            let stars: String
            let span: Int
            let isSignificant: Bool
        }
        let candidates: [BracketCandidate] = tests.compactMap { t in
            guard let iA = groupIndexByName[t.groupA], let iB = groupIndexByName[t.groupB] else { return nil }
            let p = (statMethod == .welch) ? t.welchPValue : t.mannWhitneyPValue
            guard let p, p.isFinite else { return nil }
            let lo = min(iA, iB), hi = max(iA, iB)
            return BracketCandidate(
                idxA: lo,
                idxB: hi,
                pValue: p,
                stars: BatchQCEngine.significanceStars(for: p),
                span: hi - lo,
                isSignificant: p < 0.05
            )
        }
        let prioritized = candidates.sorted { lhs, rhs in
            if lhs.isSignificant != rhs.isSignificant { return lhs.isSignificant }
            if lhs.span != rhs.span { return lhs.span < rhs.span }
            return lhs.pValue < rhs.pValue
        }
        let bracketTierPx: CGFloat = 24
        let maxBrackets = min(4, max(1, Int((plotH * 0.45 - 10) / bracketTierPx)))
        let chosen = Array(prioritized.prefix(maxBrackets)).sorted { lhs, rhs in
            if lhs.span != rhs.span { return lhs.span < rhs.span }
            return lhs.idxA < rhs.idxA
        }

        let bracketAreaPx: CGFloat = chosen.isEmpty ? 6 : CGFloat(chosen.count) * bracketTierPx + 10
        let dataBandRatio = max(0.45, Double(max(24, plotH - bracketAreaPx)) / Double(max(1, plotH)))
        let yAxisMax = dataMin + (dataMax - dataMin) / dataBandRatio

        let ticks = BatchPlotFormatter.niceTicks(minVal: dataMin, maxVal: dataMax, targetCount: 5)

        let nGroups = max(1, groups.count)
        let slotW = plotW / CGFloat(nGroups)
        let boxW = min(56, max(20, slotW * 0.42))
        let centersX: [CGFloat] = groups.indices.map { idx in
            plotRect.minX + slotW * (CGFloat(idx) + 0.5)
        }

        func yFor(_ val: Double) -> CGFloat {
            let span = max(1e-9, yAxisMax - dataMin)
            let frac = min(1.0, max(0.0, (val - dataMin) / span))
            return plotRect.maxY - CGFloat(frac) * plotRect.height
        }

        // Deterministic collision-avoiding symmetrical beeswarm placement per condition
        var placedDots: [PlacedBeeswarmDot] = []
        placedDots.reserveCapacity(points.count)
        let dotSpacing: CGFloat = 8.4
        let maxJitter = max(6, boxW * 0.46)

        for (gIdx, group) in groups.enumerated() {
            let cx = centersX[gIdx]
            let accent = ConditionAccentPalette.color(forCondition: group.condition, in: orderedConditions)
            let groupPts = points
                .filter { $0.condition == group.condition }
                .sorted { lhs, rhs in
                    if lhs.value != rhs.value { return lhs.value < rhs.value }
                    return lhs.id < rhs.id
                }
            var occupied: [CGPoint] = []
            occupied.reserveCapacity(groupPts.count)

            for pt in groupPts {
                let py = yFor(pt.value)
                var bestX = cx
                var foundClear = false
                let steps = max(1, Int(ceil(maxJitter / 3.0)))
                for k in 0...steps {
                    let offsets: [CGFloat] = (k == 0) ? [0] : [CGFloat(k) * 3.0, -CGFloat(k) * 3.0]
                    for dx in offsets {
                        if abs(dx) > maxJitter { continue }
                        let candX = cx + dx
                        let collides = occupied.contains { existing in
                            hypot(existing.x - candX, existing.y - py) < dotSpacing
                        }
                        if !collides {
                            bestX = candX
                            foundClear = true
                            break
                        }
                    }
                    if foundClear { break }
                }
                if !foundClear {
                    let hashSign: CGFloat = ((pt.id.hashValue & 1) == 0) ? 1.0 : -1.0
                    let frac = CGFloat(abs(pt.id.hashValue % 100)) / 100.0
                    bestX = cx + hashSign * frac * maxJitter
                }
                let center = CGPoint(x: bestX, y: py)
                occupied.append(center)
                placedDots.append(PlacedBeeswarmDot(id: pt.id, point: pt, center: center, accent: accent))
            }
        }

        // SuperPlot biological replicate mean diamond placement per condition
        var placedReplicates: [PlacedReplicateMarker] = []
        let repSpacing: CGFloat = 11.5
        let repMaxJitter = max(CGFloat(5.0), boxW * 0.34)
        for (gIdx, group) in groups.enumerated() where group.statisticalUnit == .biologicalReplicate && !group.replicateMeans.isEmpty {
            let cx = centersX[gIdx]
            let accent = ConditionAccentPalette.color(forCondition: group.condition, in: orderedConditions)
            let sortedReps = group.replicateMeans.sorted { lhs, rhs in
                if lhs.mean != rhs.mean { return lhs.mean < rhs.mean }
                return lhs.replicate < rhs.replicate
            }
            var occupiedReps: [CGPoint] = []
            occupiedReps.reserveCapacity(sortedReps.count)
            for rm in sortedReps where rm.mean.isFinite {
                let py = yFor(rm.mean)
                var bestX = cx
                var foundClear = false
                let steps = max(1, Int(ceil(repMaxJitter / 4.0)))
                for k in 0...steps {
                    let offsets: [CGFloat] = (k == 0) ? [CGFloat(0.0)] : [CGFloat(k) * 4.0, -CGFloat(k) * 4.0]
                    for dx in offsets {
                        if abs(dx) > repMaxJitter { continue }
                        let candX = cx + dx
                        let collides = occupiedReps.contains { existing in
                            hypot(existing.x - candX, existing.y - py) < repSpacing
                        }
                        if !collides {
                            bestX = candX
                            foundClear = true
                            break
                        }
                    }
                    if foundClear { break }
                }
                let center = CGPoint(x: bestX, y: py)
                occupiedReps.append(center)
                placedReplicates.append(PlacedReplicateMarker(
                    id: "\(group.condition)__\(rm.replicate)",
                    condition: group.condition,
                    replicate: rm.replicate,
                    fovCount: rm.fovCount,
                    mean: rm.mean,
                    center: center,
                    accent: accent
                ))
            }
        }

        // Place significance brackets neatly above the highest data value
        let topDataY = yFor(rawMax)
        let useAdjustedLabel = tests.count > 1
        var placedBrackets: [PlacedSignificanceBracket] = []
        for (tier, cand) in chosen.enumerated() {
            guard centersX.indices.contains(cand.idxA), centersX.indices.contains(cand.idxB) else { continue }
            let y = max(plotRect.minY + 14, topDataY - 12 - CGFloat(tier) * bracketTierPx)
            placedBrackets.append(PlacedSignificanceBracket(
                xA: centersX[cand.idxA],
                xB: centersX[cand.idxB],
                y: y,
                stars: cand.stars,
                pText: BatchPlotFormatter.pValueLabel(cand.pValue, adjusted: useAdjustedLabel),
                isSignificant: cand.isSignificant
            ))
        }

        return BatchPlotGeometry(
            plotRect: plotRect,
            dataMin: dataMin,
            dataMax: dataMax,
            yAxisMax: yAxisMax,
            ticks: ticks,
            groupCentersX: centersX,
            boxWidth: boxW,
            dots: placedDots,
            replicateMarkers: placedReplicates,
            brackets: placedBrackets
        )
    }
}

// MARK: - Interactive Live Box + Beeswarm Canvas Plot

private struct ConditionBoxBeeswarmPlotView: View {
    let groups: [ConditionGroupSummary]
    let tests: [PairwiseConditionStatTest]
    let points: [BatchPlotFOVPoint]
    let orderedConditions: [String]
    let metric: BatchQCMetricKind
    let statMethod: BatchQCStatMethod
    let selectedPointID: String?
    let hoveredPointID: String?
    let printTheme: Bool
    let onHoverFOV: (String?) -> Void
    let onSelectFOV: (String) -> Void
    let onDoubleClickFOV: (String) -> Void

    private func hitTestDot(at location: CGPoint, in size: CGSize) -> PlacedBeeswarmDot? {
        guard size.width > 40, size.height > 40, !groups.isEmpty else { return nil }
        let geom = BatchBeeswarmLayout.compute(
            size: size,
            groups: groups,
            tests: tests,
            points: points,
            orderedConditions: orderedConditions,
            statMethod: statMethod
        )
        var best: PlacedBeeswarmDot?
        var bestDist: CGFloat = 14.0
        for dot in geom.dots {
            let d = hypot(dot.center.x - location.x, dot.center.y - location.y)
            if d < bestDist {
                bestDist = d
                best = dot
            }
        }
        return best
    }

    var body: some View {
        let gridColor = printTheme ? Color.black.opacity(0.08) : Color.white.opacity(0.06)
        let axisColor = printTheme ? Color.black.opacity(0.32) : Color.white.opacity(0.20)
        let labelPrimary = printTheme ? Color.black.opacity(0.88) : Darkroom.text
        let labelSecondary = printTheme ? Color.black.opacity(0.60) : Darkroom.secondary
        let labelMuted = printTheme ? Color.black.opacity(0.45) : Darkroom.tertiary
        let medianColor = printTheme ? Color.black.opacity(0.92) : Color.white.opacity(0.95)
        let dotHalo = printTheme ? Color.white : Darkroom.well

        GeometryReader { geo in
            let size = geo.size
            Canvas { ctx, canvasSize in
                guard canvasSize.width > 60, canvasSize.height > 60 else { return }
                if groups.isEmpty {
                    let msg = ctx.resolve(
                        Text("No numeric data to plot")
                            .font(.system(size: 12))
                            .foregroundStyle(labelMuted)
                    )
                    ctx.draw(msg, at: CGPoint(x: canvasSize.width * 0.5, y: canvasSize.height * 0.5), anchor: .center)
                    return
                }

                let geom = BatchBeeswarmLayout.compute(
                    size: canvasSize,
                    groups: groups,
                    tests: tests,
                    points: points,
                    orderedConditions: orderedConditions,
                    statMethod: statMethod
                )
                let rect = geom.plotRect

                // Horizontal gridlines & Y ticks
                for tick in geom.ticks {
                    let y = geom.yPosition(for: tick)
                    guard y >= rect.minY - 2 && y <= rect.maxY + 2 else { continue }
                    var line = Path()
                    line.move(to: CGPoint(x: rect.minX, y: y))
                    line.addLine(to: CGPoint(x: rect.maxX, y: y))
                    ctx.stroke(line, with: .color(gridColor), lineWidth: 0.75)

                    let tickLabel = ctx.resolve(
                        Text(verbatim: BatchPlotFormatter.compact(tick))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(labelMuted)
                    )
                    ctx.draw(tickLabel, at: CGPoint(x: rect.minX - 7, y: y), anchor: .trailing)
                }

                // L-shaped clean axes
                var axes = Path()
                axes.move(to: CGPoint(x: rect.minX, y: rect.minY))
                axes.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
                axes.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
                ctx.stroke(axes, with: .color(axisColor), lineWidth: 1.0)

                // Subtle Y-axis metric caption at top-left of plot axis
                let yMetricCaption = ctx.resolve(
                    Text(verbatim: metric.rawValue)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(labelMuted)
                )
                ctx.draw(yMetricCaption, at: CGPoint(x: rect.minX + 6, y: rect.minY + 2), anchor: .topLeading)

                if !geom.brackets.isEmpty && tests.count > 1 {
                    let holmCaption = ctx.resolve(
                        Text("Holm-adj p")
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(labelMuted)
                    )
                    ctx.draw(holmCaption, at: CGPoint(x: rect.maxX - 4, y: rect.minY + 2), anchor: .topTrailing)
                }

                // Per-condition box plots (whiskers + IQR box + bold median + X label)
                for (idx, group) in groups.enumerated() {
                    let cx = geom.groupCentersX[idx]
                    let accent = ConditionAccentPalette.color(forCondition: group.condition, in: orderedConditions)
                    let yMin = geom.yPosition(for: group.minVal)
                    let yMax = geom.yPosition(for: group.maxVal)
                    let yQ25 = geom.yPosition(for: group.q25)
                    let yQ75 = geom.yPosition(for: group.q75)
                    let yMed = geom.yPosition(for: group.median)

                    // Whiskers
                    var whisker = Path()
                    whisker.move(to: CGPoint(x: cx, y: yMin))
                    whisker.addLine(to: CGPoint(x: cx, y: yMax))
                    let capHalf = geom.boxWidth * 0.24
                    whisker.move(to: CGPoint(x: cx - capHalf, y: yMin))
                    whisker.addLine(to: CGPoint(x: cx + capHalf, y: yMin))
                    whisker.move(to: CGPoint(x: cx - capHalf, y: yMax))
                    whisker.addLine(to: CGPoint(x: cx + capHalf, y: yMax))
                    ctx.stroke(whisker, with: .color(accent.opacity(printTheme ? 0.78 : 0.65)), lineWidth: 1.2)

                    // IQR box
                    let boxTop = min(yQ25, yQ75)
                    let boxHeight = max(2.0, abs(yQ25 - yQ75))
                    let boxRect = CGRect(x: cx - geom.boxWidth * 0.5, y: boxTop, width: geom.boxWidth, height: boxHeight)
                    let boxPath = Path(roundedRect: boxRect, cornerRadius: 3)
                    ctx.fill(boxPath, with: .color(accent.opacity(printTheme ? 0.16 : 0.18)))
                    ctx.stroke(boxPath, with: .color(accent.opacity(printTheme ? 0.88 : 0.75)), lineWidth: 1.25)

                    // Bold median bar
                    var medPath = Path()
                    medPath.move(to: CGPoint(x: boxRect.minX + 1, y: yMed))
                    medPath.addLine(to: CGPoint(x: boxRect.maxX - 1, y: yMed))
                    ctx.stroke(medPath, with: .color(medianColor), lineWidth: 2.2)

                    // X-axis condition label + (N / n)
                    let condDisplay = group.condition.count > 16 ? String(group.condition.prefix(15)) + "…" : group.condition
                    let countLabel = group.statisticalUnit == .biologicalReplicate
                        ? "\(condDisplay) (N=\(group.n))"
                        : "\(condDisplay) (n=\(group.n))"
                    let xLabel = ctx.resolve(
                        Text(verbatim: countLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(labelSecondary)
                    )
                    ctx.draw(xLabel, at: CGPoint(x: cx, y: rect.maxY + 14), anchor: .center)
                }

                // Beeswarm FOV dots (normal dots first; translucent cloud in SuperPlot mode so replicate diamonds stand out)
                let isSuperPlot = !geom.replicateMarkers.isEmpty
                for dot in geom.dots {
                    let isHighlighted = (dot.point.id == selectedPointID || dot.point.id == hoveredPointID)
                    if isHighlighted { continue }
                    let r: CGFloat = isSuperPlot ? 2.9 : 3.5
                    let oval = CGRect(x: dot.center.x - r, y: dot.center.y - r, width: r * 2, height: r * 2)
                    let p = Path(ellipseIn: oval)
                    let dotOpacity: Double = isSuperPlot ? (printTheme ? 0.45 : 0.52) : 1.0
                    ctx.fill(p, with: .color(dot.accent.opacity(dotOpacity)))
                    ctx.stroke(p, with: .color(dotHalo.opacity(isSuperPlot ? 0.65 : 0.85)), lineWidth: 0.9)
                }

                // SuperPlot biological replicate mean diamonds (Lord et al. JCB 2020)
                for marker in geom.replicateMarkers {
                    let d: CGFloat = 5.6
                    let cx = marker.center.x
                    let cy = marker.center.y
                    var diamond = Path()
                    diamond.move(to: CGPoint(x: cx, y: cy - d))
                    diamond.addLine(to: CGPoint(x: cx + d, y: cy))
                    diamond.addLine(to: CGPoint(x: cx, y: cy + d))
                    diamond.addLine(to: CGPoint(x: cx - d, y: cy))
                    diamond.closeSubpath()
                    ctx.stroke(diamond, with: .color(dotHalo.opacity(0.92)), lineWidth: 2.8)
                    ctx.fill(diamond, with: .color(marker.accent))
                    ctx.stroke(diamond, with: .color(medianColor), lineWidth: 1.45)
                }

                for dot in geom.dots {
                    let isSelected = (dot.point.id == selectedPointID)
                    let isHovered = (dot.point.id == hoveredPointID)
                    guard isSelected || isHovered else { continue }
                    let r: CGFloat = isHovered ? 5.2 : 4.8
                    let oval = CGRect(x: dot.center.x - r, y: dot.center.y - r, width: r * 2, height: r * 2)
                    let p = Path(ellipseIn: oval)
                    ctx.fill(p, with: .color(dot.accent))
                    ctx.stroke(p, with: .color(labelPrimary), lineWidth: 1.8)
                }

                // Publication significance brackets
                for br in geom.brackets {
                    let strokeColor = br.isSignificant ? labelPrimary.opacity(0.82) : labelMuted.opacity(0.70)
                    var bp = Path()
                    bp.move(to: CGPoint(x: br.xA, y: br.y + 4.5))
                    bp.addLine(to: CGPoint(x: br.xA, y: br.y))
                    bp.addLine(to: CGPoint(x: br.xB, y: br.y))
                    bp.addLine(to: CGPoint(x: br.xB, y: br.y + 4.5))
                    ctx.stroke(bp, with: .color(strokeColor), lineWidth: br.isSignificant ? 1.15 : 0.9)

                    let midX = (br.xA + br.xB) * 0.5
                    let textStr = "\(br.stars)  \(br.pText)"
                    let resolved = ctx.resolve(
                        Text(verbatim: textStr)
                            .font(.system(size: 10, weight: br.isSignificant ? .semibold : .regular, design: .monospaced))
                            .foregroundStyle(br.isSignificant ? labelPrimary : labelMuted)
                    )
                    ctx.draw(resolved, at: CGPoint(x: midX, y: br.y - 3), anchor: .bottom)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                guard !printTheme else { return }
                switch phase {
                case .active(let loc):
                    let hit = hitTestDot(at: loc, in: size)
                    if hoveredPointID != hit?.point.id {
                        onHoverFOV(hit?.point.id)
                    }
                case .ended:
                    if hoveredPointID != nil {
                        onHoverFOV(nil)
                    }
                }
            }
            .gesture(
                SpatialTapGesture(count: 2)
                    .onEnded { value in
                        guard !printTheme else { return }
                        if let hit = hitTestDot(at: value.location, in: size) {
                            onSelectFOV(hit.point.id)
                            onDoubleClickFOV(hit.point.id)
                        }
                    }
                    .exclusively(before:
                        SpatialTapGesture(count: 1)
                            .onEnded { value in
                                guard !printTheme else { return }
                                if let hit = hitTestDot(at: value.location, in: size) {
                                    onSelectFOV(hit.point.id)
                                }
                            }
                    )
            )
        }
    }
}

// MARK: - 2× Retina Publication PNG Export View (`ImageRenderer`)

private struct BatchPlotExportCard: View {
    let title: String
    let subtitle: String
    let groups: [ConditionGroupSummary]
    let tests: [PairwiseConditionStatTest]
    let points: [BatchPlotFOVPoint]
    let orderedConditions: [String]
    let metric: BatchQCMetricKind
    let statMethod: BatchQCStatMethod
    let printTheme: Bool

    var body: some View {
        let bg = printTheme ? Color.white : Darkroom.canvas
        let panelBg = printTheme ? Color(white: 0.97) : Darkroom.well
        let titleColor = printTheme ? Color.black.opacity(0.92) : Darkroom.text
        let subColor = printTheme ? Color.black.opacity(0.58) : Darkroom.secondary
        let border = printTheme ? Color.black.opacity(0.10) : Darkroom.hairline

        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(titleColor)
                Text(verbatim: subtitle)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(subColor)
            }

            ConditionBoxBeeswarmPlotView(
                groups: groups,
                tests: tests,
                points: points,
                orderedConditions: orderedConditions,
                metric: metric,
                statMethod: statMethod,
                selectedPointID: nil,
                hoveredPointID: nil,
                printTheme: printTheme,
                onHoverFOV: { _ in },
                onSelectFOV: { _ in },
                onDoubleClickFOV: { _ in }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 8).fill(panelBg))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(border, lineWidth: 1))

            HStack(spacing: 14) {
                ForEach(groups.prefix(6)) { group in
                    let accent = ConditionAccentPalette.color(forCondition: group.condition, in: orderedConditions)
                    let nDescriptor = group.statisticalUnit == .biologicalReplicate
                        ? "N=\(group.n) reps, \(group.fovCount) FOVs"
                        : "n=\(group.n) FOVs"
                    HStack(spacing: 5) {
                        Circle()
                            .fill(accent)
                            .frame(width: 7, height: 7)
                        Text(verbatim: "\(group.condition): \(BatchPlotFormatter.compact(group.mean)) ± \(BatchPlotFormatter.compact(group.sd)) (\(nDescriptor))")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(subColor)
                    }
                }
                Spacer(minLength: 0)
            }
        }
        .padding(22)
        .frame(width: 880, height: 520)
        .background(bg)
    }
}
