import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - AppModel Fiji Companion Interoperability (LUTs, RoiSet.zip, Live Crop & BigWarp Round-Trip)

enum FijiRoundTripAction {
    case wipe
    case residual
    case reload
    case loadBUnwarpJ
    case dismiss
}

extension AppModel {

    // MARK: Native Fiji .lut Selection & Installation

    func refreshInstalledFijiLUTs() {
        LUTGradientCache.invalidate()
        installedFijiLUTs = FijiLUTLibrary.reloadInstalledLUTs()
        bumpDisplayRevision()
        requestRedraw()
        NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
    }

    func setCustomLUT(_ channelIndex: Int, lut: FijiLUT?) {
        guard let b = bundle, b.channels.indices.contains(channelIndex) else { return }
        recordUndo("Apply Fiji LUT")
        mutateChannelDisplay(channelIndex) { d in
            if let lut {
                d.customLUTName = lut.name
                d.customLUTPath = lut.sourceURL?.path
            } else {
                d.customLUTName = nil
                d.customLUTPath = nil
            }
        }
        syncLockedRecipeIfNeeded()
        bumpDisplayRevision()
        requestRedraw()
        if let lut {
            flashStatus("Ch \(channelIndex + 1) LUT: \(lut.name) (Fiji .lut)")
        }
    }

