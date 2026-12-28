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

// MARK: - Intensity Calibration

/// Linear mapping from stored 16-bit display/texture counts back to native source intensity units:
///   `raw = isInverted ? Double(65535 - Int(u16)) : Double(u16)`
///   `physical = offset + raw * scale`
public struct IntensityCalibration: Codable, Equatable, Sendable {
    public var scale: Double
    public var offset: Double
    public var sourceType: String
    public var isInverted: Bool

    public init(scale: Double = 1.0, offset: Double = 0.0, sourceType: String = "uint16", isInverted: Bool = false) {
        self.scale = scale
        self.offset = offset
        self.sourceType = sourceType
        self.isInverted = isInverted
    }

    public static let identity = IntensityCalibration()

    public var isIdentity: Bool {
        abs(scale - 1.0) < 1e-12 && abs(offset) < 1e-12 && !isInverted
    }

    @inline(__always)
    public func physicalValue(forUInt16 u: UInt16) -> Double {
        let v = isInverted ? Double(65535 - Int(u)) : Double(u)
        return offset + v * scale
    }

    public var summaryDescription: String {
        if isIdentity { return sourceType }
        let inv = isInverted ? ", inverted" : ""
        return "\(sourceType) (scale=\(String(format: "%.6g", scale)), offset=\(String(format: "%.6g", offset))\(inv))"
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
    public var isSignedInt16Source: Bool
    public var intensityCalibration: IntensityCalibration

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
        floatMax: Float? = nil,
        isSignedInt16Source: Bool = false,
        intensityCalibration: IntensityCalibration = .identity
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
        self.isSignedInt16Source = isSignedInt16Source
        if intensityCalibration == .identity, isFloat32Source,
           let lo = floatMin, let hi = floatMax, lo.isFinite, hi.isFinite {
            let span = Double(hi) - Double(lo)
            self.intensityCalibration = IntensityCalibration(
                scale: span > 0 ? span / 65535.0 : 0.0,
                offset: Double(lo),
                sourceType: "float32",
                isInverted: photometricInterpretation == 0
            )
        } else if intensityCalibration == .identity, isSignedInt16Source {
            self.intensityCalibration = IntensityCalibration(
                scale: 1.0,
                offset: -32768.0,
                sourceType: "int16",
                isInverted: photometricInterpretation == 0
            )
        } else {
            self.intensityCalibration = intensityCalibration
        }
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
    public var intensityCalibration: IntensityCalibration { metadata.intensityCalibration }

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

    /// Widened 32-bit label lookup returning `0` when out of bounds.
    @inlinable
    public func maskLabel32(atX x: Int, y: Int) -> UInt32 {
        sample(x: x, y: y).map(UInt32.init) ?? 0
    }
}

/// Multi-resolution TIFF/OME-TIFF pyramid level descriptor (e.g. 10x Xenium `morphology.ome.tif`).
public struct TIFFPyramidLevel: Identifiable, Sendable, Equatable {
    public var id: Int { levelIndex }
    public let levelIndex: Int
    public let pageIndex: Int
    public let width: Int
    public let height: Int
    public let bitsPerSample: Int
    public let compression: UInt16
    public let isSubIFD: Bool
    public let ifdOffset: UInt64

    public var pixelCount: Int { width * height }

    public init(
        levelIndex: Int,
        pageIndex: Int,
        width: Int,
        height: Int,
        bitsPerSample: Int,
        compression: UInt16,
        isSubIFD: Bool = false,
        ifdOffset: UInt64 = 0
    ) {
        self.levelIndex = levelIndex
        self.pageIndex = pageIndex
        self.width = width
        self.height = height
        self.bitsPerSample = bitsPerSample
        self.compression = compression
        self.isSubIFD = isSubIFD
        self.ifdOffset = ifdOffset
    }
}

/// Decoded 32-bit integer segmentation label plane (row-major, 0 = background).
/// Supports >65,535 cells for whole-slide spatial tissues (Xenium Zarr, `.u32bin`, 16-bit PNG, 16/32-bit TIFF).
public struct MaskPlane: Sendable, Equatable {
    public let url: URL
    public let width: Int
    public let height: Int
    /// Row-major `UInt32` cell labels (`count == width * height`, 0 = background).
    public let labels: [UInt32]
    public let uniqueCellCount: Int
    public let maxLabelID: UInt32
    public let sourceFormat: String

    public init(
        url: URL,
        width: Int,
        height: Int,
        labels: [UInt32],
        uniqueCellCount: Int? = nil,
        maxLabelID: UInt32? = nil,
        sourceFormat: String = "u32bin"
    ) {
        self.url = url
        self.width = width
        self.height = height
        self.labels = labels
        if let uniqueCellCount, let maxLabelID {
            self.uniqueCellCount = uniqueCellCount
            self.maxLabelID = maxLabelID
        } else {
            let stats = MaskReader.countUniqueLabels(in: labels)
            self.uniqueCellCount = uniqueCellCount ?? stats.count
            self.maxLabelID = maxLabelID ?? stats.maxID
        }
        self.sourceFormat = sourceFormat
    }

    /// Promotes an existing 16-bit `TIFFPlane` label mask to a 32-bit `MaskPlane`.
    public init(from tiffPlane: TIFFPlane) {
        let converted = tiffPlane.pixels.map { UInt32($0) }
        let stats = MaskReader.countUniqueLabels(in: converted)
        self.url = tiffPlane.url
        self.width = tiffPlane.width
        self.height = tiffPlane.height
        self.labels = converted
        self.uniqueCellCount = stats.count
        self.maxLabelID = stats.maxID
        self.sourceFormat = "tiff\(tiffPlane.metadata.bitsPerSample)"
    }

    @inlinable
    public func label(x: Int, y: Int) -> UInt32? {
        guard x >= 0, y >= 0, x < width, y < height else { return nil }
        return labels[y * width + x]
    }

    /// Lossless 32-bit label lookup returning `0` when out of bounds.
    @inlinable
    public func maskLabel32(atX x: Int, y: Int) -> UInt32 {
        guard x >= 0, y >= 0, x < width, y < height else { return 0 }
        let idx = y * width + x
        guard idx < labels.count else { return 0 }
        return labels[idx]
    }

