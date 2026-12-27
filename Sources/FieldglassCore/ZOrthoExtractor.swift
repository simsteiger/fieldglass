import CoreGraphics
import Foundation
import simd

// MARK: - 3D Z-Volume & Orthogonal Cross-Section Engine (Original .ims / _TIF_Stack / Stitched Mosaic)

/// Resolved 3D Z-volume backing either an open 3D stack, a 2D DIPS MaxProj tile (mapped back to
/// its source `.ims` or `_TIF_Stack`), or a 2D stitched mosaic (mapped via `stitchOverlay.tiles`
/// back to the containing original `F<k>.ims` or stitched Z-stack!).
public struct ZVolumeSource: Sendable {
    public enum Backend: Sendable {
        case ims(IMSIndex)
        case tiffStack([URL], sizeC: Int, sizeZ: Int, width: Int, height: Int)
    }

    public let backend: Backend
    public let sourceDescription: String
    public let fileURL: URL
    public let width: Int
    public let height: Int
    public let sizeZ: Int
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let spacingZUm: Double?
    /// Offset to subtract from scaled full-resolution coordinates to get source-volume local coordinates
    /// (zero when viewing an `.ims` or single tile; `tile.solvedX / tile.solvedY` when mapping from a 2D stitch!).
    public let originOffsetX: Double
    public let originOffsetY: Double
    /// Coordinate scale from current `ChannelBundle` pixels to full-resolution source-volume space
    /// (`> 1` when `bundle` is an overview/downsampled view of a larger mosaic or stack).
    public let coordinateScaleX: Double
    public let coordinateScaleY: Double
    public let channelLabels: [String]
    public let channelWavelengths: [Int?]

    public init(
        backend: Backend,
        sourceDescription: String,
        fileURL: URL,
        width: Int,
        height: Int,
        sizeZ: Int,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double?,
        spacingZUm: Double?,
        originOffsetX: Double,
        originOffsetY: Double,
        coordinateScaleX: Double = 1.0,
        coordinateScaleY: Double = 1.0,
        channelLabels: [String],
        channelWavelengths: [Int?]
    ) {
        self.backend = backend
        self.sourceDescription = sourceDescription
        self.fileURL = fileURL
        self.width = width
        self.height = height
        self.sizeZ = sizeZ
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.spacingZUm = spacingZUm
        self.originOffsetX = originOffsetX
        self.originOffsetY = originOffsetY
        self.coordinateScaleX = coordinateScaleX.isFinite && coordinateScaleX > 0 ? coordinateScaleX : 1.0
        self.coordinateScaleY = coordinateScaleY.isFinite && coordinateScaleY > 0 ? coordinateScaleY : 1.0
        self.channelLabels = channelLabels
        self.channelWavelengths = channelWavelengths
    }

    /// Physical Z/XY anisotropy factor (e.g. `0.375 / 0.1206 = 3.11×`), clamped safely for crisp display.
    public var zAspectRatio: Double {
        guard let dx = physicalSizeXUm, let dz = spacingZUm, dx > 0, dz > 0 else { return 2.5 }
        return min(max(dz / dx, 0.5), 8.0)
    }
}

/// Channel compositing blend mode for 3D orthogonal & Line-Z views.
public enum ZMergeMode: String, CaseIterable, Sendable, Equatable {
    case additive = "Merge"
    case screen = "Screen"
    case maxBlend = "Max"
}

/// Interactive display override for one channel inside the 3D Orthogonal / Line-Z viewer.
public struct ZChannelDisplayOverride: Sendable, Equatable {
    public var blackPoint: UInt16
    public var whitePoint: UInt16
    public var gamma: Float
    public var tint: ChannelTint
    public var lut: ChannelLUT
    public var customLUTName: String?
    public var customLUTPath: String?

    public init(
        blackPoint: UInt16,
        whitePoint: UInt16,
        gamma: Float,
        tint: ChannelTint,
        lut: ChannelLUT,
        customLUTName: String? = nil,
        customLUTPath: String? = nil
    ) {
        self.blackPoint = blackPoint
        self.whitePoint = max(whitePoint, blackPoint &+ 1)
        self.gamma = max(0.1, min(gamma, 4.0))
        self.tint = tint
        self.lut = lut
        self.customLUTName = customLUTName
        self.customLUTPath = customLUTPath
    }
}

/// Extracted 3D cropped volume around a Cell or ROI (`width × height × sizeZ` for each channel).
public struct CellZOrthoVolume: Sendable {
    public struct ChannelVolume: Sendable, Identifiable {
        public let id: Int
        public let label: String
        public let wavelengthNm: Int?
        public let tint: ChannelTint
        public let lut: ChannelLUT
        public let customLUTName: String?
        public let customLUTPath: String?
        public let blackPoint: UInt16
        public let whitePoint: UInt16
        public let gamma: Float
        public let isVisible: Bool
        /// Flattened `z * (width * height) + y * width + x`
        public let voxels: [UInt16]

        public init(
            id: Int,
            label: String,
            wavelengthNm: Int?,
            tint: ChannelTint,
            lut: ChannelLUT,
            customLUTName: String? = nil,
            customLUTPath: String? = nil,
            blackPoint: UInt16,
            whitePoint: UInt16,
            gamma: Float,
            isVisible: Bool,
            voxels: [UInt16]
        ) {
            self.id = id
            self.label = label
            self.wavelengthNm = wavelengthNm
            self.tint = tint
            self.lut = lut
            self.customLUTName = customLUTName
            self.customLUTPath = customLUTPath
            self.blackPoint = blackPoint
            self.whitePoint = whitePoint
            self.gamma = gamma
            self.isVisible = isVisible
            self.voxels = voxels
        }

        /// Baseline overall-image display captured when the volume was extracted.
        public var overallDisplay: ZChannelDisplayOverride {
            ZChannelDisplayOverride(
                blackPoint: blackPoint,
                whitePoint: whitePoint,
                gamma: gamma,
                tint: tint,
                lut: lut,
                customLUTName: customLUTName,
                customLUTPath: customLUTPath
            )
        }
    }

    public let title: String
    public let subtitle: String
    public let sourceDescription: String
    public let cropX: Int
    public let cropY: Int
    public let width: Int
    public let height: Int
    public let sizeZ: Int
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let spacingZUm: Double?
    public let zAspectRatio: Double
    public let channels: [ChannelVolume]
    /// Optional 2D Cellpose mask crop (`width × height`) aligned to the volume XY.
    public let maskCrop: [UInt16]?
    public let highlightCellID: UInt16?
    /// Spotiflow spots inside this crop (coordinates local to crop `0..<width`, `0..<height`, preserving channel identity).
    public let localSpots: [(x: Double, y: Double, z: Double?, nm: Int?, channelLabel: String, prob: Double)]
}

/// Extracted 2D Oblique Line-Z cross-section along an arbitrary ruler line `(start → end)` across all Z planes.
public struct LineZCrossSection: Sendable {
    public struct ChannelSlice: Sendable, Identifiable {
        public let id: Int
        public let label: String
        public let wavelengthNm: Int?
        public let tint: ChannelTint
        public let lut: ChannelLUT
        public let customLUTName: String?
        public let customLUTPath: String?
        public let blackPoint: UInt16
        public let whitePoint: UInt16
        public let gamma: Float
        public let isVisible: Bool
        /// Flattened `z * lengthPx + step`
        public let pixels: [UInt16]

