import AppKit
import Foundation
import SwiftUI
import FieldglassCore

// DIPS workbench logic on AppModel: stage compare (wipe / residual), cell inspector, seam QC, runner entry points.

enum StageCompareMode: String, CaseIterable {
    case off
    case wipe
    case difference
}

enum CompareSource: Equatable {
    /// Another DIPS stage of the same FOV (decoded into `compareBundle`).
    case stage
    /// The same-shape raw sibling planes already attached to the bundle.
    case rawSibling
}

extension AppModel {
    // MARK: Reset

    func resetWorkbenchState() {
        compareToken += 1
        compareMode = .off
        compareBundle = nil
        compareSource = nil
        isCompareLoading = false
        compareGeneration += 1
        selectedCellID = nil
        activeSignalProfileFilter = nil
        showStitchSeams = false
        showStitchInspector = false
        inspectedSeamID = nil
        showIMSTileGrid = false
        imsTileGridURLs = []
        customSpotiflow = nil
        showSpotiflowOverlay = false
        showSpotiflowInvestigator = false
        hiddenSpotChannels = []
        selectedSpotID = nil
        spotCellFilter = .all
    }

    // MARK: Stage compare (W wipe · D residual)

    /// A same-shape partner exists: cached stage, another stage on disk, or the raw sibling planes.
    var canCompare: Bool {
        guard let b = bundle, !b.isLabelMask, !b.isStandardRGB, !splitGrid else { return false }
        return hasValidStageCache() || b.dipsStages.count > 1 || b.hasAnyRawSibling
    }

    private var partnerReady: Bool {
        switch compareSource {
        case .stage?: return compareBundle != nil
        case .rawSibling?: return bundle?.hasAnyRawSibling == true
        case nil: return false
        }
    }

    /// The compare mode the shader actually renders (off until the partner is decoded; always off in split grid).
    var activeCompare: StageCompareMode {
        compareMode != .off && partnerReady && !splitGrid && bundle?.isLabelMask != true ? compareMode : .off
    }

    /// 0 off, 1 wipe, 2 difference — what the Metal uniform carries.
    var gpuCompareCode: Int {
        switch activeCompare {
        case .off: return 0
        case .wipe: return 1
        case .difference: return 2
        }
    }

    func toggleCompare(_ mode: StageCompareMode) {
        setCompare(compareMode == mode ? .off : mode)
    }

    func setCompare(_ mode: StageCompareMode) {
        if mode == .off {
            compareToken += 1
            compareMode = .off
            compareBundle = nil
            compareSource = nil
            isCompareLoading = false
            compareGeneration += 1
            requestRedraw()
            return
        }
        guard canCompare else {
            flashStatus("Stage compare needs a second same-shape DIPS stage or a raw sibling")
            return
        }
        compareMode = mode
        resolveCompare()
        requestRedraw()
    }

    /// Picks the partner: cached stage (0 ms) → async-load the natural neighbour stage → raw sibling planes.
    func resolveCompare() {
        guard let b = bundle, compareMode != .off else { return }
        compareToken += 1
        if hasValidStageCache(), let cached = stageCache?.bundle,
           cached.width == b.width, cached.height == b.height {
            compareBundle = cached
            compareSource = .stage
            isCompareLoading = false
            compareGeneration += 1
            return
        }
        if b.dipsStages.count > 1 {
            loadPartnerStage(for: b)
        } else if b.hasAnyRawSibling {
            compareBundle = nil
            compareSource = .rawSibling
            isCompareLoading = false
            compareGeneration += 1
        }
    }

