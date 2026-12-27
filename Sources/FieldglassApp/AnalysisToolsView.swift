import AppKit
import CoreGraphics
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - Analysis Studio (Threshold & Particles + 2D Colocalization)

enum AnalysisStudioTab: String, CaseIterable, Identifiable {
    case threshold = "Threshold & Particles"
    case colocalization = "2D Colocalization"
    var id: String { rawValue }
}

struct AnalysisToolsView: View {
    let model: AppModel

    // Threshold & Particle controls
    @ViewState private var minParticleAreaPx: Int = 8
    @ViewState private var maxParticleAreaText: String = ""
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
    @ViewState private var rawThresholdStatsCache: (key: String, stats: ChannelStats)? = nil
    @ViewState private var rawStatsTask: Task<Void, Never>? = nil
    @ViewState private var thresholdFullDomain: Bool = false

    // 2D Colocalization controls
    @ViewState private var colocChannelA: Int = 0
    @ViewState private var colocChannelB: Int = 1
    @ViewState private var colocUsePartnerB: Bool = false
    @ViewState private var didInitColocDefaults: Bool = false
    @ViewState private var colocManualThresholds: Bool = false
    @ViewState private var manualThreshAText: String = ""
    @ViewState private var manualThreshBText: String = ""
    @ViewState private var isComputingColoc: Bool = false
    @ViewState private var activeColocRunToken: Int = 0
    @ViewState private var suppressColocChangeTriggers: Bool = false

    // Chrome popovers
    @ViewState private var showROIScopePopover: Bool = false
    @ViewState private var showToolsPopover: Bool = false

    private static let liveCountPixelLimit = 4_500_000