    /// Compatibility display bridge for legacy `UInt16` callers (lossless up to 65,535;
    /// folds higher IDs modularly into `1...65535` to preserve visual separation instead of clamping into `65535`).
    public func toUInt16TIFFPlane() -> TIFFPlane {
        let pixels16: [UInt16] = labels.map { id in
            if id == 0 { return 0 }
            if id <= UInt32(UInt16.max) { return UInt16(id) }
            return UInt16(((id - 1) % 65_535) + 1)
        }
        let meta = TIFFMetadata(
            width: width,
            height: height,
            bitsPerSample: 16,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: UInt64(0),
            imageDescription: nil,
            fileFormat: sourceFormat.uppercased()
        )
        return TIFFPlane(url: url, metadata: meta, pixels: pixels16)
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
    /// 256-bin linear-scaled display histogram over `[0, 65535]` (outlier-capped so real fluorescence peaks read clearly).
    public let displayLinearBins: [Float]
    /// Data-adaptive histogram domain `[adaptiveDomainMin, adaptiveDomainMax]` so low-range camera data
    /// (e.g. 500–2500 out of 65535) fills the histogram width with cleanly separable B/W handles.
    public let adaptiveDomainMin: UInt16
    public let adaptiveDomainMax: UInt16
    /// 256-bin log-scaled histogram over `[adaptiveDomainMin, adaptiveDomainMax]`.
    public let adaptiveBins: [Float]
    /// 256-bin linear-scaled histogram over `[adaptiveDomainMin, adaptiveDomainMax]` (Fiji-style dual display).
    public let adaptiveLinearBins: [Float]
    /// True when the image contains an isolated border-padding spike at exact 0 (e.g. `dips stitch` margins)
    /// separated from the actual camera background floor (`p01 > 32`, `< 5%` zeros).
    public let hasDetachedZeroPadding: Bool
    /// Precomputed deterministic Smart Brightness window `(B, W, γ)` computed off-main-thread during load
    /// so clicking Smart is instantaneous (<0.05 ms) even on 16K×16K multichannel stitches.
    public let smartBlack: UInt16
    public let smartWhite: UInt16
    public let smartGamma: Float
    public let hasPrecomputedSmartWindow: Bool
    /// Peak bin of the lower 50% of the 16-bit histogram (camera background pedestal).
    public let bgMode: Double
    /// Robust lower-half background noise spread (MAD-scaled sigma) around `bgMode`.
    public let bgSigma: Double
    /// Estimated peak-to-background SNR `max(0, (p99 - bgMode) / max(bgSigma, 1.0))`.
    public let estimatedSNR: Double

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
        displayLinearBins: [Float]? = nil,
        adaptiveDomainMin: UInt16? = nil,
        adaptiveDomainMax: UInt16? = nil,
        adaptiveBins: [Float]? = nil,
        adaptiveLinearBins: [Float]? = nil,
        hasDetachedZeroPadding: Bool = false,
        smartBlack: UInt16? = nil,
        smartWhite: UInt16? = nil,
        smartGamma: Float? = nil,
        bgMode: Double = 0,
        bgSigma: Double = 0,
        estimatedSNR: Double = 0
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
        self.displayLinearBins = displayLinearBins ?? displayBins
        self.adaptiveDomainMin = adaptiveDomainMin ?? 0
        self.adaptiveDomainMax = adaptiveDomainMax ?? 65535
        self.adaptiveBins = adaptiveBins ?? displayBins
        self.adaptiveLinearBins = adaptiveLinearBins ?? adaptiveBins ?? displayBins
        self.hasDetachedZeroPadding = hasDetachedZeroPadding
        if let sb = smartBlack, let sw = smartWhite {
            self.smartBlack = sb
            self.smartWhite = sw
            self.smartGamma = smartGamma ?? 1.0
            self.hasPrecomputedSmartWindow = true
        } else {
            self.smartBlack = p01
            self.smartWhite = max(p99, p01 &+ 1)
            self.smartGamma = 1.0
            self.hasPrecomputedSmartWindow = false
        }
        self.bgMode = bgMode
        self.bgSigma = bgSigma
        self.estimatedSNR = estimatedSNR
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

    public static let blue    = ChannelTint(name: "Blue",    r: 0.28, g: 0.56, b: 1.00)
    public static let cyan    = ChannelTint(name: "Cyan",    r: 0.14, g: 0.88, b: 0.98)
    public static let teal    = ChannelTint(name: "Teal",    r: 0.14, g: 0.80, b: 0.72)
    public static let green   = ChannelTint(name: "Green",   r: 0.12, g: 0.96, b: 0.42)
    public static let lime    = ChannelTint(name: "Lime",    r: 0.74, g: 0.98, b: 0.16)
    public static let yellow  = ChannelTint(name: "Yellow",  r: 0.98, g: 0.86, b: 0.20)
    public static let orange  = ChannelTint(name: "Orange",  r: 1.00, g: 0.54, b: 0.16)
    public static let coral   = ChannelTint(name: "Coral",   r: 1.00, g: 0.30, b: 0.24)
    public static let magenta = ChannelTint(name: "Magenta", r: 0.98, g: 0.22, b: 0.78)
    public static let violet  = ChannelTint(name: "Violet",  r: 0.64, g: 0.36, b: 1.00)
    public static let rose    = ChannelTint(name: "Rose",    r: 1.00, g: 0.52, b: 0.74)
    public static let gray    = ChannelTint(name: "Gray",    r: 1.00, g: 1.00, b: 1.00)

    /// 12 perceptually distinct darkroom fluorescence tints (4×3 picker grid).
    public static let presets: [ChannelTint] = [
        .blue, .cyan, .teal, .green,
        .lime, .yellow, .orange, .coral,
        .magenta, .violet, .rose, .gray,
    ]

    /// Assigns non-colliding, high-separation fluorescence colors across Primary (e.g. Xenium) and
    /// Partner (e.g. Dragonfly confocal) stacks so up to 12 channels stay visually distinguishable in
    /// Overlay and Cross-Modality Split Grid modes.
    public static func smartCrossModalityPalettes(
        primaryLabels: [String],
        primaryWavelengths: [Int?],
        partnerLabels: [String],
        partnerWavelengths: [Int?]
    ) -> (primary: [ChannelTint], partner: [ChannelTint]) {
        func isDapiLike(_ label: String, _ nm: Int?) -> Bool {
            if let nm, (350...449).contains(nm) { return true }
            let l = label.lowercased()
            return l.contains("dapi") || l.contains("hoechst") || l.contains("405") || l.contains("nucle")
        }

        var used = Set<ChannelTint>()
        func pickFirst(_ candidates: [ChannelTint]) -> ChannelTint {
            for c in candidates where !used.contains(c) {
                used.insert(c)
                return c
            }
            for c in presets where !used.contains(c) {
                used.insert(c)
                return c
            }
            return candidates.first ?? .gray
        }

        // Primary morphology palette: cool / structural anchors (Blue DAPI, Teal membrane, Violet, Rose, Gray)
        let primaryOrder: [ChannelTint] = [.teal, .violet, .rose, .green, .gray, .yellow]
        var primOut: [ChannelTint] = []
        for i in 0..<primaryLabels.count {
            let nm = i < primaryWavelengths.count ? primaryWavelengths[i] : nil
            if isDapiLike(primaryLabels[i], nm) && !used.contains(.blue) {
                used.insert(.blue)
                primOut.append(.blue)
            } else {
                primOut.append(pickFirst(primaryOrder))
            }
        }

        // Partner / Confocal marker palette: vivid high-pop accents strictly avoiding every Primary tint
        // (Cyan confocal DAPI, Lime 488, Orange/Coral 561, Magenta 637, Yellow, ...)
        var partOut: [ChannelTint] = []
        for i in 0..<partnerLabels.count {
            let label = partnerLabels[i]
            let lower = label.lowercased()
            let nm = i < partnerWavelengths.count ? partnerWavelengths[i] : nil
            if isDapiLike(label, nm) {
                partOut.append(pickFirst([.cyan, .blue, .teal, .gray]))
            } else if (nm.map { (450...529).contains($0) } ?? false) || lower.contains("488") || lower.contains("h2ax") || lower.contains("gfp") {
                partOut.append(pickFirst([.lime, .green, .yellow, .cyan]))
            } else if (nm.map { (530...609).contains($0) } ?? false) || lower.contains("561") || lower.contains("pml") || lower.contains("568") || lower.contains("594") {
                partOut.append(pickFirst([.orange, .coral, .yellow, .rose]))
            } else if (nm.map { (610...679).contains($0) } ?? false) || lower.contains("637") || lower.contains("647") || lower.contains("fish") || lower.contains("alt") {
                partOut.append(pickFirst([.magenta, .coral, .rose, .violet]))
            } else {
                partOut.append(pickFirst([.lime, .orange, .magenta, .yellow, .coral, .cyan]))
            }
        }
        return (primOut, partOut)
    }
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
    /// Optional installed Fiji `.lut` display name (renders via GPU 1D LUT atlas `lutMode == 6`).
    public var customLUTName: String?
    /// Optional absolute path to a custom `.lut` file (used if outside `/Applications/Fiji.app/luts/`).
    public var customLUTPath: String?

    public init(
        blackPoint: UInt16,
        whitePoint: UInt16,
        gamma: Float = 1.0,
        tint: ChannelTint,
        lut: ChannelLUT = .tint,
        isVisible: Bool = true,
        customLUTName: String? = nil,
        customLUTPath: String? = nil
    ) {
        self.blackPoint = blackPoint
        self.whitePoint = whitePoint
        self.gamma = gamma
        self.tint = tint
        self.lut = lut
        self.isVisible = isVisible
        self.customLUTName = customLUTName
        self.customLUTPath = customLUTPath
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
    /// True when the displayed planes are a computed Z-projection across Z slices.
    public let isMIP: Bool
    /// Optional 0-based inclusive substack range used when `isMIP` is true (`nil` means full `0...(sizeZ - 1)`).
    public let zProjectionRange: ClosedRange<Int>?

    public var hasZ: Bool { sizeZ > 1 }
    public var hasT: Bool { sizeT > 1 }
    public var isMultiPlane: Bool { hasZ || hasT }

    public init(
        sizeC: Int,
        sizeZ: Int,
        sizeT: Int,
        currentZ: Int = 0,
        currentT: Int = 0,
        spacingZUm: Double? = nil,
        isMIP: Bool = false,
        zProjectionRange: ClosedRange<Int>? = nil
    ) {
        let clampedC = max(1, sizeC)
        let clampedZ = max(1, sizeZ)
        let clampedT = max(1, sizeT)
        self.sizeC = clampedC
        self.sizeZ = clampedZ
        self.sizeT = clampedT
        self.currentZ = min(max(0, currentZ), max(0, clampedZ - 1))
        self.currentT = min(max(0, currentT), max(0, clampedT - 1))
        self.spacingZUm = spacingZUm
        self.isMIP = isMIP
        if isMIP, let r = zProjectionRange, clampedZ > 1 {
            let lo = min(max(r.lowerBound, 0), clampedZ - 1)
            let hi = min(max(r.upperBound, lo), clampedZ - 1)
            self.zProjectionRange = (lo == 0 && hi == clampedZ - 1) ? nil : (lo...hi)
        } else {
            self.zProjectionRange = nil
        }
    }

    public func withZSpacing(_ newSpacingZUm: Double?) -> StackDimensions {
        StackDimensions(
            sizeC: sizeC,
            sizeZ: sizeZ,
            sizeT: sizeT,
            currentZ: currentZ,
            currentT: currentT,
            spacingZUm: newSpacingZUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil },
            isMIP: isMIP,
            zProjectionRange: zProjectionRange
        )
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
    public let fieldToken: String
    public let gridCol: Int
    public let gridRow: Int
    /// Nominal un-registered tile top-left in mosaic pixels.
    public let nominalX: Double
    public let nominalY: Double
    /// Authoritative (`dips-coords/v2`) or IRLS-solved (`v1`) tile top-left in mosaic pixels.
    public let solvedX: Double
    public let solvedY: Double
    /// Tile pixel dimensions (defaults to 0 when inherited from overlay `tileWidthPx`/`tileHeightPx`).
    public let widthPx: Int
    public let heightPx: Int
    /// Normalized `[0, 1]` footprint inside the stitched mosaic.
    public let normX: Double
    public let normY: Double
    public let normW: Double
    public let normH: Double
    /// Optional physical stage origin `[x_um, y_um]` or `[x_um, y_um, z_um]` from `dips-coords/v2`.
    public let physicalOriginUm: [Double]?
    /// Optional per-channel source paths from `dips-coords/v2` (`{"405": "_denoised/..."}`).
    public let sourceChannelPaths: [String: String]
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
        sourceURLs: [URL] = [],
        fieldToken: String? = nil,
        widthPx: Int = 0,
        heightPx: Int = 0,
        physicalOriginUm: [Double]? = nil,
        sourceChannelPaths: [String: String] = [:]
    ) {
        self.id = id
        self.fieldToken = (fieldToken?.isEmpty == false) ? fieldToken! : "F\(id)"
        self.gridCol = gridCol
        self.gridRow = gridRow
        self.nominalX = nominalX
        self.nominalY = nominalY
        self.solvedX = solvedX
        self.solvedY = solvedY
        self.widthPx = widthPx
        self.heightPx = heightPx
        self.normX = normX
        self.normY = normY
        self.normW = normW
        self.normH = normH
        self.physicalOriginUm = physicalOriginUm
        self.sourceChannelPaths = sourceChannelPaths
        self.sourceURLs = sourceURLs
    }
}

public struct DIPSStitchRejectedSeam: Identifiable, Sendable, Equatable {
    public let id: Int
    public let tileA: Int
    public let tileB: Int
    public let orientation: String
    public let offsetX: Double
    public let offsetY: Double
    public let confidence: Double
    public let reason: String

