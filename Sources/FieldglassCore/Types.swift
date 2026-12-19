import Foundation

// MARK: - Core Errors

public enum FieldglassError: Error, LocalizedError, Sendable, Equatable {
    case fileUnreadable(URL, String)
    case invalidTIFFHeader(URL, String)
    case unsupportedTIFFFormat(URL, String)
    case truncatedTIFFData(URL, String)
    case emptyInput
    case dimensionMismatch(expectedWidth: Int, expectedHeight: Int, actualWidth: Int, actualHeight: Int, fileName: String)
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileUnreadable(let url, let detail):
            return "Could not read \(url.lastPathComponent): \(detail)"
        case .invalidTIFFHeader(let url, let detail):
            return "Invalid TIFF header in \(url.lastPathComponent): \(detail)"
        case .unsupportedTIFFFormat(let url, let detail):
            return "Unsupported TIFF format in \(url.lastPathComponent): \(detail)"
        case .truncatedTIFFData(let url, let detail):
            return "Truncated TIFF pixel data in \(url.lastPathComponent): \(detail)"
        case .emptyInput:
            return "No supported single-channel TIFF files were found."
        case .dimensionMismatch(let ew, let eh, let aw, let ah, let fileName):
            return "Dimension mismatch in \(fileName): expected \(ew)×\(eh), got \(aw)×\(ah)."
        case .exportFailed(let detail):
            return "Export failed: \(detail)"
        }
    }
}

// MARK: - TIFF Metadata & Plane

public struct TIFFMetadata: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let bitsPerSample: Int
    public let samplesPerPixel: Int
    public let compression: UInt16
    public let photometricInterpretation: UInt16
    public let isBigEndian: Bool
    public let ifdOffset: UInt64
    public let imageDescription: String?
    public let pageIndex: Int
    public let totalPages: Int
    public let channelName: String?
    public let omeColorRGBA: UInt32?
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let fileFormat: String?
    public let isFloat32Source: Bool
    public let floatMin: Float?
    public let floatMax: Float?

    public init(
        width: Int,
        height: Int,
        bitsPerSample: Int,
        samplesPerPixel: Int,
        compression: UInt16,
        photometricInterpretation: UInt16,
        isBigEndian: Bool,
        ifdOffset: UInt64,
        imageDescription: String?,
        pageIndex: Int = 0,
        totalPages: Int = 1,
        channelName: String? = nil,
        omeColorRGBA: UInt32? = nil,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        fileFormat: String? = nil,
        isFloat32Source: Bool = false,
        floatMin: Float? = nil,
        floatMax: Float? = nil
    ) {
        self.width = width
        self.height = height
        self.bitsPerSample = bitsPerSample
        self.samplesPerPixel = samplesPerPixel
        self.compression = compression
        self.photometricInterpretation = photometricInterpretation
        self.isBigEndian = isBigEndian
        self.ifdOffset = ifdOffset
        self.imageDescription = imageDescription
        self.pageIndex = pageIndex
        self.totalPages = totalPages
        self.channelName = channelName
        self.omeColorRGBA = omeColorRGBA
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.fileFormat = fileFormat
        self.isFloat32Source = isFloat32Source
        self.floatMin = floatMin
        self.floatMax = floatMax
    }

    public init(
        width: Int,
        height: Int,
        bitsPerSample: Int,
        samplesPerPixel: Int,
        compression: UInt16,
        photometricInterpretation: UInt16,
        isBigEndian: Bool,
        ifdOffset: UInt32,
        imageDescription: String?
    ) {
        self.init(
            width: width,
            height: height,
            bitsPerSample: bitsPerSample,
            samplesPerPixel: samplesPerPixel,
            compression: compression,
            photometricInterpretation: photometricInterpretation,
            isBigEndian: isBigEndian,
            ifdOffset: UInt64(ifdOffset),
            imageDescription: imageDescription
        )
    }
}

/// Decoded single-channel 16-bit grayscale image plane (row-major, top-to-bottom).
/// 8-bit grayscale TIFFs are promoted linearly to uint16 (`val * 257`) only if explicitly promoted,
/// or stored cleanly with `sourceBitsPerSample` preserved so the cursor readout remains truthful.
public struct TIFFPlane: Sendable, Equatable {
    public let url: URL
    public let metadata: TIFFMetadata
    /// Raw uint16 samples, count == `metadata.width * metadata.height`.
    public let pixels: [UInt16]

    public var width: Int { metadata.width }
    public var height: Int { metadata.height }

    public init(url: URL, metadata: TIFFMetadata, pixels: [UInt16]) {
        self.url = url
        self.metadata = metadata
        self.pixels = pixels
    }

    @inlinable
    public func sample(x: Int, y: Int) -> UInt16? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        return pixels[y * width + x]
    }
}

// MARK: - Histogram & Windowing Statistics

public struct ChannelStats: Sendable, Equatable {
    public let minValue: UInt16
    public let maxValue: UInt16
    public let p001: UInt16
    public let p01: UInt16
    public let median: UInt16
    public let p99: UInt16
    public let p999: UInt16
    public let clippedHighCount: Int
    public let zeroCount: Int
    public let totalPixels: Int
    /// 256-bin display histogram over `[0, 65535]`, normalized to `[0.0, 1.0]` (log-compressed).
    public let displayBins: [Float]
    /// Data-adaptive histogram domain `[adaptiveDomainMin, adaptiveDomainMax]` so low-range camera data
    /// (e.g. 500–2500 out of 65535) fills the histogram width with cleanly separable B/W handles.
    public let adaptiveDomainMin: UInt16
    public let adaptiveDomainMax: UInt16
    /// 256-bin log-scaled histogram over `[adaptiveDomainMin, adaptiveDomainMax]`.
    public let adaptiveBins: [Float]