    private var effectiveMaxAreaPx: Int {
        let trimmed = maxParticleAreaText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let parsed = Int(trimmed), parsed > 0 else { return Int.max }
        return max(minParticleAreaPx, parsed)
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

    private var currentParticleInputSignature: String {
        let scopeTag: String = {
            switch model.analysisScope {
            case .fullImage:
                return "full"
            case .quickCrop:
                let r = model.spotROIRect.map { "\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width)),\(Int($0.height))" } ?? "none"
                return "crop:\(r)"
            case .roi(let id):
                return "roi:\(id.uuidString):\(model.roiGeometryRevision)"
            }
        }()
        return "\(model.imagePixelGeneration)|\(model.showRaw ? 1 : 0)|\(model.thresholdChannelIndex)|\(model.thresholdLower)|\(model.thresholdUpper)|\(minParticleAreaPx)|\(effectiveMaxAreaPx)|\(excludeEdgeParticles ? 1 : 0)|\(scopeTag)"
    }

    private var isParticleCountStale: Bool {
        !liveAutoCount
            && !isCountingParticles
            && model.lastParticleSummary != nil
            && !lastCountedParticleSignature.isEmpty
            && lastCountedParticleSignature != currentParticleInputSignature
    }

    private func activeThresholdStats(for activeCh: LoadedChannel?) -> ChannelStats? {
        guard let ch = activeCh else { return nil }
        guard model.showRaw, let rawPlane = ch.rawPlane else { return ch.stats }
        let key = "\(model.imagePixelGeneration):\(ch.index):raw"
        if let cached = rawThresholdStatsCache, cached.key == key {
            return cached.stats
        }
        if rawPlane.pixels.count <= 2_000_000 {
            return HistogramMath.computeStats(pixels: rawPlane.pixels)
        }
        return ch.stats
    }

    private func refreshRawThresholdStatsIfNeeded() {
        rawStatsTask?.cancel()
        rawStatsTask = nil
        guard model.showRaw,
              let b = model.bundle,
              !b.channels.isEmpty else {
            return
        }
        let safeIdx = b.channels.indices.contains(model.thresholdChannelIndex) ? model.thresholdChannelIndex : 0
        let ch = b.channels[safeIdx]
        guard let rawPlane = ch.rawPlane else { return }
        let key = "\(model.imagePixelGeneration):\(ch.index):raw"
        if rawThresholdStatsCache?.key == key { return }
        let pixels = rawPlane.pixels
        rawStatsTask = Task {
            let computed = await Task.detached(priority: .userInitiated) {
                HistogramMath.computeStats(pixels: pixels)
            }.value
            await MainActor.run {
                guard !Task.isCancelled else { return }
                rawThresholdStatsCache = (key: key, stats: computed)
            }
        }
    }

    var body: some View {
        attachSecondaryObservers(attachPrimaryObservers(rootContent))
    }

    private var rootContent: some View {
        VStack(spacing: 0) {
            topTabBar
            Divider().overlay(Darkroom.hairline)
            if model.bundle == nil {
                emptyState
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
            syncThresholdTextFields()
            initializeSmartDefaults()
            refreshRawThresholdStatsIfNeeded()
            if model.lastParticleSummary != nil && lastCountedParticleSignature.isEmpty {
                lastCountedParticleSignature = currentParticleInputSignature
            }
            if model.analysisStudioTab == .colocalization {
                recomputeColocalization()
            } else if liveAutoCount && model.lastParticleSummary == nil && activeScopePixelCount <= Self.liveCountPixelLimit && !model.isDepthColorProjectionActive {
                scheduleLiveParticleCount(immediate: true)
            }
        }
        .onDisappear {
            liveCountTask?.cancel()
            liveCountTask = nil
            rawStatsTask?.cancel()
            rawStatsTask = nil
            isCountingParticles = false
            isComputingColoc = false
        }
    }

    private func attachPrimaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.analysisStudioTab) { _, tab in
                if tab == .colocalization {
                    initializeSmartDefaults()
                    recomputeColocalization()
                } else if liveAutoCount && model.lastParticleSummary == nil && activeScopePixelCount <= Self.liveCountPixelLimit {
                    scheduleLiveParticleCount(immediate: true)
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
            .onChange(of: model.analysisScope) { _, _ in
                refreshAfterDataChange()
            }
            .onChange(of: model.imagePixelGeneration) { _, _ in
                invalidateThresholdCache(clearSummaryWhenManual: true)
                reconcileChannelIndices()
                refreshRawThresholdStatsIfNeeded()
                if activeScopePixelCount > Self.liveCountPixelLimit {
                    liveAutoCount = false
                }
                if model.analysisStudioTab == .colocalization {
                    recomputeColocalization()
                } else {
                    scheduleLiveParticleCount(immediate: true)
                }
            }
    }

    private func attachSecondaryObservers<V: View>(_ content: V) -> some View {
        content
            .onChange(of: model.roiGeometryRevision) { _, _ in
                guard case .roi = model.analysisScope else { return }
                refreshAfterDataChange()
            }
            .onChange(of: model.showRaw) { _, _ in
                refreshRawThresholdStatsIfNeeded()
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
                refreshRawThresholdStatsIfNeeded()
                if model.analysisStudioTab == .threshold {
                    scheduleLiveParticleCount(immediate: true)
                }
            }
            .onChange(of: model.managedROIs.count) { _, _ in
                if case .roi(let id) = model.analysisScope,
                   !model.managedROIs.contains(where: { $0.id == id }) {
                    model.setAnalysisScope(.fullImage)
                }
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

    private func refreshAfterDataChange() {
        invalidateThresholdCache()
        if model.analysisStudioTab == .colocalization {
            recomputeColocalization()
        } else {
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
        let digits = lowerText.filter(\.isNumber)
        if let parsed = Int(digits) {
            let clamped = UInt16(clamping: min(max(0, parsed), 65535))
            model.setManualThreshold(lower: clamped, upper: max(clamped, model.thresholdUpper))
        }
        syncThresholdTextFields()
    }

    private func commitUpperField() {
        let digits = upperText.filter(\.isNumber)
        if let parsed = Int(digits) {
            let clamped = UInt16(clamping: min(max(0, parsed), 65535))
            model.setManualThreshold(lower: min(clamped, model.thresholdLower), upper: clamped)
        }
        syncThresholdTextFields()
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
        guard liveAutoCount, model.bundle != nil, !model.isDepthColorProjectionActive else { return }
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
        guard !model.isDepthColorProjectionActive else { return }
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
        guard !model.isDepthColorProjectionActive else { return }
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
        let digits = raw.filter(\.isNumber)
        guard !digits.isEmpty else {
            return (fallback, "\(fallback)")
        }
        if let parsed = Int(digits) {
            let clamped = UInt16(clamping: min(max(0, parsed), 65535))
            return (clamped, "\(clamped)")
        }
        return (UInt16.max, "\(UInt16.max)")
    }

    private func recomputeColocalization() {
        guard model.analysisStudioTab == .colocalization else { return }
        guard let b = model.bundle, !b.channels.isEmpty else { return }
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
            let parsedA = parseClampedManualThreshold(manualThreshAText, fallback: model.lastColocalization?.thresholdA ?? 0)
            let parsedB = parseClampedManualThreshold(manualThreshBText, fallback: model.lastColocalization?.thresholdB ?? 0)
            if manualThreshAText != parsedA.text { manualThreshAText = parsedA.text }
            if manualThreshBText != parsedB.text { manualThreshBText = parsedB.text }
            manualA = parsedA.value
            manualB = parsedB.value
        } else {
            manualA = nil
            manualB = nil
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

    private var topTabBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Darkroom.secondary)
                Text("Analysis")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
            }

            HStack(spacing: 3) {
                ForEach(AnalysisStudioTab.allCases) { tab in
                    Button(tab.rawValue) { model.analysisStudioTab = tab }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: model.analysisStudioTab == tab))
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.black.opacity(0.28)))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Darkroom.hairline))