        /// Baseline overall-image display captured when the Line-Z slice was extracted.
        public var overallDisplay: ZChannelDisplayOverride {
            ZChannelDisplayOverride(
                blackPoint: blackPoint,
                whitePoint: whitePoint,
                gamma: gamma,
                tint: tint,
                lut: lut,
                customLUTName: customLUTName,
                customLUTPath: customLUTPath
            )
        }
    }

    public let title: String
    public let sourceDescription: String
    public let lengthPx: Int
    public let lineWidthPx: Int
    public let sizeZ: Int
    public let lengthUm: Double?
    public let physicalStepUm: Double?
    public let spacingZUm: Double?
    public let zAspectRatio: Double
    public let channels: [ChannelSlice]
}

public enum ZOrthoExtractor {

    // MARK: - 1. Automatic 3D Z-Volume Resolution (Current 3D Stack / Tile .ims / Stitched → Original Tile .ims)

    /// Resolves the best 3D Z-stack backing `bundle` at `targetImagePoint` (in current bundle pixel coordinates).
    /// Handles:
    /// 1. Open multi-Z `.ims` or OME/ImageJ Z-stack directly.
    /// 2. 2D DIPS MaxProj tile → finds original `F<k>.ims` at experiment root or `_TIF_Stack` Z-stack.
    /// 3. 2D Stitched Mosaic → checks for stitched Z-stack first, then maps `(targetImagePoint)` via
    ///    `stitchOverlay.tiles` back into the exact containing original `F<k>.ims` tile!
    public static func resolveZSource(
        for bundle: ChannelBundle,
        targetImagePoint: CGPoint?,
        targetRect: CGRect? = nil
    ) -> ZVolumeSource? {
        let firstSourceURL = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url
        let isOMEZarr = bundle.fileFormat == "OME-Zarr"
            || (firstSourceURL.map(OMEZarrReader.isOMEZarrDirectory) ?? false)
        // OME-Zarr stores cannot be sliced through TIFFReader/IMSReader; guard cleanly.
        guard !isOMEZarr else { return nil }

        let downsample = max(1, bundle.overviewDownsampleFactor)
        let fullMosaicW = Double(bundle.originalWidth ?? (bundle.width * downsample))
        let fullMosaicH = Double(bundle.originalHeight ?? (bundle.height * downsample))
        let overviewScaleX = downsample > 1 ? fullMosaicW / Double(max(1, bundle.width)) : 1.0
        let overviewScaleY = downsample > 1 ? fullMosaicH / Double(max(1, bundle.height)) : 1.0

        func nativePhysicalX(_ sourcePhysX: Double?, scaleX: Double) -> Double? {
            if let s = sourcePhysX, s.isFinite, s > 0 { return s }
            guard let bx = bundle.physicalSizeXUm, bx.isFinite, bx > 0 else { return nil }
            return scaleX > 1.0 ? (bx / scaleX) : bx
        }
        func nativePhysicalY(_ sourcePhysY: Double?, scaleY: Double) -> Double? {
            if let s = sourcePhysY, s.isFinite, s > 0 { return s }
            guard let by = bundle.physicalSizeYUm, by.isFinite, by > 0 else { return nil }
            return scaleY > 1.0 ? (by / scaleY) : by
        }

        // Case 1: The currently open bundle is ALREADY a 3D Z-stack!
        if let dims = bundle.stackDimensions, dims.sizeZ > 1, let firstURL = bundle.sourceURLs.first {
            if firstURL.pathExtension.lowercased() == "ims",
               let idx = try? IMSReader.inspectStack(url: firstURL), idx.sizeZ > 1 {
                let sX = (downsample > 1 && idx.width != bundle.width)
                    ? Double(idx.width) / Double(max(1, bundle.width))
                    : 1.0
                let sY = (downsample > 1 && idx.height != bundle.height)
                    ? Double(idx.height) / Double(max(1, bundle.height))
                    : 1.0
                return ZVolumeSource(
                    backend: .ims(idx),
                    sourceDescription: "Open .ims (\(idx.sizeZ) Z)",
                    fileURL: firstURL,
                    width: idx.width, height: idx.height, sizeZ: idx.sizeZ,
                    physicalSizeXUm: nativePhysicalX(idx.physicalSizeXUm, scaleX: sX),
                    physicalSizeYUm: nativePhysicalY(idx.physicalSizeYUm, scaleY: sY),
                    spacingZUm: idx.spacingZUm ?? dims.spacingZUm,
                    originOffsetX: 0, originOffsetY: 0,
                    coordinateScaleX: sX, coordinateScaleY: sY,
                    channelLabels: idx.channels.enumerated().map { i, c in c.excitation.map { "\($0) nm" } ?? c.name ?? "Ch \(i + 1)" },
                    channelWavelengths: idx.channels.map(\.excitation)
                )
            }
            // Guard non-TIFF or single-plane files cleanly by verifying TIFFReader stack geometry first.
            if let idx = try? TIFFReader.inspectStack(url: firstURL),
               idx.sizeZ > 1, idx.width > 0, idx.height > 0 {
                let sX = (downsample > 1 && idx.width != bundle.width)
                    ? Double(idx.width) / Double(max(1, bundle.width))
                    : 1.0
                let sY = (downsample > 1 && idx.height != bundle.height)
                    ? Double(idx.height) / Double(max(1, bundle.height))
                    : 1.0
                return ZVolumeSource(
                    backend: .tiffStack(bundle.sourceURLs, sizeC: bundle.channels.count, sizeZ: idx.sizeZ, width: idx.width, height: idx.height),
                    sourceDescription: "Open Z-Stack (\(idx.sizeZ) Z)",
                    fileURL: firstURL,
                    width: idx.width, height: idx.height, sizeZ: idx.sizeZ,
                    physicalSizeXUm: nativePhysicalX(idx.physicalSizeXUm, scaleX: sX),
                    physicalSizeYUm: nativePhysicalY(idx.physicalSizeYUm, scaleY: sY),
                    spacingZUm: idx.spacingZUm ?? dims.spacingZUm,
                    originOffsetX: 0, originOffsetY: 0,
                    coordinateScaleX: sX, coordinateScaleY: sY,
                    channelLabels: bundle.channels.map(\.label),
                    channelWavelengths: bundle.channels.map(\.wavelengthNm)
                )
            }
            return nil
        }

        guard let firstURL = firstSourceURL else { return nil }
        let expRoot = bundle.dipsOverview?.experimentRoot ?? DIPSFiles.experimentRoot(containing: firstURL)
        let fm = FileManager.default

        // Case 2: 2D Stitched Mosaic — check for a full multi-Z stitched file first, else map point → original tile `.ims`!
        if let overlay = bundle.stitchOverlay {
            // 2a. Check if a multi-Z stitched stack exists in `_TIF_Stack/_stitched`
            if let expRoot {
                let stackStitchCandidates = [
                    expRoot.appendingPathComponent("_TIF_Stack/_stitched", isDirectory: true),
                    expRoot.appendingPathComponent("_stitched_stack", isDirectory: true)
                ]
                for dir in stackStitchCandidates where DIPSFiles.isDirectory(dir) {
                    if let multi = DIPSFiles.imageTIFFs(dir).first(where: { $0.lastPathComponent.lowercased().contains("fused") || $0.lastPathComponent.lowercased().contains("multichannel") }),
                       let idx = try? TIFFReader.inspectStack(url: multi),
                       idx.sizeZ > 1 {
                        let matchesBundle = (idx.width == bundle.width && idx.height == bundle.height)
                        let matchesFullRes = downsample > 1
                            && abs(Double(idx.width) - fullMosaicW) <= Double(downsample)
                            && abs(Double(idx.height) - fullMosaicH) <= Double(downsample)
                        if matchesBundle || matchesFullRes {
                            let sX = matchesBundle ? 1.0 : Double(idx.width) / Double(max(1, bundle.width))
                            let sY = matchesBundle ? 1.0 : Double(idx.height) / Double(max(1, bundle.height))
                            return ZVolumeSource(
                                backend: .tiffStack([multi], sizeC: idx.sizeC, sizeZ: idx.sizeZ, width: idx.width, height: idx.height),
                                sourceDescription: "Stitched Z-Stack (\(idx.sizeZ) Z)",
                                fileURL: multi,
                                width: idx.width, height: idx.height, sizeZ: idx.sizeZ,
                                physicalSizeXUm: nativePhysicalX(idx.physicalSizeXUm, scaleX: sX),
                                physicalSizeYUm: nativePhysicalY(idx.physicalSizeYUm, scaleY: sY),
                                spacingZUm: idx.spacingZUm,
                                originOffsetX: 0, originOffsetY: 0,
                                coordinateScaleX: sX, coordinateScaleY: sY,
                                channelLabels: bundle.channels.map(\.label),
                                channelWavelengths: bundle.channels.map(\.wavelengthNm)
                            )
                        }
                    }
                }
            }

            // 2b. Map target point / full cell bounding rect on the stitched mosaic to the containing raw tile `F<k>.ims`
            let pt = targetImagePoint ?? targetRect.map { CGPoint(x: $0.midX, y: $0.midY) }
                ?? CGPoint(x: Double(bundle.width) / 2, y: Double(bundle.height) / 2)
            let tile = bestContainingTile(in: overlay, point: pt, rect: targetRect, mosaicW: bundle.width, mosaicH: bundle.height)
            if let tile, let expRoot {
                if let imsURL = findIMSFile(fieldID: tile.id, in: expRoot, fm: fm),
                   let idx = try? IMSReader.inspectStack(url: imsURL), idx.sizeZ > 1 {
                    let tileOriginX = tile.normX * fullMosaicW
                    let tileOriginY = tile.normY * fullMosaicH
                    return ZVolumeSource(
                        backend: .ims(idx),
                        sourceDescription: "Original Tile F\(tile.id) · \(imsURL.lastPathComponent) (\(idx.sizeZ) Z)",
                        fileURL: imsURL,
                        width: idx.width, height: idx.height, sizeZ: idx.sizeZ,
                        physicalSizeXUm: nativePhysicalX(idx.physicalSizeXUm, scaleX: overviewScaleX),
                        physicalSizeYUm: nativePhysicalY(idx.physicalSizeYUm, scaleY: overviewScaleY),
                        spacingZUm: idx.spacingZUm,
                        originOffsetX: tileOriginX,
                        originOffsetY: tileOriginY,
                        coordinateScaleX: overviewScaleX,
                        coordinateScaleY: overviewScaleY,
                        channelLabels: idx.channels.enumerated().map { i, c in c.excitation.map { "\($0) nm" } ?? c.name ?? "Ch \(i + 1)" },
                        channelWavelengths: idx.channels.map(\.excitation)
                    )
                }
            }
        }

        // Case 3: 2D DIPS MaxProj tile (e.g. `..._F7.tif`) → find matching `F7.ims` or `_TIF_Stack` Z-stack!
        if let expRoot {
            let fieldID = ProcessCorrectionAnalyzer.extractFieldID(from: firstURL.lastPathComponent)
            if let imsURL = findIMSFile(fieldID: fieldID, in: expRoot, fm: fm),
               let idx = try? IMSReader.inspectStack(url: imsURL), idx.sizeZ > 1 {
                let sX = (downsample > 1 && idx.width != bundle.width)
                    ? Double(idx.width) / Double(max(1, bundle.width))
                    : 1.0
                let sY = (downsample > 1 && idx.height != bundle.height)
                    ? Double(idx.height) / Double(max(1, bundle.height))
                    : 1.0
                return ZVolumeSource(
                    backend: .ims(idx),
                    sourceDescription: "Original .ims · \(imsURL.lastPathComponent) (\(idx.sizeZ) Z)",
                    fileURL: imsURL,
                    width: idx.width, height: idx.height, sizeZ: idx.sizeZ,
                    physicalSizeXUm: nativePhysicalX(idx.physicalSizeXUm, scaleX: sX),
                    physicalSizeYUm: nativePhysicalY(idx.physicalSizeYUm, scaleY: sY),
                    spacingZUm: idx.spacingZUm,
                    originOffsetX: 0, originOffsetY: 0,
                    coordinateScaleX: sX, coordinateScaleY: sY,
                    channelLabels: idx.channels.enumerated().map { i, c in c.excitation.map { "\($0) nm" } ?? c.name ?? "Ch \(i + 1)" },
                    channelWavelengths: idx.channels.map(\.excitation)
                )
            }
            // Fallback: look for `_TIF_Stack` matching tile
            let stackDir = expRoot.appendingPathComponent("_TIF_Stack", isDirectory: true)
            if DIPSFiles.isDirectory(stackDir),
               let stackURL = findMatchingStackTIFF(fieldID: fieldID, in: stackDir),
               let idx = try? TIFFReader.inspectStack(url: stackURL), idx.sizeZ > 1 {
                let sX = (downsample > 1 && idx.width != bundle.width)
                    ? Double(idx.width) / Double(max(1, bundle.width))
                    : 1.0
                let sY = (downsample > 1 && idx.height != bundle.height)
                    ? Double(idx.height) / Double(max(1, bundle.height))
                    : 1.0
                return ZVolumeSource(
                    backend: .tiffStack([stackURL], sizeC: idx.sizeC, sizeZ: idx.sizeZ, width: idx.width, height: idx.height),
                    sourceDescription: "DIPS _TIF_Stack · \(stackURL.lastPathComponent) (\(idx.sizeZ) Z)",
                    fileURL: stackURL,
                    width: idx.width, height: idx.height, sizeZ: idx.sizeZ,
                    physicalSizeXUm: nativePhysicalX(idx.physicalSizeXUm, scaleX: sX),
                    physicalSizeYUm: nativePhysicalY(idx.physicalSizeYUm, scaleY: sY),
                    spacingZUm: idx.spacingZUm,
                    originOffsetX: 0, originOffsetY: 0,
                    coordinateScaleX: sX, coordinateScaleY: sY,
                    channelLabels: bundle.channels.map(\.label),
                    channelWavelengths: bundle.channels.map(\.wavelengthNm)
                )
            }
        }
        return nil
    }