    public var clippedHighFraction: Double {
        guard totalPixels > 0 else { return 0 }
        return Double(clippedHighCount) / Double(totalPixels)
    }

    public var hasClipWarning: Bool {
        clippedHighCount > 0
    }

    public init(
        minValue: UInt16,
        maxValue: UInt16,
        p001: UInt16,
        p01: UInt16,
        median: UInt16,
        p99: UInt16,
        p999: UInt16,
        clippedHighCount: Int,
        zeroCount: Int,
        totalPixels: Int,
        displayBins: [Float],
        adaptiveDomainMin: UInt16? = nil,
        adaptiveDomainMax: UInt16? = nil,
        adaptiveBins: [Float]? = nil
    ) {
        self.minValue = minValue
        self.maxValue = maxValue
        self.p001 = p001
        self.p01 = p01
        self.median = median
        self.p99 = p99
        self.p999 = p999
        self.clippedHighCount = clippedHighCount
        self.zeroCount = zeroCount
        self.totalPixels = totalPixels
        self.displayBins = displayBins
        self.adaptiveDomainMin = adaptiveDomainMin ?? 0
        self.adaptiveDomainMax = adaptiveDomainMax ?? 65535
        self.adaptiveBins = adaptiveBins ?? displayBins
    }
}

// MARK: - Color & Channel Display Configuration

public struct ChannelTint: Sendable, Equatable, Codable, Hashable {
    public var r: Float
    public var g: Float
    public var b: Float
    public var name: String

    public init(name: String, r: Float, g: Float, b: Float) {
        self.name = name
        self.r = r
        self.g = g
        self.b = b
    }

    public static let green   = ChannelTint(name: "Green",   r: 0.12, g: 0.96, b: 0.42)
    public static let magenta = ChannelTint(name: "Magenta", r: 0.98, g: 0.22, b: 0.78)
    public static let cyan    = ChannelTint(name: "Cyan",    r: 0.14, g: 0.88, b: 0.98)
    public static let yellow  = ChannelTint(name: "Yellow",  r: 0.98, g: 0.86, b: 0.20)
    public static let blue    = ChannelTint(name: "Blue",    r: 0.28, g: 0.56, b: 1.00)
    public static let orange  = ChannelTint(name: "Orange",  r: 1.00, g: 0.54, b: 0.16)
    public static let gray    = ChannelTint(name: "Gray",    r: 1.00, g: 1.00, b: 1.00)

    public static let presets: [ChannelTint] = [
        .green, .magenta, .cyan, .yellow, .blue, .orange, .gray
    ]
}

/// Scientific lookup-table rendering mode for a fluorescence channel.
public enum ChannelLUT: String, CaseIterable, Sendable, Equatable, Codable, Hashable {
    /// Additive wavelength RGB tint (default for multichannel compositing).
    case tint
    /// Pure luminance grayscale (microscopy morphology standard).
    case grayscale
    /// Perceptually uniform Inferno/Fire heatmap (reveals faint signal & background gradients).
    case fire
    /// Perceptually uniform Viridis colormap (colorblind-safe scientific standard).
    case viridis
    /// Fiji Cyan Hot ramp (obsidian → deep teal → bright cyan → white peaks).
    case cyanHot
    /// Inverted grayscale (black signal on white background for publication inspection).
    case invertedGray

    public var shortLabel: String {
        switch self {
        case .tint: return "Tint"
        case .grayscale: return "Gray"
        case .fire: return "Fire"
        case .viridis: return "Viridis"
        case .cyanHot: return "Cyan"
        case .invertedGray: return "Inv"
        }
    }

    public var gpuCode: UInt32 {
        switch self {
        case .tint: return 0
        case .grayscale: return 1
        case .fire: return 2
        case .invertedGray: return 3
        case .viridis: return 4
        case .cyanHot: return 5
        }
    }

    /// 6-stop perceptually uniform Inferno/Fire colormap matching the Metal shader exactly.
    @inlinable
    public static func evaluateFire(_ t: Float) -> SIMD3<Float> {
        evaluateRamp(t, stops: [
            SIMD3(0.001, 0.000, 0.014),
            SIMD3(0.258, 0.039, 0.406),
            SIMD3(0.578, 0.148, 0.404),
            SIMD3(0.865, 0.317, 0.226),
            SIMD3(0.988, 0.645, 0.040),
            SIMD3(0.988, 0.998, 0.645),
        ])
    }

    /// 6-stop perceptually uniform Viridis colormap matching the Metal shader exactly.
    @inlinable
    public static func evaluateViridis(_ t: Float) -> SIMD3<Float> {
        evaluateRamp(t, stops: [
            SIMD3(0.267, 0.005, 0.329),
            SIMD3(0.254, 0.265, 0.530),
            SIMD3(0.164, 0.471, 0.558),
            SIMD3(0.135, 0.659, 0.518),
            SIMD3(0.478, 0.821, 0.318),
            SIMD3(0.993, 0.906, 0.144),
        ])
    }