    public init(
        id: Int,
        tileA: Int,
        tileB: Int,
        orientation: String,
        offsetX: Double,
        offsetY: Double,
        confidence: Double,
        reason: String
    ) {
        self.id = id
        self.tileA = tileA
        self.tileB = tileB
        self.orientation = orientation
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.confidence = confidence
        self.reason = reason
    }
}

/// Deterministic pixel-to-source-tile provenance reconstructed from `dips-coords/v2` (or `v1`) stitch coordinates.
public struct DIPSPixelProvenance: Sendable, Equatable {
    public let mosaicX: Double
    public let mosaicY: Double
    public let tileID: Int
    public let fieldToken: String
    public let gridCol: Int
    public let gridRow: Int
    public let localX: Double
    public let localY: Double
    public let physicalXUm: Double?
    public let physicalYUm: Double?
    public let physicalZUm: Double?
    public let sourceChannelURLs: [String: URL]
    public let overlappingTileIDs: [Int]

    public init(
        mosaicX: Double,
        mosaicY: Double,
        tileID: Int,
        fieldToken: String,
        gridCol: Int,
        gridRow: Int,
        localX: Double,
        localY: Double,
        physicalXUm: Double? = nil,
        physicalYUm: Double? = nil,
        physicalZUm: Double? = nil,
        sourceChannelURLs: [String: URL] = [:],
        overlappingTileIDs: [Int] = []
    ) {
        self.mosaicX = mosaicX
        self.mosaicY = mosaicY
        self.tileID = tileID
        self.fieldToken = fieldToken
        self.gridCol = gridCol
        self.gridRow = gridRow
        self.localX = localX
        self.localY = localY
        self.physicalXUm = physicalXUm
        self.physicalYUm = physicalYUm
        self.physicalZUm = physicalZUm
        self.sourceChannelURLs = sourceChannelURLs
        self.overlappingTileIDs = overlappingTileIDs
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
    /// Robust Huber weight recorded by the solver (`1.0` when un-downweighted).
    public let robustWeight: Double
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
        robustWeight: Double = 1.0,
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
        self.robustWeight = robustWeight
        self.overlapX = overlapX
        self.overlapY = overlapY
        self.overlapW = overlapW
        self.overlapH = overlapH
    }
}

public struct DIPSStitchOverlay: Sendable, Equatable {
    public let schemaVersion: Int
    public let gridRows: Int
    public let gridCols: Int
    public let tileCount: Int
    public let overlapPercent: Double
    public let strategy: String
    public let meanConfidence: Double?
    public let minConfidence: Double?
    public let seams: [DIPSStitchSeam]
    public let rejectedSeams: [DIPSStitchRejectedSeam]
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
    public let originOffsetX: Double
    public let originOffsetY: Double
    public let pixelSizeUm: [Double?]
    public let projection: String?
    public let offsetConvention: String?
    public let metadataBaseDirectory: URL?

    public var worstSeam: DIPSStitchSeam? {
        seams.min { $0.confidence < $1.confidence }
    }

    public var worstResidualSeam: DIPSStitchSeam? {
        seams.max { $0.residualPx < $1.residualPx }
    }

    public var hasPreStitchTiles: Bool {
        tiles.contains { !$0.sourceURLs.isEmpty || !$0.sourceChannelPaths.isEmpty }
    }