    /// Fast check whether a bundle likely has a 3D Z source (open Z-stack, raw .ims, or DIPS _TIF_Stack).
    /// Returns `false` cleanly for OME-Zarr stores and single-plane non-stack images.
    public static func likelyHasZSource(for bundle: ChannelBundle) -> Bool {
        let firstURL = bundle.sourceURLs.first ?? bundle.channels.first?.plane.url
        if bundle.fileFormat == "OME-Zarr" || (firstURL.map(OMEZarrReader.isOMEZarrDirectory) ?? false) {
            return false
        }
        if let d = bundle.stackDimensions, d.sizeZ > 1 {
            guard let u = firstURL else { return false }
            let ext = u.pathExtension.lowercased()
            return ext == "ims" || ext == "tif" || ext == "tiff" || ext == "lsm" || ext == "stk"
        }
        if let ov = bundle.dipsOverview {
            if ov.steps.contains(where: { $0.step == .rawIMS && $0.isPresent }) { return true }
            if DIPSFiles.isDirectory(ov.experimentRoot.appendingPathComponent("_TIF_Stack", isDirectory: true)) {
                return true
            }
        }
        return false
    }

    // MARK: - 2. Extract 3D Cell / ROI Orthogonal Volume

    /// Extracts a cropped 3D volume around `rectInBundle` (in current bundle coordinates) for all channels.
    /// Accounts for `source.coordinateScaleX/Y` (overview downsample factor) and guards single-plane stacks cleanly.
    public static func extractCellVolume(
        bundle: ChannelBundle,
        source: ZVolumeSource,
        rectInBundle: CGRect,
        title: String,
        highlightCellID: UInt16? = nil,
        spots: [SpotiflowSpot] = []
    ) throws -> CellZOrthoVolume {
        guard source.sizeZ > 1 else {
            throw FieldglassError.fileUnreadable(source.fileURL, "3D orthogonal extraction requires a multi-Z stack (found \(source.sizeZ) Z plane).")
        }
        let scaleX = source.coordinateScaleX
        let scaleY = source.coordinateScaleY

        // Map bundle rect (possibly overview-downsampled) into full-res source-volume local pixel coordinates
        let rawMinX = Int(floor(Double(rectInBundle.minX) * scaleX - source.originOffsetX))
        let rawMinY = Int(floor(Double(rectInBundle.minY) * scaleY - source.originOffsetY))
        let rawMaxX = Int(ceil(Double(rectInBundle.maxX) * scaleX - source.originOffsetX))
        let rawMaxY = Int(ceil(Double(rectInBundle.maxY) * scaleY - source.originOffsetY))

        var x0 = min(max(0, rawMinX), max(0, source.width - 1))
        var y0 = min(max(0, rawMinY), max(0, source.height - 1))
        var x1 = min(max(x0 + 1, rawMaxX), source.width)
        var y1 = min(max(y0 + 1, rawMaxY), source.height)
        // Center-crop cleanly only if region exceeds the generous 768 px 3D subvolume budget
        // so full segmented cells & their cytoplasm are NEVER unexpectedly truncated!
        let maxSide = 768
        if x1 - x0 > maxSide {
            let cx = (x0 + x1) / 2
            x0 = max(0, min(source.width - maxSide, cx - maxSide / 2))
            x1 = min(source.width, x0 + maxSide)
        }
        if y1 - y0 > maxSide {
            let cy = (y0 + y1) / 2
            y0 = max(0, min(source.height - maxSide, cy - maxSide / 2))
            y1 = min(source.height, y0 + maxSide)
        }
        let w = max(1, x1 - x0)
        let h = max(1, y1 - y0)
        let tIndex = max(0, bundle.stackDimensions?.currentT ?? 0)

        let rawVolumes = try readAllChannelsSubvolume(source: source, x: x0, y: y0, width: w, height: h, tIndex: tIndex)
        let channels = buildChannelVolumes(rawVolumes: rawVolumes, source: source, bundle: bundle)

        // Optional local Cellpose mask crop (inverse-mapped cleanly when bundle is overview-downsampled)
        var maskCrop: [UInt16]? = nil
        if let mask = bundle.maskPlane {
            var crop = [UInt16](repeating: 0, count: w * h)
            let invScaleX = 1.0 / max(1e-9, scaleX)
            let invScaleY = 1.0 / max(1e-9, scaleY)
            for dy in 0..<h {
                let my = Int(((Double(y0 + dy) + source.originOffsetY) * invScaleY).rounded(.down))
                guard my >= 0, my < mask.height else { continue }
                let mRow = my * mask.width
                let cRow = dy * w
                for dx in 0..<w {
                    let mx = Int(((Double(x0 + dx) + source.originOffsetX) * invScaleX).rounded(.down))
                    guard mx >= 0, mx < mask.width else { continue }
                    crop[cRow + dx] = mask.pixels[mRow + mx]
                }
            }
            maskCrop = crop
        }

        // Local Spotiflow spots inside crop (scaled from bundle overview coords to source crop coords)
        let localSpots: [(x: Double, y: Double, z: Double?, nm: Int?, channelLabel: String, prob: Double)] = spots.compactMap { s in
            let lx = s.xPx * scaleX - source.originOffsetX - Double(x0)
            let ly = s.yPx * scaleY - source.originOffsetY - Double(y0)
            guard lx >= 0, lx < Double(w), ly >= 0, ly < Double(h) else { return nil }
            return (lx, ly, s.zPx, s.wavelengthNm, s.channelLabel, s.probability)
        }

        let dzStr = source.spacingZUm.map { String(format: "%.3f µm Z-step", $0) } ?? "Z uncalibrated"
        let sub = "\(w)×\(h)×\(source.sizeZ) · \(dzStr)"
        return CellZOrthoVolume(
            title: title,
            subtitle: sub,
            sourceDescription: source.sourceDescription,
            cropX: x0, cropY: y0,
            width: w, height: h, sizeZ: source.sizeZ,
            physicalSizeXUm: source.physicalSizeXUm,
            physicalSizeYUm: source.physicalSizeYUm,
            spacingZUm: source.spacingZUm,
            zAspectRatio: source.zAspectRatio,
            channels: channels,
            maskCrop: maskCrop,
            highlightCellID: highlightCellID,
            localSpots: localSpots
        )
    }