    /// 6-stop Cyan Hot colormap matching the Metal shader exactly.
    @inlinable
    public static func evaluateCyanHot(_ t: Float) -> SIMD3<Float> {
        evaluateRamp(t, stops: [
            SIMD3(0.000, 0.000, 0.000),
            SIMD3(0.000, 0.180, 0.320),
            SIMD3(0.000, 0.480, 0.680),
            SIMD3(0.050, 0.800, 0.920),
            SIMD3(0.520, 0.960, 1.000),
            SIMD3(1.000, 1.000, 1.000),
        ])
    }

    @inlinable
    public static func evaluateRamp(_ t: Float, stops: [SIMD3<Float>]) -> SIMD3<Float> {
        let clamped = min(max(t, 0), 1)
        let scaled = clamped * Float(stops.count - 1)
        let lo = min(Int(scaled), stops.count - 2)
        let frac = scaled - Float(lo)
        return stops[lo] * (1 - frac) + stops[lo + 1] * frac
    }
}

// MARK: - Calibrated Scale Bar Math (shared by GPU canvas overlay & PNG export)

public struct ScaleBarSpec: Sendable, Equatable {
    public let lengthUm: Double
    public let lengthImagePixels: Double
    public let lengthDisplayPixels: Double
    public let label: String

    public init(lengthUm: Double, lengthImagePixels: Double, lengthDisplayPixels: Double, label: String) {
        self.lengthUm = lengthUm
        self.lengthImagePixels = lengthImagePixels
        self.lengthDisplayPixels = lengthDisplayPixels
        self.label = label
    }
}

public enum ScaleBarMath {
    private static let candidatesUm: [Double] = [0.5, 1, 2, 5, 10, 20, 50, 100, 200, 500, 1000, 2000, 5000]

    /// Computes a clean rounded scale bar (1/2/5 × 10^n µm or mm) when real XY calibration exists.
    /// - Parameters:
    ///   - viewportWidthPx: Available viewport width in the same pixel/point coordinate space as `scalePxPerImagePx`.
    ///   - scalePxPerImagePx: Display pixels (or points) per image pixel.
    ///   - physicalSizeXUm: Physical µm per image pixel along X.
    public static func compute(
        viewportWidthPx: Double,
        scalePxPerImagePx: Double,
        physicalSizeXUm: Double?,
        maxFraction: Double = 0.18,
        minDisplayPx: Double = 32
    ) -> ScaleBarSpec? {
        guard let umPerPx = physicalSizeXUm,
              umPerPx.isFinite, umPerPx > 0,
              viewportWidthPx.isFinite, viewportWidthPx > 0,
              scalePxPerImagePx.isFinite, scalePxPerImagePx > 0 else { return nil }
        let maxDisplayPx = viewportWidthPx * maxFraction
        let maxUm = (maxDisplayPx / scalePxPerImagePx) * umPerPx
        var chosen = candidatesUm.last { $0 <= maxUm }
        if let c = chosen {
            let dispPx = (c / umPerPx) * scalePxPerImagePx
            if dispPx < minDisplayPx { chosen = nil }
        }
        if chosen == nil {
            let fallback = candidatesUm.first { (($0 / umPerPx) * scalePxPerImagePx) >= minDisplayPx }
            if let f = fallback, (f / umPerPx) * scalePxPerImagePx <= viewportWidthPx * 0.35 {
                chosen = f
            }
        }
        guard let um = chosen else { return nil }
        let imgPx = um / umPerPx
        let dispPx = imgPx * scalePxPerImagePx
        let label: String
        if um >= 1000 {
            let mm = um / 1000
            label = mm == floor(mm) ? "\(Int(mm)) mm" : String(format: "%.1f mm", mm)
        } else if um < 1 {
            label = String(format: "%.1f µm", um)
        } else {
            label = "\(Int(um.rounded())) µm"
        }
        return ScaleBarSpec(lengthUm: um, lengthImagePixels: imgPx, lengthDisplayPixels: dispPx, label: label)
    }
}

public struct ChannelDisplaySettings: Sendable, Equatable {
    public var blackPoint: UInt16
    public var whitePoint: UInt16
    public var gamma: Float
    public var tint: ChannelTint
    public var lut: ChannelLUT
    public var isVisible: Bool

    public init(
        blackPoint: UInt16,
        whitePoint: UInt16,
        gamma: Float = 1.0,
        tint: ChannelTint,
        lut: ChannelLUT = .tint,
        isVisible: Bool = true
    ) {
        self.blackPoint = blackPoint
        self.whitePoint = whitePoint
        self.gamma = gamma
        self.tint = tint
        self.lut = lut
        self.isVisible = isVisible
    }

    /// True if the current white point sits at or above the uint16 saturation ceiling (65535)
    /// OR if the underlying channel has saturated pixels and whitePoint clips into them.
    public var isWhiteAtCeiling: Bool {
        whitePoint >= 65535
    }
}

public struct LoadedChannel: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let index: Int
    public let label: String
    public let wavelengthNm: Int?
    public let plane: TIFFPlane
    public let stats: ChannelStats
    public let rawSiblingURL: URL?
    public let rawPlane: TIFFPlane?
    public var display: ChannelDisplaySettings

    public var hasMatchingRawSibling: Bool {
        rawPlane != nil
    }

    public init(
        id: UUID = UUID(),
        index: Int,
        label: String,
        wavelengthNm: Int?,
        plane: TIFFPlane,
        stats: ChannelStats,
        rawSiblingURL: URL?,
        rawPlane: TIFFPlane?,
        display: ChannelDisplaySettings
    ) {
        self.id = id
        self.index = index
        self.label = label
        self.wavelengthNm = wavelengthNm
        self.plane = plane
        self.stats = stats
        self.rawSiblingURL = rawSiblingURL
        self.rawPlane = rawPlane
        self.display = display
    }
}