    func presentImportPartnerLUTPanel(channelIndex: Int) {
        let panel = NSOpenPanel()
        panel.title = "Import ImageJ / Fiji .lut File"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType(filenameExtension: "lut") ?? .data]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let installed = try FijiLUTLibrary.installUserLUT(from: url)
            LUTGradientCache.invalidate()
            installedFijiLUTs = FijiLUTLibrary.installedLUTs()
            setPartnerCustomLUT(channelIndex, lut: installed)
            bumpDisplayRevision()
            requestRedraw()
            NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
            flashStatus("Partner Ch \(channelIndex + 1) LUT: \(installed.name) (Fiji .lut)")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func installAndApplyFijiLUT(from url: URL, channelIndex: Int = 0) {
        do {
            let installed = try FijiLUTLibrary.installUserLUT(from: url)
            LUTGradientCache.invalidate()
            installedFijiLUTs = FijiLUTLibrary.installedLUTs()
            NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
            if bundle != nil {
                setCustomLUT(channelIndex, lut: installed)
            } else {
                flashStatus("Installed Fiji LUT “\(installed.name)”")
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: ImageJ .roi / RoiSet.zip Import & Export

    func importImageJROIs(from url: URL) {
        do {
            let imported = try ImageJROICodec.load(from: url)
            guard !imported.isEmpty else {
                flashStatus("No ImageJ ROIs found in \(url.lastPathComponent)")
                return
            }
            recordUndo("Import ImageJ ROIs")
            spotROIRect = nil
            managedROIs.append(contentsOf: imported)
            selectedROIID = imported.first?.id
            selectedROIIDs = imported.first.map { [$0.id] } ?? []
            showManagedROIs = true
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            flashStatus("Imported \(imported.count) ImageJ ROI\(imported.count == 1 ? "" : "s") from \(url.lastPathComponent)")
            requestRedraw()
        } catch {
            errorMessage = "ROI import failed: \(error.localizedDescription)"
        }
    }

    func importGeoJSONROIs(from url: URL) {
        do {
            let imported = try ROICoordinateExporter.importGeoJSON(from: url)
            guard !imported.isEmpty else {
                flashStatus("No GeoJSON ROIs found in \(url.lastPathComponent)")
                return
            }
            recordUndo("Import GeoJSON ROIs")
            spotROIRect = nil
            managedROIs.append(contentsOf: imported)
            selectedROIID = imported.first?.id
            selectedROIIDs = imported.first.map { [$0.id] } ?? []
            showManagedROIs = true
            bumpROIGeometryRevision()
            measureManagedROIs()
            scheduleAutoSaveSidecarIfEnabled()
            flashStatus("Imported \(imported.count) GeoJSON ROI\(imported.count == 1 ? "" : "s") from \(url.lastPathComponent)")
            requestRedraw()
        } catch {
            errorMessage = "GeoJSON ROI import failed: \(error.localizedDescription)"
        }
    }

    func presentImportROIPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import ROIs (.roi, RoiSet.zip, or .geojson)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "roi") ?? .data,
            .zip,
            UTType(filenameExtension: "geojson") ?? .json,
            .json,
        ]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            let ext = url.pathExtension.lowercased()
            if ext == "geojson" || ext == "json" {
                importGeoJSONROIs(from: url)
            } else {
                importImageJROIs(from: url)
            }
        }
    }

    func presentExportRoiSetPanel() {
        let rois = effectiveExportROIs()
        guard !rois.isEmpty else {
            flashStatus("No ROIs to export — draw an ROI first")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Fiji ROI Manager Archive (RoiSet.zip)"
        panel.nameFieldStringValue = "\(bundle?.title ?? "Fieldglass")_RoiSet.zip"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try ImageJROICodec.save(rois, to: dest)
            flashStatus("Exported \(rois.count) ROI\(rois.count == 1 ? "" : "s") to \(dest.lastPathComponent)")
        } catch {
            errorMessage = "RoiSet.zip export failed: \(error.localizedDescription)"
        }
    }

    func presentExportSelectedRoiSetPanel() {
        let selIDs = effectiveSelectedROIIDs
        let selected = managedROIs.filter { selIDs.contains($0.id) }
        guard !selected.isEmpty else {
            presentExportRoiSetPanel()
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Selected ROIs (RoiSet.zip)"
        panel.nameFieldStringValue = "\(bundle?.title ?? "Fieldglass")_Selected_\(selected.count)_RoiSet.zip"
        panel.allowedContentTypes = [.zip]
        guard panel.runModal() == .OK, let dest = panel.url else { return }
        do {
            try ImageJROICodec.save(selected, to: dest)
            flashStatus("Exported \(selected.count) selected ROI\(selected.count == 1 ? "" : "s") to \(dest.lastPathComponent)")
        } catch {
            errorMessage = "RoiSet.zip export failed: \(error.localizedDescription)"
        }
    }

    /// Deterministic sentinel UUID for the temporary `Crop_ROI` row synthesized from `spotROIRect` when `managedROIs` is empty.
    static let syntheticCropROIID = UUID(uuidString: "00000000-0000-0000-0000-000000C20901")!

    func effectiveExportROIs() -> [ImageJROI] {
        var list = managedROIs
        if list.isEmpty, let r = spotROIRect, r.width >= Self.minROISizePx, r.height >= Self.minROISizePx {
            list.append(ImageJROI(
                id: Self.syntheticCropROIID,
                name: "Crop_ROI",
                type: .rect,
                bounds: r.standardized,
                strokeColorARGB: 0xFF34D399
            ))
        }
        return list
    }

    // MARK: Enhanced Send to Fiji (with automatic RoiSet.zip & Live Round-Trip File Watcher)

    func openActiveInFijiWithROIsAndWatch() {
        var urls = activeFileURLs
        guard !urls.isEmpty, let b = bundle else {
            flashStatus("Nothing loaded to send to Fiji")
            return
        }
        // Formats Fiji cannot open natively (.npy, .nrrd, .heic, .heif, .webp, .zarr), directory sources,
        // or paths missing on disk (e.g. unsaved in-memory crops) are staged as lossless 16-bit ImageJ TIFFs!
        var wasStagedToSingleTIFF = false
        let fijiIncompatibleExts: Set<String> = ["npy", "nrrd", "heic", "heif", "webp", "zarr"]
        let fm = FileManager.default
        let needsStaging = urls.contains { url in
            if fijiIncompatibleExts.contains(url.pathExtension.lowercased()) || OMEZarrReader.isOMEZarrDirectory(url) {
                return true
            }
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            return !exists || isDir.boolValue
        }
        if needsStaging {
            let handoffDir = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/Fieldglass/FijiHandoff", isDirectory: true)
            try? fm.createDirectory(at: handoffDir, withIntermediateDirectories: true)
            let base = (b.title as NSString).deletingPathExtension
            let clean = (base.isEmpty ? b.title : base)
                .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            let staged = handoffDir.appendingPathComponent("\(clean)_16bit.tif")
            var cfg = ExportConfiguration()
            cfg.format = .rawTIFF16
            cfg.raw16PreserveAllChannels = true
            cfg.showRaw = showRaw
            if (try? HeadlessExporter.exportConfigured(bundle: b, config: cfg, to: staged)) != nil {
                urls = [staged]
                wasStagedToSingleTIFF = true
            }
        }

        // For true single multi-channel files (.tif, .ome.tif, .ims) or staged single TIFFs, pass ALL channels (1...N)
        // so Fiji configures every channel's LUT & B/W range and uses Stack.setActiveChannels(...) for visibility/solo.
        // For multi-file per-channel bundles, `activeFileURLs` collapses to the soloed channel's file (`urls.count == 1`),
        // so detect multi-file bundles from `distinctSourceURLs` rather than `urls.count`!
        let distinctSourceURLs = Set(b.channels.map { $0.plane.url.standardizedFileURL })
        let isSingleMultiChannelFile = wasStagedToSingleTIFF || (distinctSourceURLs.count == 1 && b.channels.count > 1)
        let soloIdx = b.channels.indices.first(where: { isSoloed($0) })
        let activeChannels = isSingleMultiChannelFile ? b.channels : (soloIdx.map { [b.channels[$0]] } ?? b.channels)
        let specs = activeChannels.map { ch -> FijiOpenRequest.ChannelSpec in
            let info = FijiOpenRequest.lutInfo(for: ch.display)
            return FijiOpenRequest.ChannelSpec(
                black: ch.display.blackPoint,
                white: ch.display.whitePoint,
                lutName: info.name,
                mergeSlot: info.mergeSlot,
                isVisible: ch.display.isVisible,
                invertLUT: ch.display.lut == .invertedGray
            )
        }

        // Automatically bundle active Fieldglass ROIs into a temporary RoiSet.zip for Fiji's ROI Manager!
        var roiSetURL: URL? = nil
        let rois = effectiveExportROIs()
        if !rois.isEmpty {
            let tmpZip = FileManager.default.temporaryDirectory
                .appendingPathComponent("fieldglass-rois-\(UUID().uuidString.prefix(8)).zip")
            if (try? ImageJROICodec.save(rois, to: tmpZip)) != nil {
                roiSetURL = tmpZip
            }
        }

        let request = FijiOpenRequest(
            urls: urls,
            title: b.title,
            channels: specs,
            physicalSizeXUm: b.physicalSizeXUm,
            currentZOneBased: b.stackDimensions?.hasZ == true && !isMIP ? (displayZ + 1) : nil,
            isLabelMask: b.isLabelMask,
            roiSetURL: roiSetURL
        )

        armRoundTripWatcher(urls: urls, kind: .imageEdited, label: b.title)
        FijiBridge.open(request: request) { [weak self] message, isError in
            if isError { self?.errorMessage = message } else {
                let roiSuffix = roiSetURL != nil ? " (+ \(rois.count) ROI\(rois.count == 1 ? "" : "s"))" : ""
                self?.flashStatus(message + roiSuffix)
            }
        }
    }

    /// Exports the active Canvas Crop or Selected Managed ROI as a lossless calibrated 16-bit ImageJ TIFF
    /// and opens it directly in Fiji with live round-trip watching enabled.
    func sendActiveCropToFiji() {
        sendActiveRegionToFiji()
    }

    /// Stages non-TIFF, directory, missing-on-disk, or multi-file per-channel bundles as a single lossless
    /// 16-bit TIFF in `~/Library/Caches/Fieldglass/FijiHandoff/` so Fiji BigWarp and bUnwarpJ always receive
    /// a clean single-file TIFF stack without Bio-Formats dialogs or missing channels.
    private func stageForFijiRegistrationIfNeeded(
        candidateURL: URL?,
        bundle targetBundle: ChannelBundle?,
        role: String,
        useShowRaw: Bool
    ) -> URL? {
        let fm = FileManager.default
        let distinctBundleURLs = Set((targetBundle?.channels ?? []).map { $0.plane.url.standardizedFileURL })
        let isMultiFileBundle = distinctBundleURLs.count > 1

        if let url = candidateURL {
            var isDir: ObjCBool = false
            let exists = fm.fileExists(atPath: url.path, isDirectory: &isDir)
            let ext = url.pathExtension.lowercased()
            let isNativeSingleTIFF = exists && !isDir.boolValue && (ext == "tif" || ext == "tiff")
            if isNativeSingleTIFF && !isMultiFileBundle {
                return url
            }
        }

        let stagingBundle: ChannelBundle? = {
            if let url = candidateURL, fm.fileExists(atPath: url.path) {
                let matchesLoaded = targetBundle.map { b in
                    distinctBundleURLs.count == 1 && distinctBundleURLs.first == url.standardizedFileURL
                } ?? false
                if !matchesLoaded, let loadedFromDisk = try? ChannelLoader.load(urls: [url]) {
                    return loadedFromDisk
                }
            }
            return targetBundle
        }()
        guard let stagingBundle else { return nil }

        let handoffDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/Fieldglass/FijiHandoff", isDirectory: true)
        try? fm.createDirectory(at: handoffDir, withIntermediateDirectories: true)

        let rawBase = (candidateURL?.deletingPathExtension().lastPathComponent)
            .flatMap { $0.isEmpty ? nil : $0 }
            ?? (stagingBundle.title as NSString).deletingPathExtension
        let stem = rawBase.isEmpty ? stagingBundle.title : rawBase
        let clean = stem
            .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
        let keyStr = "\(candidateURL?.standardizedFileURL.path ?? stagingBundle.title)|\(role)|\(stagingBundle.channels.count)"
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in keyStr.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        let slug = clean.isEmpty ? role : String(clean.prefix(32))
        let stagedURL = handoffDir.appendingPathComponent("\(slug)_\(role)_\(String(format: "%08llx", hash & 0xFFFF_FFFF))_16bit.tif")
        do {
            try HeadlessExporter.writeRaw16BitTIFF(
                bundle: stagingBundle,
                to: stagedURL,
                showRaw: useShowRaw,
                preserveAllChannels: true
            )
            return stagedURL
        } catch {
            errorMessage = "Could not stage \(role) image as 16-bit TIFF for Fiji: \(error.localizedDescription)"
            return nil
        }
    }

    /// Launches Fiji BigWarp with Primary (fixed) + Partner (moving) + `bigwarp_landmarks.csv`
    /// and automatically reloads landmarks whenever BigWarp saves the CSV.
    func launchFijiBigWarp() {
        let fm = FileManager.default
        let rawFixedCandidate: URL? = {
            if let primary = spatialBundle?.primaryImageURL, fm.fileExists(atPath: primary.path) {
                return primary
            }
            return activeFileURLs.first
        }()
        let rawMovingCandidate: URL? = {
            if let partner = spatialBundle?.partnerImageURL {
                let raw = partner.deletingLastPathComponent().appendingPathComponent("partner_raw.tif")
                if fm.fileExists(atPath: raw.path) { return raw }
                if fm.fileExists(atPath: partner.path) { return partner }
            }
            if let raw = rawPartnerSourceURL, fm.fileExists(atPath: raw.path) { return raw }
            return arbitraryPartnerURL ?? compareBundle?.sourceURLs.first
        }()
        let hasPartnerContext = (rawMovingCandidate != nil || compareBundle != nil)
        guard bundle != nil, hasPartnerContext else {
            flashStatus("Load a registered Partner image (⌃⌘D) or .fgspatial bundle first to launch Fiji BigWarp")
            return
        }
        guard let fixedURL = stageForFijiRegistrationIfNeeded(
            candidateURL: rawFixedCandidate,
            bundle: bundle,
            role: "fixed",
            useShowRaw: showRaw
        ), let movingURL = stageForFijiRegistrationIfNeeded(
            candidateURL: rawMovingCandidate,
            bundle: compareBundle,
            role: "moving",
            useShowRaw: false
        ) else {
            if errorMessage == nil {
                flashStatus("Load a registered Partner image (⌃⌘D) or .fgspatial bundle first to launch Fiji BigWarp")
            }
            return
        }
        let csvURL: URL = {
            if let existing = spatialBundle?.bigWarpLandmarksURL { return existing }
            let dir = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/Fieldglass/BigWarp", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            // Key the cache CSV per (fixed, moving) image pair so unrelated datasets never collide.
            let pairKey = "\(fixedURL.standardizedFileURL.path)|\(movingURL.standardizedFileURL.path)"
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in pairKey.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
            let fixedSlug = fixedURL.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .prefix(32)
            let movingSlug = movingURL.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .prefix(32)
            let hashHex = String(format: "%016llx", hash)
            return dir.appendingPathComponent("bigwarp_\(fixedSlug)__\(movingSlug)_\(hashHex).csv")
        }()
        if !bigWarpLandmarks.isEmpty || !fm.fileExists(atPath: csvURL.path) {
            do {
                try BigWarpCSV.save(bigWarpLandmarks, to: csvURL)
            } catch {
                errorMessage = "Could not save BigWarp landmarks CSV before launching Fiji: \(error.localizedDescription)"
                return
            }
        }
        armRoundTripWatcher(urls: [csvURL], kind: .bigWarpLandmarksUpdated, label: csvURL.lastPathComponent)
        FijiBigWarpLauncher.launch(fixedURL: fixedURL, movingURL: movingURL, landmarksCSV: csvURL) { [weak self] msg, isErr in
            if isErr { self?.errorMessage = msg } else { self?.flashStatus(msg) }
        }
    }

    /// Launches Fiji's `bUnwarpJ` plugin with Primary (fixed) + Partner (moving) images and watches the output
    /// folder so saving any `*_direct_transf.txt` file triggers a live "Load bUnwarpJ Transform" banner.
    func launchFijiBUnwarpJ() {
        let fm = FileManager.default
        let rawFixedCandidate: URL? = {
            if let primary = spatialBundle?.primaryImageURL, fm.fileExists(atPath: primary.path) {
                return primary
            }
            return activeFileURLs.first
        }()
        let rawMovingCandidate: URL? = {
            if let partner = spatialBundle?.partnerImageURL {
                let raw = partner.deletingLastPathComponent().appendingPathComponent("partner_raw.tif")
                if fm.fileExists(atPath: raw.path) { return raw }
                if fm.fileExists(atPath: partner.path) { return partner }
            }
            if let raw = rawPartnerSourceURL, fm.fileExists(atPath: raw.path) { return raw }
            return arbitraryPartnerURL ?? compareBundle?.sourceURLs.first
        }()
        let hasPartnerContext = (rawMovingCandidate != nil || compareBundle != nil)
        guard bundle != nil, hasPartnerContext else {
            flashStatus("Load a Partner image (⌃⌘D) or .fgspatial bundle first to launch Fiji bUnwarpJ")
            return
        }
        guard let fixedURL = stageForFijiRegistrationIfNeeded(
            candidateURL: rawFixedCandidate,
            bundle: bundle,
            role: "fixed",
            useShowRaw: showRaw
        ), let movingURL = stageForFijiRegistrationIfNeeded(
            candidateURL: rawMovingCandidate,
            bundle: compareBundle,
            role: "moving",
            useShowRaw: false
        ) else {
            if errorMessage == nil {
                flashStatus("Load a Partner image (⌃⌘D) or .fgspatial bundle first to launch Fiji bUnwarpJ")
            }
            return
        }
        let outDir: URL = {
            if let existing = spatialBundle?.bundleURL { return existing }
            let baseDir = fm.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/Fieldglass/bUnwarpJ", isDirectory: true)
            let pairKey = "\(fixedURL.standardizedFileURL.path)|\(movingURL.standardizedFileURL.path)"
            var hash: UInt64 = 0xcbf29ce484222325
            for byte in pairKey.utf8 {
                hash ^= UInt64(byte)
                hash &*= 0x100000001b3
            }
            let slug = movingURL.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "[^A-Za-z0-9._-]+", with: "_", options: .regularExpression)
                .prefix(28)
            return baseDir.appendingPathComponent("\(slug)_\(String(format: "%08llx", hash & 0xFFFF_FFFF))", isDirectory: true)
        }()
        if fijiWatcher == nil {
            fijiWatcher = FijiRoundTripWatcher { [weak self] notice in
                self?.handleFijiRoundTripNotice(notice)
            }
        }
        fijiWatcher?.watchDirectory(
            outDir,
            matchingSuffixes: ["_direct_transf.txt", "_inverse_transf.txt", "_transf.txt"],
            kind: .bUnwarpJTransformUpdated,
            label: outDir.lastPathComponent
        )
        FijiBUnwarpJLauncher.launch(fixedURL: fixedURL, movingURL: movingURL, outputDir: outDir) { [weak self] msg, isErr in
            if isErr { self?.errorMessage = msg } else { self?.flashStatus(msg) }
        }
    }

    // MARK: Fiji AutoRun Bridge Plugin Management (Opt-In)

    func installFijiBridgePlugin() {
        do {
            let msg = try FijiAutoRunInstaller.install()
            fijiAutoRunInstalled = FijiAutoRunInstaller.isInstalled()
            NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
            flashStatus(msg)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func uninstallFijiBridgePlugin() {
        do {
            let msg = try FijiAutoRunInstaller.uninstall()
            fijiAutoRunInstalled = FijiAutoRunInstaller.isInstalled()
            NotificationCenter.default.post(name: .fieldglassPreferencesDidChange, object: self)
            flashStatus(msg)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    // MARK: Round-Trip File Watcher Banner Handling

    func armRoundTripWatcher(urls: [URL], kind: FijiRoundTripNotice.Kind, label: String) {
        if fijiWatcher == nil {
            fijiWatcher = FijiRoundTripWatcher { [weak self] notice in
                self?.handleFijiRoundTripNotice(notice)
            }
        }
        for url in urls {
            fijiWatcher?.watch(url: url, kind: kind, label: label)
        }
    }

    private func handleFijiRoundTripNotice(_ notice: FijiRoundTripNotice) {
        fijiRoundTripNotice = notice
        if notice.kind == .bigWarpLandmarksUpdated {
            if let loaded = try? BigWarpCSV.load(from: notice.fileURL), !loaded.isEmpty {
                recordUndo("Sync BigWarp Landmarks from Fiji")
                bigWarpLandmarks = loaded
                spatialBundle?.bigWarpLandmarks = loaded
                showBigWarpLandmarks = true
                recomputeLandmarkAffineFit()
                flashStatus("Synced \(loaded.count) landmarks live from Fiji BigWarp")
                requestRedraw()
            }
        }
    }

    func performFijiRoundTripAction(_ action: FijiRoundTripAction) {
        guard let notice = fijiRoundTripNotice else { return }
        switch action {
        case .dismiss:
            fijiRoundTripNotice = nil
        case .reload:
            fijiRoundTripNotice = nil
            if loadedFileURLs.count > 1,
               loadedFileURLs.contains(where: { $0.standardizedFileURL == notice.fileURL.standardizedFileURL }) {
                reload(urls: loadedFileURLs)
            } else {
                reload(urls: [notice.fileURL])
            }
        case .wipe:
            fijiRoundTripNotice = nil
            loadExternalPartnerImage(url: notice.fileURL, label: "Fiji: \(notice.label)", defaultMode: .wipe)
        case .residual:
            fijiRoundTripNotice = nil
            loadExternalPartnerImage(url: notice.fileURL, label: "Fiji: \(notice.label)", defaultMode: .difference)
        case .loadBUnwarpJ:
            fijiRoundTripNotice = nil
            importBUnwarpJTransform(from: notice.fileURL)
        }
    }
}