    // MARK: - 3. Extract Oblique Line-Z Cross-Section (Along Arbitrary Ruler Line)

    /// Extracts an oblique 2D Line-Z cross-section along `(start → end)` in bundle coordinates,
    /// averaging across `lineWidthPx` perpendicular pixels at every Z plane!
    public static func extractLineZ(
        bundle: ChannelBundle,
        source: ZVolumeSource,
        startInBundle: CGPoint,
        endInBundle: CGPoint,
        lineWidthPx: Int = 1
    ) throws -> LineZCrossSection {
        guard source.sizeZ > 1 else {
            throw FieldglassError.fileUnreadable(source.fileURL, "Line-Z extraction requires a multi-Z stack (found \(source.sizeZ) Z plane).")
        }
        let scaleX = source.coordinateScaleX
        let scaleY = source.coordinateScaleY
        let sx = Double(startInBundle.x) * scaleX - source.originOffsetX
        let sy = Double(startInBundle.y) * scaleY - source.originOffsetY
        let ex = Double(endInBundle.x) * scaleX - source.originOffsetX
        let ey = Double(endInBundle.y) * scaleY - source.originOffsetY

        let dx = ex - sx
        let dy = ey - sy
        let dist = max(1.0, (dx * dx + dy * dy).squareRoot())
        let steps = max(2, min(1024, Int(dist.rounded()) + 1))
        let avgScale = 0.5 * (scaleX + scaleY)
        let scaledLW = Int((Double(max(1, lineWidthPx)) * avgScale).rounded())
        let lw = max(1, min(51, scaledLW))
        let halfW = Double(lw - 1) * 0.5
        // Unit perpendicular normal
        let nx = -dy / dist
        let ny = dx / dist

        // Tight bounding box covering the line + perpendicular half-width so HDF5 reads only the needed patch!
        let pad = Int(ceil(halfW)) + 2
        let minX = max(0, min(source.width - 1, Int(floor(min(sx, ex))) - pad))
        let maxX = max(minX + 1, min(source.width, Int(ceil(max(sx, ex))) + pad + 1))
        let minY = max(0, min(source.height - 1, Int(floor(min(sy, ey))) - pad))
        let maxY = max(minY + 1, min(source.height, Int(ceil(max(sy, ey))) + pad + 1))
        let cropW = maxX - minX
        let cropH = maxY - minY

        let tIndex = max(0, bundle.stackDimensions?.currentT ?? 0)
        let rawVolumes = try readAllChannelsSubvolume(source: source, x: minX, y: minY, width: cropW, height: cropH, tIndex: tIndex)
        let chVols = buildChannelVolumes(rawVolumes: rawVolumes, source: source, bundle: bundle)

        // Precompute sample offsets in local crop coordinates
        var sampleCoords: [[(x: Int, y: Int)]] = []
        sampleCoords.reserveCapacity(steps)
        for i in 0..<steps {
            let t = steps > 1 ? Double(i) / Double(steps - 1) : 0
            let cx = sx + dx * t
            let cy = sy + dy * t
            var pts: [(Int, Int)] = []
            pts.reserveCapacity(lw)
            for k in 0..<lw {
                let off = Double(k) - halfW
                let px = Int((cx + nx * off).rounded(.down)) - minX
                let py = Int((cy + ny * off).rounded(.down)) - minY
                if px >= 0 && px < cropW && py >= 0 && py < cropH {
                    pts.append((px, py))
                }
            }
            if pts.isEmpty {
                let px = min(max(0, Int(cx.rounded(.down)) - minX), cropW - 1)
                let py = min(max(0, Int(cy.rounded(.down)) - minY), cropH - 1)
                pts.append((px, py))
            }
            sampleCoords.append(pts)
        }

        let depth = source.sizeZ
        let planeSize = cropW * cropH
        let slices: [LineZCrossSection.ChannelSlice] = chVols.map { ch in
            var out = [UInt16](repeating: 0, count: depth * steps)
            for z in 0..<depth {
                let zBase = z * planeSize
                let rowBase = z * steps
                for i in 0..<steps {
                    let pts = sampleCoords[i]
                    var sum = 0
                    for (px, py) in pts {
                        sum += Int(ch.voxels[zBase + py * cropW + px])
                    }
                    out[rowBase + i] = UInt16(clamping: sum / max(1, pts.count))
                }
            }
            return LineZCrossSection.ChannelSlice(
                id: ch.id, label: ch.label, wavelengthNm: ch.wavelengthNm,
                tint: ch.tint, lut: ch.lut, customLUTName: ch.customLUTName, customLUTPath: ch.customLUTPath,
                blackPoint: ch.blackPoint, whitePoint: ch.whitePoint,
                gamma: ch.gamma, isVisible: ch.isVisible,
                pixels: out
            )
        }

        let lengthUm: Double?
        if let pxUm = source.physicalSizeXUm, let pyUm = source.physicalSizeYUm ?? source.physicalSizeXUm {
            lengthUm = ((dx * pxUm) * (dx * pxUm) + (dy * pyUm) * (dy * pyUm)).squareRoot()
        } else {
            lengthUm = nil
        }
        let stepUm = lengthUm.map { $0 / Double(max(1, steps - 1)) }
        let aspect: Double = {
            guard let sUm = stepUm, let dz = source.spacingZUm, sUm > 0, dz > 0 else { return source.zAspectRatio }
            return min(max(dz / sUm, 0.5), 8.0)
        }()

        let lenLabel = lengthUm.map { String(format: "%.1f µm", $0) } ?? "\(steps) px"
        return LineZCrossSection(
            title: "Oblique Line-Z Cross-Section · \(lenLabel) × \(depth) Z (width \(lw) px)",
            sourceDescription: source.sourceDescription,
            lengthPx: steps,
            lineWidthPx: lw,
            sizeZ: depth,
            lengthUm: lengthUm,
            physicalStepUm: stepUm,
            spacingZUm: source.spacingZUm,
            zAspectRatio: aspect,
            channels: slices
        )
    }