public struct StackDimensions: Sendable, Equatable {
    public let sizeC: Int
    public let sizeZ: Int
    public let sizeT: Int
    public let currentZ: Int
    public let currentT: Int
    public let spacingZUm: Double?
    /// True when the displayed planes are a computed Max Intensity Projection across all Z slices.
    public let isMIP: Bool

    public var hasZ: Bool { sizeZ > 1 }
    public var hasT: Bool { sizeT > 1 }

    public init(
        sizeC: Int,
        sizeZ: Int,
        sizeT: Int,
        currentZ: Int = 0,
        currentT: Int = 0,
        spacingZUm: Double? = nil,
        isMIP: Bool = false
    ) {
        self.sizeC = max(1, sizeC)
        self.sizeZ = max(1, sizeZ)
        self.sizeT = max(1, sizeT)
        self.currentZ = min(max(0, currentZ), max(0, sizeZ - 1))
        self.currentT = min(max(0, currentT), max(0, sizeT - 1))
        self.spacingZUm = spacingZUm
        self.isMIP = isMIP
    }
}

public struct DIPSStageEntry: Identifiable, Sendable, Equatable, Hashable {
    public var id: String { token }
    /// Canonical DIPS stage token, e.g. "_uncorrected", "_corrected", "_denoised", "_registered", "_illumination", "_raw".
    public let token: String
    /// Human label, e.g. "Uncorrected", "Corrected", "Denoised".
    public let displayName: String
    /// Matching file URLs (1 or more channels) for this exact FOV in this stage.
    public let urls: [URL]
    public let isCurrent: Bool

    public init(token: String, displayName: String, urls: [URL], isCurrent: Bool) {
        self.token = token
        self.displayName = displayName
        self.urls = urls
        self.isCurrent = isCurrent
    }
}

public struct DIPSMetadataSummary: Sendable, Equatable {
    public let projectionMethod: String?
    public let stageName: String?
    public let objective: String?
    public let camera: String?
    public let binning: String?
    public let resolutionXUm: Double?
    public let resolutionYUm: Double?
    public let resolutionZUm: Double?
    public let stitchGrid: String?
    public let stitchStrategy: String?
    public let stitchQuality: String?
    public let denoiseQCSeverity: String?
    public let denoiseQCDetail: String?
    public let tiffFormat: String?

    public init(
        projectionMethod: String? = nil,
        stageName: String? = nil,
        objective: String? = nil,
        camera: String? = nil,
        binning: String? = nil,
        resolutionXUm: Double? = nil,
        resolutionYUm: Double? = nil,
        resolutionZUm: Double? = nil,
        stitchGrid: String? = nil,
        stitchStrategy: String? = nil,
        stitchQuality: String? = nil,
        denoiseQCSeverity: String? = nil,
        denoiseQCDetail: String? = nil,
        tiffFormat: String? = nil
    ) {
        self.projectionMethod = projectionMethod
        self.stageName = stageName
        self.objective = objective
        self.camera = camera
        self.binning = binning
        self.resolutionXUm = resolutionXUm
        self.resolutionYUm = resolutionYUm
        self.resolutionZUm = resolutionZUm
        self.stitchGrid = stitchGrid
        self.stitchStrategy = stitchStrategy
        self.stitchQuality = stitchQuality
        self.denoiseQCSeverity = denoiseQCSeverity
        self.denoiseQCDetail = denoiseQCDetail
        self.tiffFormat = tiffFormat
    }
}

// MARK: - Deep DIPS Pipeline, Stitching Seam QC, Per-Cell Stats & Step Runner

public enum DIPSStepID: String, CaseIterable, Sendable, Equatable, Codable, Hashable {
    case rawIMS
    case process
    case denoise
    case stitch
    case segment
    case stats

    public var label: String {
        switch self {
        case .rawIMS: return "IMS"
        case .process: return "Process"
        case .denoise: return "Denoise"
        case .stitch: return "Stitch"
        case .segment: return "Segment"
        case .stats: return "Stats"
        }
    }
}

public struct DIPSPipelineStep: Identifiable, Sendable, Equatable {
    public var id: DIPSStepID { step }
    public let step: DIPSStepID
    public let isPresent: Bool
    public let isCurrent: Bool
    /// Short status chip, e.g. "9 .ims", "MaxProj", "QC warn", "3×3 · 12/12", "98 cells", "CSV".
    public let badge: String?
    /// Target file(s) to open in Fieldglass when clicking this step pill (empty if not yet generated).
    public let openURLs: [URL]
    /// Optional auxiliary folder or report file (e.g. CSV path for Stats).
    public let detailPath: URL?

    public init(
        step: DIPSStepID,
        isPresent: Bool,
        isCurrent: Bool,
        badge: String? = nil,
        openURLs: [URL] = [],
        detailPath: URL? = nil
    ) {
        self.step = step
        self.isPresent = isPresent
        self.isCurrent = isCurrent
        self.badge = badge
        self.openURLs = openURLs
        self.detailPath = detailPath
    }
}

public struct DIPSDatasetOverview: Sendable, Equatable {
    public let experimentRoot: URL
    public let projectionRoot: URL?
    public let experimentName: String
    public let experimentYAMLURL: URL?
    public let steps: [DIPSPipelineStep]
    /// Optional target names from `experiment.yaml`, e.g. `405: "DAPI"`, `488: "C23"`.
    public let experimentChannelTargets: [Int: String]