            Spacer(minLength: 8)

            Button {
                showToolsPopover.toggle()
            } label: {
                HStack(spacing: 4) {
                    Text("Tools")
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
            }
            .buttonStyle(DarkroomButtonStyle(compact: true, active: showToolsPopover || model.showPixelMatrix))
            .popover(isPresented: $showToolsPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 4) {
                    popoverToolRow(title: "Masks Manager", shortcut: "⇧⌘M", symbol: "circle.hexagongrid", active: model.showMaskManager) {
                        showToolsPopover = false
                        model.openMaskManager()
                    }
                    popoverToolRow(title: "Cellpose Segmentation…", shortcut: "⌥⌘C", symbol: "brain.head.profile", active: false) {
                        showToolsPopover = false
                        model.openCellposeForActiveRegion(restrictToROI: model.analysisScope != .fullImage)
                    }
                    popoverToolRow(title: "9×9 Pixel Matrix", shortcut: "", symbol: "grid", active: model.showPixelMatrix) {
                        showToolsPopover = false
                        model.togglePixelMatrix()
                    }
                }
                .padding(8)
                .frame(width: 220)
                .background(Darkroom.card)
            }

            WorkbenchWindowTrailingControls(model: model, kind: .analysisStudio, showPin: true, onClose: nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(Darkroom.sidebar)
    }

    private func popoverToolRow(title: String, shortcut: String, symbol: String, active: Bool, action: @escaping () -> Void) -> some View {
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
        }
        .buttonStyle(.plain)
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

            if !model.managedROIs.isEmpty {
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
        let isROIScope: Bool = {
            if case .roi = model.analysisScope { return true }
            return false
        }()
        return Button {
            showROIScopePopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "selection.pin.in.out").font(.system(size: 10))
                Text(verbatim: isROIScope ? model.analysisScopeDisplayLabel : "ROI (\(model.managedROIs.count))")
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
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
                        ForEach(model.managedROIs) { roi in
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

                Picker("", selection: Binding(
                    get: { model.thresholdChannelIndex },
                    set: {
                        model.thresholdChannelIndex = $0
                        model.thresholdPrefixCache = nil
                        model.requestRedraw()
                    }
                )) {
                    ForEach(channels) { ch in
                        Text(verbatim: "Ch \(ch.index + 1) · \(ch.label)").tag(ch.index)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity)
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

            HStack(spacing: 6) {
                Text("Style")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                ForEach([(0, "Red Fill"), (1, "Over/Under"), (2, "Outline")], id: \.0) { code, title in
                    Button(title) {
                        model.thresholdOverlayMode = code
                        model.requestRedraw()
                    }
                    .buttonStyle(DarkroomButtonStyle(compact: true, active: model.thresholdOverlayMode == code))
                }
                Spacer(minLength: 0)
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
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private func thresholdRangeCard(activeCh: LoadedChannel?, cov: (foreground: Int, total: Int, percent: Double)) -> some View {
        let displayStats = activeThresholdStats(for: activeCh)
        let showingRawHistogram = model.showRaw && activeCh?.rawPlane != nil
        let histDomainMin: UInt16 = thresholdFullDomain ? 0 : (displayStats?.adaptiveDomainMin ?? 0)
        let histDomainMax: UInt16 = thresholdFullDomain
            ? UInt16.max
            : UInt16(min(Int(UInt16.max), max(Int(displayStats?.adaptiveDomainMax ?? UInt16.max), Int(histDomainMin) + 1)))
        let sliderMin = Double(histDomainMin)
        let sliderMax = Double(max(Int(histDomainMax), Int(histDomainMin) + 1))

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
                    if model.analysisScope != .fullImage {
                        HStack(spacing: 4) {
                            Image(systemName: "info.circle")
                                .font(.system(size: 10))
                            Text("Full-image histogram")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(Darkroom.tertiary)
                        .help("Histogram displays full-image intensity distribution while area coverage and object counts use the active ROI/Crop scope")
                    }
                    Spacer(minLength: 4)
                    HStack(spacing: 2) {
                        Button("Data") {
                            thresholdFullDomain = false
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: !thresholdFullDomain))
                        .help("Fit histogram and both Lower/Upper sliders to the channel's active data range")

                        Button("Full") {
                            thresholdFullDomain = true
                        }
                        .buttonStyle(DarkroomButtonStyle(compact: true, active: thresholdFullDomain))
                        .help("Show full 16-bit range (0–65,535) on histogram and both sliders")
                    }
                    .padding(2)
                    .background(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).fill(Color.black.opacity(0.28)))
                    .overlay(RoundedRectangle(cornerRadius: DarkroomMetrics.radiusControl).strokeBorder(Darkroom.hairline))
                }

                ThresholdHistogramView(
                    stats: stats,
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
                    .textFieldStyle(.roundedBorder)
                    .font(Darkroom.mono)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 68)
                    .onSubmit {
                        commitLowerField()
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
                    .onExitCommand {
                        syncThresholdTextFields()
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
            }

            // Upper slider + exact uint16 numeric field (unified domain with histogram & Lower slider)
            HStack(spacing: 8) {
                Text("Upper")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                    .frame(width: 42, alignment: .leading)
                Slider(value: Binding(
                    get: { min(max(Double(model.thresholdUpper), sliderMin), sliderMax) },
                    set: {
                        let hi = UInt16(clamping: Int($0.rounded()))
                        model.setManualThreshold(lower: min(hi, model.thresholdLower), upper: hi)
                    }
                ), in: sliderMin...sliderMax)
                .controlSize(.mini)
                TextField("65535", text: $upperText)
                    .textFieldStyle(.roundedBorder)
                    .font(Darkroom.mono)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 68)
                    .onSubmit {
                        commitUpperField()
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
                    .onExitCommand {
                        syncThresholdTextFields()
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
            }

            HStack(spacing: 6) {
                Text(verbatim: String(format: "Area %.2f%%", cov.percent))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color(red: 0.22, green: 0.86, blue: 0.98))
                Text(verbatim: "· \(Fmt.grouped(cov.foreground)) / \(Fmt.grouped(cov.total)) px")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Darkroom.tertiary)
                Spacer()
            }
        }
        .padding(11)
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
    }

    private var particleFilterCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Object Filters")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Darkroom.text)
                Spacer()
                if isParticleCountStale {
                    Button {
                        runManualParticleCount()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 10, weight: .semibold))
                            Text("Stale — click Count")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(Darkroom.amber)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(Darkroom.amber.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(Darkroom.amber.opacity(0.35), lineWidth: 0.7))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                } else if isCountingParticles {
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
                    Stepper(value: $minParticleAreaPx, in: 1...50_000, step: 2) {
                        Text(verbatim: "\(minParticleAreaPx)")
                            .font(Darkroom.mono)
                            .monospacedDigit()
                            .frame(minWidth: 34, alignment: .trailing)
                    }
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
                        .textFieldStyle(.roundedBorder)
                        .font(Darkroom.mono)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 68)
                        .onSubmit {
                            scheduleLiveParticleCount(immediate: true)
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                        .onExitCommand {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                }
            }