    public var isAuthoritativeV2: Bool { schemaVersion >= 2 }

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
        mosaicHeightPx: Double = 0,
        schemaVersion: Int = 1,
        rejectedSeams: [DIPSStitchRejectedSeam] = [],
        originOffsetX: Double = 0,
        originOffsetY: Double = 0,
        pixelSizeUm: [Double?] = [],
        projection: String? = nil,
        offsetConvention: String? = nil,
        metadataBaseDirectory: URL? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.gridRows = gridRows
        self.gridCols = gridCols
        self.tileCount = tileCount
        self.overlapPercent = overlapPercent
        self.strategy = strategy
        self.meanConfidence = meanConfidence
        self.minConfidence = minConfidence
        self.seams = seams
        self.rejectedSeams = rejectedSeams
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
        self.originOffsetX = originOffsetX
        self.originOffsetY = originOffsetY
        self.pixelSizeUm = pixelSizeUm
        self.projection = projection
        self.offsetConvention = offsetConvention
        self.metadataBaseDirectory = metadataBaseDirectory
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
    public var id: UInt32 { cellID }
    public let cellID: UInt32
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
        cellID: UInt32,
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
    /// Full 32-bit cell map supporting >65,535 cells without dropping high IDs.
    public let cellsByID32: [UInt32: DIPSCellStats]
    /// Full 32-bit ordered cell IDs in CSV row order.
    public let orderedCellIDs32: [UInt32]
    /// 16-bit projection of `cellsByID32` (`cellID <= 65535`) preserved for legacy UI callers.
    public let cellsByID: [UInt16: DIPSCellStats]
    /// 16-bit projection of `orderedCellIDs32` (`cellID <= 65535`) preserved for legacy UI callers.
    public let orderedCellIDs: [UInt16]
    public let wavelengths: [Int]
    public let signalProfileCounts: [String: Int]

    public var cellCount: Int { orderedCellIDs32.count }

    public subscript(_ id: UInt32) -> DIPSCellStats? { cellsByID32[id] }
    public subscript(_ id: UInt16) -> DIPSCellStats? { cellsByID32[UInt32(id)] }
    public subscript(_ id: Int) -> DIPSCellStats? {
        guard id >= 0, id <= Int(UInt32.max) else { return nil }
        return cellsByID32[UInt32(id)]
    }

    public init(
        csvURL: URL,
        cellsByID32: [UInt32: DIPSCellStats],
        orderedCellIDs32: [UInt32],
        wavelengths: [Int],
        signalProfileCounts: [String: Int]
    ) {
        self.csvURL = csvURL
        self.cellsByID32 = cellsByID32
        self.orderedCellIDs32 = orderedCellIDs32
        var map16: [UInt16: DIPSCellStats] = [:]
        map16.reserveCapacity(min(cellsByID32.count, Int(UInt16.max)))
        var order16: [UInt16] = []
        order16.reserveCapacity(min(orderedCellIDs32.count, Int(UInt16.max)))
        for id32 in orderedCellIDs32 where id32 <= UInt32(UInt16.max) {
            let id16 = UInt16(id32)
            order16.append(id16)
            if let cell = cellsByID32[id32] {
                map16[id16] = cell
            }
        }
        for (id32, cell) in cellsByID32 where id32 <= UInt32(UInt16.max) {
            let id16 = UInt16(id32)
            if map16[id16] == nil {
                map16[id16] = cell
            }
        }
        self.cellsByID = map16
        self.orderedCellIDs = order16
        self.wavelengths = wavelengths
        self.signalProfileCounts = signalProfileCounts
    }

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
        var map32: [UInt32: DIPSCellStats] = [:]
        map32.reserveCapacity(cellsByID.count)
        for (k, v) in cellsByID {
            map32[UInt32(k)] = v
        }
        self.cellsByID32 = map32
        self.orderedCellIDs32 = orderedCellIDs.map(UInt32.init)
        self.wavelengths = wavelengths
        self.signalProfileCounts = signalProfileCounts
    }
}

public enum DIPSCommandKind: String, CaseIterable, Sendable, Equatable, Codable, Hashable {
    case process
    case denoise
    case stitch
    case segment
    case cellpose
    case stats
    case spots
    case zproject

    public var title: String {
        switch self {
        case .process: return "Process (.ims → TIFF)"
        case .denoise: return "Denoise (Noise2Void)"
        case .stitch: return "Stitch (Mosaic)"
        case .segment: return "DIPS Segment (Folder)"
        case .cellpose: return "Cellpose (Any Image / ROI)"
        case .stats: return "Stats (Per-Cell CSV)"
        case .spots: return "Spotiflow (Single / Multi-Run Batch)"
        case .zproject: return "Z-Project"
        }
    }
}

/// Execution scope shared across Cellpose/SAM, Spotiflow, Mask Stats, and Analysis Studio.
public enum ROIRunScope: String, CaseIterable, Identifiable, Sendable, Codable {
    case fullImage = "Full Image"
    case activeRegion = "Active ROI / Crop"
    case selectedROIs = "Selected ROIs"
    case allManagedROIs = "All Managed ROIs"
    public var id: String { rawValue }
}

/// How newly generated Cellpose / SAM segmentation masks combine with existing mask layers.
public enum CellposeOutputMode: String, CaseIterable, Identifiable, Sendable, Codable {
    case addNewLayer = "Add as New Layer"
    case mergeIntoActive = "Merge into Active Layer"
    case replaceActive = "Replace Active Layer"
    public var id: String { rawValue }
}

/// Serializable ROI geometry passed to Python CellposeSAM & Spotiflow runners for exact per-ROI execution.
public struct ROIScopeGeometry: Sendable, Codable, Equatable {
    public let name: String
    /// `"rect"`, `"oval"`, or `"polygon"`
    public let shape: String
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    /// Optional polygon vertices in full-image pixel coordinates (`[[x, y], ...]`).
    public let polygon: [[Double]]?

    public init(name: String, shape: String = "rect", x: Int, y: Int, width: Int, height: Int, polygon: [[Double]]? = nil) {
        self.name = name
        self.shape = shape
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.polygon = polygon
    }

    public static func from(roi: ImageJROI, imageWidth: Int, imageHeight: Int) -> ROIScopeGeometry? {
        guard roi.type.isClosedArea else { return nil }
        let x0 = max(0, min(imageWidth - 1, Int(floor(roi.bounds.minX))))
        let y0 = max(0, min(imageHeight - 1, Int(floor(roi.bounds.minY))))
        let x1 = max(x0 + 1, min(imageWidth, Int(ceil(roi.bounds.maxX))))
        let y1 = max(y0 + 1, min(imageHeight, Int(ceil(roi.bounds.maxY))))
        let w = x1 - x0, h = y1 - y0
        guard w >= 8, h >= 8 else { return nil }
        switch roi.type {
        case .oval:
            return ROIScopeGeometry(name: roi.name, shape: "oval", x: x0, y: y0, width: w, height: h)
        case .polygon, .freehand, .traced:
            let pts = roi.points.count >= 3 ? roi.points.map { [Double($0.x), Double($0.y)] } : nil
            return ROIScopeGeometry(name: roi.name, shape: pts != nil ? "polygon" : "rect", x: x0, y: y0, width: w, height: h, polygon: pts)
        default:
            return ROIScopeGeometry(name: roi.name, shape: "rect", x: x0, y: y0, width: w, height: h)
        }
    }

    public static func from(rect: CGRect, name: String = "Crop", imageWidth: Int, imageHeight: Int) -> ROIScopeGeometry? {
        let x0 = max(0, min(imageWidth - 1, Int(floor(rect.minX))))
        let y0 = max(0, min(imageHeight - 1, Int(floor(rect.minY))))
        let x1 = max(x0 + 1, min(imageWidth, Int(ceil(rect.maxX))))
        let y1 = max(y0 + 1, min(imageHeight, Int(ceil(rect.maxY))))
        let w = x1 - x0, h = y1 - y0
        guard w >= 8, h >= 8 else { return nil }
        return ROIScopeGeometry(name: name, shape: "rect", x: x0, y: y0, width: w, height: h)
    }
}

/// Intensity normalization applied before Cellpose inference.
public enum CellposeIntensityScaling: String, CaseIterable, Identifiable, Sendable, Codable {
    case linear = "linear"
    case log = "log"
    case displayWindow = "display"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .linear: return "Linear (1–99%)"
        case .log: return "Log (log1p)"
        case .displayWindow: return "Display (B/W/γ)"
        }
    }
}