    public init(
        experimentRoot: URL,
        projectionRoot: URL? = nil,
        experimentName: String,
        experimentYAMLURL: URL? = nil,
        steps: [DIPSPipelineStep],
        experimentChannelTargets: [Int: String] = [:]
    ) {
        self.experimentRoot = experimentRoot
        self.projectionRoot = projectionRoot
        self.experimentName = experimentName
        self.experimentYAMLURL = experimentYAMLURL
        self.steps = steps
        self.experimentChannelTargets = experimentChannelTargets
    }
}

public struct DIPSStitchTile: Identifiable, Sendable, Equatable {
    public let id: Int
    public let gridCol: Int
    public let gridRow: Int
    /// Nominal un-registered tile top-left in mosaic pixels.
    public let nominalX: Double
    public let nominalY: Double
    /// Global IRLS graph-optimized tile top-left in mosaic pixels.
    public let solvedX: Double
    public let solvedY: Double
    /// Normalized `[0, 1]` footprint inside the stitched mosaic.
    public let normX: Double
    public let normY: Double
    public let normW: Double
    public let normH: Double
    /// Pre-stitch source tile TIFFs discovered on disk (one per wavelength channel).
    public let sourceURLs: [URL]

    public var shiftFromNominalX: Double { solvedX - nominalX }
    public var shiftFromNominalY: Double { solvedY - nominalY }

    public init(
        id: Int,
        gridCol: Int,
        gridRow: Int,
        nominalX: Double,
        nominalY: Double,
        solvedX: Double,
        solvedY: Double,
        normX: Double,
        normY: Double,
        normW: Double,
        normH: Double,
        sourceURLs: [URL] = []
    ) {
        self.id = id
        self.gridCol = gridCol
        self.gridRow = gridRow
        self.nominalX = nominalX
        self.nominalY = nominalY
        self.solvedX = solvedX
        self.solvedY = solvedY
        self.normX = normX
        self.normY = normY
        self.normW = normW
        self.normH = normH
        self.sourceURLs = sourceURLs
    }
}

public struct DIPSStitchSeam: Identifiable, Sendable, Equatable {
    public let id: Int
    public let tileA: Int
    public let tileB: Int
    /// `"vertical"` or `"horizontal"` (geometric seam-line orientation on the mosaic).
    public let orientation: String
    public let confidence: Double
    public let shiftMagnitude: Double
    /// Normalized seam centerline endpoints in `[0, 1]` mosaic coordinates.
    public let x1: Double
    public let y1: Double
    public let x2: Double
    public let y2: Double
    /// Raw pairwise offset recorded in `stitching_metadata.json`.
    public let offsetX: Double
    public let offsetY: Double
    /// Full pairwise measured displacement `(posB - posA)` in pixels before global optimization.
    public let measuredStepX: Double
    public let measuredStepY: Double
    /// Global IRLS graph-optimized displacement `(posB - posA)` in pixels.
    public let solvedStepX: Double
    public let solvedStepY: Double
    /// Graph optimization residual error `||solvedStep - measuredStep||` in pixels.
    public let residualPx: Double
    /// Exact pixel-overlap corridor (`tileA ∩ tileB`) in normalized `[0, 1]` mosaic coordinates.
    public let overlapX: Double
    public let overlapY: Double
    public let overlapW: Double
    public let overlapH: Double

    public var qualityBucket: String {
        if confidence >= 0.90 { return "excellent" }
        if confidence >= 0.80 { return "good" }
        if confidence >= 0.70 { return "fair" }
        return "poor"
    }

    public var hasOverlapRect: Bool { overlapW > 0.0001 && overlapH > 0.0001 }

    public init(
        id: Int,
        tileA: Int,
        tileB: Int,
        orientation: String,
        confidence: Double,
        shiftMagnitude: Double,
        x1: Double,
        y1: Double,
        x2: Double,
        y2: Double,
        offsetX: Double = 0,
        offsetY: Double = 0,
        measuredStepX: Double = 0,
        measuredStepY: Double = 0,
        solvedStepX: Double = 0,
        solvedStepY: Double = 0,
        residualPx: Double = 0,
        overlapX: Double = 0,
        overlapY: Double = 0,
        overlapW: Double = 0,
        overlapH: Double = 0
    ) {
        self.id = id
        self.tileA = tileA
        self.tileB = tileB
        self.orientation = orientation
        self.confidence = confidence
        self.shiftMagnitude = shiftMagnitude
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.measuredStepX = measuredStepX
        self.measuredStepY = measuredStepY
        self.solvedStepX = solvedStepX
        self.solvedStepY = solvedStepY
        self.residualPx = residualPx
        self.overlapX = overlapX
        self.overlapY = overlapY
        self.overlapW = overlapW
        self.overlapH = overlapH
    }
}

public struct DIPSStitchOverlay: Sendable, Equatable {
    public let gridRows: Int
    public let gridCols: Int
    public let tileCount: Int
    public let overlapPercent: Double
    public let strategy: String
    public let meanConfidence: Double?
    public let minConfidence: Double?
    public let seams: [DIPSStitchSeam]
    public let tiles: [DIPSStitchTile]
    public let tileWidthPx: Int
    public let tileHeightPx: Int
    public let blendWidthPx: Int
    public let meanResidualPx: Double
    public let maxResidualPx: Double
    public let irlsIterations: Int
    public let channelSources: [Int: String]
    public let mosaicWidthPx: Double
    public let mosaicHeightPx: Double