            HStack(spacing: 12) {
                Toggle("Exclude edges", isOn: $excludeEdgeParticles)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                    .onChange(of: excludeEdgeParticles) { _, _ in
                        scheduleLiveParticleCount(immediate: true)
                    }
                    .help("Skip objects touching the image or ROI border")

                Toggle("Live count", isOn: $liveAutoCount)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Darkroom.secondary)
                    .onChange(of: liveAutoCount) { _, on in
                        if on { scheduleLiveParticleCount(immediate: true) }
                    }
                    .help("Automatically recount objects as you adjust threshold or filters")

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
        .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))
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
                .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true, fill: true))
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
                        .contentShape(Capsule())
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
                        Text("Lower the threshold, decrease Min px, or disable Exclude edges.")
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
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))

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
                VStack(spacing: 8) {
                    Text("Pick an auto-threshold method or drag the histogram markers.")
                        .font(.system(size: 12))
                        .foregroundStyle(Darkroom.secondary)
                    Text(activeScopePixelCount > Self.liveCountPixelLimit
                         ? "Large image — click Count when ready to segment individual objects."
                         : "Enable Live count or click Count to inspect individual objects.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Darkroom.tertiary)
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
                    .buttonStyle(DarkroomButtonStyle(compact: false, prominent: true))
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
                        Picker("", selection: $colocChannelA) {
                            ForEach(channels) { ch in
                                Text(verbatim: "Ch \(ch.index + 1) · \(ch.label)").tag(ch.index)
                            }
                        }
                        .labelsHidden()
                        .onChange(of: colocChannelA) { _, _ in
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
                        Picker("", selection: $colocChannelB) {
                            if colocUsePartnerB && !partnerChannels.isEmpty {
                                ForEach(partnerChannels) { ch in
                                    Text(verbatim: "Partner \(ch.index + 1) · \(ch.label)").tag(ch.index)
                                }
                            } else {
                                ForEach(channels) { ch in
                                    Text(verbatim: "Ch \(ch.index + 1) · \(ch.label)").tag(ch.index)
                                }
                            }
                        }
                        .labelsHidden()
                        .onChange(of: colocChannelB) { _, _ in
                            guard !suppressColocChangeTriggers else { return }
                            recomputeColocalization()
                        }
                    }

                    if !partnerChannels.isEmpty {
                        Toggle("Use partner channel for Y", isOn: $colocUsePartnerB)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Darkroom.secondary)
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
                .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))

                // Costes vs Manual threshold selector
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Thresholds")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                        Spacer()
                        HStack(spacing: 3) {
                            Button("Costes Auto") {
                                colocManualThresholds = false
                                recomputeColocalization()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: !colocManualThresholds))
                            Button("Manual") {
                                if let r = model.lastColocalization {
                                    manualThreshAText = "\(r.thresholdA)"
                                    manualThreshBText = "\(r.thresholdB)"
                                }
                                colocManualThresholds = true
                                recomputeColocalization()
                            }
                            .buttonStyle(DarkroomButtonStyle(compact: true, active: colocManualThresholds))
                        }
                    }

                    if colocManualThresholds {
                        HStack(spacing: 10) {
                            HStack(spacing: 5) {
                                Text("tA").font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                                TextField("0", text: $manualThreshAText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(Darkroom.mono)
                                    .multilineTextAlignment(.trailing)
                                    .onSubmit {
                                        recomputeColocalization()
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                                    .onExitCommand {
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                            }
                            HStack(spacing: 5) {
                                Text("tB").font(Darkroom.mono).foregroundStyle(Darkroom.secondary)
                                TextField("0", text: $manualThreshBText)
                                    .textFieldStyle(.roundedBorder)
                                    .font(Darkroom.mono)
                                    .multilineTextAlignment(.trailing)
                                    .onSubmit {
                                        recomputeColocalization()
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                                    .onExitCommand {
                                        NSApp.keyWindow?.makeFirstResponder(nil)
                                    }
                            }
                            Button("Apply") { recomputeColocalization() }
                                .buttonStyle(DarkroomButtonStyle(compact: true))
                        }
                    } else if let r = model.lastColocalization {
                        HStack {
                            Text(verbatim: "Costes tA = \(Fmt.grouped(r.thresholdA))   ·   tB = \(Fmt.grouped(r.thresholdB))")
                                .font(Darkroom.mono)
                                .foregroundStyle(Darkroom.secondary)
                            Spacer()
                        }
                    }
                }
                .padding(11)
                .background(RoundedRectangle(cornerRadius: 8).fill(Darkroom.card))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Darkroom.hairline))

                // Metrics
                if let r = model.lastColocalization {
                    let interp = colocalizationInterpretation(r)
                    HStack(spacing: 7) {
                        Circle().fill(interp.color).frame(width: 7, height: 7)
                        Text(verbatim: interp.text)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Darkroom.text)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 7).fill(interp.color.opacity(0.10)))
                    .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(interp.color.opacity(0.28)))

                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                        tonalMetricWell("Pearson r", value: String(format: "%.3f", r.pearsonR))
                        tonalMetricWell("Pearson (>Thr)", value: String(format: "%.3f", r.pearsonAboveThreshold))
                        tonalMetricWell("Manders M1 (A in B)", value: String(format: "%.3f", r.mandersM1), dotColor: channelDotColor(for: chA))
                        tonalMetricWell("Manders M2 (B in A)", value: String(format: "%.3f", r.mandersM2), dotColor: channelDotColor(for: chB))
                        tonalMetricWell("Li's ICQ", value: String(format: "%+.3f", r.liICQ))
                        tonalMetricWell("A+B+ Overlap", value: String(format: "%.1f%%", r.doublePositivePercent))
                            .help(String(format: "Double-positive pixels: %.2f%% of total · %.1f%% Jaccard IoU among above-threshold pixels",
                                         r.doublePositivePercent, r.jaccardOverlapPercent))
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: String(format: "Quadrants · A+B+ %.1f%%  ·  A+B− %.1f%%  ·  A−B+ %.1f%%  (IoU %.1f%%)",
                                              r.doublePositivePercent, r.aOnlyPercent, r.bOnlyPercent, r.jaccardOverlapPercent))
                        Text(verbatim: String(format: "Regression · B = %.3f·A %@ %.1f   ·   %@",
                                              r.regressionSlope,
                                              r.regressionIntercept >= 0 ? "+" : "−",
                                              abs(r.regressionIntercept),
                                              "\(Fmt.grouped(r.pixelCount)) px"))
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
            Text("┄ Threshold").foregroundStyle(Color(red: 0.22, green: 0.86, blue: 0.98))
        }
        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
        .fixedSize()

        let showPlotReady = !model.isDepthColorProjectionActive && !isComputingColoc && (model.lastColocalization != nil)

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
                    .buttonStyle(DarkroomButtonStyle(compact: true, prominent: true))
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.65)))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
            } else if isComputingColoc {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Computing 2D cytofluorogram…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Darkroom.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.65)))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
            } else if let r = model.lastColocalization {
                CytofluorogramCanvas(
                    result: r,
                    colorA: channelDotColor(for: chA),
                    colorB: channelDotColor(for: chB)
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.black.opacity(0.65)))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Darkroom.hairline))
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

    private func colocalizationInterpretation(_ r: ColocalizationResult) -> (text: String, color: Color) {
        if r.pearsonR >= 0.70 { return ("Strong positive correlation", WorkbenchPalette.emerald) }
        if r.pearsonR >= 0.35 { return ("Moderate positive overlap", Color(red: 0.22, green: 0.86, blue: 0.98)) }
        if r.pearsonR >= -0.15 { return ("Weak or independent distribution", Darkroom.amber) }
        return ("Mutually exclusive distribution", Color(red: 0.98, green: 0.44, blue: 0.62))
    }

    private func csvEscape(_ raw: String) -> String {
        if raw.contains(",") || raw.contains("\"") || raw.contains("\n") {
            return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return raw
    }

    private func copyColocalizationTSV(_ r: ColocalizationResult) {
        let header = "Scope\tChA\tChB\tPixels\tPearson_r\tPearson_thr\tManders_M1\tManders_M2\tLi_ICQ\tCostes_tA\tCostes_tB\tOverlap_Pct\tJaccard_IoU_Pct\tSlope\tIntercept"
        let row = String(
            format: "%@\t%@\t%@\t%d\t%.4f\t%.4f\t%.4f\t%.4f\t%.4f\t%u\t%u\t%.2f\t%.2f\t%.4f\t%.2f",
            model.analysisScopeDisplayLabel, r.channelALabel, r.channelBLabel, r.pixelCount,
            r.pearsonR, r.pearsonAboveThreshold, r.mandersM1, r.mandersM2, r.liICQ,
            r.thresholdA, r.thresholdB, r.doublePositivePercent, r.jaccardOverlapPercent,
            r.regressionSlope, r.regressionIntercept
        )
        ClipboardAndSaveHelper.copyText(
            header + "\n" + row + "\n",
            status: "Copied colocalization metrics (TSV)",
            model: model
        )
    }

    private func exportColocalizationCSV(_ r: ColocalizationResult) {
        let stem = FilenameSlugifier.slug(from: model.bundle?.title ?? "fieldglass", fallback: "fieldglass")
        let header = "Scope,ChA,ChB,Pixels,Pearson_r,Pearson_thr,Manders_M1,Manders_M2,Li_ICQ,Costes_tA,Costes_tB,Overlap_Pct,Jaccard_IoU_Pct,Slope,Intercept"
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
            HStack(spacing: 5) {
                TableExportToolbarButtons(
                    showSummary: false,
                    isDisabled: false,
                    copyHelp: "Copy 2D colocalization metrics as TSV",
                    csvHelp: "Export 2D colocalization metrics as CSV",
                    prominentCopy: false,
                    onCopyTSV: { copyColocalizationTSV(r) },
                    onExportCSV: { exportColocalizationCSV(r) }
                )

                Button {
                    copyCytofluorogramPNG(r)
                } label: {
                    Label("Copy Plot", systemImage: "doc.on.doc")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Copy publication-ready PNG cytofluorogram to clipboard")

                Button {
                    exportCytofluorogramPNG(r)
                } label: {
                    Label("PNG…", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(DarkroomButtonStyle(compact: true))
                .fixedSize()
                .help("Save publication-ready PNG cytofluorogram")
            }
        }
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
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.white.opacity(0.035)))
    }
}