    // MARK: - 4. Cutout-Local Smart Brightness & Fast RGBA Rendering for XY / XZ / YZ & Line-Z

    /// Computes a deterministic, background-suppressing Smart Brightness window strictly on a 3D cutout's
    /// actual voxels (`voxels`), so dim or mostly empty regions reveal hidden signal without affecting the main image.
    public static func smartCutoutWindow(for voxels: [UInt16]) -> (black: UInt16, white: UInt16, gamma: Float) {
        guard !voxels.isEmpty else { return (0, 65535, 1.0) }
        let stats = HistogramMath.computeStats(pixels: voxels)
        return HistogramMath.smartFluorescenceWindow(pixels: voxels, stats: stats)
    }

    /// Computes a local 1–99% percentile stretch strictly on a 3D cutout's voxels.
    public static func percentileCutoutWindow(for voxels: [UInt16]) -> (black: UInt16, white: UInt16, gamma: Float) {
        guard !voxels.isEmpty else { return (0, 65535, 1.0) }
        let stats = HistogramMath.computeStats(pixels: voxels)
        let w = HistogramMath.defaultWindow(for: stats)
        return (w.black, max(w.white, w.black &+ 1), 1.0)
    }

    @inline(__always)
    private static func blendChannel(_ rgb: SIMD3<Float>, into accum: inout SIMD3<Float>, mode: ZMergeMode) {
        let c = SIMD3<Float>(min(max(rgb.x, 0), 1), min(max(rgb.y, 0), 1), min(max(rgb.z, 0), 1))
        switch mode {
        case .additive:
            accum = SIMD3(min(1, accum.x + c.x), min(1, accum.y + c.y), min(1, accum.z + c.z))
        case .screen:
            accum = SIMD3(
                1 - (1 - accum.x) * (1 - c.x),
                1 - (1 - accum.y) * (1 - c.y),
                1 - (1 - accum.z) * (1 - c.z)
            )
        case .maxBlend:
            accum = SIMD3(max(accum.x, c.x), max(accum.y, c.y), max(accum.z, c.z))
        }
    }

    public static func renderXY(
        volume: CellZOrthoVolume,
        zIndex: Int,
        mip: Bool,
        visibleChannelIDs: Set<Int>,
        displayOverrides: [Int: ZChannelDisplayOverride] = [:],
        mergeMode: ZMergeMode = .additive,
        globalGamma: Float = 1.0
    ) -> CGImage? {
        let w = volume.width, h = volume.height, planeSize = w * h
        let zClamped = min(max(0, zIndex), max(0, volume.sizeZ - 1))
        var accum = [SIMD3<Float>](repeating: .zero, count: planeSize)
        let gMult = max(0.2, min(globalGamma, 4.0))
        let visibleChannels = volume.channels.filter { visibleChannelIDs.contains($0.id) }
        var invCount = 0

        for ch in visibleChannels {
            let ov = displayOverrides[ch.id]
            let black = ov?.blackPoint ?? ch.blackPoint
            let white = max(ov?.whitePoint ?? ch.whitePoint, black &+ 1)
            let lo = Float(black)
            let invSpan = 1.0 / Float(max(1, Int(white) - Int(black)))
            let g = max(0.05, (ov?.gamma ?? ch.gamma) * gMult)
            let tint = ov?.tint ?? ch.tint
            let lut = ov?.lut ?? ch.lut
            let customName = ov != nil ? ov?.customLUTName : ch.customLUTName
            let customPath = ov != nil ? ov?.customLUTPath : ch.customLUTPath
            let customLUT = resolveCustomLUT(name: customName, path: customPath)
            if customLUT == nil && lut == .invertedGray { invCount += 1 }
            let evalLUT: ChannelLUT = (customLUT == nil && lut == .invertedGray) ? .grayscale : lut
            for idx in 0..<planeSize {
                let raw: UInt16
                if mip {
                    var best: UInt16 = 0
                    for z in 0..<volume.sizeZ {
                        let v = ch.voxels[z * planeSize + idx]
                        if v > best { best = v }
                    }
                    raw = best
                } else {
                    raw = ch.voxels[zClamped * planeSize + idx]
                }
                let t = pow(min(max((Float(raw) - lo) * invSpan, 0), 1), g)
                let rgb = evaluateColor(t: t, lut: evalLUT, tint: tint, customLUT: customLUT)
                blendChannel(rgb, into: &accum[idx], mode: mergeMode)
            }
        }
        if !visibleChannels.isEmpty && invCount == visibleChannels.count {
            for idx in 0..<planeSize {
                accum[idx] = SIMD3(1 - min(max(accum[idx].x, 0), 1),
                                   1 - min(max(accum[idx].y, 0), 1),
                                   1 - min(max(accum[idx].z, 0), 1))
            }
        }
        return makeCGImage(accum: accum, width: w, height: h)
    }

