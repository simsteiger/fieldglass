import AppKit
import Foundation
import UniformTypeIdentifiers
import FieldglassCore

// MARK: - AppModel Fiji Companion Interoperability (LUTs, RoiSet.zip, Live Crop & BigWarp Round-Trip)

enum FijiRoundTripAction {
    case wipe
    case residual
    case reload
    case dismiss
}

extension AppModel {

    // MARK: Native Fiji .lut Selection & Installation

    func refreshInstalledFijiLUTs() {
        LUTGradientCache.invalidate()
        installedFijiLUTs = FijiLUTLibrary.reloadInstalledLUTs()
        bumpDisplayRevision()
        requestRedraw()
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

    func presentImportROIPanel() {
        let panel = NSOpenPanel()
        panel.title = "Import ImageJ / Fiji ROIs (.roi or RoiSet.zip)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [
            UTType(filenameExtension: "roi") ?? .data,
            .zip,
        ]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            importImageJROIs(from: url)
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
        // Formats Fiji cannot open natively (.npy, .nrrd, .heic, .heif, .webp, .zarr) are staged as lossless 16-bit ImageJ TIFFs!
        var wasStagedToSingleTIFF = false
        let fijiIncompatibleExts: Set<String> = ["npy", "nrrd", "heic", "heif", "webp", "zarr"]
        if urls.contains(where: { fijiIncompatibleExts.contains($0.pathExtension.lowercased()) || OMEZarrReader.isOMEZarrDirectory($0) }) {
            let handoffDir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/Fieldglass/FijiHandoff", isDirectory: true)
            try? FileManager.default.createDirectory(at: handoffDir, withIntermediateDirectories: true)
            let base = (b.title as NSString).deletingPathExtension
            let clean = (base.isEmpty ? b.title : base)
                .replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            let staged = handoffDir.appendingPathComponent("\(clean)_16bit.tif")
            var cfg = ExportConfiguration()
            cfg.format = .rawTIFF16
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

    /// Launches Fiji BigWarp with Primary (fixed) + Partner (moving) + `bigwarp_landmarks.csv`
    /// and automatically reloads landmarks whenever BigWarp saves the CSV.
    func launchFijiBigWarp() {
        let fm = FileManager.default
        let fixedURL: URL? = {
            if let primary = spatialBundle?.primaryImageURL, fm.fileExists(atPath: primary.path) {
                return primary
            }
            return activeFileURLs.first { url in
                var isDir: ObjCBool = false
                fm.fileExists(atPath: url.path, isDirectory: &isDir)
                return !isDir.boolValue
            }
        }()
        let movingURL: URL? = {
            if let partner = spatialBundle?.partnerImageURL {
                let raw = partner.deletingLastPathComponent().appendingPathComponent("partner_raw.tif")
                if fm.fileExists(atPath: raw.path) { return raw }
                if fm.fileExists(atPath: partner.path) { return partner }
            }
            return arbitraryPartnerURL ?? compareBundle?.sourceURLs.first
        }()
        guard let fixedURL, let movingURL else {
            flashStatus("Load a registered Partner image (⌘D) or .fgspatial bundle first to launch Fiji BigWarp")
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

    // MARK: Fiji AutoRun Bridge Plugin Management (Opt-In)

    func installFijiBridgePlugin() {
        do {
            let msg = try FijiAutoRunInstaller.install()
            fijiAutoRunInstalled = FijiAutoRunInstaller.isInstalled()
            flashStatus(msg)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func uninstallFijiBridgePlugin() {
        do {
            let msg = try FijiAutoRunInstaller.uninstall()
            fijiAutoRunInstalled = FijiAutoRunInstaller.isInstalled()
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
        }
    }
}