// MARK: - Interactive 16-bit Threshold Histogram

private struct ThresholdHistogramView: View {
    let stats: ChannelStats
    let lower: UInt16
    let upper: UInt16
    let overlayMode: Int
    let useFullDomain: Bool
    let onDragRange: (UInt16, UInt16) -> Void
    @ViewState private var draggingLower: Bool? = nil
    @ViewState private var hoverX: CGFloat? = nil

    var body: some View {
        let domLo = useFullDomain ? 0.0 : Double(stats.adaptiveDomainMin)
        let domHi = useFullDomain
            ? 65535.0
            : Double(max(Int(stats.adaptiveDomainMax), Int(stats.adaptiveDomainMin) + 1))
        let bins = useFullDomain ? stats.displayBins : stats.adaptiveBins
        let linBins = useFullDomain ? stats.displayLinearBins : stats.adaptiveLinearBins
        let isOverUnder = (overlayMode == 1)
        let underBlue = Color(red: 0.14, green: 0.44, blue: 1.0)
        let overRed = Color(red: 1.0, green: 0.22, blue: 0.18)
        let accent: Color = overlayMode == 2
            ? Color(red: 0.16, green: 0.90, blue: 0.96)
            : Color(red: 1.0, green: 0.30, blue: 0.28)
        let loColor = isOverUnder ? underBlue : accent
        let hiColor = isOverUnder ? overRed : Color.white.opacity(0.85)

        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let loFrac = min(1.0, max(0.0, (Double(lower) - domLo) / (domHi - domLo)))
            let hiFrac = min(1.0, max(0.0, (Double(upper) - domLo) / (domHi - domLo)))
            let xLo = CGFloat(loFrac) * w
            let xHi = CGFloat(hiFrac) * w

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Color.black.opacity(0.45))