    /// Renders XZ cross-section (`width × sizeZ`, top = Z 0, bottom = Z N-1) at horizontal row `yIndex`.
    public static func renderXZ(
        volume: CellZOrthoVolume,
        yIndex: Int,
        mip: Bool,
        visibleChannelIDs: Set<Int>,
        displayOverrides: [Int: ZChannelDisplayOverride] = [:],
        mergeMode: ZMergeMode = .additive,
        globalGamma: Float = 1.0
    ) -> CGImage? {
        let w = volume.width, h = volume.height, d = volume.sizeZ, planeSize = w * h
        let yClamped = min(max(0, yIndex), max(0, h - 1))
        var accum = [SIMD3<Float>](repeating: .zero, count: w * d)
        let gMult = max(0.2, min(globalGamma, 4.0))
        let visibleChannels = volume.channels.filter { visibleChannelIDs.contains($0.id) }
        var invCount = 0

        for ch in visibleChannels {
            let ov = displayOverrides[ch.id]
            let black = ov?.blackPoint ?? ch.blackPoint
            let white = max(ov?.whitePoint ?? ch.whitePoint, black &+ 1)
            let lo = Float(black)
            let invSpan = 1.0 / Float(max(1, Int(white) - Int(black)))
            let g = max(0.05, (ov?.gamma ?? ch.gamma) * gMult)
            let tint = ov?.tint ?? ch.tint
            let lut = ov?.lut ?? ch.lut
            let customName = ov != nil ? ov?.customLUTName : ch.customLUTName
            let customPath = ov != nil ? ov?.customLUTPath : ch.customLUTPath
            let customLUT = resolveCustomLUT(name: customName, path: customPath)
            if customLUT == nil && lut == .invertedGray { invCount += 1 }
            let evalLUT: ChannelLUT = (customLUT == nil && lut == .invertedGray) ? .grayscale : lut
            for z in 0..<d {
                let zBase = z * planeSize
                for x in 0..<w {
                    let raw: UInt16
                    if mip {
                        var best: UInt16 = 0
                        for y in 0..<h {
                            let v = ch.voxels[zBase + y * w + x]
                            if v > best { best = v }
                        }
                        raw = best
                    } else {
                        raw = ch.voxels[zBase + yClamped * w + x]
                    }
                    let t = pow(min(max((Float(raw) - lo) * invSpan, 0), 1), g)
                    let rgb = evaluateColor(t: t, lut: evalLUT, tint: tint, customLUT: customLUT)
                    blendChannel(rgb, into: &accum[z * w + x], mode: mergeMode)
                }
            }
        }
        if !visibleChannels.isEmpty && invCount == visibleChannels.count {
            for idx in 0..<(w * d) {
                accum[idx] = SIMD3(1 - min(max(accum[idx].x, 0), 1),
                                   1 - min(max(accum[idx].y, 0), 1),
                                   1 - min(max(accum[idx].z, 0), 1))
            }
        }
        return makeCGImage(accum: accum, width: w, height: d)
    }

    /// Renders YZ cross-section (`sizeZ × height`, left = Z 0, right = Z N-1) at vertical column `xIndex`.
    public static func renderYZ(
        volume: CellZOrthoVolume,
        xIndex: Int,
        mip: Bool,
        visibleChannelIDs: Set<Int>,
        displayOverrides: [Int: ZChannelDisplayOverride] = [:],
        mergeMode: ZMergeMode = .additive,
        globalGamma: Float = 1.0
    ) -> CGImage? {
        let w = volume.width, h = volume.height, d = volume.sizeZ, planeSize = w * h
        let xClamped = min(max(0, xIndex), max(0, w - 1))
        var accum = [SIMD3<Float>](repeating: .zero, count: d * h)
        let gMult = max(0.2, min(globalGamma, 4.0))
        let visibleChannels = volume.channels.filter { visibleChannelIDs.contains($0.id) }
        var invCount = 0

        for ch in visibleChannels {
            let ov = displayOverrides[ch.id]
            let black = ov?.blackPoint ?? ch.blackPoint
            let white = max(ov?.whitePoint ?? ch.whitePoint, black &+ 1)
            let lo = Float(black)
            let invSpan = 1.0 / Float(max(1, Int(white) - Int(black)))
            let g = max(0.05, (ov?.gamma ?? ch.gamma) * gMult)
            let tint = ov?.tint ?? ch.tint
            let lut = ov?.lut ?? ch.lut
            let customName = ov != nil ? ov?.customLUTName : ch.customLUTName
            let customPath = ov != nil ? ov?.customLUTPath : ch.customLUTPath
            let customLUT = resolveCustomLUT(name: customName, path: customPath)
            if customLUT == nil && lut == .invertedGray { invCount += 1 }
            let evalLUT: ChannelLUT = (customLUT == nil && lut == .invertedGray) ? .grayscale : lut
            for y in 0..<h {
                for z in 0..<d {
                    let zBase = z * planeSize
                    let raw: UInt16
                    if mip {
                        var best: UInt16 = 0
                        for x in 0..<w {
                            let v = ch.voxels[zBase + y * w + x]
                            if v > best { best = v }
                        }
                        raw = best
                    } else {
                        raw = ch.voxels[zBase + y * w + xClamped]
                    }
                    let t = pow(min(max((Float(raw) - lo) * invSpan, 0), 1), g)
                    let rgb = evaluateColor(t: t, lut: evalLUT, tint: tint, customLUT: customLUT)
                    blendChannel(rgb, into: &accum[y * d + z], mode: mergeMode)
                }
            }
        }
        if !visibleChannels.isEmpty && invCount == visibleChannels.count {
            for idx in 0..<(d * h) {
                accum[idx] = SIMD3(1 - min(max(accum[idx].x, 0), 1),
                                   1 - min(max(accum[idx].y, 0), 1),
                                   1 - min(max(accum[idx].z, 0), 1))
            }
        }
        return makeCGImage(accum: accum, width: d, height: h)
    }