/// Configuration for running standalone Cellpose (v4 CellposeSAM `cpsam` or v3 `cyto3`/`nuclei`/`cyto2`/custom)
/// directly on any open Fieldglass image (`.ims`, OME-TIFF, BigTIFF, PNG, `.npy`, `.nrrd`), a single ROI, or batch Multi-ROIs!
public struct CellposeRunConfig: Sendable, Equatable, Codable {
    public var modelNameOrPath: String
    /// Optional friendly label for the resulting segmentation mask layer (e.g. `"Nuclei"`, `"Cytoplasm"`, `"Tumor ROIs"`).
    public var layerName: String
    /// 0-based channel index for primary segmentation signal (e.g. DAPI for nuclei, membrane for cyto3).
    public var primaryChannelIndex: Int
    /// Optional 0-based nuclear helper channel index (`nil` = single-channel segmentation).
    public var secondaryChannelIndex: Int?
    /// Cell diameter in pixels (`0` = automatic estimation).
    public var diameterPx: Double
    public var flowThreshold: Double
    public var cellprobThreshold: Double
    public var minSizePx: Int
    /// `"auto"` (ALWAYS prefers Apple Silicon MPS / CUDA GPU whenever available), `"mps"`, `"cuda"`, or `"cpu"`.
    public var device: String
    /// Full image, Active ROI/Crop, Selected ROIs, or All Managed ROIs.
    public var roiScope: ROIRunScope
    /// How the resulting mask attaches to Fieldglass's multi-layer mask stack.
    public var outputMode: CellposeOutputMode
    /// Intensity scaling before Cellpose inference (`.log` prevents single saturated hotspots from crushing dim foci).
    public var intensityScaling: CellposeIntensityScaling
    /// Legacy convenience alias kept in sync with `roiScope != .fullImage`.
    public var restrictToActiveROI: Bool {
        get { roiScope != .fullImage }
        set { roiScope = newValue ? .activeRegion : .fullImage }
    }

    public static let builtinModels: [String] = [
        "cpsam",
        "nuclei",
        "cyto3",
        "cyto2",
        "tissuenet_cp3",
        "livecell_cp3",
    ]

    public init(
        modelNameOrPath: String = "cpsam",
        layerName: String = "",
        primaryChannelIndex: Int = 0,
        secondaryChannelIndex: Int? = nil,
        diameterPx: Double = 0,
        flowThreshold: Double = 0.4,
        cellprobThreshold: Double = 0.0,
        minSizePx: Int = 15,
        device: String = "auto",
        roiScope: ROIRunScope = .fullImage,
        outputMode: CellposeOutputMode = .addNewLayer,
        intensityScaling: CellposeIntensityScaling = .linear,
        restrictToActiveROI: Bool = false
    ) {
        self.modelNameOrPath = modelNameOrPath
        self.layerName = layerName
        self.primaryChannelIndex = primaryChannelIndex
        self.secondaryChannelIndex = secondaryChannelIndex
        self.diameterPx = diameterPx
        self.flowThreshold = flowThreshold
        self.cellprobThreshold = cellprobThreshold
        self.minSizePx = minSizePx
        self.device = device
        self.roiScope = restrictToActiveROI ? .activeRegion : roiScope
        self.outputMode = outputMode
        self.intensityScaling = intensityScaling
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelNameOrPath = try c.decodeIfPresent(String.self, forKey: .modelNameOrPath) ?? "cpsam"
        layerName = try c.decodeIfPresent(String.self, forKey: .layerName) ?? ""
        primaryChannelIndex = try c.decodeIfPresent(Int.self, forKey: .primaryChannelIndex) ?? 0
        secondaryChannelIndex = try c.decodeIfPresent(Int.self, forKey: .secondaryChannelIndex)
        diameterPx = try c.decodeIfPresent(Double.self, forKey: .diameterPx) ?? 0
        flowThreshold = try c.decodeIfPresent(Double.self, forKey: .flowThreshold) ?? 0.4
        cellprobThreshold = try c.decodeIfPresent(Double.self, forKey: .cellprobThreshold) ?? 0.0
        minSizePx = try c.decodeIfPresent(Int.self, forKey: .minSizePx) ?? 15
        device = try c.decodeIfPresent(String.self, forKey: .device) ?? "auto"
        roiScope = try c.decodeIfPresent(ROIRunScope.self, forKey: .roiScope) ?? .fullImage
        outputMode = try c.decodeIfPresent(CellposeOutputMode.self, forKey: .outputMode) ?? .addNewLayer
        intensityScaling = try c.decodeIfPresent(CellposeIntensityScaling.self, forKey: .intensityScaling) ?? .linear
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
    public var stitchCropBlackBorders: Bool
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
        stitchCropBlackBorders: Bool = false,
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
        self.stitchCropBlackBorders = stitchCropBlackBorders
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
    /// Lossless 32-bit segmentation label plane preserved whenever loaded via `MaskReader` (>65,535 labels).
    public let maskPlane32: MaskPlane?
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
    /// All discovered Spotiflow runs under `_spots/` (e.g., `general`, `hybiss`, `synth_complex`) for multi-run comparison.
    public let spotiflowRuns: [SpotiflowRun]
    /// When a huge stitch (>16,384 px) was opened via pyramid or block-mean overview to fit Metal GPU textures,
    /// stores the overview downsample factor (`2`, `4`, …) and native full-resolution pixel dimensions.
    public let overviewDownsampleFactor: Int
    public let originalWidth: Int?
    public let originalHeight: Int?

    public var hasAnyRawSibling: Bool {
        channels.contains { $0.hasMatchingRawSibling }
    }

    public var hasMaskOverlay: Bool {
        maskPlane != nil || maskPlane32 != nil
    }

    /// Lossless 32-bit segmentation mask label lookup at pixel `(x, y)`:
    /// reads `maskPlane32` when present, else widens `maskPlane` to `UInt32` (`0` when out of bounds or absent).
    @inlinable
    public func maskLabel32(atX x: Int, y: Int) -> UInt32 {
        if let m32 = maskPlane32 {
            return m32.maskLabel32(atX: x, y: y)
        }
        if let m16 = maskPlane, let v = m16.sample(x: x, y: y) {
            return UInt32(v)
        }
        return 0
    }

    public var effectivePhysicalSizeYUm: Double? {
        physicalSizeYUm ?? physicalSizeXUm
    }

    public var hasValidCalibration: Bool {
        guard let x = physicalSizeXUm else { return false }
        return x.isFinite && x > 0
    }

    /// Returns a non-destructive copy of this bundle with updated physical XY pixel size and optional Z spacing.
    public func withPhysicalCalibration(xyUm: Double?, zSpacingUm: Double?) -> ChannelBundle {
        withPhysicalCalibration(xUm: xyUm, yUm: xyUm, zSpacingUm: zSpacingUm)
    }

    /// Returns a non-destructive copy of this bundle with updated physical X/Y pixel sizes and optional Z spacing.
    public func withPhysicalCalibration(xUm: Double?, yUm: Double?, zSpacingUm: Double?) -> ChannelBundle {
        let validX = xUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }
        let validY = yUm.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil } ?? validX
        let updatedDims = stackDimensions?.withZSpacing(zSpacingUm)
        return ChannelBundle(
            title: title,
            sourceDirectory: sourceDirectory,
            width: width,
            height: height,
            channels: channels,
            isStandardRGB: isStandardRGB,
            physicalSizeXUm: validX,
            physicalSizeYUm: validY,
            fileFormat: fileFormat,
            isLabelMask: isLabelMask,
            maskURL: maskURL,
            maskPlane: maskPlane,
            maskPlane32: maskPlane32,
            maskCellCount: maskCellCount,
            stackDimensions: updatedDims,
            sourceURLs: sourceURLs,
            dipsStages: dipsStages,
            dipsInfo: dipsInfo,
            dipsOverview: dipsOverview,
            stitchOverlay: stitchOverlay,
            cellTable: cellTable,
            spotiflow: spotiflow,
            spotiflowRuns: spotiflowRuns,
            overviewDownsampleFactor: overviewDownsampleFactor,
            originalWidth: originalWidth,
            originalHeight: originalHeight
        )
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
        maskPlane32: MaskPlane? = nil,
        maskCellCount: Int = 0,
        stackDimensions: StackDimensions? = nil,
        sourceURLs: [URL] = [],
        dipsStages: [DIPSStageEntry] = [],
        dipsInfo: DIPSMetadataSummary? = nil,
        dipsOverview: DIPSDatasetOverview? = nil,
        stitchOverlay: DIPSStitchOverlay? = nil,
        cellTable: DIPSCellTable? = nil,
        spotiflow: SpotiflowDataset? = nil,
        spotiflowRuns: [SpotiflowRun] = [],
        overviewDownsampleFactor: Int = 1,
        originalWidth: Int? = nil,
        originalHeight: Int? = nil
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
        self.maskPlane = maskPlane ?? maskPlane32?.toUInt16TIFFPlane()
        self.maskPlane32 = maskPlane32
        self.maskCellCount = maskCellCount
        self.stackDimensions = stackDimensions
        self.sourceURLs = sourceURLs
        self.dipsStages = dipsStages
        self.dipsInfo = dipsInfo
        self.dipsOverview = dipsOverview
        self.stitchOverlay = stitchOverlay
        self.cellTable = cellTable
        self.spotiflow = spotiflow ?? spotiflowRuns.first?.dataset
        self.spotiflowRuns = spotiflowRuns.isEmpty ? (spotiflow.map { [SpotiflowRun(id: "default", name: $0.modelName ?? "default", modelName: $0.modelName, directory: $0.sourceDirectory, dataset: $0)] } ?? []) : spotiflowRuns
        self.overviewDownsampleFactor = max(1, overviewDownsampleFactor)
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
    }
}