                Canvas { ctx, size in
                    let n = bins.count
                    guard n > 0 else { return }
                    let bw = size.width / CGFloat(n)
                    let topReserve: CGFloat = 16
                    let barMaxH = max(8, size.height - topReserve)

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
                        let x = CGFloat(i) * bw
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
                        ctx.stroke(hLine, with: .color(Color.white.opacity(0.45)),
                                   style: StrokeStyle(lineWidth: 1.0, dash: [3, 2]))

                        let hoverVal = UInt16(clamping: Int((domLo + Double(hx / max(1, size.width)) * (domHi - domLo)).rounded()))
                        let label = ctx.resolve(
                            Text(verbatim: "I \(Fmt.grouped(hoverVal))")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundColor(Color.white.opacity(0.92))
                        )
                        let ls = label.measure(in: size)
                        let pw = ls.width + 10
                        let ph = ls.height + 4
                        let placeLeft = hx > size.width * 0.55
                        let px = placeLeft ? 6 : max(6, size.width - pw - 6)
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
                    ctx.stroke(hiLine, with: .color(hiColor), lineWidth: 1.5)

                    // Top handle grips + non-colliding L / U micro-labels (10 pt)
                    let loGripX = max(1, min(size.width - 9, xLo - 4))
                    let hiGripX = max(1, min(size.width - 9, xHi - 4))
                    let loGrip = CGRect(x: loGripX, y: 2, width: 8, height: 10)
                    ctx.fill(Path(roundedRect: loGrip, cornerRadius: 2), with: .color(loColor))
                    let hiGrip = CGRect(x: hiGripX, y: 2, width: 8, height: 10)
                    ctx.fill(Path(roundedRect: hiGrip, cornerRadius: 2), with: .color(hiColor))

                    var labelLX: CGFloat
                    var labelUX: CGFloat
                    let minSep: CGFloat = 16
                    if xHi - xLo >= 32 {
                        labelLX = min(size.width - 10, max(10, xLo + 11))
                        labelUX = max(10, min(size.width - 10, xHi - 11))
                    } else if xLo > 22 && xHi < size.width - 22 {
                        labelLX = xLo - 11
                        labelUX = xHi + 11
                    } else if xLo <= 22 {
                        labelLX = max(12, xLo + 11)
                        labelUX = min(size.width - 8, labelLX + minSep)
                    } else {
                        labelUX = min(size.width - 12, xHi - 11)
                        labelLX = max(8, labelUX - minSep)
                    }
                    if labelUX - labelLX < minSep {
                        let mid = (labelLX + labelUX) * 0.5
                        labelLX = max(8, min(size.width - 8 - minSep, mid - minSep * 0.5))
                        labelUX = min(size.width - 8, labelLX + minSep)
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
                    hoverX = min(max(0, pt.x), w)
                case .ended:
                    hoverX = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        let x = min(max(0, val.location.x), w)
                        let rawVal = UInt16(clamping: Int((domLo + Double(x / w) * (domHi - domLo)).rounded()))
                        if draggingLower == nil {
                            let distLo = abs(x - xLo)
                            let distHi = abs(x - xHi)
                            let grabUpper = (distHi < 14 && distHi <= distLo)
                                || (upper < UInt16.max && distHi < distLo)
                            draggingLower = !grabUpper
                        }
                        if draggingLower == true {
                            onDragRange(min(rawVal, upper), upper)
                        } else {
                            onDragRange(lower, max(rawVal, lower))
                        }
                    }
                    .onEnded { _ in draggingLower = nil }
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
            .background(Color.black.opacity(0.28))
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
        let threshCyan = Color(red: 0.22, green: 0.86, blue: 0.98)

        // Plot frame background & subtle gridlines
        ctx.fill(Path(plotRect), with: .color(Color.black.opacity(0.55)))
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

        // Linear regression line (amber) — exact Liang–Barsky line-box clipping against [axisAMin, axisAMax] × [axisBMin, axisBMax]
        if let (p0, p1) = clipRegressionLine(
            slope: result.regressionSlope,
            intercept: result.regressionIntercept,
            minX: Double(result.axisAMin),
            maxX: Double(result.axisAMax),
            minY: Double(result.axisBMin),
            maxY: Double(result.axisBMax)
        ) {
            let x0 = plotRect.minX + CGFloat((p0.x - Double(result.axisAMin)) / spanA) * plotRect.width
            let y0 = plotRect.maxY - CGFloat((p0.y - Double(result.axisBMin)) / spanB) * plotRect.height
            let x1 = plotRect.minX + CGFloat((p1.x - Double(result.axisAMin)) / spanA) * plotRect.width
            let y1 = plotRect.maxY - CGFloat((p1.y - Double(result.axisBMin)) / spanB) * plotRect.height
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

        // Threshold intersection badges (tA & tB)
        let tAText = ctx.resolve(
            Text(verbatim: "tA \(compactTick(Int(result.thresholdA)))")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(threshCyan)
        )
        let tASz = tAText.measure(in: plotRect.size)
        let tAW = tASz.width + 8
        let tAH = tASz.height + 4
        let tAX = min(max(plotRect.minX + 4, tx - tAW * 0.5), plotRect.maxX - tAW - 4)
        let tARect = CGRect(x: tAX, y: plotRect.maxY - tAH - 5, width: tAW, height: tAH)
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
        let tBY = min(max(plotRect.minY + 5, ty - tBH * 0.5), plotRect.maxY - tBH - 5)
        var tBRect = CGRect(x: plotRect.minX + 5, y: tBY, width: tBW, height: tBH)
        if tBRect.intersects(tARect) {
            tBRect.origin.y = max(plotRect.minY + 5, tARect.minY - tBH - 4)
        }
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
        let headerCenterX = min(size.width - 28, barCenterX + 2)
        ctx.draw(
            Text("Density (log)").font(.system(size: 10, weight: .semibold)).foregroundColor(Darkroom.secondary),
            at: CGPoint(x: headerCenterX, y: plotRect.minY - 4),
            anchor: .bottom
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
            ctx.stroke(hc, with: .color(Color.white.opacity(0.45)), lineWidth: 0.9)
        }
    }

    private func compactTick(_ value: Int) -> String {
        if value >= 10_000 { return String(format: "%.1fk", Double(value) / 1000.0) }
        return "\(value)"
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

        // Regression line — exact Liang–Barsky clipping against [axisAMin, axisAMax] × [axisBMin, axisBMax]
        if let (p0, p1) = clipRegressionLine(
            slope: result.regressionSlope,
            intercept: result.regressionIntercept,
            minX: Double(result.axisAMin),
            maxX: Double(result.axisAMax),
            minY: Double(result.axisBMin),
            maxY: Double(result.axisBMax)
        ) {
            let x0 = plot.minX + CGFloat((p0.x - Double(result.axisAMin)) / spanA) * plot.width
            let y0 = plot.minY + CGFloat((p0.y - Double(result.axisBMin)) / spanB) * plot.height
            let x1 = plot.minX + CGFloat((p1.x - Double(result.axisAMin)) / spanA) * plot.width
            let y1 = plot.minY + CGFloat((p1.y - Double(result.axisBMin)) / spanB) * plot.height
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
        ctx.setStrokeColor(red: 0.22, green: 0.86, blue: 0.98, alpha: 0.9)
        ctx.setLineWidth(1.8)
        ctx.setLineDash(phase: 0, lengths: [8, 6])
        ctx.move(to: CGPoint(x: tx, y: plot.minY)); ctx.addLine(to: CGPoint(x: tx, y: plot.maxY))
        ctx.move(to: CGPoint(x: plot.minX, y: ty)); ctx.addLine(to: CGPoint(x: plot.maxX, y: ty))
        ctx.strokePath()
        ctx.restoreGState()
        ctx.setFillColor(red: 0.22, green: 0.86, blue: 0.98, alpha: 0.95)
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
            .foregroundColor: NSColor(red: 0.22, green: 0.86, blue: 0.98, alpha: 1),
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

        let tALabel = "tA \(result.thresholdA)"
        let tASz = (tALabel as NSString).size(withAttributes: badgeAttrs)
        let tAW = tASz.width + 14
        let tAH = tASz.height + 8
        let tARect = CGRect(x: min(max(plot.minX + 8, tx - tAW * 0.5), plot.maxX - tAW - 8), y: plot.minY + 10, width: tAW, height: tAH)
        drawExportPill(tALabel, attrs: badgeAttrs, border: (0.22, 0.86, 0.98, 0.5), rect: tARect)

        let tBLabel = "tB \(result.thresholdB)"
        let tBSz = (tBLabel as NSString).size(withAttributes: badgeAttrs)
        let tBW = tBSz.width + 14
        let tBH = tBSz.height + 8
        var tBRect = CGRect(x: plot.minX + 10, y: min(max(plot.minY + 10, ty - tBH * 0.5), plot.maxY - tBH - 10), width: tBW, height: tBH)
        if tBRect.intersects(tARect) {
            tBRect.origin.y = min(plot.maxY - tBH - 10, tARect.maxY + 8)
        }
        drawExportPill(tBLabel, attrs: badgeAttrs, border: (0.22, 0.86, 0.98, 0.5), rect: tBRect)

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