    /// Renders an Oblique Line-Z cross-section (`lengthPx × sizeZ`) for `visibleChannelIDs` (or a single channel).
    public static func renderLineZ(
        section: LineZCrossSection,
        visibleChannelIDs: Set<Int>,
        displayOverrides: [Int: ZChannelDisplayOverride] = [:],
        mergeMode: ZMergeMode = .additive,
        globalGamma: Float = 1.0
    ) -> CGImage? {
        let w = section.lengthPx, h = section.sizeZ
        guard w > 0, h > 0 else { return nil }
        var accum = [SIMD3<Float>](repeating: .zero, count: w * h)
        let gMult = max(0.2, min(globalGamma, 4.0))
        let visibleChannels = section.channels.filter { visibleChannelIDs.contains($0.id) }
        var invCount = 0

        for ch in visibleChannels {
            let ov = displayOverrides[ch.id]
            let black = ov?.blackPoint ?? ch.blackPoint
            let white = max(ov?.whitePoint ?? ch.whitePoint, black &+ 1)
            let lo = Float(black)
            let invSpan = 1.0 / Float(max(1, Int(white) - Int(black)))
            let g = max(0.05, (ov?.gamma ?? ch.gamma) * gMult)
            let tint = ov?.tint ?? ch.tint
            let lut = ov?.lut ?? ch.lut
            let customName = ov != nil ? ov?.customLUTName : ch.customLUTName
            let customPath = ov != nil ? ov?.customLUTPath : ch.customLUTPath
            let customLUT = resolveCustomLUT(name: customName, path: customPath)
            if customLUT == nil && lut == .invertedGray { invCount += 1 }
            let evalLUT: ChannelLUT = (customLUT == nil && lut == .invertedGray) ? .grayscale : lut
            for idx in 0..<(w * h) {
                let t = pow(min(max((Float(ch.pixels[idx]) - lo) * invSpan, 0), 1), g)
                let rgb = evaluateColor(t: t, lut: evalLUT, tint: tint, customLUT: customLUT)
                blendChannel(rgb, into: &accum[idx], mode: mergeMode)
            }
        }
        if !visibleChannels.isEmpty && invCount == visibleChannels.count {
            for idx in 0..<(w * h) {
                accum[idx] = SIMD3(1 - min(max(accum[idx].x, 0), 1),
                                   1 - min(max(accum[idx].y, 0), 1),
                                   1 - min(max(accum[idx].z, 0), 1))
            }
        }
        return makeCGImage(accum: accum, width: w, height: h)
    }