// MARK: - Spotiflow Subpixel Spot Detections

public struct SpotiflowSpot: Identifiable, Sendable, Equatable, Codable {
    public let id: Int
    public let xPx: Double
    public let yPx: Double
    public let zPx: Double?
    public let probability: Double
    public let wavelengthNm: Int?
    public let channelLabel: String
    public let cellID: UInt32?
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
        cellID: UInt32? = nil,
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

    private enum CodingKeys: String, CodingKey {
        case id, xPx, yPx, zPx, probability, wavelengthNm, channelLabel, cellID, peakIntensity
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(Int.self, forKey: .id)
        xPx = try c.decode(Double.self, forKey: .xPx)
        yPx = try c.decode(Double.self, forKey: .yPx)
        zPx = try c.decodeIfPresent(Double.self, forKey: .zPx)
        probability = try c.decode(Double.self, forKey: .probability)
        wavelengthNm = try c.decodeIfPresent(Int.self, forKey: .wavelengthNm)
        channelLabel = try c.decode(String.self, forKey: .channelLabel)
        cellID = try c.decodeIfPresent(UInt32.self, forKey: .cellID)
        peakIntensity = try c.decodeIfPresent(UInt16.self, forKey: .peakIntensity)
    }

    private static let genericUnassignedChannelLabels: Set<String> = [
        "all", "spots", "spot", "unknown", "default",
        "rs-fish", "rsfish", "spotiflow", "unassigned", "none",
    ]