    public var worstSeam: DIPSStitchSeam? {
        seams.min { $0.confidence < $1.confidence }
    }

    public var worstResidualSeam: DIPSStitchSeam? {
        seams.max { $0.residualPx < $1.residualPx }
    }

    public var hasPreStitchTiles: Bool {
        tiles.contains { !$0.sourceURLs.isEmpty }
    }

    public init(
        gridRows: Int,
        gridCols: Int,
        tileCount: Int,
        overlapPercent: Double,
        strategy: String,
        meanConfidence: Double? = nil,
        minConfidence: Double? = nil,
        seams: [DIPSStitchSeam],
        tiles: [DIPSStitchTile] = [],
        tileWidthPx: Int = 1024,
        tileHeightPx: Int = 1024,
        blendWidthPx: Int = 80,
        meanResidualPx: Double = 0,
        maxResidualPx: Double = 0,
        irlsIterations: Int = 0,
        channelSources: [Int: String] = [:],
        mosaicWidthPx: Double = 0,
        mosaicHeightPx: Double = 0
    ) {
        self.gridRows = gridRows
        self.gridCols = gridCols
        self.tileCount = tileCount
        self.overlapPercent = overlapPercent
        self.strategy = strategy
        self.meanConfidence = meanConfidence
        self.minConfidence = minConfidence
        self.seams = seams
        self.tiles = tiles
        self.tileWidthPx = tileWidthPx
        self.tileHeightPx = tileHeightPx
        self.blendWidthPx = blendWidthPx
        self.meanResidualPx = meanResidualPx
        self.maxResidualPx = maxResidualPx
        self.irlsIterations = irlsIterations
        self.channelSources = channelSources
        self.mosaicWidthPx = mosaicWidthPx
        self.mosaicHeightPx = mosaicHeightPx
    }
}

public struct DIPSCellChannelStats: Identifiable, Sendable, Equatable {
    public var id: Int { wavelengthNm }
    public let wavelengthNm: Int
    public let meanIntensity: Double?
    public let medianIntensity: Double?
    public let correctedMean: Double?
    public let snr: Double?
    public let localBleed: Double?
    public let signalPositive: Bool?
    public let signalPositiveOtsu: Bool?
    public let gmmState: String?

    public init(
        wavelengthNm: Int,
        meanIntensity: Double? = nil,
        medianIntensity: Double? = nil,
        correctedMean: Double? = nil,
        snr: Double? = nil,
        localBleed: Double? = nil,
        signalPositive: Bool? = nil,
        signalPositiveOtsu: Bool? = nil,
        gmmState: String? = nil
    ) {
        self.wavelengthNm = wavelengthNm
        self.meanIntensity = meanIntensity
        self.medianIntensity = medianIntensity
        self.correctedMean = correctedMean
        self.snr = snr
        self.localBleed = localBleed
        self.signalPositive = signalPositive
        self.signalPositiveOtsu = signalPositiveOtsu
        self.gmmState = gmmState
    }
}

public struct DIPSCellStats: Identifiable, Sendable, Equatable {
    public var id: UInt16 { cellID }
    public let cellID: UInt16
    public let areaPx: Double?
    public let areaUm2: Double?
    public let centroidX: Double?
    public let centroidY: Double?
    public let solidity: Double?
    public let eccentricity: Double?
    public let distanceToBorderUm: Double?
    public let nearestNeighborDistance: Double?
    public let signalProfile: String?
    public let nPositiveChannels: Int?
    public let channels: [DIPSCellChannelStats]

    public init(
        cellID: UInt16,
        areaPx: Double? = nil,
        areaUm2: Double? = nil,
        centroidX: Double? = nil,
        centroidY: Double? = nil,
        solidity: Double? = nil,
        eccentricity: Double? = nil,
        distanceToBorderUm: Double? = nil,
        nearestNeighborDistance: Double? = nil,
        signalProfile: String? = nil,
        nPositiveChannels: Int? = nil,
        channels: [DIPSCellChannelStats] = []
    ) {
        self.cellID = cellID
        self.areaPx = areaPx
        self.areaUm2 = areaUm2
        self.centroidX = centroidX
        self.centroidY = centroidY
        self.solidity = solidity
        self.eccentricity = eccentricity
        self.distanceToBorderUm = distanceToBorderUm
        self.nearestNeighborDistance = nearestNeighborDistance
        self.signalProfile = signalProfile
        self.nPositiveChannels = nPositiveChannels
        self.channels = channels
    }
}

public struct DIPSCellTable: Sendable, Equatable {
    public let csvURL: URL
    public let cellsByID: [UInt16: DIPSCellStats]
    public let orderedCellIDs: [UInt16]
    public let wavelengths: [Int]
    public let signalProfileCounts: [String: Int]

    public var cellCount: Int { orderedCellIDs.count }

    public init(
        csvURL: URL,
        cellsByID: [UInt16: DIPSCellStats],
        orderedCellIDs: [UInt16],
        wavelengths: [Int],
        signalProfileCounts: [String: Int]
    ) {
        self.csvURL = csvURL
        self.cellsByID = cellsByID
        self.orderedCellIDs = orderedCellIDs
        self.wavelengths = wavelengths
        self.signalProfileCounts = signalProfileCounts
    }
}

public enum DIPSCommandKind: String, CaseIterable, Sendable, Equatable, Codable, Hashable {
    case process
    case denoise
    case stitch
    case segment
    case stats
    case zproject