    /// Natural neighbour: Denoised ↔ Corrected, Corrected ↔ Uncorrected, Uncorrected ↔ Corrected.
    private func loadPartnerStage(for b: ChannelBundle) {
        let stages = b.dipsStages
        let idx = stages.firstIndex(where: \.isCurrent) ?? 0
        let partner = idx > 0 ? stages[idx - 1] : stages[min(idx + 1, stages.count - 1)]
        guard !partner.isCurrent, !partner.urls.isEmpty else {
            compareMode = .off
            return
        }
        compareBundle = nil
        compareSource = .stage
        isCompareLoading = true
        compareGeneration += 1
        let token = compareToken
        let urls = partner.urls
        let z = b.stackDimensions?.hasZ == true ? displayZ : nil
        let t = displayT
        let mip = isMIP
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<ChannelBundle, any Error> in
                Result { try ChannelLoader.load(urls: urls, zIndex: z, tIndex: t, mip: mip) }
            }.value
            guard let self, token == self.compareToken else { return }
            self.isCompareLoading = false
            switch result {
            case .success(let loaded):
                guard let cur = self.bundle, loaded.width == cur.width, loaded.height == cur.height else {
                    self.compareMode = .off
                    self.compareSource = nil
                    self.flashStatus("\(partner.displayName) has a different shape — cannot compare")
                    self.requestRedraw()
                    return
                }
                self.compareBundle = loaded
                self.compareGeneration += 1
                self.requestRedraw()
            case .failure(let error):
                self.compareMode = .off
                self.compareSource = nil
                self.errorMessage = error.localizedDescription
                self.requestRedraw()
            }
        }
    }

    /// Called after any same-FOV bundle install (slice, stage swap, blink): the partner must be re-resolved.
    func refreshCompareAfterInstall() {
        guard compareMode != .off else { return }
        compareBundle = nil
        compareGeneration += 1
        resolveCompare()
    }

    /// Partner planes aligned to the primary channels (matched by wavelength, else index).
    func partnerPlanes() -> [TIFFPlane?] {
        guard let b = bundle else { return [] }
        let channels = Array(b.channels.prefix(Self.maxChannels))
        switch compareSource {
        case .stage?:
            guard let cb = compareBundle, cb.width == b.width, cb.height == b.height else { return [] }
            return channels.enumerated().map { i, ch in
                let match = cb.channels.first { ch.wavelengthNm != nil && $0.wavelengthNm == ch.wavelengthNm }
                    ?? (cb.channels.indices.contains(i) ? cb.channels[i] : nil)
                guard let match else { return nil }
                return showRaw ? (match.rawPlane ?? match.plane) : match.plane
            }
        case .rawSibling?:
            return channels.map { ch in
                let plane = showRaw ? ch.plane : ch.rawPlane
                guard let plane, plane.width == b.width, plane.height == b.height else { return nil }
                return plane
            }
        case nil:
            return []
        }
    }

    /// (left of the curtain, right of the curtain) stage pills.
    var compareLabels: (partner: String, current: String) {
        guard let b = bundle else { return ("PARTNER", "CURRENT") }
        let current: String
        if let stage = b.dipsStages.first(where: \.isCurrent) {
            current = stage.displayName.uppercased()
        } else {
            current = showRaw ? "RAW" : "CORRECTED"
        }
        switch compareSource {
        case .stage?:
            if let cb = compareBundle { return (Self.stageLabel(cb), current) }
            return ("LOADING…", current)
        case .rawSibling?:
            return (showRaw ? "CORRECTED" : "RAW", current)
        case nil:
            return ("PARTNER", current)
        }
    }

    func setWipe(fraction: Double) {
        let clamped = min(max(fraction, 0.05), 0.95)
        guard clamped != wipePosition else { return }
        wipePosition = clamped
        requestRedraw()
    }

    func setDiffGain(_ gain: Float) {
        diffGain = min(max(gain.rounded(), 1), 10)
        requestRedraw()
    }

    // MARK: Cell inspector

    var canSelectCells: Bool {
        guard let b = bundle else { return false }
        return (b.hasMaskOverlay || b.isLabelMask) && !rulerMode && !splitGrid
    }

    /// Label under an image pixel, independent of the mask-overlay visibility toggle.
    func cellLabel(atPixel p: PixelCoord) -> UInt16? {
        guard let b = bundle else { return nil }
        let id: UInt16?
        if b.isLabelMask {
            id = b.channels.first?.plane.sample(x: p.x, y: p.y)
        } else {
            id = b.maskPlane?.sample(x: p.x, y: p.y)
        }
        guard let id, id > 0 else { return nil }
        return id
    }

    /// Canvas click: labelled cell → select; background → clear.
    func selectCell(atDevice p: CGPoint) {
        guard canSelectCells, let b = bundle, localize(p).tile != nil else { return }
        let ip = imagePoint(fromDevice: p)
        let x = Int(ip.x.rounded(.down))
        let y = Int(ip.y.rounded(.down))
        guard x >= 0, y >= 0, x < b.width, y < b.height else { return selectCell(id: nil) }
        selectCell(id: cellLabel(atPixel: PixelCoord(x: x, y: y)))
    }

    func selectCell(id: UInt16?) {
        guard selectedCellID != id else { return }
        selectedCellID = id
        requestRedraw()
    }

    var selectedCellStats: DIPSCellStats? {
        guard let id = selectedCellID else { return nil }
        return bundle?.cellTable?.cellsByID[id]
    }

    /// Selects a cell from the population list and centers the canvas on its centroid at 200 %.
    func selectAndCenter(cell id: UInt16) {
        selectCell(id: id)
        if let s = bundle?.cellTable?.cellsByID[id], let cx = s.centroidX, let cy = s.centroidY {
            focus(onImage: CGPoint(x: cx, y: cy), atScale: 2.0)
        }
    }

    func setSignalProfileFilter(_ profile: String?) {
        activeSignalProfileFilter = (activeSignalProfileFilter == profile) ? nil : profile
        requestRedraw()
    }

    func matchingCellIDs() -> [UInt16] {
        guard let filter = activeSignalProfileFilter, let table = bundle?.cellTable else { return [] }
        return table.orderedCellIDs.filter { table.cellsByID[$0]?.signalProfile == filter }
    }

    /// Cell IDs shown in the population quick-jump list (filtered by the active signal profile).
    var populationCellIDs: [UInt16] {
        guard let table = bundle?.cellTable else { return [] }
        guard let filter = activeSignalProfileFilter else { return table.orderedCellIDs }
        return table.orderedCellIDs.filter { table.cellsByID[$0]?.signalProfile == filter }
    }

    // MARK: Stitching seams (S)

    var canShowSeams: Bool { bundle?.stitchOverlay?.seams.isEmpty == false }

    func toggleSeams() {
        guard canShowSeams else {
            flashStatus("No stitching seam data for this image")
            return
        }
        showStitchSeams.toggle()
        flashStatus(showStitchSeams ? "Stitching seams on" : "Stitching seams off")
    }

    func seamImagePoints(_ s: DIPSStitchSeam) -> (CGPoint, CGPoint)? {
        guard let b = bundle else { return nil }
        let w = Double(b.width)
        let h = Double(b.height)
        return (CGPoint(x: s.x1 * w, y: s.y1 * h), CGPoint(x: s.x2 * w, y: s.y2 * h))
    }

    func seamOverlapImageRect(_ s: DIPSStitchSeam) -> CGRect? {
        guard let b = bundle, s.hasOverlapRect else { return nil }
        let w = Double(b.width)
        let h = Double(b.height)
        return CGRect(x: s.overlapX * w, y: s.overlapY * h, width: s.overlapW * w, height: s.overlapH * h)
    }

    func tileImageRect(_ t: DIPSStitchTile) -> CGRect? {
        guard let b = bundle, t.normW > 0, t.normH > 0 else { return nil }
        let w = Double(b.width)
        let h = Double(b.height)
        return CGRect(x: t.normX * w, y: t.normY * h, width: t.normW * w, height: t.normH * h)
    }

    func openStitchInspector(seam: DIPSStitchSeam? = nil) {
        guard let overlay = bundle?.stitchOverlay, !overlay.seams.isEmpty else {
            flashStatus("No stitching graph data for this image")
            return
        }
        let target = seam ?? overlay.worstResidualSeam ?? overlay.worstSeam ?? overlay.seams.first
        inspectedSeamID = target?.id
        showStitchInspector = true
    }

    func jumpToSeam(_ seam: DIPSStitchSeam) {
        guard let (a, c) = seamImagePoints(seam) else { return }
        showStitchSeams = true
        showStitchInspector = false
        focus(onImage: CGPoint(x: (a.x + c.x) / 2, y: (a.y + c.y) / 2), atScale: 2.0)
        flashStatus(String(format: "Seam F%d↔F%d · conf %.2f · Δ%.1fpx", seam.tileA, seam.tileB, seam.confidence, seam.residualPx))
    }

    func jumpToWorstSeam() {
        guard let seam = bundle?.stitchOverlay?.worstSeam else { return }
        jumpToSeam(seam)
    }

    // MARK: Pipeline stepper & runner

    func openRunner(_ kind: DIPSCommandKind? = nil) {
        if let kind { runnerKind = kind }
        runner.prepare(kind: runnerKind, bundle: bundle)
        showRunnerSheet = true
    }

    static func commandKind(for step: DIPSStepID) -> DIPSCommandKind {
        switch step {
        case .rawIMS, .process: return .process
        case .denoise: return .denoise
        case .stitch: return .stitch
        case .segment: return .segment
        case .stats: return .stats
        }
    }

    /// Stepper click: multi-tile `.ims` opens the pre-stitch stage grid; single/present step opens output; missing step opens runner.
    func activate(step: DIPSPipelineStep) {
        if step.step == .rawIMS, step.openURLs.count >= 2 {
            openIMSTileGrid(urls: step.openURLs)
            return
        }
        if step.isPresent, !step.openURLs.isEmpty {
            reload(urls: step.openURLs)
        } else if step.step == .rawIMS {
            flashStatus("No .ims source found next to this experiment")
        } else {
            openRunner(Self.commandKind(for: step.step))
        }
    }

    // MARK: Pre-Stitch Raw .ims Tile Grid

    var stitchableIMSTileURLs: [URL] {
        if let rawStep = bundle?.dipsOverview?.steps.first(where: { $0.step == .rawIMS }),
           rawStep.openURLs.count >= 2 {
            return rawStep.openURLs
        }
        guard let dir = bundle?.sourceDirectory,
              let entries = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
            return []
        }
        return IMSTileGridLoader.discoverStitchableTiles(from: entries)
    }

    var canOpenIMSTileGrid: Bool { stitchableIMSTileURLs.count >= 2 }

    func openIMSTileGrid(urls: [URL]? = nil) {
        let targets = urls ?? stitchableIMSTileURLs
        guard targets.count >= 2 else {
            flashStatus("Need at least 2 raw .ims tiles in the experiment folder to preview a stage grid")
            return
        }
        imsTileGridURLs = targets
        showIMSTileGrid = true
    }

    // MARK: Spotiflow Subpixel Spot Investigator (O / ⌥⌘O)

    var effectiveSpotiflow: SpotiflowDataset? { customSpotiflow ?? bundle?.spotiflow }
    var canShowSpots: Bool { effectiveSpotiflow != nil }

    func toggleSpots() {
        guard let ds = effectiveSpotiflow else {
            flashStatus("No Spotiflow detections loaded — use DIPS › Load Spotiflow Spots CSV…")
            return
        }
        showSpotiflowOverlay.toggle()
        flashStatus(showSpotiflowOverlay
                    ? "Spotiflow overlay on (\(Fmt.grouped(filteredSpotiflowSpots().count)) / \(Fmt.grouped(ds.totalCount)) spots)"
                    : "Spotiflow overlay off")
    }

    func openSpotiflowInvestigator() {
        showSpotiflowInvestigator = true
    }

    func filteredSpotiflowSpots() -> [SpotiflowSpot] {
        guard let ds = effectiveSpotiflow else { return [] }
        let hiddenLabels = Set(ds.channels.filter { hiddenSpotChannels.contains($0.id) }.map(\.label))
        return ds.spots.filter { spot in
            guard spot.probability >= spotProbThreshold else { return false }
            if hiddenLabels.contains(spot.channelLabel) { return false }
            switch spotCellFilter {
            case .all: return true
            case .inCell: return spot.isInsideCell
            case .outsideCell: return !spot.isInsideCell
            }
        }
    }

    func presentLoadSpotiflowCSVPanel() {
        guard let b = bundle else { return }
        let panel = NSOpenPanel()
        panel.title = "Load Spotiflow Detections CSV"
        panel.message = "Select one or more Spotiflow CSV files (_spots.csv or spotiflow-predict output)"
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.directoryURL = b.sourceDirectory
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        if let loaded = SpotiflowReader.load(
            csvURLs: panel.urls,
            channels: b.channels,
            maskPlane: b.maskPlane,
            width: b.width,
            height: b.height
        ) {
            customSpotiflow = loaded
            spotProbThreshold = loaded.defaultThreshold
            hiddenSpotChannels = []
            showSpotiflowOverlay = true
            flashStatus("Loaded \(Fmt.grouped(loaded.totalCount)) Spotiflow spots across \(loaded.channels.count) channel(s)")
        } else {
            errorMessage = "Could not parse Spotiflow coordinates (expected x_px/y_px or x/y CSV columns)."
        }
    }

    // MARK: Contrast Lock (⌘K) & Reproducible Display Recipes (.fieldglass.json)

    var isContrastLocked: Bool { lockedRecipe != nil }

    func currentDisplayRecipe() -> DisplayRecipe? {
        guard let b = bundle, !b.isLabelMask else { return nil }
        return DisplayRecipe.capture(
            from: b,
            showScaleBar: showScaleBar,
            showMasks: showMasks,
            showClipOverlay: showClipOverlay
        )
    }

    func toggleContrastLock() {
        if lockedRecipe != nil {
            lockedRecipe = nil
            flashStatus("Contrast lock off — new FOVs auto-window 1–99%")
            return
        }
        guard let recipe = currentDisplayRecipe() else { return }
        lockedRecipe = recipe
        flashStatus("Contrast locked across FOVs (⌘K)")
    }

    func applyDisplayRecipe(_ recipe: DisplayRecipe, lock: Bool = false) {
        guard let b = bundle, !b.isLabelMask else { return }
        let updated = recipe.applied(to: b)
        for i in updated.channels.indices {
            let d = updated.channels[i].display
            setWindow(i, black: d.blackPoint, white: d.whitePoint)
            setGamma(i, d.gamma)
            setTint(i, d.tint)
            setLUT(i, d.lut)
            if bundle?.channels[i].display.isVisible != d.isVisible {
                toggleVisibility(i)
            }
        }
        if lock || isContrastLocked {
            lockedRecipe = currentDisplayRecipe()
        }
        requestRedraw()
    }

    func presentSaveRecipePanel() {
        guard let b = bundle, let recipe = currentDisplayRecipe() else { return }
        let panel = NSSavePanel()
        panel.title = "Save Display Recipe"
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        panel.directoryURL = b.sourceDirectory
        let stem = DIPSInspector.tiffStem(of: b.sourceURLs.first ?? b.sourceDirectory)
        panel.nameFieldStringValue = "\(stem).fieldglass.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try recipe.save(to: url)
            flashStatus("Saved recipe \(url.lastPathComponent)")
        } catch {
            errorMessage = "Could not save recipe: \(error.localizedDescription)"
        }
    }

    func presentApplyRecipePanel() {
        guard let b = bundle, !b.isLabelMask else { return }
        let panel = NSOpenPanel()
        panel.title = "Apply Display Recipe"
        panel.message = "Choose a .fieldglass.json display recipe"
        panel.allowedContentTypes = [.json]
        panel.directoryURL = b.sourceDirectory
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let recipe = try DisplayRecipe.load(from: url)
            applyDisplayRecipe(recipe)
            flashStatus("Applied recipe \(url.lastPathComponent)")
        } catch {
            errorMessage = "Could not read recipe: \(error.localizedDescription)"
        }
    }

    func copyRecipeToPasteboard() {
        guard let recipe = currentDisplayRecipe() else { return }
        do {
            let data = try recipe.encodeJSON()
            guard let text = String(data: data, encoding: .utf8) else { return }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.setString(text, forType: .string)
            flashStatus("Copied .fieldglass.json recipe to clipboard")
        } catch {
            errorMessage = "Could not encode recipe: \(error.localizedDescription)"
        }
    }
}