    /// Normalizes a channel label for cross-engine spot matching:
    /// lowercases, trims whitespace, strips a leading `"partner:"` prefix and trailing `" nm"` / `"nm"` suffix.
    public static func normalizedChannelLabel(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("partner:") {
            s = String(s.dropFirst("partner:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if s.hasSuffix(" nm") {
            s = String(s.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if s.hasSuffix("nm"), s.count > 2 {
            let before = s[s.index(s.endIndex, offsetBy: -3)]
            if before.isNumber || before.isWhitespace {
                s = String(s.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    /// Parses a fluorescence wavelength in nanometres (`350...850`) from a channel or spot label
    /// (e.g., `"488 nm"`, `"Ch 488"`, `"561nm_PML"`, `"DAPI"` -> `405`).
    public static func parseWavelengthNm(in text: String) -> Int? {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        var fallback: Int? = nil
        for match in lower.matches(of: /([0-9]+)(?:\s*nm)?/) {
            guard match.1.count == 3, let nm = Int(match.1), (350...850).contains(nm) else { continue }
            if match.0.hasSuffix("nm") {
                return nm
            }
            if fallback == nil {
                fallback = nm
            }
        }
        if let fallback { return fallback }
        if lower.contains("dapi") || lower.contains("hoechst") {
            return 405
        }
        return nil
    }

    /// Parses a 1-based channel index token such as `"ch 2"`, `"channel 2"`, `"c2"`, or `"ch_02"`.
    private static func parseOneBasedChannelNumber(in normalized: String) -> Int? {
        guard let match = normalized.wholeMatch(of: /(?:channel|ch|c)[\s_\-:#]*0*([1-9][0-9]*)/) else {
            return nil
        }
        return Int(match.1)
    }

    /// Canonical matcher determining whether `spot` belongs to a specific channel in a stack of `totalChannelCount` channels.
    /// Guarantees unassigned/generic spots never get duplicated across every channel of a multi-channel stack.
    public static func spot(
        _ spot: SpotiflowSpot,
        matchesChannelIndex index: Int,
        label: String,
        wavelengthNm: Int?,
        totalChannelCount: Int
    ) -> Bool {
        let spotExplicitNm = spot.wavelengthNm.flatMap { $0 > 0 ? $0 : nil }
        let channelExplicitNm = wavelengthNm.flatMap { $0 > 0 ? $0 : nil }

        // 1. Explicit positive wavelengths on both sides take strict precedence.
        if let sNm = spotExplicitNm, let cNm = channelExplicitNm {
            return sNm == cNm
        }

        let normSpot = normalizedChannelLabel(spot.channelLabel)
        let normChan = normalizedChannelLabel(label)

        // 2. Unassigned / generic spot labels without wavelength ONLY match a single-channel image.
        let isGenericSpot = normSpot.isEmpty || genericUnassignedChannelLabels.contains(normSpot)
        if spotExplicitNm == nil && isGenericSpot {
            return totalChannelCount == 1
        }

        // 3. Cross-check wavelength parsed from labels when at least one side carries a wavelength.
        let spotEffectiveNm = spotExplicitNm ?? parseWavelengthNm(in: spot.channelLabel)
        let chanEffectiveNm = channelExplicitNm ?? parseWavelengthNm(in: label)
        if let sNm = spotExplicitNm, let cNm = chanEffectiveNm {
            return sNm == cNm
        }
        if let sNm = spotEffectiveNm, let cNm = channelExplicitNm {
            return sNm == cNm
        }
        if let sNm = spotEffectiveNm, let cNm = chanEffectiveNm {
            return sNm == cNm
        }

        // 4. Exact normalized label match (e.g., "GFP" == "gfp", "Partner: 488 nm" == "488").
        if !normSpot.isEmpty && !normChan.isEmpty && normSpot == normChan {
            return true
        }

        // 5. 1-based channel token match ("ch N", "channel N", "cN") when no wavelength conflicts.
        if let chNum = parseOneBasedChannelNumber(in: normSpot), chNum == index + 1 {
            return true
        }

        return false
    }

    /// Convenience wrapper around `SpotiflowSpot.spot(_:matchesChannelIndex:label:wavelengthNm:totalChannelCount:)`.
    public func matchesChannel(
        index: Int,
        label: String,
        wavelengthNm: Int?,
        totalChannelCount: Int
    ) -> Bool {
        Self.spot(
            self,
            matchesChannelIndex: index,
            label: label,
            wavelengthNm: wavelengthNm,
            totalChannelCount: totalChannelCount
        )
    }

    /// Convenience wrapper matching against a `LoadedChannel`.
    public func matchesChannel(_ channel: LoadedChannel, totalChannelCount: Int) -> Bool {
        Self.spot(
            self,
            matchesChannelIndex: channel.index,
            label: channel.label,
            wavelengthNm: channel.wavelengthNm,
            totalChannelCount: totalChannelCount
        )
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
    public let skippedRowCount: Int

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
        spotsOutsideCells: Int,
        skippedRowCount: Int = 0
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
        self.skippedRowCount = max(0, skippedRowCount)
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
    public let spotsPerCell: [UInt32: [Int: Int]]
    public let totalSpotsPerCell: [UInt32: Int]
    public let denseCluster: SpotiflowCluster?
    public let modelName: String?
    /// Count of malformed or unparseable CSV rows skipped during import (e.g. non-numeric coordinates or probability).
    public let skippedRowCount: Int

    public var totalCount: Int { spots.count }
    public var hasHeatmaps: Bool { channels.contains { $0.heatmapURL != nil } }

    public init(
        sourceDirectory: URL,
        channels: [SpotiflowChannelSummary],
        spots: [SpotiflowSpot],
        defaultThreshold: Double = 0.5,
        spotsPerCell: [UInt32: [Int: Int]] = [:],
        totalSpotsPerCell: [UInt32: Int] = [:],
        denseCluster: SpotiflowCluster? = nil,
        modelName: String? = nil,
        skippedRowCount: Int = 0
    ) {
        self.sourceDirectory = sourceDirectory
        self.channels = channels
        self.spots = spots
        self.defaultThreshold = defaultThreshold
        self.spotsPerCell = spotsPerCell
        self.totalSpotsPerCell = totalSpotsPerCell
        self.denseCluster = denseCluster
        self.modelName = modelName
        self.skippedRowCount = max(0, skippedRowCount)
    }
}

/// One named Spotiflow run discovered under `_spots/` or `_spots/<run_name>/` (enables instant A/B model switching).
public struct SpotiflowRun: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let modelName: String?
    public let directory: URL
    public let dataset: SpotiflowDataset

    public init(id: String, name: String, modelName: String?, directory: URL, dataset: SpotiflowDataset) {
        self.id = id
        self.name = name
        self.modelName = modelName
        self.directory = directory
        self.dataset = dataset
    }
}

/// Spatial nearest-neighbor consensus comparison between two Spotiflow runs (e.g., `general` vs `hybiss`).
public struct SpotiflowComparison: Sendable, Equatable {
    public let runAName: String
    public let runBName: String
    public let matchRadiusPx: Double
    public let sharedIDsA: Set<Int>
    public let sharedIDsB: Set<Int>
    public let onlyInA: [SpotiflowSpot]
    public let onlyInB: [SpotiflowSpot]
    public let sharedCount: Int
    public let meanDistancePx: Double

    public var totalA: Int { sharedCount + onlyInA.count }
    public var totalB: Int { sharedCount + onlyInB.count }
    public var f1Score: Double {
        let denom = totalA + totalB
        return denom > 0 ? (2.0 * Double(sharedCount)) / Double(denom) : 0
    }
    public var jaccard: Double {
        let union = sharedCount + onlyInA.count + onlyInB.count
        return union > 0 ? Double(sharedCount) / Double(union) : 0
    }

    public init(
        runAName: String,
        runBName: String,
        matchRadiusPx: Double,
        sharedIDsA: Set<Int>,
        sharedIDsB: Set<Int>,
        onlyInA: [SpotiflowSpot],
        onlyInB: [SpotiflowSpot],
        sharedCount: Int,
        meanDistancePx: Double
    ) {
        self.runAName = runAName
        self.runBName = runBName
        self.matchRadiusPx = matchRadiusPx
        self.sharedIDsA = sharedIDsA
        self.sharedIDsB = sharedIDsB
        self.onlyInA = onlyInA
        self.onlyInB = onlyInB
        self.sharedCount = sharedCount
        self.meanDistancePx = meanDistancePx
    }
}

/// Configuration for a single Spotiflow run inside a single or multi-model/per-channel batch.
public struct SpotiflowRunConfig: Identifiable, Sendable, Equatable, Codable {
    public static let builtinModels: [String] = ["general", "hybiss", "synth_complex", "fluo_live", "smfish_3d", "synth_3d"]

    public let id: UUID
    public var label: String
    public var modelNameOrPath: String
    /// Wavelengths to run on (empty = all non-DAPI fluorescence channels).
    public var channels: [Int]
    public var probThreshold: Double
    public var minDistance: Int
    public var subpix: Bool
    public var saveHeatmap: Bool
    public var device: String
    public var enabled: Bool

    public var safeSlug: String {
        let base = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = base.isEmpty ? URL(fileURLWithPath: modelNameOrPath).lastPathComponent : base
        let cleaned = raw.lowercased().map { ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" }
        let str = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "_-"))
        return str.isEmpty ? "run" : str
    }

    public init(
        id: UUID = UUID(),
        label: String = "general",
        modelNameOrPath: String = "general",
        channels: [Int] = [],
        probThreshold: Double = 0.30,
        minDistance: Int = 1,
        subpix: Bool = true,
        saveHeatmap: Bool = true,
        device: String = "auto",
        enabled: Bool = true
    ) {
        self.id = id
        self.label = label
        self.modelNameOrPath = modelNameOrPath
        self.channels = channels
        self.probThreshold = probThreshold
        self.minDistance = minDistance
        self.subpix = subpix
        self.saveHeatmap = saveHeatmap
        self.device = device
        self.enabled = enabled
    }
}

// MARK: - Spatial-First Spotiflow Analytics (O(N) single-pass for 110k+ spot stitches)

public struct SpotiflowColocalizedPair: Identifiable, Sendable, Equatable {
    public let id: Int
    public let spotA: SpotiflowSpot
    public let spotB: SpotiflowSpot
    public let distancePx: Double
    public let distanceNm: Double?
    public let cellID: UInt32?

    public init(id: Int, spotA: SpotiflowSpot, spotB: SpotiflowSpot, distancePx: Double, distanceNm: Double?, cellID: UInt32?) {
        self.id = id
        self.spotA = spotA
        self.spotB = spotB
        self.distancePx = distancePx
        self.distanceNm = distanceNm
        self.cellID = cellID
    }
}

/// Cross-channel spot overlap / colocalization summary computed in O(N) via spatial hashing.
public struct SpotiflowColocalizationSummary: Sendable, Equatable {
    public let channelALabel: String
    public let channelANm: Int?
    public let channelBLabel: String
    public let channelBNm: Int?
    public let radiusPx: Double
    public let totalA: Int
    public let totalB: Int
    public let colocalizedCount: Int
    public let meanDistancePx: Double
    public let medianDistancePx: Double
    public let colocalizedSpotIDs: Set<Int>
    public let perCellColocalized: [UInt32: Int]
    public let topPairs: [SpotiflowColocalizedPair]

    public var fractionOfA: Double { totalA > 0 ? Double(colocalizedCount) / Double(totalA) : 0 }
    public var fractionOfB: Double { totalB > 0 ? Double(colocalizedCount) / Double(totalB) : 0 }
    public var jaccard: Double {
        let union = totalA + totalB - colocalizedCount
        return union > 0 ? Double(colocalizedCount) / Double(union) : 0
    }

    public init(
        channelALabel: String,
        channelANm: Int?,
        channelBLabel: String,
        channelBNm: Int?,
        radiusPx: Double,
        totalA: Int,
        totalB: Int,
        colocalizedCount: Int,
        meanDistancePx: Double,
        medianDistancePx: Double,
        colocalizedSpotIDs: Set<Int>,
        perCellColocalized: [UInt32: Int],
        topPairs: [SpotiflowColocalizedPair]
    ) {
        self.channelALabel = channelALabel
        self.channelANm = channelANm
        self.channelBLabel = channelBLabel
        self.channelBNm = channelBNm
        self.radiusPx = radiusPx
        self.totalA = totalA
        self.totalB = totalB
        self.colocalizedCount = colocalizedCount
        self.meanDistancePx = meanDistancePx
        self.medianDistancePx = medianDistancePx
        self.colocalizedSpotIDs = colocalizedSpotIDs
        self.perCellColocalized = perCellColocalized
        self.topPairs = topPairs
    }
}

/// Spatial scope for Spotiflow Investigation: scopes analytics, histogram, and table to a
/// selected cell, dragged ROI box, clicked spot neighborhood, current viewport, or full image.
public enum SpotInvestigationScope: Sendable, Equatable, Hashable {
    case fullImage
    case viewport(minX: Double, minY: Double, maxX: Double, maxY: Double)
    case region(minX: Double, minY: Double, maxX: Double, maxY: Double)
    case cell(UInt32)
    case spotNeighborhood(spotID: Int, centerX: Double, centerY: Double, radiusPx: Double)

    public var shortLabel: String {
        switch self {
        case .fullImage: return "Full Image"
        case .viewport: return "Current View"
        case .region(let x0, let y0, let x1, let y1):
            return "ROI \(Int((x1 - x0).rounded()))×\(Int((y1 - y0).rounded())) px"
        case .cell(let cid): return "Cell #\(cid)"
        case .spotNeighborhood(let id, _, _, _): return "Spot #\(id) Area"
        }
    }

    @inlinable
    public func contains(_ spot: SpotiflowSpot) -> Bool {
        switch self {
        case .fullImage:
            return true
        case .viewport(let x0, let y0, let x1, let y1),
             .region(let x0, let y0, let x1, let y1):
            return spot.xPx >= x0 && spot.xPx <= x1 && spot.yPx >= y0 && spot.yPx <= y1
        case .cell(let cid):
            return spot.cellID == cid
        case .spotNeighborhood(_, let cx, let cy, let r):
            let dx = spot.xPx - cx
            let dy = spot.yPx - cy
            return (dx * dx + dy * dy) <= (r * r)
        }
    }
}

/// Precomputed single-pass O(N) summary for `SpotiflowInvestigatorView` so 110,000+ spots
/// open and scrub in < 15 ms with zero full sorting on `@MainActor`.
public struct SpotiflowAnalyticsSummary: Sendable, Equatable {
    public let totalInScope: Int
    public let passingCount: Int
    /// 32-bin probability histogram across `[0, 1]` for all spots matching scope + channel + cell filter.
    public let probabilityBins: [Int]
    public let perChannelTotal: [String: Int]
    public let perChannelPassing: [String: Int]
    /// Ranked `(cellID, spotCount)` pairs sorted descending by count (capped at top 80 cells).
    public let topCells: [(cellID: UInt32, count: Int)]
    public let totalCellsWithSpots: Int
    public let meanSpotsPerCell: Double
    /// Bounded top-K spots (default 300) selected in O(N) without sorting the full 110k array.
    public let topSpots: [SpotiflowSpot]

    public static func == (lhs: SpotiflowAnalyticsSummary, rhs: SpotiflowAnalyticsSummary) -> Bool {
        lhs.totalInScope == rhs.totalInScope &&
        lhs.passingCount == rhs.passingCount &&
        lhs.probabilityBins == rhs.probabilityBins &&
        lhs.perChannelTotal == rhs.perChannelTotal &&
        lhs.perChannelPassing == rhs.perChannelPassing &&
        lhs.totalCellsWithSpots == rhs.totalCellsWithSpots &&
        lhs.topSpots.count == rhs.topSpots.count &&
        lhs.topSpots.first?.id == rhs.topSpots.first?.id
    }

    public init(
        totalInScope: Int,
        passingCount: Int,
        probabilityBins: [Int],
        perChannelTotal: [String: Int],
        perChannelPassing: [String: Int],
        topCells: [(cellID: UInt32, count: Int)],
        totalCellsWithSpots: Int,
        meanSpotsPerCell: Double,
        topSpots: [SpotiflowSpot]
    ) {
        self.totalInScope = totalInScope
        self.passingCount = passingCount
        self.probabilityBins = probabilityBins
        self.perChannelTotal = perChannelTotal
        self.perChannelPassing = perChannelPassing
        self.topCells = topCells
        self.totalCellsWithSpots = totalCellsWithSpots
        self.meanSpotsPerCell = meanSpotsPerCell
        self.topSpots = topSpots
    }
}

/// 2D spatial hash grid for O(1) spot hit-testing and fast ROI/loupe neighbor queries on 110k+ spots.
public struct SpotiflowSpatialIndex: Sendable {
    public let cellSize: Double
    private let buckets: [Int64: [Int]]
    private let spots: [SpotiflowSpot]

    public init(spots: [SpotiflowSpot], cellSize: Double = 32.0) {
        self.cellSize = max(4.0, cellSize)
        self.spots = spots
        var grid: [Int64: [Int]] = [:]
        grid.reserveCapacity(min(spots.count, 32768))
        for (i, s) in spots.enumerated() {
            let cx = Int64(floor(s.xPx / self.cellSize))
            let cy = Int64(floor(s.yPx / self.cellSize))
            let key = (cx << 32) ^ (cy & 0xFFFF_FFFF)
            grid[key, default: []].append(i)
        }
        self.buckets = grid
    }

    /// Finds the nearest spot within `maxRadiusPx` of `(x, y)` passing `predicate` in O(1) time.
    public func nearestSpot(
        toX x: Double,
        y: Double,
        maxRadiusPx: Double,
        matching predicate: (SpotiflowSpot) -> Bool = { _ in true }
    ) -> SpotiflowSpot? {
        let r = max(0.5, maxRadiusPx)
        let r2 = r * r
        let minCX = Int64(floor((x - r) / cellSize))
        let maxCX = Int64(floor((x + r) / cellSize))
        let minCY = Int64(floor((y - r) / cellSize))
        let maxCY = Int64(floor((y + r) / cellSize))

        var best: SpotiflowSpot?
        var bestD2 = r2
        for cy in minCY...maxCY {
            for cx in minCX...maxCX {
                let key = (cx << 32) ^ (cy & 0xFFFF_FFFF)
                guard let indices = buckets[key] else { continue }
                for idx in indices {
                    let s = spots[idx]
                    let dx = s.xPx - x
                    let dy = s.yPx - y
                    let d2 = dx * dx + dy * dy
                    if d2 <= bestD2, predicate(s) {
                        bestD2 = d2
                        best = s
                    }
                }
            }
        }
        return best
    }

    /// Returns all spots within `[minX...maxX, minY...maxY]` in O(ROI area) time.
    public func spots(inMinX minX: Double, minY: Double, maxX: Double, maxY: Double) -> [SpotiflowSpot] {
        let minCX = Int64(floor(minX / cellSize))
        let maxCX = Int64(floor(maxX / cellSize))
        let minCY = Int64(floor(minY / cellSize))
        let maxCY = Int64(floor(maxY / cellSize))
        var out: [SpotiflowSpot] = []
        for cy in minCY...maxCY {
            for cx in minCX...maxCX {
                let key = (cx << 32) ^ (cy & 0xFFFF_FFFF)
                guard let indices = buckets[key] else { continue }
                for idx in indices {
                    let s = spots[idx]
                    if s.xPx >= minX && s.xPx <= maxX && s.yPx >= minY && s.yPx <= maxY {
                        out.append(s)
                    }
                }
            }
        }
        return out
    }

    /// Visits every spot whose bucket intersects `[minX...maxX] × [minY...maxY]` (exact bounds check included).
    public func forEachSpot(
        inMinX minX: Double,
        maxX: Double,
        minY: Double,
        maxY: Double,
        _ body: (SpotiflowSpot) -> Void
    ) {
        guard minX.isFinite, maxX.isFinite, minY.isFinite, maxY.isFinite else { return }
        let minCX = Int64(floor(minX / cellSize))
        let maxCX = Int64(floor(maxX / cellSize))
        let minCY = Int64(floor(minY / cellSize))
        let maxCY = Int64(floor(maxY / cellSize))
        guard minCX <= maxCX && minCY <= maxCY else { return }
        for cy in minCY...maxCY {
            for cx in minCX...maxCX {
                let key = (cx << 32) ^ (cy & 0xFFFF_FFFF)
                guard let indices = buckets[key] else { continue }
                for idx in indices {
                    let s = spots[idx]
                    if s.xPx >= minX && s.xPx <= maxX && s.yPx >= minY && s.yPx <= maxY {
                        body(s)
                    }
                }
            }
        }
    }
}