    private static func makeCGImage(accum: [SIMD3<Float>], width: Int, height: Int) -> CGImage? {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let c = accum[i]
            let p = i * 4
            rgba[p]     = UInt8(min(255, max(0, Int((c.x * 255).rounded()))))
            rgba[p + 1] = UInt8(min(255, max(0, Int((c.y * 255).rounded()))))
            rgba[p + 2] = UInt8(min(255, max(0, Int((c.z * 255).rounded()))))
        }
        return makeCGImage(rgba: rgba, width: width, height: height)
    }

    /// Computes a generous, centered, square bounding box containing the FULL segmented cell `cellID` inside `maskPlane`,
    /// scaling padding proportionally (`max(padPx, 45% of max cell dimension)`) so the whole cell + surrounding context
    /// sits centered in XY with zero awkward cropping.
    public static func cellBoundingRect(in mask: TIFFPlane, cellID: UInt16, padPx: Int = 40) -> CGRect? {
        guard cellID > 0 else { return nil }
        let w = mask.width, h = mask.height
        var minX = w, maxX = -1, minY = h, maxY = -1
        for y in 0..<h {
            let row = y * w
            for x in 0..<w {
                if mask.pixels[row + x] == cellID {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let cellW = maxX - minX + 1
        let cellH = maxY - minY + 1
        let dynamicPad = max(padPx, Int((Double(max(cellW, cellH)) * 0.45).rounded()))
        let side = min(max(cellW, cellH) + dynamicPad * 2, max(w, h))
        let cx = Double(minX + maxX + 1) * 0.5
        let cy = Double(minY + maxY + 1) * 0.5
        let half = Double(side) * 0.5
        var x0 = Int(floor(cx - half))
        var y0 = Int(floor(cy - half))
        var x1 = x0 + side
        var y1 = y0 + side
        // Keep full cell inside bounds when near an image border without shrinking the opposite margin unnecessarily
        if x0 < 0 { x1 = min(w, x1 - x0); x0 = 0 }
        if y0 < 0 { y1 = min(h, y1 - y0); y0 = 0 }
        if x1 > w { x0 = max(0, x0 - (x1 - w)); x1 = w }
        if y1 > h { y0 = max(0, y0 - (y1 - h)); y1 = h }
        // Guarantee the cell's full [minX..maxX, minY..maxY] is ALWAYS contained!
        x0 = min(x0, minX); y0 = min(y0, minY)
        x1 = max(x1, min(w, maxX + 1)); y1 = max(y1, min(h, maxY + 1))
        return CGRect(x: x0, y: y0, width: max(1, x1 - x0), height: max(1, y1 - y0))
    }

    // MARK: - Private helpers

    private static func readAllChannelsSubvolume(
        source: ZVolumeSource,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        tIndex: Int = 0
    ) throws -> [[UInt16]] {
        switch source.backend {
        case .ims(let idx):
            let clampedT = min(max(0, tIndex), max(0, idx.sizeT - 1))
            return try (0..<idx.sizeC).map { c in
                try IMSReader.readSubvolume(index: idx, channel: c, x: x, y: y, width: width, height: height, tIndex: clampedT)
            }
        case .tiffStack(let urls, let sizeC, let sizeZ, _, _):
            let planeSize = width * height
            var result = Array(repeating: [UInt16](repeating: 0, count: sizeZ * planeSize), count: sizeC)
            if urls.count == 1 {
                let idx = try TIFFReader.inspectStack(url: urls[0])
                let clampedT = min(max(0, tIndex), max(0, idx.sizeT - 1))
                for z in 0..<sizeZ {
                    let dims = StackDimensions(sizeC: idx.sizeC, sizeZ: idx.sizeZ, sizeT: idx.sizeT,
                                               currentZ: z, currentT: clampedT, spacingZUm: idx.spacingZUm, isMIP: false)
                    try TIFFReader.withReader(index: idx, dims: dims) { read in
                        for c in 0..<min(sizeC, idx.sizeC) {
                            let plane = try read(c)
                            copyCrop(from: plane, x: x, y: y, width: width, height: height, into: &result[c], zOffset: z * planeSize)
                        }
                    }
                }
            } else {
                for (c, u) in urls.prefix(sizeC).enumerated() {
                    let idx = try TIFFReader.inspectStack(url: u)
                    let clampedT = min(max(0, tIndex), max(0, idx.sizeT - 1))
                    for z in 0..<min(sizeZ, idx.sizeZ) {
                        let dims = StackDimensions(sizeC: 1, sizeZ: idx.sizeZ, sizeT: idx.sizeT,
                                                   currentZ: z, currentT: clampedT, spacingZUm: idx.spacingZUm, isMIP: false)
                        try TIFFReader.withReader(index: idx, dims: dims) { read in
                            let plane = try read(0)
                            copyCrop(from: plane, x: x, y: y, width: width, height: height, into: &result[c], zOffset: z * planeSize)
                        }
                    }
                }
            }
            return result
        }
    }

    private static func copyCrop(from plane: TIFFPlane, x: Int, y: Int, width: Int, height: Int, into dest: inout [UInt16], zOffset: Int) {
        let pw = plane.width
        for dy in 0..<height {
            let sy = y + dy
            guard sy >= 0, sy < plane.height else { continue }
            let srcRow = sy * pw + x
            let dstRow = zOffset + dy * width
            for dx in 0..<width {
                if x + dx < pw { dest[dstRow + dx] = plane.pixels[srcRow + dx] }
            }
        }
    }

    private static func buildChannelVolumes(
        rawVolumes: [[UInt16]],
        source: ZVolumeSource,
        bundle: ChannelBundle
    ) -> [CellZOrthoVolume.ChannelVolume] {
        // Check if 3-channel 405+488+637 so far-red renders Magenta cleanly
        let presentNm = Set(source.channelWavelengths.compactMap { $0 })
        let farRedMagenta = presentNm.contains(405) && presentNm.contains(488) && !presentNm.contains(561) && !presentNm.contains(594)

        return rawVolumes.enumerated().map { idx, voxels in
            let nm = idx < source.channelWavelengths.count ? source.channelWavelengths[idx] : nil
            let label = idx < source.channelLabels.count ? source.channelLabels[idx] : "Channel \(idx + 1)"
            let matched: LoadedChannel? = {
                if let nm, let byNm = bundle.channels.first(where: { $0.wavelengthNm == nm }) {
                    return byNm
                }
                if idx < bundle.channels.count {
                    let cand = bundle.channels[idx]
                    if nm == nil || cand.wavelengthNm == nil || cand.wavelengthNm == nm {
                        return cand
                    }
                }
                return nil
            }()

            // Use the main window's exact overall-image B/W when viewing the same 3D stack.
            // When mapping from a 2D processed/stitched TIFF back into raw `.ims`, sample the full-FOV
            // pyramid overview plane (< 0.5 ms) so an empty cutout starts at the honest overall-image brightness
            // (and clicking "Smart (Cutout)" stretches strictly to the cutout's voxels!).
            let isSameOpen = bundle.stackDimensions?.sizeZ == source.sizeZ
            let bw: (UInt16, UInt16)
            if isSameOpen, let m = matched {
                bw = (m.display.blackPoint, max(m.display.whitePoint, m.display.blackPoint &+ 1))
            } else if case .ims(let imsIdx) = source.backend,
                      let overviewPlane = try? IMSReader.readPyramidPreviewPlane(index: imsIdx, channel: idx, targetMaxEdge: 256),
                      !overviewPlane.pixels.isEmpty {
                let stats = HistogramMath.computeStats(pixels: overviewPlane.pixels)
                let w = HistogramMath.defaultWindow(for: stats)
                bw = (w.black, max(w.white, w.black &+ 1))
            } else {
                let stats = HistogramMath.computeStats(pixels: voxels)
                let w = HistogramMath.defaultWindow(for: stats)
                bw = (w.black, max(w.white, w.black &+ 1))
            }
            let tint: ChannelTint
            if let m = matched {
                tint = m.display.tint
            } else if farRedMagenta, let nm, [637, 640, 647].contains(nm) {
                tint = .magenta
            } else {
                tint = ChannelLoader.defaultTint(forWavelengthNm: nm, fallbackIndex: idx)
            }
            return CellZOrthoVolume.ChannelVolume(
                id: idx,
                label: matched?.label ?? label,
                wavelengthNm: nm,
                tint: tint,
                lut: matched?.display.lut ?? .tint,
                customLUTName: matched?.display.customLUTName,
                customLUTPath: matched?.display.customLUTPath,
                blackPoint: bw.0,
                whitePoint: bw.1,
                gamma: matched?.display.gamma ?? 1.0,
                isVisible: matched?.display.isVisible ?? true,
                voxels: voxels
            )
        }
    }

    private static func bestContainingTile(
        in overlay: DIPSStitchOverlay,
        point: CGPoint,
        rect: CGRect? = nil,
        mosaicW: Int,
        mosaicH: Int
    ) -> DIPSStitchTile? {
        let mw = Double(max(1, mosaicW))
        let mh = Double(max(1, mosaicH))
        let nx = Double(point.x) / mw
        let ny = Double(point.y) / mh

        if let r = rect, r.width > 0, r.height > 0 {
            let nr = CGRect(x: Double(r.minX) / mw, y: Double(r.minY) / mh,
                            width: Double(r.width) / mw, height: Double(r.height) / mh)
            let targetArea = max(1e-12, Double(nr.width * nr.height))
            // Prefer the tile that contains the largest fraction of the FULL cell/ROI rect;
            // among tiles containing 100% of the rect, pick the one with the largest minimum edge margin!
            return overlay.tiles.max { a, b in
                let ra = CGRect(x: a.normX, y: a.normY, width: a.normW, height: a.normH)
                let rb = CGRect(x: b.normX, y: b.normY, width: b.normW, height: b.normH)
                let ia = ra.intersection(nr)
                let ib = rb.intersection(nr)
                let fracA = ia.isNull ? 0.0 : Double(ia.width * ia.height) / targetArea
                let fracB = ib.isNull ? 0.0 : Double(ib.width * ib.height) / targetArea
                if abs(fracA - fracB) > 0.005 { return fracA < fracB }
                let margA = min(min(nr.minX - ra.minX, ra.maxX - nr.maxX), min(nr.minY - ra.minY, ra.maxY - nr.maxY))
                let margB = min(min(nr.minX - rb.minX, rb.maxX - nr.maxX), min(nr.minY - rb.minY, rb.maxY - nr.maxY))
                return margA < margB
            }
        }

        // Point fallback: prefer tile whose center is closest among tiles containing `point`
        let containing = overlay.tiles.filter { t in
            nx >= t.normX && nx <= t.normX + t.normW && ny >= t.normY && ny <= t.normY + t.normH
        }
        let candidates = containing.isEmpty ? overlay.tiles : containing
        return candidates.min { a, b in
            let ax = a.normX + a.normW * 0.5 - nx, ay = a.normY + a.normH * 0.5 - ny
            let bx = b.normX + b.normW * 0.5 - nx, by = b.normY + b.normH * 0.5 - ny
            return (ax * ax + ay * ay) < (bx * bx + by * by)
        }
    }

    private static func findIMSFile(fieldID: Int?, in expRoot: URL, fm: FileManager) -> URL? {
        guard let items = try? fm.contentsOfDirectory(at: expRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return nil }
        let ims = items.filter { !$0.lastPathComponent.hasPrefix("._") && $0.pathExtension.lowercased() == "ims" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        if let fid = fieldID, let exact = ims.first(where: { ProcessCorrectionAnalyzer.extractFieldID(from: $0.lastPathComponent) == fid }) {
            return exact
        }
        return ims.count == 1 ? ims[0] : nil
    }

    private static func findMatchingStackTIFF(fieldID: Int?, in stackDir: URL) -> URL? {
        let subdirs = [
            stackDir.appendingPathComponent("_multichannel", isDirectory: true),
            stackDir.appendingPathComponent("_corrected/_multichannel", isDirectory: true),
            stackDir
        ]
        for dir in subdirs where DIPSFiles.isDirectory(dir) {
            let tiffs = DIPSFiles.imageTIFFs(dir)
            if let fid = fieldID, let match = tiffs.first(where: { ProcessCorrectionAnalyzer.extractFieldID(from: $0.lastPathComponent) == fid }) {
                return match
            }
            if let first = tiffs.first { return first }
        }
        return nil
    }

    private static func resolveCustomLUT(name: String?, path: String?) -> FijiLUT? {
        if let hit = FijiLUTLibrary.lookup(name: name, path: path) { return hit }
        if let path, !path.isEmpty { return FijiLUTLibrary.load(from: URL(fileURLWithPath: path)) }
        return nil
    }

    @inline(__always)
    private static func evaluateColor(t: Float, lut: ChannelLUT, tint: ChannelTint, customLUT: FijiLUT? = nil) -> SIMD3<Float> {
        if let customLUT {
            return customLUT.sample(t)
        }
        switch lut {
        case .tint: return SIMD3(tint.r * t, tint.g * t, tint.b * t)
        case .grayscale: return SIMD3(t, t, t)
        case .invertedGray: return SIMD3(1 - t, 1 - t, 1 - t)
        case .fire: return ChannelLUT.evaluateFire(t)
        case .viridis: return ChannelLUT.evaluateViridis(t)
        case .cyanHot: return ChannelLUT.evaluateCyanHot(t)
        }
    }

    private static func makeCGImage(rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }
}