    public var title: String {
        switch self {
        case .process: return "Process (.ims → TIFF)"
        case .denoise: return "Denoise (Noise2Void)"
        case .stitch: return "Stitch (Mosaic)"
        case .segment: return "Segment (Cellpose)"
        case .stats: return "Stats (Per-Cell CSV)"
        case .zproject: return "Z-Project"
        }
    }
}

public struct DIPSCommandOptions: Sendable, Equatable {
    public var projection: String
    public var tiffFormat: String
    public var skipFFC: Bool
    public var skipCA: Bool
    public var storeRaw: Bool
    public var storeMultichannel: Bool
    public var force: Bool
    public var denoiseEpochs: Int
    public var denoiseMode: String
    public var stitchRegistration: String
    public var stitchUseGPU: Bool
    public var stitchDiagnostics: Bool
    public var segmentMode: String
    public var segmentChannel: String
    public var segmentModel: String
    public var segmentUseGPU: Bool
    public var statsBackgroundMode: String
    public var statsSNRThreshold: Double
    public var statsVisualize: Bool

    public init(
        projection: String = "maximum",
        tiffFormat: String = "imagej",
        skipFFC: Bool = false,
        skipCA: Bool = false,
        storeRaw: Bool = false,
        storeMultichannel: Bool = true,
        force: Bool = false,
        denoiseEpochs: Int = 15,
        denoiseMode: String = "maxproj",
        stitchRegistration: String = "fiji",
        stitchUseGPU: Bool = false,
        stitchDiagnostics: Bool = false,
        segmentMode: String = "auto",
        segmentChannel: String = "405",
        segmentModel: String = "nuclei",
        segmentUseGPU: Bool = true,
        statsBackgroundMode: String = "regional",
        statsSNRThreshold: Double = 3.0,
        statsVisualize: Bool = false
    ) {
        self.projection = projection
        self.tiffFormat = tiffFormat
        self.skipFFC = skipFFC
        self.skipCA = skipCA
        self.storeRaw = storeRaw
        self.storeMultichannel = storeMultichannel
        self.force = force
        self.denoiseEpochs = denoiseEpochs
        self.denoiseMode = denoiseMode
        self.stitchRegistration = stitchRegistration
        self.stitchUseGPU = stitchUseGPU
        self.stitchDiagnostics = stitchDiagnostics
        self.segmentMode = segmentMode
        self.segmentChannel = segmentChannel
        self.segmentModel = segmentModel
        self.segmentUseGPU = segmentUseGPU
        self.statsBackgroundMode = statsBackgroundMode
        self.statsSNRThreshold = statsSNRThreshold
        self.statsVisualize = statsVisualize
    }
}

public struct ChannelBundle: Sendable, Equatable {
    public let title: String
    public let sourceDirectory: URL
    public let width: Int
    public let height: Int
    public var channels: [LoadedChannel]
    /// True when loaded from a standard color photo/figure RGB(A) TIFF via ImageIO (linear 0–65535 display).
    public let isStandardRGB: Bool
    /// Physical pixel size in micrometres from OME-XML, ImageJ, IMS, or DIPS metadata JSON when present.
    public let physicalSizeXUm: Double?
    /// Physical Y pixel size in micrometres when distinct from X (falls back to `physicalSizeXUm`).
    public let physicalSizeYUm: Double?
    /// Human-readable container format badge (e.g. `"IMS"`, `"OME-TIFF"`, `"ImageJ"`, `"TIFF"`, `"RGB TIFF"`).
    public let fileFormat: String?
    /// True when the opened file is a standalone Cellpose/integer segmentation label mask (`*_mask.tif`).
    public let isLabelMask: Bool
    /// Optional same-dimension uint16 Cellpose label mask auto-discovered in `_masks/` (or next to the image).
    public let maskURL: URL?
    public let maskPlane: TIFFPlane?
    public let maskCellCount: Int
    /// Z-stack / Time-series hyperstack dimensions when `sizeZ > 1` or `sizeT > 1`.
    public let stackDimensions: StackDimensions?
    /// Primary source URLs used to load this bundle (for lazy Z/T slice & MIP reloading).
    public let sourceURLs: [URL]
    /// Discovered DIPS pipeline stages (`_uncorrected`, `_corrected`, `_denoised`, ...) for this exact FOV.
    public let dipsStages: [DIPSStageEntry]
    /// Optional DIPS provenance & calibration summary read from sidecar JSON/CSV files.
    public let dipsInfo: DIPSMetadataSummary?
    /// Full DIPS experiment pipeline overview (IMS → Process → Denoise → Stitch → Segment → Stats).
    public let dipsOverview: DIPSDatasetOverview?
    /// Parsed stitching seam geometry & confidence scores when viewing a DIPS stitched mosaic.
    public let stitchOverlay: DIPSStitchOverlay?
    /// Per-cell quantitative measurements parsed from DIPS `_statistics/*_mask_stats.csv`.
    public let cellTable: DIPSCellTable?
    /// Auto-discovered or user-loaded Spotiflow subpixel spot detections & optional probability heatmaps.
    public let spotiflow: SpotiflowDataset?

    public var hasAnyRawSibling: Bool {
        channels.contains { $0.hasMatchingRawSibling }
    }

    public var hasMaskOverlay: Bool {
        maskPlane != nil
    }

    public var effectivePhysicalSizeYUm: Double? {
        physicalSizeYUm ?? physicalSizeXUm
    }

    public var hasValidCalibration: Bool {
        guard let x = physicalSizeXUm else { return false }
        return x.isFinite && x > 0
    }

    public init(
        title: String,
        sourceDirectory: URL,
        width: Int,
        height: Int,
        channels: [LoadedChannel],
        isStandardRGB: Bool = false,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        fileFormat: String? = nil,
        isLabelMask: Bool = false,
        maskURL: URL? = nil,
        maskPlane: TIFFPlane? = nil,
        maskCellCount: Int = 0,
        stackDimensions: StackDimensions? = nil,
        sourceURLs: [URL] = [],
        dipsStages: [DIPSStageEntry] = [],
        dipsInfo: DIPSMetadataSummary? = nil,
        dipsOverview: DIPSDatasetOverview? = nil,
        stitchOverlay: DIPSStitchOverlay? = nil,
        cellTable: DIPSCellTable? = nil,
        spotiflow: SpotiflowDataset? = nil
    ) {
        self.title = title
        self.sourceDirectory = sourceDirectory
        self.width = width
        self.height = height
        self.channels = channels
        self.isStandardRGB = isStandardRGB
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.fileFormat = fileFormat
        self.isLabelMask = isLabelMask
        self.maskURL = maskURL
        self.maskPlane = maskPlane
        self.maskCellCount = maskCellCount
        self.stackDimensions = stackDimensions
        self.sourceURLs = sourceURLs
        self.dipsStages = dipsStages
        self.dipsInfo = dipsInfo
        self.dipsOverview = dipsOverview
        self.stitchOverlay = stitchOverlay
        self.cellTable = cellTable
        self.spotiflow = spotiflow
    }
}

// MARK: - Spotiflow Subpixel Spot Detections

public struct SpotiflowSpot: Identifiable, Sendable, Equatable {
    public let id: Int
    public let xPx: Double
    public let yPx: Double
    public let zPx: Double?
    public let probability: Double
    public let wavelengthNm: Int?
    public let channelLabel: String
    public let cellID: UInt16?
    public let peakIntensity: UInt16?

    public var isInsideCell: Bool { (cellID ?? 0) > 0 }

    public init(
        id: Int,
        xPx: Double,
        yPx: Double,
        zPx: Double? = nil,
        probability: Double,
        wavelengthNm: Int? = nil,
        channelLabel: String,
        cellID: UInt16? = nil,
        peakIntensity: UInt16? = nil
    ) {
        self.id = id
        self.xPx = xPx
        self.yPx = yPx
        self.zPx = zPx
        self.probability = probability
        self.wavelengthNm = wavelengthNm
        self.channelLabel = channelLabel
        self.cellID = cellID
        self.peakIntensity = peakIntensity
    }
}

public struct SpotiflowChannelSummary: Identifiable, Sendable, Equatable {
    public let id: String
    public let wavelengthNm: Int?
    public let label: String
    public let csvURL: URL
    public let heatmapURL: URL?
    public let totalSpots: Int
    public let medianProbability: Double
    public let meanProbability: Double
    public let spotsInCells: Int
    public let spotsOutsideCells: Int

    public init(
        id: String,
        wavelengthNm: Int?,
        label: String,
        csvURL: URL,
        heatmapURL: URL?,
        totalSpots: Int,
        medianProbability: Double,
        meanProbability: Double,
        spotsInCells: Int,
        spotsOutsideCells: Int
    ) {
        self.id = id
        self.wavelengthNm = wavelengthNm
        self.label = label
        self.csvURL = csvURL
        self.heatmapURL = heatmapURL
        self.totalSpots = totalSpots
        self.medianProbability = medianProbability
        self.meanProbability = meanProbability
        self.spotsInCells = spotsInCells
        self.spotsOutsideCells = spotsOutsideCells
    }
}

public struct SpotiflowCluster: Sendable, Equatable {
    public let xPx: Double
    public let yPx: Double
    public let count: Int

    public init(xPx: Double, yPx: Double, count: Int) {
        self.xPx = xPx
        self.yPx = yPx
        self.count = count
    }
}

public struct SpotiflowDataset: Sendable, Equatable {
    public let sourceDirectory: URL
    public let channels: [SpotiflowChannelSummary]
    public let spots: [SpotiflowSpot]
    public let defaultThreshold: Double
    /// Cell ID -> [wavelengthNm (or 0 if untagged) -> spot count].
    public let spotsPerCell: [UInt16: [Int: Int]]
    public let totalSpotsPerCell: [UInt16: Int]
    public let denseCluster: SpotiflowCluster?
    public let modelName: String?

    public var totalCount: Int { spots.count }
    public var hasHeatmaps: Bool { channels.contains { $0.heatmapURL != nil } }

    public init(
        sourceDirectory: URL,
        channels: [SpotiflowChannelSummary],
        spots: [SpotiflowSpot],
        defaultThreshold: Double = 0.5,
        spotsPerCell: [UInt16: [Int: Int]] = [:],
        totalSpotsPerCell: [UInt16: Int] = [:],
        denseCluster: SpotiflowCluster? = nil,
        modelName: String? = nil
    ) {
        self.sourceDirectory = sourceDirectory
        self.channels = channels
        self.spots = spots
        self.defaultThreshold = defaultThreshold
        self.spotsPerCell = spotsPerCell
        self.totalSpotsPerCell = totalSpotsPerCell
        self.denseCluster = denseCluster
        self.modelName = modelName
    }
}
