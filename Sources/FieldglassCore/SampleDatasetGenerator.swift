import Foundation

/// Output descriptor returned by `SampleDatasetGenerator.ensureSampleDataset(in:)`.
public struct SampleDatasetResult: Sendable, Equatable {
    public let directory: URL
    public let fieldURLs: [URL]
    public let firstFieldURL: URL
    public let maskURL: URL

    public init(directory: URL, fieldURLs: [URL], firstFieldURL: URL, maskURL: URL) {
        self.directory = directory
        self.fieldURLs = fieldURLs
        self.firstFieldURL = firstFieldURL
        self.maskURL = maskURL
    }
}

/// Output descriptor returned by `SampleDatasetGenerator.ensureComparisonSampleDataset(in:)`.
public struct ComparisonSampleBundle: Sendable, Equatable {
    public let directory: URL
    public let imageURL: URL
    public let referenceMaskURL: URL
    public let competingMaskURL: URL
    public let spotsCSVURL: URL
    public let partnerImageURL: URL

    public init(
        directory: URL,
        imageURL: URL,
        referenceMaskURL: URL,
        competingMaskURL: URL,
        spotsCSVURL: URL,
        partnerImageURL: URL
    ) {
        self.directory = directory
        self.imageURL = imageURL
        self.referenceMaskURL = referenceMaskURL
        self.competingMaskURL = competingMaskURL
        self.spotsCSVURL = spotsCSVURL
        self.partnerImageURL = partnerImageURL
    }
}

/// Deterministic, zero-dependency generator for Fieldglass's built-in 4-channel 16-bit
/// calibrated fluorescence microscopy sample dataset (2 FOVs + exact nuclear instance masks).
public enum SampleDatasetGenerator {
    private static let imageWidth: Int = 1024
    private static let imageHeight: Int = 1024
    private static let comparisonImageWidth: Int = 512
    private static let comparisonImageHeight: Int = 512
    private static let physicalPixelSizeUm: Double = 0.12

    public static var defaultCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Fieldglass/SampleDataset-v2", isDirectory: true)
    }

    public static var defaultComparisonCacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("Fieldglass/SampleDataset-Compare-v1", isDirectory: true)
    }

    /// Ensures the built-in 2-FOV, 4-channel calibrated sample dataset and `_masks/` nuclear
    /// segmentation exist on disk, returning immediately if already cached and non-empty.
    public static func ensureSampleDataset(in directory: URL? = nil) throws -> SampleDatasetResult {
        let targetDir = directory ?? defaultCacheDirectory
        let masksDir = targetDir.appendingPathComponent("_masks", isDirectory: true)
        let field1URL = targetDir.appendingPathComponent("field_01_fluorescence.tif", isDirectory: false)
        let field2URL = targetDir.appendingPathComponent("field_02_fluorescence.tif", isDirectory: false)
        let mask1URL = masksDir.appendingPathComponent("field_01_fluorescence_mask.tif", isDirectory: false)
        let mask2URL = masksDir.appendingPathComponent("field_02_fluorescence_mask.tif", isDirectory: false)

        if isNonEmptyFile(field1URL) && isNonEmptyFile(field2URL) && isNonEmptyFile(mask1URL) {
            return SampleDatasetResult(
                directory: targetDir,
                fieldURLs: [field1URL, field2URL],
                firstFieldURL: field1URL,
                maskURL: mask1URL
            )
        }

        try FileManager.default.createDirectory(at: masksDir, withIntermediateDirectories: true)

        let jobs: [(seed: UInt64, imageURL: URL, maskURL: URL)] = [
            (1, field1URL, mask1URL),
            (2, field2URL, mask2URL),
        ]
        let errorBox = LockedError()
        DispatchQueue.concurrentPerform(iterations: jobs.count) { idx in
            let job = jobs[idx]
            do {
                try generateFieldOfView(
                    seed: job.seed,
                    imageURL: job.imageURL,
                    maskURL: job.maskURL,
                    sourceDirectory: targetDir
                )
            } catch {
                errorBox.record(error)
            }
        }
        if let err = errorBox.take() {
            throw err
        }

        return SampleDatasetResult(
            directory: targetDir,
            fieldURLs: [field1URL, field2URL],
            firstFieldURL: field1URL,
            maskURL: mask1URL
        )
    }

    /// Ensures the curated 3-channel (DAPI / Membrane / RNA-FISH) 512×512 comparison & registration
    /// demo dataset exists on disk, including Reference Mask A (20 cells), Competing Mask B
    /// (2 deliberate splits, 1 merge, 1 missing cell, and subtle 1–2 px boundary shifts), calibrated
    /// RNA-FISH spots CSV, and a slightly shifted confocal partner image for Wipe / Residual / Anaglyph QC.
    public static func ensureComparisonSampleDataset(in directory: URL? = nil) throws -> ComparisonSampleBundle {
        let targetDir = directory ?? defaultComparisonCacheDirectory
        let masksDir = targetDir.appendingPathComponent("_masks", isDirectory: true)
        let spotsDir = targetDir.appendingPathComponent("_spots", isDirectory: true)
        let imageURL = targetDir.appendingPathComponent("fov_01_fluorescence.tif", isDirectory: false)
        let referenceMaskURL = masksDir.appendingPathComponent("fov_01_fluorescence_mask.tif", isDirectory: false)
        let competingMaskURL = masksDir.appendingPathComponent("fov_01_fluorescence_alt_mask.tif", isDirectory: false)
        let spotsCSVURL = spotsDir.appendingPathComponent("fov_01_fluorescence_spots.csv", isDirectory: false)
        let partnerImageURL = targetDir.appendingPathComponent("fov_01_partner_confocal.tif", isDirectory: false)

        if isNonEmptyFile(imageURL)
            && isNonEmptyFile(referenceMaskURL)
            && isNonEmptyFile(competingMaskURL)
            && isNonEmptyFile(spotsCSVURL)
            && isNonEmptyFile(partnerImageURL) {
            return ComparisonSampleBundle(
                directory: targetDir,
                imageURL: imageURL,
                referenceMaskURL: referenceMaskURL,
                competingMaskURL: competingMaskURL,
                spotsCSVURL: spotsCSVURL,
                partnerImageURL: partnerImageURL
            )
        }

        try FileManager.default.createDirectory(at: masksDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: spotsDir, withIntermediateDirectories: true)

        try generateComparisonSample(
            imageURL: imageURL,
            referenceMaskURL: referenceMaskURL,
            competingMaskURL: competingMaskURL,
            spotsCSVURL: spotsCSVURL,
            partnerImageURL: partnerImageURL,
            sourceDirectory: targetDir
        )

        return ComparisonSampleBundle(
            directory: targetDir,
            imageURL: imageURL,
            referenceMaskURL: referenceMaskURL,
            competingMaskURL: competingMaskURL,
            spotsCSVURL: spotsCSVURL,
            partnerImageURL: partnerImageURL
        )
    }

    private final class LockedError: @unchecked Sendable {
        private let lock = NSLock()
        private var error: Error?

        func record(_ err: Error) {
            lock.lock()
            if error == nil { error = err }
            lock.unlock()
        }

        func take() -> Error? {
            lock.lock()
            defer { lock.unlock() }
            return error
        }
    }

    // MARK: - Deterministic PRNG (SplitMix64)

    private struct DeterministicRNG {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed &+ 0x9E3779B97F4A7C15
        }

        mutating func nextUInt64() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }

        mutating func nextDouble() -> Double {
            let shifted = nextUInt64() >> 11
            return Double(shifted) * (1.0 / 9007199254740992.0)
        }

        mutating func nextRange(_ lo: Double, _ hi: Double) -> Double {
            lo + (hi - lo) * nextDouble()
        }

        mutating func nextInt(in range: ClosedRange<Int>) -> Int {
            let span = UInt64(range.upperBound - range.lowerBound + 1)
            return range.lowerBound + Int(nextUInt64() % span)
        }
    }

    // MARK: - Synthetic Cell & Puncta Models

    private struct ChromatinFeature {
        let x: Float
        let y: Float
        let radiusSq: Float
        let invRadiusSq: Float
        /// Negative for dark nucleolar cavities, positive for bright heterochromatin chromocenters.
        let relativeStrength: Float
    }

    private struct NucleusCell {
        let id: UInt16
        let cx: Double
        let cy: Double
        let rx: Double
        let ry: Double
        let cosT: Double
        let sinT: Double
        let h2c: Float
        let h2s: Float
        let h3c: Float
        let h3s: Float
        let peakDAPI: Float
        let texPhaseX: Float
        let texPhaseY: Float
        let features: [ChromatinFeature]

        // Polarized cytoplasmic footprint for F-Actin & RNA territory
        let cytoCX: Double
        let cytoCY: Double
        let cytoRx: Double
        let cytoRy: Double
        let cytoCosT: Double
        let cytoSinT: Double
        let cytoH2c: Float
        let cytoH2s: Float
        let cytoH3c: Float
        let cytoH3s: Float
        let cytoPeak: Float
        let cortexPeak: Float
    }

    private struct StressFiber {
        let p0x: Double
        let p0y: Double
        let p1x: Double
        let p1y: Double
        let p2x: Double
        let p2y: Double
        let width: Double
        let peak: Float
        let beadFreq: Float
        let beadPhase: Float
    }

    private struct Punctum {
        let x: Double
        let y: Double
        let sigma: Double
        let amplitude: Double
    }

    // MARK: - Field of View Synthesis

    private static func generateFieldOfView(
        seed: UInt64,
        imageURL: URL,
        maskURL: URL,
        sourceDirectory: URL
    ) throws {
        let w = imageWidth
        let h = imageHeight
        let pixelCount = w * h

        var rng = DeterministicRNG(seed: seed &* 0xD1B54A32D192ED03 ^ 0x517CC1B727220A95)
        let cells = generateCells(width: w, height: h, targetCount: 26, rng: &rng)
        let fibers = generateStressFibers(cells: cells, width: w, height: h, rng: &rng)
        let rnaASpots = generateRNAASpots(cells: cells, targetCount: 420, width: w, height: h, rng: &rng)
        let rnaBSpots = generateRNABSpots(
            cells: cells,
            rnaASpots: rnaASpots,
            targetCount: 310,
            colocFraction: 0.355,
            width: w,
            height: h,
            rng: &rng
        )

        // 1. Render Ch 0 (405 nm · DAPI) + exact 16-bit nuclear instance mask
        var dapiBuf = [Float](repeating: 0.0, count: pixelCount)
        var maskPixels = [UInt16](repeating: 0, count: pixelCount)
        renderDAPIAndMask(cells: cells, width: w, height: h, dapi: &dapiBuf, mask: &maskPixels)

        // 2. Render Ch 1 (488 nm · F-Actin) — perinuclear halos, cortex, curved stress fibers
        var actinBuf = [Float](repeating: 0.0, count: pixelCount)
        var cellTerritory = [Float](repeating: 0.0, count: pixelCount)
        renderActinAndTerritory(
            cells: cells,
            fibers: fibers,
            width: w,
            height: h,
            actin: &actinBuf,
            territory: &cellTerritory
        )

        // 3. Render Ch 2 (561 nm · RNA A) — clean FISH dark background + crisp diffraction-limited puncta
        var rnaABuf = [Float](repeating: 0.0, count: pixelCount)
        splatPuncta(rnaASpots, width: w, height: h, into: &rnaABuf)

        // 4. Render Ch 3 (637 nm · RNA B) — clean FISH dark background + crisp puncta (~35% coloc)
        var rnaBBuf = [Float](repeating: 0.0, count: pixelCount)
        splatPuncta(rnaBSpots, width: w, height: h, into: &rnaBBuf)

        // 5. Finalize 16-bit camera readout (baseline + deterministic photon/read noise)
        let dapiPixels = finalizeChannel(
            signal: dapiBuf,
            baseline: 180.0,
            readNoise: 14.0,
            shotGain: 0.32,
            noiseSeed: seed &* 1009 &+ 11
        )
        let actinPixels = finalizeChannel(
            signal: actinBuf,
            baseline: 185.0,
            readNoise: 16.0,
            shotGain: 0.36,
            noiseSeed: seed &* 1009 &+ 29
        )
        let rnaAPixels = finalizeChannel(
            signal: rnaABuf,
            baseline: 175.0,
            readNoise: 15.0,
            shotGain: 0.28,
            noiseSeed: seed &* 1009 &+ 47
        )
        let rnaBPixels = finalizeChannel(
            signal: rnaBBuf,
            baseline: 170.0,
            readNoise: 15.0,
            shotGain: 0.28,
            noiseSeed: seed &* 1009 &+ 73
        )

        // 6. Export 4-channel calibrated ImageJ 16-bit TIFF
        let stubStats = ChannelStats(
            minValue: 0,
            maxValue: 65535,
            p001: 120,
            p01: 160,
            median: 220,
            p99: 26000,
            p999: 34000,
            clippedHighCount: 0,
            zeroCount: 0,
            totalPixels: pixelCount,
            displayBins: []
        )

        let channelSpecs: [(Int, String, Int, [UInt16], ChannelTint, UInt16, UInt16)] = [
            (0, "405 nm · DAPI", 405, dapiPixels, .blue, 140, 29000),
            (1, "488 nm · F-Actin", 488, actinPixels, .green, 140, 14500),
            (2, "561 nm · RNA A", 561, rnaAPixels, .magenta, 140, 12000),
            (3, "637 nm · RNA B", 637, rnaBPixels, .cyan, 140, 11000),
        ]

        var loadedChannels: [LoadedChannel] = []
        loadedChannels.reserveCapacity(4)
        for spec in channelSpecs {
            let meta = TIFFMetadata(
                width: w,
                height: h,
                bitsPerSample: 16,
                samplesPerPixel: 1,
                compression: 1,
                photometricInterpretation: 1,
                isBigEndian: false,
                ifdOffset: 0,
                imageDescription: nil,
                pageIndex: spec.0,
                totalPages: 4,
                channelName: spec.1,
                physicalSizeXUm: physicalPixelSizeUm,
                physicalSizeYUm: physicalPixelSizeUm,
                fileFormat: "ImageJ"
            )
            let plane = TIFFPlane(url: imageURL, metadata: meta, pixels: spec.3)
            let display = ChannelDisplaySettings(
                blackPoint: spec.5,
                whitePoint: spec.6,
                gamma: 1.0,
                tint: spec.4
            )
            loadedChannels.append(LoadedChannel(
                index: spec.0,
                label: spec.1,
                wavelengthNm: spec.2,
                plane: plane,
                stats: stubStats,
                rawSiblingURL: nil,
                rawPlane: nil,
                display: display
            ))
        }

        let bundle = ChannelBundle(
            title: imageURL.lastPathComponent,
            sourceDirectory: sourceDirectory,
            width: w,
            height: h,
            channels: loadedChannels,
            physicalSizeXUm: physicalPixelSizeUm,
            physicalSizeYUm: physicalPixelSizeUm,
            fileFormat: "ImageJ",
            sourceURLs: [imageURL]
        )

        try HeadlessExporter.writeRaw16BitTIFF(
            bundle: bundle,
            to: imageURL,
            showRaw: false,
            preserveAllChannels: true
        )

        // 7. Export exact 16-bit instance label mask (IDs 1...N)
        let maskMeta = TIFFMetadata(
            width: w,
            height: h,
            bitsPerSample: 16,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: 0,
            imageDescription: nil,
            pageIndex: 0,
            totalPages: 1,
            channelName: "Nuclei Mask",
            physicalSizeXUm: physicalPixelSizeUm,
            physicalSizeYUm: physicalPixelSizeUm,
            fileFormat: "ImageJ"
        )
        let maskPlane = TIFFPlane(url: maskURL, metadata: maskMeta, pixels: maskPixels)
        let maskChannel = LoadedChannel(
            index: 0,
            label: "Nuclei Mask",
            wavelengthNm: nil,
            plane: maskPlane,
            stats: stubStats,
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(
                blackPoint: 0,
                whitePoint: UInt16(max(1, cells.count)),
                gamma: 1.0,
                tint: .gray,
                lut: .grayscale
            )
        )
        let maskBundle = ChannelBundle(
            title: maskURL.lastPathComponent,
            sourceDirectory: maskURL.deletingLastPathComponent(),
            width: w,
            height: h,
            channels: [maskChannel],
            physicalSizeXUm: physicalPixelSizeUm,
            physicalSizeYUm: physicalPixelSizeUm,
            fileFormat: "ImageJ",
            isLabelMask: true,
            maskCellCount: cells.count,
            sourceURLs: [maskURL]
        )
        try HeadlessExporter.writeRaw16BitTIFF(
            bundle: maskBundle,
            to: maskURL,
            showRaw: false,
            preserveAllChannels: true
        )
    }

    // MARK: - Cell & Geometry Generation

    private static func generateCells(
        width: Int,
        height: Int,
        targetCount: Int,
        rng: inout DeterministicRNG
    ) -> [NucleusCell] {
        var cells: [NucleusCell] = []
        cells.reserveCapacity(targetCount)

        let margin = 70.0
        let minX = margin
        let maxX = Double(width) - margin
        let minY = margin
        let maxY = Double(height) - margin

        var candidates: [(Double, Double)] = []
        let cols = 6
        let rows = 5
        let cellW = (maxX - minX) / Double(cols)
        let cellH = (maxY - minY) / Double(rows)
        for gy in 0..<rows {
            for gx in 0..<cols {
                let jitterX = rng.nextRange(0.14, 0.86)
                let jitterY = rng.nextRange(0.14, 0.86)
                let px = minX + (Double(gx) + jitterX) * cellW
                let py = minY + (Double(gy) + jitterY) * cellH
                candidates.append((px, py))
            }
        }
        if candidates.count > 1 {
            for i in stride(from: candidates.count - 1, through: 1, by: -1) {
                let j = rng.nextInt(in: 0...i)
                candidates.swapAt(i, j)
            }
        }

        func tryAddCell(cx: Double, cy: Double) -> Bool {
            let rx = rng.nextRange(35.0, 55.0)
            let aspect = rng.nextRange(0.68, 0.92)
            let ry = max(28.0, min(55.0, rx * aspect))
            let maxR = max(rx, ry)

            for existing in cells {
                let existingMax = max(existing.rx, existing.ry)
                let minDist = (maxR + existingMax) * 1.18 + 14.0
                let dx = cx - existing.cx
                let dy = cy - existing.cy
                if (dx * dx + dy * dy) < (minDist * minDist) {
                    return false
                }
            }

            let theta = rng.nextRange(0.0, Double.pi)
            let cosT = cos(theta)
            let sinT = sin(theta)

            let h2c = Float(rng.nextRange(-0.055, 0.055))
            let h2s = Float(rng.nextRange(-0.055, 0.055))
            let h3c = Float(rng.nextRange(-0.045, 0.045))
            let h3s = Float(rng.nextRange(-0.045, 0.045))

            var features: [ChromatinFeature] = []
            let nucleoliCount = rng.nextInt(in: 1...2)
            for _ in 0..<nucleoliCount {
                let angle = rng.nextRange(0.0, 2.0 * Double.pi)
                let dist = rng.nextRange(0.10, 0.45)
                let lu = cos(angle) * rx * dist
                let lv = sin(angle) * ry * dist
                let fx = Float(cx + lu * cosT - lv * sinT)
                let fy = Float(cy + lu * sinT + lv * cosT)
                let rad = Float(rng.nextRange(9.0, 15.0))
                let r2 = rad * rad
                let depth = Float(-rng.nextRange(0.40, 0.56))
                features.append(ChromatinFeature(x: fx, y: fy, radiusSq: r2, invRadiusSq: 1.0 / r2, relativeStrength: depth))
            }

            let speckleCount = rng.nextInt(in: 1...3)
            for _ in 0..<speckleCount {
                let angle = rng.nextRange(0.0, 2.0 * Double.pi)
                let dist = rng.nextRange(0.18, 0.72)
                let lu = cos(angle) * rx * dist
                let lv = sin(angle) * ry * dist
                let fx = Float(cx + lu * cosT - lv * sinT)
                let fy = Float(cy + lu * sinT + lv * cosT)
                let rad = Float(rng.nextRange(5.5, 9.5))
                let r2 = rad * rad
                let boost = Float(rng.nextRange(0.26, 0.46))
                features.append(ChromatinFeature(x: fx, y: fy, radiusSq: r2, invRadiusSq: 1.0 / r2, relativeStrength: boost))
            }

            let cytoAngle = theta + rng.nextRange(-0.55, 0.55)
            let cytoCos = cos(cytoAngle)
            let cytoSin = sin(cytoAngle)
            let shiftMag = rng.nextRange(8.0, 22.0)
            let cytoCX = cx + cytoCos * shiftMag
            let cytoCY = cy + cytoSin * shiftMag
            let cytoRx = rx * rng.nextRange(2.05, 2.70)
            let cytoRy = ry * rng.nextRange(1.65, 2.20)

            let cellID = UInt16(cells.count + 1)
            let peakDAPI = Float(rng.nextRange(17500.0, 31500.0))
            let cytoPeak = Float(rng.nextRange(1400.0, 2800.0))
            let cortexPeak = Float(rng.nextRange(2600.0, 5400.0))

            cells.append(NucleusCell(
                id: cellID,
                cx: cx,
                cy: cy,
                rx: rx,
                ry: ry,
                cosT: cosT,
                sinT: sinT,
                h2c: h2c,
                h2s: h2s,
                h3c: h3c,
                h3s: h3s,
                peakDAPI: peakDAPI,
                texPhaseX: Float(rng.nextRange(0.0, 6.28)),
                texPhaseY: Float(rng.nextRange(0.0, 6.28)),
                features: features,
                cytoCX: cytoCX,
                cytoCY: cytoCY,
                cytoRx: cytoRx,
                cytoRy: cytoRy,
                cytoCosT: cytoCos,
                cytoSinT: cytoSin,
                cytoH2c: Float(rng.nextRange(-0.11, 0.11)),
                cytoH2s: Float(rng.nextRange(-0.11, 0.11)),
                cytoH3c: Float(rng.nextRange(-0.09, 0.09)),
                cytoH3s: Float(rng.nextRange(-0.09, 0.09)),
                cytoPeak: cytoPeak,
                cortexPeak: cortexPeak
            ))
            return true
        }

        for candidate in candidates {
            if cells.count >= targetCount { break }
            _ = tryAddCell(cx: candidate.0, cy: candidate.1)
        }

        var attempts = 0
        while cells.count < targetCount && attempts < 800 {
            attempts += 1
            let cx = rng.nextRange(minX, maxX)
            let cy = rng.nextRange(minY, maxY)
            _ = tryAddCell(cx: cx, cy: cy)
        }

        return cells
    }

    private static func generateStressFibers(
        cells: [NucleusCell],
        width: Int,
        height: Int,
        rng: inout DeterministicRNG
    ) -> [StressFiber] {
        var fibers: [StressFiber] = []
        fibers.reserveCapacity(cells.count * 12)

        let fw = Double(width - 1)
        let fh = Double(height - 1)

        for cell in cells {
            let fiberCount = rng.nextInt(in: 8...12)
            for fIdx in 0..<fiberCount {
                let sideSign = (fIdx % 2 == 0) ? 1.0 : -1.0
                let laneFrac = rng.nextRange(0.28, 0.92) * sideSign
                let startU = -cell.cytoRx * rng.nextRange(0.75, 1.08)
                let endU = cell.cytoRx * rng.nextRange(0.75, 1.08)
                let startV = cell.cytoRy * (laneFrac * rng.nextRange(0.55, 0.95))
                let endV = cell.cytoRy * (laneFrac * rng.nextRange(0.55, 0.95) + rng.nextRange(-0.22, 0.22))

                let midU = (startU + endU) * 0.5 + rng.nextRange(-18.0, 18.0)
                let bowExtra = sideSign * max(cell.ry * 0.65, cell.cytoRy * rng.nextRange(0.35, 0.78))
                let midV = (startV + endV) * 0.5 + bowExtra * rng.nextRange(0.45, 0.85)

                let p0x = min(max(cell.cytoCX + startU * cell.cytoCosT - startV * cell.cytoSinT, 4.0), fw - 4.0)
                let p0y = min(max(cell.cytoCY + startU * cell.cytoSinT + startV * cell.cytoCosT, 4.0), fh - 4.0)
                let p1x = min(max(cell.cytoCX + midU * cell.cytoCosT - midV * cell.cytoSinT, 4.0), fw - 4.0)
                let p1y = min(max(cell.cytoCY + midU * cell.cytoSinT + midV * cell.cytoCosT, 4.0), fh - 4.0)
                let p2x = min(max(cell.cytoCX + endU * cell.cytoCosT - endV * cell.cytoSinT, 4.0), fw - 4.0)
                let p2y = min(max(cell.cytoCY + endU * cell.cytoSinT + endV * cell.cytoCosT, 4.0), fh - 4.0)

                let widthPx = rng.nextRange(1.15, 2.25)
                let peak = Float(rng.nextRange(3400.0, 10800.0))
                fibers.append(StressFiber(
                    p0x: p0x, p0y: p0y,
                    p1x: p1x, p1y: p1y,
                    p2x: p2x, p2y: p2y,
                    width: widthPx,
                    peak: peak,
                    beadFreq: Float(rng.nextRange(10.0, 22.0)),
                    beadPhase: Float(rng.nextRange(0.0, 6.28))
                ))
            }
        }

        // Intercellular cortical actin cables connecting nearby cells
        for i in 0..<cells.count {
            let a = cells[i]
            for j in (i + 1)..<cells.count {
                let b = cells[j]
                let dx = b.cytoCX - a.cytoCX
                let dy = b.cytoCY - a.cytoCY
                let dist = sqrt(dx * dx + dy * dy)
                if dist > 110.0 && dist < 245.0 && rng.nextDouble() < 0.45 {
                    let nx = -dy / dist
                    let ny = dx / dist
                    let bow = rng.nextRange(-26.0, 26.0)
                    let midX = (a.cytoCX + b.cytoCX) * 0.5 + nx * bow
                    let midY = (a.cytoCY + b.cytoCY) * 0.5 + ny * bow
                    let startFrac = min(0.32, (a.rx * 0.85) / dist)
                    let endFrac = max(0.68, 1.0 - (b.rx * 0.85) / dist)
                    let p0x = a.cytoCX + dx * startFrac + nx * rng.nextRange(-14.0, 14.0)
                    let p0y = a.cytoCY + dy * startFrac + ny * rng.nextRange(-14.0, 14.0)
                    let p2x = a.cytoCX + dx * endFrac + nx * rng.nextRange(-14.0, 14.0)
                    let p2y = a.cytoCY + dy * endFrac + ny * rng.nextRange(-14.0, 14.0)
                    fibers.append(StressFiber(
                        p0x: min(max(p0x, 4.0), fw - 4.0),
                        p0y: min(max(p0y, 4.0), fh - 4.0),
                        p1x: min(max(midX, 4.0), fw - 4.0),
                        p1y: min(max(midY, 4.0), fh - 4.0),
                        p2x: min(max(p2x, 4.0), fw - 4.0),
                        p2y: min(max(p2y, 4.0), fh - 4.0),
                        width: rng.nextRange(1.3, 2.1),
                        peak: Float(rng.nextRange(2800.0, 7400.0)),
                        beadFreq: Float(rng.nextRange(12.0, 20.0)),
                        beadPhase: Float(rng.nextRange(0.0, 6.28))
                    ))
                }
            }
        }

        return fibers
    }

    private static func samplePointInCell(
        _ cell: NucleusCell,
        preferNuclear: Bool,
        width: Int,
        height: Int,
        rng: inout DeterministicRNG
    ) -> (Double, Double) {
        let angle = rng.nextRange(0.0, 2.0 * Double.pi)
        let x: Double
        let y: Double
        if preferNuclear {
            let r = sqrt(rng.nextDouble()) * 0.88
            let lu = cos(angle) * cell.rx * r
            let lv = sin(angle) * cell.ry * r
            x = cell.cx + lu * cell.cosT - lv * cell.sinT
            y = cell.cy + lu * cell.sinT + lv * cell.cosT
        } else {
            let r = sqrt(rng.nextRange(0.10, 0.92))
            let lu = cos(angle) * cell.cytoRx * r
            let lv = sin(angle) * cell.cytoRy * r
            x = cell.cytoCX + lu * cell.cytoCosT - lv * cell.cytoSinT
            y = cell.cytoCY + lu * cell.cytoSinT + lv * cell.cytoCosT
        }
        let clampedX = min(max(x, 18.0), Double(width - 19))
        let clampedY = min(max(y, 18.0), Double(height - 19))
        return (clampedX, clampedY)
    }

    private static func generateRNAASpots(
        cells: [NucleusCell],
        targetCount: Int,
        width: Int,
        height: Int,
        rng: inout DeterministicRNG
    ) -> [Punctum] {
        guard !cells.isEmpty else { return [] }
        var spots: [Punctum] = []
        spots.reserveCapacity(targetCount)

        let minSepSq = 5.0 * 5.0
        var attempts = 0
        while spots.count < targetCount && attempts < targetCount * 25 {
            attempts += 1
            let cell = cells[rng.nextInt(in: 0...(cells.count - 1))]
            let isNuclear = rng.nextDouble() < 0.28
            let pt = samplePointInCell(cell, preferNuclear: isNuclear, width: width, height: height, rng: &rng)

            var tooClose = false
            for existing in spots {
                let dx = pt.0 - existing.x
                let dy = pt.1 - existing.y
                if (dx * dx + dy * dy) < minSepSq {
                    tooClose = true
                    break
                }
            }
            if tooClose { continue }

            let sigma = rng.nextRange(1.30, 1.70)
            let amp = rng.nextRange(9500.0, 31500.0)
            spots.append(Punctum(x: pt.0, y: pt.1, sigma: sigma, amplitude: amp))
        }
        return spots
    }

    private static func generateRNABSpots(
        cells: [NucleusCell],
        rnaASpots: [Punctum],
        targetCount: Int,
        colocFraction: Double,
        width: Int,
        height: Int,
        rng: inout DeterministicRNG
    ) -> [Punctum] {
        guard !cells.isEmpty else { return [] }
        var spots: [Punctum] = []
        spots.reserveCapacity(targetCount)

        // ~35% genuine subpixel colocalization (0.4-1.4 px offset from distinct Ch 2 puncta)
        let colocTarget = min(rnaASpots.count, Int((Double(targetCount) * colocFraction).rounded()))
        var indices = Array(0..<rnaASpots.count)
        if indices.count > 1 {
            for i in stride(from: indices.count - 1, through: 1, by: -1) {
                let j = rng.nextInt(in: 0...i)
                indices.swapAt(i, j)
            }
        }

        let maxX = Double(width - 19)
        let maxY = Double(height - 19)
        for k in 0..<colocTarget {
            let partner = rnaASpots[indices[k]]
            let dist = rng.nextRange(0.40, 1.40)
            let angle = rng.nextRange(0.0, 2.0 * Double.pi)
            let sx = min(max(partner.x + cos(angle) * dist, 18.0), maxX)
            let sy = min(max(partner.y + sin(angle) * dist, 18.0), maxY)
            let sigma = rng.nextRange(1.30, 1.70)
            let amp = rng.nextRange(9500.0, 30500.0)
            spots.append(Punctum(x: sx, y: sy, sigma: sigma, amplitude: amp))
        }

        let minSameSepSq = 5.0 * 5.0
        let minCrossSepSq = 4.5 * 4.5
        var attempts = 0
        while spots.count < targetCount && attempts < targetCount * 30 {
            attempts += 1
            let cell = cells[rng.nextInt(in: 0...(cells.count - 1))]
            let isNuclear = rng.nextDouble() < 0.25
            let pt = samplePointInCell(cell, preferNuclear: isNuclear, width: width, height: height, rng: &rng)

            var clash = false
            for existing in spots {
                let dx = pt.0 - existing.x
                let dy = pt.1 - existing.y
                if (dx * dx + dy * dy) < minSameSepSq {
                    clash = true
                    break
                }
            }
            if clash { continue }
            for partner in rnaASpots {
                let dx = pt.0 - partner.x
                let dy = pt.1 - partner.y
                if (dx * dx + dy * dy) < minCrossSepSq {
                    clash = true
                    break
                }
            }
            if clash { continue }

            let sigma = rng.nextRange(1.30, 1.70)
            let amp = rng.nextRange(9000.0, 29500.0)
            spots.append(Punctum(x: pt.0, y: pt.1, sigma: sigma, amplitude: amp))
        }
        return spots
    }

    // MARK: - Fast Smooth Polynomial Helpers

    @inline(__always)
    private static func smoothFalloff(_ x: Float, edge0: Float, edge1: Float) -> Float {
        if x <= edge0 { return 1.0 }
        if x >= edge1 { return 0.0 }
        let t = (x - edge0) / (edge1 - edge0)
        return 1.0 - t * t * (3.0 - 2.0 * t)
    }

    @inline(__always)
    private static func smoothBump(_ x: Float, center: Float, invHalfWidth: Float) -> Float {
        let d = (x - center) * invHalfWidth
        let d2 = d * d
        if d2 >= 1.0 { return 0.0 }
        let m = 1.0 - d2
        return m * m
    }

    // MARK: - Rasterization (Tight Bounding Boxes, Fast Float Math)

    private static func renderDAPIAndMask(
        cells: [NucleusCell],
        width: Int,
        height: Int,
        dapi: inout [Float],
        mask: inout [UInt16]
    ) {
        dapi.withUnsafeMutableBufferPointer { dapiPtr in
            mask.withUnsafeMutableBufferPointer { maskPtr in
                let dapiBase = dapiPtr.baseAddress!
                let maskBase = maskPtr.baseAddress!

                for cell in cells {
                    let maxR = max(cell.rx, cell.ry)
                    let pad = Int(ceil(maxR * 1.22)) + 4
                    let x0 = max(0, Int(floor(cell.cx)) - pad)
                    let x1 = min(width - 1, Int(ceil(cell.cx)) + pad)
                    let y0 = max(0, Int(floor(cell.cy)) - pad)
                    let y1 = min(height - 1, Int(ceil(cell.cy)) + pad)

                    let cx = Float(cell.cx)
                    let cy = Float(cell.cy)
                    let invRx = Float(1.0 / cell.rx)
                    let invRy = Float(1.0 / cell.ry)
                    let cosT = Float(cell.cosT)
                    let sinT = Float(cell.sinT)
                    let peak = cell.peakDAPI
                    let h2c = cell.h2c
                    let h2s = cell.h2s
                    let h3c = cell.h3c
                    let h3s = cell.h3s
                    let features = cell.features
                    let cellID = cell.id

                    for y in y0...y1 {
                        let fy = Float(y)
                        let dy = fy - cy
                        let rowOffset = y * width
                        for x in x0...x1 {
                            let fx = Float(x)
                            let dx = fx - cx
                            let u = dx * cosT + dy * sinT
                            let v = -dx * sinT + dy * cosT
                            let nx = u * invRx
                            let ny = v * invRy
                            let r2 = nx * nx + ny * ny
                            if r2 > 1.48 { continue }

                            let r = sqrtf(r2)
                            let boundaryScale: Float
                            if r > 1e-5 {
                                let invR = 1.0 / r
                                let ux = nx * invR
                                let uy = ny * invR
                                let ux2 = ux * ux
                                let uy2 = uy * uy
                                let cos2 = ux2 - uy2
                                let sin2 = 2.0 * ux * uy
                                let cos3 = ux * (4.0 * ux2 - 3.0)
                                let sin3 = uy * (3.0 - 4.0 * uy2)
                                boundaryScale = 1.0 + h2c * cos2 + h2s * sin2 + h3c * cos3 + h3s * sin3
                            } else {
                                boundaryScale = 1.0
                            }

                            let rn = r / boundaryScale
                            if rn > 1.10 { continue }

                            let idx = rowOffset + x
                            if rn <= 1.0 {
                                maskBase[idx] = cellID
                            }

                            let edgeMask = smoothFalloff(rn, edge0: 0.88, edge1: 1.10)
                            let dome = max(Float(0.0), 1.0 - 0.34 * rn * rn)
                            let laminaRim = 0.28 * smoothBump(rn, center: 0.89, invHalfWidth: 4.8)
                            // Fast subtle deterministic chromatin granularity
                            let texWave = 1.0 + 0.06 * sinf(u * 0.16 + cell.texPhaseX) * cosf(v * 0.16 + cell.texPhaseY)

                            var factor = (0.72 * dome + laminaRim) * texWave

                            for feat in features {
                                let fdx = fx - feat.x
                                let fdy = fy - feat.y
                                let fd2 = fdx * fdx + fdy * fdy
                                if fd2 < feat.radiusSq {
                                    let m = 1.0 - fd2 * feat.invRadiusSq
                                    factor *= (1.0 + feat.relativeStrength * m * m)
                                }
                            }

                            let intensity = max(Float(0.0), peak * factor * edgeMask)
                            dapiBase[idx] += intensity
                        }
                    }
                }
            }
        }
    }

    private static func renderActinAndTerritory(
        cells: [NucleusCell],
        fibers: [StressFiber],
        width: Int,
        height: Int,
        actin: inout [Float],
        territory: inout [Float]
    ) {
        actin.withUnsafeMutableBufferPointer { actinPtr in
            territory.withUnsafeMutableBufferPointer { terrPtr in
                let actinBase = actinPtr.baseAddress!
                let terrBase = terrPtr.baseAddress!

                // 1. Perinuclear cytoplasm halos + cortical actin rim
                for cell in cells {
                    let maxR = max(cell.cytoRx, cell.cytoRy)
                    let pad = Int(ceil(maxR * 1.24)) + 6
                    let x0 = max(0, Int(floor(cell.cytoCX)) - pad)
                    let x1 = min(width - 1, Int(ceil(cell.cytoCX)) + pad)
                    let y0 = max(0, Int(floor(cell.cytoCY)) - pad)
                    let y1 = min(height - 1, Int(ceil(cell.cytoCY)) + pad)

                    let cx = Float(cell.cytoCX)
                    let cy = Float(cell.cytoCY)
                    let invRx = Float(1.0 / cell.cytoRx)
                    let invRy = Float(1.0 / cell.cytoRy)
                    let cosT = Float(cell.cytoCosT)
                    let sinT = Float(cell.cytoSinT)
                    let h2c = cell.cytoH2c
                    let h2s = cell.cytoH2s
                    let h3c = cell.cytoH3c
                    let h3s = cell.cytoH3s
                    let cytoPeak = cell.cytoPeak
                    let cortexPeak = cell.cortexPeak

                    let nucCX = Float(cell.cx)
                    let nucCY = Float(cell.cy)
                    let nucInvRx = Float(1.0 / cell.rx)
                    let nucInvRy = Float(1.0 / cell.ry)
                    let nucCos = Float(cell.cosT)
                    let nucSin = Float(cell.sinT)

                    for y in y0...y1 {
                        let fy = Float(y)
                        let dy = fy - cy
                        let ndy = fy - nucCY
                        let rowOffset = y * width
                        for x in x0...x1 {
                            let fx = Float(x)
                            let dx = fx - cx
                            let u = dx * cosT + dy * sinT
                            let v = -dx * sinT + dy * cosT
                            let nx = u * invRx
                            let ny = v * invRy
                            let r2 = nx * nx + ny * ny
                            if r2 > 1.62 { continue }

                            let r = sqrtf(r2)
                            let boundaryScale: Float
                            if r > 1e-5 {
                                let invR = 1.0 / r
                                let ux = nx * invR
                                let uy = ny * invR
                                let ux2 = ux * ux
                                let uy2 = uy * uy
                                let cos2 = ux2 - uy2
                                let sin2 = 2.0 * ux * uy
                                let cos3 = ux * (4.0 * ux2 - 3.0)
                                let sin3 = uy * (3.0 - 4.0 * uy2)
                                boundaryScale = 1.0 + h2c * cos2 + h2s * sin2 + h3c * cos3 + h3s * sin3
                            } else {
                                boundaryScale = 1.0
                            }

                            let rn = r / boundaryScale
                            if rn > 1.12 { continue }

                            let idx = rowOffset + x
                            let edgeMask = smoothFalloff(rn, edge0: 0.84, edge1: 1.12)

                            let terrVal = edgeMask * max(Float(0.0), 1.0 - 0.35 * rn * rn)
                            if terrVal > terrBase[idx] {
                                terrBase[idx] = terrVal
                            }

                            let ndx = fx - nucCX
                            let nu = ndx * nucCos + ndy * nucSin
                            let nv = -ndx * nucSin + ndy * nucCos
                            let nux = nu * nucInvRx
                            let nvy = nv * nucInvRy
                            let nr = sqrtf(nux * nux + nvy * nvy)

                            let periHalo = 0.78 * smoothBump(nr, center: 1.18, invHalfWidth: 1.35)
                            let nucExclusion = 0.52 + 0.48 * (1.0 - smoothFalloff(nr, edge0: 0.55, edge1: 1.15))
                            let cortexRim = cortexPeak * smoothBump(rn, center: 0.90, invHalfWidth: 5.5)

                            let body = cytoPeak * (0.55 * max(Float(0.0), 1.0 - 0.45 * rn * rn) + periHalo) * nucExclusion
                            actinBase[idx] += (body + cortexRim) * edgeMask
                        }
                    }
                }

                // 2. Curved filamentous stress fibers (quadratic Bézier -> 8-segment max-composited scratch)
                var scratch: [Float] = []
                let segCount = 8
                let invSeg = 1.0 / Double(segCount)

                for fiber in fibers {
                    let cutoffDist = fiber.width * 3.2
                    let radius = Int(ceil(cutoffDist)) + 1
                    let minFx = min(fiber.p0x, min(fiber.p1x, fiber.p2x))
                    let maxFx = max(fiber.p0x, max(fiber.p1x, fiber.p2x))
                    let minFy = min(fiber.p0y, min(fiber.p1y, fiber.p2y))
                    let maxFy = max(fiber.p0y, max(fiber.p1y, fiber.p2y))

                    let bx0 = max(0, Int(floor(minFx)) - radius)
                    let bx1 = min(width - 1, Int(ceil(maxFx)) + radius)
                    let by0 = max(0, Int(floor(minFy)) - radius)
                    let by1 = min(height - 1, Int(ceil(maxFy)) + radius)
                    if bx0 > bx1 || by0 > by1 { continue }

                    let bw = bx1 - bx0 + 1
                    let bh = by1 - by0 + 1
                    let area = bw * bh
                    if scratch.count < area {
                        scratch = [Float](repeating: 0.0, count: area)
                    } else {
                        scratch.withUnsafeMutableBufferPointer { sb in
                            sb.baseAddress!.initialize(repeating: 0.0, count: area)
                        }
                    }

                    let cutoffD2 = Float(cutoffDist * cutoffDist)
                    let invCutoffD2 = Float(1.0 / (cutoffDist * cutoffDist))
                    let peak = fiber.peak
                    let beadFreq = fiber.beadFreq
                    let beadPhase = fiber.beadPhase

                    scratch.withUnsafeMutableBufferPointer { sb in
                        let sBase = sb.baseAddress!
                        var prevX = fiber.p0x
                        var prevY = fiber.p0y

                        for s in 1...segCount {
                            let t1 = Double(s) * invSeg
                            let mt = 1.0 - t1
                            let curX = mt * mt * fiber.p0x + 2.0 * mt * t1 * fiber.p1x + t1 * t1 * fiber.p2x
                            let curY = mt * mt * fiber.p0y + 2.0 * mt * t1 * fiber.p1y + t1 * t1 * fiber.p2y

                            let segDx = Float(curX - prevX)
                            let segDy = Float(curY - prevY)
                            let segLenSq = segDx * segDx + segDy * segDy
                            if segLenSq > 1e-5 {
                                let invSegLenSq = 1.0 / segLenSq
                                let t0 = Float(Double(s - 1) * invSeg)
                                let invSegF = Float(invSeg)
                                let pX = Float(prevX)
                                let pY = Float(prevY)

                                let sx0 = max(bx0, Int(floor(min(prevX, curX))) - radius)
                                let sx1 = min(bx1, Int(ceil(max(prevX, curX))) + radius)
                                let sy0 = max(by0, Int(floor(min(prevY, curY))) - radius)
                                let sy1 = min(by1, Int(ceil(max(prevY, curY))) + radius)

                                if sx0 <= sx1 && sy0 <= sy1 {
                                    for py in sy0...sy1 {
                                        let dpy = Float(py) - pY
                                        let localRow = (py - by0) * bw
                                        for px in sx0...sx1 {
                                            let dpx = Float(px) - pX
                                            var proj = (dpx * segDx + dpy * segDy) * invSegLenSq
                                            if proj < 0.0 { proj = 0.0 }
                                            else if proj > 1.0 { proj = 1.0 }

                                            let ex = dpx - proj * segDx
                                            let ey = dpy - proj * segDy
                                            let d2 = ex * ex + ey * ey
                                            if d2 >= cutoffD2 { continue }

                                            let radial = 1.0 - d2 * invCutoffD2
                                            let profile = radial * radial * radial
                                            let uCurve = t0 + proj * invSegF
                                            let arch = 4.0 * uCurve * (1.0 - uCurve)
                                            let taper: Float = 0.25 + 0.75 * arch
                                            let bead: Float = 1.0 + 0.10 * cosf(uCurve * beadFreq + beadPhase)
                                            let val = peak * taper * bead * profile

                                            let sIdx = localRow + (px - bx0)
                                            if val > sBase[sIdx] {
                                                sBase[sIdx] = val
                                            }
                                        }
                                    }
                                }
                            }

                            prevX = curX
                            prevY = curY
                        }

                        for ly in 0..<bh {
                            let dstRow = (by0 + ly) * width + bx0
                            let srcRow = ly * bw
                            for lx in 0..<bw {
                                let v = sBase[srcRow + lx]
                                if v > 0.0 {
                                    actinBase[dstRow + lx] += v
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func splatPuncta(
        _ spots: [Punctum],
        width: Int,
        height: Int,
        into buffer: inout [Float]
    ) {
        buffer.withUnsafeMutableBufferPointer { bufPtr in
            let base = bufPtr.baseAddress!
            for spot in spots {
                let rad = Int(ceil(spot.sigma * 4.2))
                let x0 = max(0, Int(floor(spot.x)) - rad)
                let x1 = min(width - 1, Int(ceil(spot.x)) + rad)
                let y0 = max(0, Int(floor(spot.y)) - rad)
                let y1 = min(height - 1, Int(ceil(spot.y)) + rad)
                let invTwoSigmaSq = 1.0 / (2.0 * spot.sigma * spot.sigma)
                let amp = spot.amplitude

                for y in y0...y1 {
                    let dy = Double(y) - spot.y
                    let dy2 = dy * dy
                    let rowOffset = y * width
                    for x in x0...x1 {
                        let dx = Double(x) - spot.x
                        let r2 = dx * dx + dy2
                        let val = Float(amp * exp(-r2 * invTwoSigmaSq))
                        base[rowOffset + x] += val
                    }
                }
            }
        }
    }

    private static func finalizeChannel(
        signal: [Float],
        baseline: Float,
        readNoise: Float,
        shotGain: Float,
        noiseSeed: UInt64
    ) -> [UInt16] {
        let count = signal.count
        let readVar = readNoise * readNoise
        let scale: Float = 1.0 / 26754.0

        return [UInt16](unsafeUninitializedCapacity: count) { out, initialized in
            signal.withUnsafeBufferPointer { sigPtr in
                let src = sigPtr.baseAddress!
                let dst = out.baseAddress!
                var s: UInt64 = noiseSeed &+ 0x9E3779B97F4A7C15
                for i in 0..<count {
                    s = s &* 6364136223846793005 &+ 1442695040888963407
                    let u1 = Int32((s >> 17) & 0x7FFF)
                    let u2 = Int32((s >> 32) & 0x7FFF)
                    let u3 = Int32((s >> 47) & 0x7FFF)
                    let z = Float(u1 + u2 + u3 - 49150) * scale

                    let sig = src[i] > 0.0 ? src[i] : 0.0
                    let sigma = sqrtf(readVar + shotGain * sig)
                    let raw = baseline + sig + z * sigma
                    if raw <= 0.0 {
                        dst[i] = 0
                    } else if raw >= 65535.0 {
                        dst[i] = 65535
                    } else {
                        dst[i] = UInt16(raw)
                    }
                }
            }
            initialized = count
        }
    }

    // MARK: - Curated Dual-Mask Comparison & Registration Sample (512×512, 3-ch)

    private struct ComparisonCell {
        let id: UInt16
        let cx: Double
        let cy: Double
        let rx: Double
        let ry: Double
        let cosT: Double
        let sinT: Double
        let h2c: Float
        let h2s: Float
        let h3c: Float
        let h3s: Float
        let nucOffsetX: Double
        let nucOffsetY: Double
        let nucRx: Double
        let nucRy: Double
        let peakDAPI: Float
        let peakMembrane: Float
        let peakCyto: Float
        let texPhaseX: Float
        let texPhaseY: Float
        let features: [ChromatinFeature]
        let shiftX: Double
        let shiftY: Double
        let scaleB: Double
    }

    private struct ComparisonSpot {
        let x: Double
        let y: Double
        let sigma: Double
        let amplitude: Double
        let probability: Double
    }

    @inline(__always)
    private static func harmonicBoundaryScale(
        ux: Float,
        uy: Float,
        h2c: Float,
        h2s: Float,
        h3c: Float,
        h3s: Float
    ) -> Float {
        let ux2 = ux * ux
        let uy2 = uy * uy
        let cos2 = ux2 - uy2
        let sin2 = 2.0 * ux * uy
        let cos3 = ux * (4.0 * ux2 - 3.0)
        let sin3 = uy * (3.0 - 4.0 * uy2)
        return 1.0 + h2c * cos2 + h2s * sin2 + h3c * cos3 + h3s * sin3
    }

    private static func generateComparisonSample(
        imageURL: URL,
        referenceMaskURL: URL,
        competingMaskURL: URL,
        spotsCSVURL: URL,
        partnerImageURL: URL,
        sourceDirectory: URL
    ) throws {
        let w = comparisonImageWidth
        let h = comparisonImageHeight
        let pixelCount = w * h

        var rng = DeterministicRNG(seed: 0xC049_A510_0001_5EED)
        let cells = generateComparisonCells(rng: &rng)
        let spots = generateComparisonSpots(cells: cells, width: w, height: h, rng: &rng)

        var dapiBuf = [Float](repeating: 0.0, count: pixelCount)
        var membraneBuf = [Float](repeating: 0.0, count: pixelCount)
        var rnaBuf = [Float](repeating: 0.0, count: pixelCount)
        var maskAPixels = [UInt16](repeating: 0, count: pixelCount)

        renderComparisonDAPIAndMembraneAndMaskA(
            cells: cells,
            width: w,
            height: h,
            dapi: &dapiBuf,
            membrane: &membraneBuf,
            maskA: &maskAPixels
        )

        let puncta = spots.map { Punctum(x: $0.x, y: $0.y, sigma: $0.sigma, amplitude: $0.amplitude) }
        splatPuncta(puncta, width: w, height: h, into: &rnaBuf)

        let (maskBPixels, maskBCount) = renderComparisonMaskB(cells: cells, width: w, height: h)

        let primaryDAPI = finalizeChannel(
            signal: dapiBuf,
            baseline: 175.0,
            readNoise: 14.0,
            shotGain: 0.30,
            noiseSeed: 7001
        )
        let primaryMembrane = finalizeChannel(
            signal: membraneBuf,
            baseline: 185.0,
            readNoise: 15.0,
            shotGain: 0.34,
            noiseSeed: 7019
        )
        let primaryRNA = finalizeChannel(
            signal: rnaBuf,
            baseline: 170.0,
            readNoise: 14.0,
            shotGain: 0.28,
            noiseSeed: 7039
        )

        var partnerDAPIBuf = [Float](repeating: 0.0, count: pixelCount)
        var partnerMembraneBuf = [Float](repeating: 0.0, count: pixelCount)
        var partnerRNABuf = [Float](repeating: 0.0, count: pixelCount)
        resamplePartnerImage(
            width: w,
            height: h,
            srcDAPI: dapiBuf,
            srcMembrane: membraneBuf,
            srcRNA: rnaBuf,
            dstDAPI: &partnerDAPIBuf,
            dstMembrane: &partnerMembraneBuf,
            dstRNA: &partnerRNABuf
        )

        let partnerDAPI = finalizeChannel(
            signal: partnerDAPIBuf,
            baseline: 190.0,
            readNoise: 16.0,
            shotGain: 0.34,
            noiseSeed: 9103
        )
        let partnerMembrane = finalizeChannel(
            signal: partnerMembraneBuf,
            baseline: 195.0,
            readNoise: 17.0,
            shotGain: 0.38,
            noiseSeed: 9127
        )
        let partnerRNA = finalizeChannel(
            signal: partnerRNABuf,
            baseline: 180.0,
            readNoise: 15.0,
            shotGain: 0.31,
            noiseSeed: 9151
        )

        try writeComparisonImageTIFF(
            width: w,
            height: h,
            dapi: primaryDAPI,
            membrane: primaryMembrane,
            rna: primaryRNA,
            to: imageURL,
            sourceDirectory: sourceDirectory
        )
        try writeComparisonImageTIFF(
            width: w,
            height: h,
            dapi: partnerDAPI,
            membrane: partnerMembrane,
            rna: partnerRNA,
            to: partnerImageURL,
            sourceDirectory: sourceDirectory
        )
        try writeComparisonMaskTIFF(
            width: w,
            height: h,
            pixels: maskAPixels,
            cellCount: cells.count,
            label: "Reference Mask A",
            to: referenceMaskURL
        )
        try writeComparisonMaskTIFF(
            width: w,
            height: h,
            pixels: maskBPixels,
            cellCount: maskBCount,
            label: "Competing Mask B",
            to: competingMaskURL
        )
        try writeComparisonSpotsCSV(spots: spots, to: spotsCSVURL)
    }

    private static func generateComparisonCells(rng: inout DeterministicRNG) -> [ComparisonCell] {
        let colCenters: [Double] = [60.0, 158.0, 256.0, 354.0, 452.0]
        let rowCenters: [Double] = [68.0, 194.0, 320.0, 444.0]
        var cells: [ComparisonCell] = []
        cells.reserveCapacity(20)

        for row in 0..<4 {
            for col in 0..<5 {
                let id = UInt16(row * 5 + col + 1)
                let isSplit = (id == 2 || id == 14)
                let isMergeFirst = (id == 7)
                let isMergeSecond = (id == 8)
                let isMissing = (id == 19)

                let cx: Double
                let cy: Double
                let rx: Double
                let ry: Double
                let theta: Double
                let harmonicCap: Double

                if isMergeFirst {
                    cx = 180.0
                    cy = 194.0
                    rx = 23.0
                    ry = 20.5
                    theta = 0.08
                    harmonicCap = 0.02
                } else if isMergeSecond {
                    cx = 232.0
                    cy = 195.0
                    rx = 23.0
                    ry = 20.5
                    theta = -0.06
                    harmonicCap = 0.02
                } else if isSplit {
                    cx = colCenters[col] + rng.nextRange(-6.0, 6.0)
                    cy = rowCenters[row] + rng.nextRange(-8.0, 8.0)
                    rx = 29.0
                    ry = 19.5
                    theta = rng.nextRange(-0.40, 0.40)
                    harmonicCap = 0.025
                } else if isMissing {
                    cx = colCenters[col] + rng.nextRange(-7.0, 7.0)
                    cy = rowCenters[row] + rng.nextRange(-8.0, 8.0)
                    rx = 22.0
                    ry = 19.0
                    theta = rng.nextRange(0.0, Double.pi)
                    harmonicCap = 0.04
                } else {
                    cx = colCenters[col] + rng.nextRange(-8.0, 8.0)
                    cy = rowCenters[row] + rng.nextRange(-9.0, 9.0)
                    rx = rng.nextRange(22.5, 27.0)
                    ry = rx * rng.nextRange(0.76, 0.92)
                    theta = rng.nextRange(0.0, Double.pi)
                    harmonicCap = 0.045
                }

                let cosT = cos(theta)
                let sinT = sin(theta)
                let h2c = Float(rng.nextRange(-harmonicCap, harmonicCap))
                let h2s = Float(rng.nextRange(-harmonicCap, harmonicCap))
                let h3c = Float(rng.nextRange(-harmonicCap * 0.75, harmonicCap * 0.75))
                let h3s = Float(rng.nextRange(-harmonicCap * 0.75, harmonicCap * 0.75))

                let nucRx = rx * rng.nextRange(0.52, 0.60)
                let nucRy = ry * rng.nextRange(0.52, 0.60)
                let nucOffsetX = rng.nextRange(-1.8, 1.8)
                let nucOffsetY = rng.nextRange(-1.8, 1.8)
                let nucCX = cx + nucOffsetX
                let nucCY = cy + nucOffsetY

                var features: [ChromatinFeature] = []
                let nucAng = rng.nextRange(0.0, 2.0 * Double.pi)
                let nucDist = rng.nextRange(0.10, 0.36)
                let nlu = cos(nucAng) * nucRx * nucDist
                let nlv = sin(nucAng) * nucRy * nucDist
                let nfx = Float(nucCX + nlu * cosT - nlv * sinT)
                let nfy = Float(nucCY + nlu * sinT + nlv * cosT)
                let nrad = Float(rng.nextRange(4.2, 6.2))
                features.append(ChromatinFeature(
                    x: nfx,
                    y: nfy,
                    radiusSq: nrad * nrad,
                    invRadiusSq: 1.0 / (nrad * nrad),
                    relativeStrength: Float(-rng.nextRange(0.38, 0.52))
                ))

                let speckleCount = rng.nextInt(in: 1...2)
                for _ in 0..<speckleCount {
                    let ang = rng.nextRange(0.0, 2.0 * Double.pi)
                    let dist = rng.nextRange(0.18, 0.68)
                    let lu = cos(ang) * nucRx * dist
                    let lv = sin(ang) * nucRy * dist
                    let fx = Float(nucCX + lu * cosT - lv * sinT)
                    let fy = Float(nucCY + lu * sinT + lv * cosT)
                    let rad = Float(rng.nextRange(2.8, 4.6))
                    features.append(ChromatinFeature(
                        x: fx,
                        y: fy,
                        radiusSq: rad * rad,
                        invRadiusSq: 1.0 / (rad * rad),
                        relativeStrength: Float(rng.nextRange(0.28, 0.45))
                    ))
                }

                let dimScale: Float = isMissing ? 0.72 : 1.0
                let peakDAPI = Float(rng.nextRange(19500.0, 30500.0)) * dimScale
                let peakMembrane = Float(rng.nextRange(8200.0, 14200.0)) * dimScale
                let peakCyto = Float(rng.nextRange(1900.0, 3400.0)) * dimScale

                let shiftAngle = rng.nextRange(0.0, 2.0 * Double.pi)
                let shiftMag = (isSplit || isMergeFirst || isMergeSecond || isMissing)
                    ? 0.0
                    : rng.nextRange(1.25, 1.95)
                let shiftX = cos(shiftAngle) * shiftMag
                let shiftY = sin(shiftAngle) * shiftMag
                let scaleB: Double = (isSplit || isMergeFirst || isMergeSecond || isMissing)
                    ? 1.0
                    : ((id % 2 == 0) ? rng.nextRange(1.02, 1.055) : rng.nextRange(0.945, 0.98))

                cells.append(ComparisonCell(
                    id: id,
                    cx: cx,
                    cy: cy,
                    rx: rx,
                    ry: ry,
                    cosT: cosT,
                    sinT: sinT,
                    h2c: h2c,
                    h2s: h2s,
                    h3c: h3c,
                    h3s: h3s,
                    nucOffsetX: nucOffsetX,
                    nucOffsetY: nucOffsetY,
                    nucRx: nucRx,
                    nucRy: nucRy,
                    peakDAPI: peakDAPI,
                    peakMembrane: peakMembrane,
                    peakCyto: peakCyto,
                    texPhaseX: Float(rng.nextRange(0.0, 6.28)),
                    texPhaseY: Float(rng.nextRange(0.0, 6.28)),
                    features: features,
                    shiftX: shiftX,
                    shiftY: shiftY,
                    scaleB: scaleB
                ))
            }
        }
        return cells
    }

    private static func generateComparisonSpots(
        cells: [ComparisonCell],
        width: Int,
        height: Int,
        rng: inout DeterministicRNG
    ) -> [ComparisonSpot] {
        var spots: [ComparisonSpot] = []
        spots.reserveCapacity(cells.count * 9)

        let minSepSq = 16.0
        let maxX = Double(width - 13)
        let maxY = Double(height - 13)

        func boundaryPoint(for cell: ComparisonCell, angle: Double, radialFraction: Double) -> (Double, Double) {
            let ux = Float(cos(angle))
            let uy = Float(sin(angle))
            let bScale = Double(harmonicBoundaryScale(
                ux: ux, uy: uy,
                h2c: cell.h2c, h2s: cell.h2s, h3c: cell.h3c, h3s: cell.h3s
            ))
            let lu = Double(ux) * cell.rx * bScale * radialFraction
            let lv = Double(uy) * cell.ry * bScale * radialFraction
            let px = min(max(cell.cx + lu * cell.cosT - lv * cell.sinT, 12.0), maxX)
            let py = min(max(cell.cy + lu * cell.sinT + lv * cell.cosT, 12.0), maxY)
            return (px, py)
        }

        func tryAppend(x: Double, y: Double, rng: inout DeterministicRNG) -> Bool {
            for existing in spots {
                let dx = x - existing.x
                let dy = y - existing.y
                if (dx * dx + dy * dy) < minSepSq {
                    return false
                }
            }
            spots.append(ComparisonSpot(
                x: x,
                y: y,
                sigma: rng.nextRange(1.30, 1.56),
                amplitude: rng.nextRange(13500.0, 29500.0),
                probability: rng.nextRange(0.76, 0.98)
            ))
            return true
        }

        for cell in cells {
            let isSplit = (cell.id == 2 || cell.id == 14)

            // 6 interior spots per cell (for split cells, 3 strictly in left half & 3 strictly in right half)
            if isSplit {
                for side in [-1.0, 1.0] {
                    var placed = 0
                    var attempts = 0
                    while placed < 3 && attempts < 40 {
                        attempts += 1
                        let baseAngle = side < 0.0
                            ? rng.nextRange(Double.pi * 0.68, Double.pi * 1.32)
                            : rng.nextRange(-Double.pi * 0.32, Double.pi * 0.32)
                        let rFrac = rng.nextRange(0.28, 0.72)
                        let pt = boundaryPoint(for: cell, angle: baseAngle, radialFraction: rFrac)
                        if tryAppend(x: pt.0, y: pt.1, rng: &rng) {
                            placed += 1
                        }
                    }
                }
            } else {
                var placed = 0
                var attempts = 0
                while placed < 6 && attempts < 60 {
                    attempts += 1
                    let ang = rng.nextRange(0.0, 2.0 * Double.pi)
                    let rFrac = sqrt(rng.nextRange(0.04, 0.54))
                    let pt = boundaryPoint(for: cell, angle: ang, radialFraction: rFrac)
                    if tryAppend(x: pt.0, y: pt.1, rng: &rng) {
                        placed += 1
                    }
                }
            }

            // 3 boundary-zone spots per cell (for shifted cells, straddling Mask A vs Mask B edges)
            let shiftMag = sqrt(cell.shiftX * cell.shiftX + cell.shiftY * cell.shiftY)
            if shiftMag > 0.5 {
                let localShiftX = cell.shiftX * cell.cosT + cell.shiftY * cell.sinT
                let localShiftY = -cell.shiftX * cell.sinT + cell.shiftY * cell.cosT
                let shiftLocalAngle = atan2(localShiftY, localShiftX)
                let probes: [(Double, Double)] = [
                    (shiftLocalAngle + rng.nextRange(-0.18, 0.18), 1.03),
                    (shiftLocalAngle + Double.pi + rng.nextRange(-0.18, 0.18), 0.94),
                    (shiftLocalAngle + Double.pi * 0.5 + rng.nextRange(-0.35, 0.35), 0.96),
                ]
                for (ang, rFrac) in probes {
                    var offset = 0.0
                    for _ in 0..<8 {
                        let pt = boundaryPoint(for: cell, angle: ang + offset, radialFraction: rFrac)
                        if tryAppend(x: pt.0, y: pt.1, rng: &rng) { break }
                        offset += 0.22
                    }
                }
            } else {
                var placed = 0
                var attempts = 0
                while placed < 3 && attempts < 30 {
                    attempts += 1
                    let ang = rng.nextRange(0.0, 2.0 * Double.pi)
                    let rFrac = rng.nextRange(0.86, 0.95)
                    let pt = boundaryPoint(for: cell, angle: ang, radialFraction: rFrac)
                    if tryAppend(x: pt.0, y: pt.1, rng: &rng) {
                        placed += 1
                    }
                }
            }
        }

        return spots
    }

    private static func renderComparisonDAPIAndMembraneAndMaskA(
        cells: [ComparisonCell],
        width: Int,
        height: Int,
        dapi: inout [Float],
        membrane: inout [Float],
        maskA: inout [UInt16]
    ) {
        dapi.withUnsafeMutableBufferPointer { dapiPtr in
            membrane.withUnsafeMutableBufferPointer { memPtr in
                maskA.withUnsafeMutableBufferPointer { maskPtr in
                    let dapiBase = dapiPtr.baseAddress!
                    let memBase = memPtr.baseAddress!
                    let maskBase = maskPtr.baseAddress!

                    for cell in cells {
                        let maxR = max(cell.rx, cell.ry)
                        let pad = Int(ceil(maxR * 1.20)) + 4
                        let x0 = max(0, Int(floor(cell.cx)) - pad)
                        let x1 = min(width - 1, Int(ceil(cell.cx)) + pad)
                        let y0 = max(0, Int(floor(cell.cy)) - pad)
                        let y1 = min(height - 1, Int(ceil(cell.cy)) + pad)

                        let cx = Float(cell.cx)
                        let cy = Float(cell.cy)
                        let invRx = Float(1.0 / cell.rx)
                        let invRy = Float(1.0 / cell.ry)
                        let cosT = Float(cell.cosT)
                        let sinT = Float(cell.sinT)
                        let h2c = cell.h2c
                        let h2s = cell.h2s
                        let h3c = cell.h3c
                        let h3s = cell.h3s

                        let nucCX = Float(cell.cx + cell.nucOffsetX)
                        let nucCY = Float(cell.cy + cell.nucOffsetY)
                        let invNucRx = Float(1.0 / cell.nucRx)
                        let invNucRy = Float(1.0 / cell.nucRy)

                        let peakDAPI = cell.peakDAPI
                        let peakMem = cell.peakMembrane
                        let peakCyto = cell.peakCyto
                        let features = cell.features
                        let cellID = cell.id

                        for y in y0...y1 {
                            let fy = Float(y)
                            let dy = fy - cy
                            let ndy = fy - nucCY
                            let rowOffset = y * width
                            for x in x0...x1 {
                                let fx = Float(x)
                                let dx = fx - cx
                                let u = dx * cosT + dy * sinT
                                let v = -dx * sinT + dy * cosT
                                let nx = u * invRx
                                let ny = v * invRy
                                let r2 = nx * nx + ny * ny
                                if r2 > 1.48 { continue }

                                let r = sqrtf(r2)
                                let boundaryScale: Float
                                if r > 1e-5 {
                                    let invR = 1.0 / r
                                    boundaryScale = harmonicBoundaryScale(
                                        ux: nx * invR,
                                        uy: ny * invR,
                                        h2c: h2c,
                                        h2s: h2s,
                                        h3c: h3c,
                                        h3s: h3s
                                    )
                                } else {
                                    boundaryScale = 1.0
                                }

                                let rn = r / boundaryScale
                                if rn > 1.12 { continue }

                                let idx = rowOffset + x
                                if rn <= 1.0 {
                                    maskBase[idx] = cellID
                                }

                                // Membrane channel: crisp plasma membrane rim + soft cytoplasmic glow
                                let memEdge = smoothFalloff(rn, edge0: 0.94, edge1: 1.11)
                                let rim = peakMem * smoothBump(rn, center: 0.93, invHalfWidth: 7.2)
                                let cyto = peakCyto * (0.48 * max(Float(0.0), 1.0 - 0.35 * rn * rn)) * memEdge
                                let memTex = 1.0 + 0.05 * sinf(u * 0.22 + cell.texPhaseX) * cosf(v * 0.22 + cell.texPhaseY)
                                memBase[idx] += max(Float(0.0), (rim + cyto) * memTex)

                                // DAPI nuclear channel inside cell body
                                let ndx = fx - nucCX
                                let nu = ndx * cosT + ndy * sinT
                                let nv = -ndx * sinT + ndy * cosT
                                let nnx = nu * invNucRx
                                let nny = nv * invNucRy
                                let nr2 = nnx * nnx + nny * nny
                                if nr2 <= 1.45 {
                                    let nr = sqrtf(nr2)
                                    let nScale: Float
                                    if nr > 1e-5 {
                                        let invNR = 1.0 / nr
                                        nScale = harmonicBoundaryScale(
                                            ux: nnx * invNR,
                                            uy: nny * invNR,
                                            h2c: h2c * 0.65,
                                            h2s: h2s * 0.65,
                                            h3c: h3c * 0.65,
                                            h3s: h3s * 0.65
                                        )
                                    } else {
                                        nScale = 1.0
                                    }
                                    let nrn = nr / nScale
                                    if nrn <= 1.10 {
                                        let edgeMask = smoothFalloff(nrn, edge0: 0.86, edge1: 1.10)
                                        let dome = max(Float(0.0), 1.0 - 0.34 * nrn * nrn)
                                        let laminaRim = 0.26 * smoothBump(nrn, center: 0.88, invHalfWidth: 4.8)
                                        let texWave = 1.0 + 0.06 * sinf(nu * 0.24 + cell.texPhaseX) * cosf(nv * 0.24 + cell.texPhaseY)
                                        var factor = (0.74 * dome + laminaRim) * texWave
                                        for feat in features {
                                            let fdx = fx - feat.x
                                            let fdy = fy - feat.y
                                            let fd2 = fdx * fdx + fdy * fdy
                                            if fd2 < feat.radiusSq {
                                                let m = 1.0 - fd2 * feat.invRadiusSq
                                                factor *= (1.0 + feat.relativeStrength * m * m)
                                            }
                                        }
                                        dapiBase[idx] += max(Float(0.0), peakDAPI * factor * edgeMask)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func renderComparisonMaskB(
        cells: [ComparisonCell],
        width: Int,
        height: Int
    ) -> (pixels: [UInt16], uniqueCount: Int) {
        var maskB = [UInt16](repeating: 0, count: width * height)
        var nextLabel: UInt16 = 1
        var mergedLabel: UInt16 = 0
        var mergeCellA: ComparisonCell? = nil

        maskB.withUnsafeMutableBufferPointer { maskPtr in
            let maskBase = maskPtr.baseAddress!

            for cell in cells {
                // Deliberate missing cell (#19): omitted from Competing Mask B
                if cell.id == 19 { continue }

                // Deliberate split cells (#2 and #14): bisected along minor axis into two daughter IDs
                if cell.id == 2 || cell.id == 14 {
                    let leftLabel = nextLabel
                    nextLabel += 1
                    let rightLabel = nextLabel
                    nextLabel += 1

                    let maxR = max(cell.rx, cell.ry)
                    let pad = Int(ceil(maxR * 1.18)) + 3
                    let x0 = max(0, Int(floor(cell.cx)) - pad)
                    let x1 = min(width - 1, Int(ceil(cell.cx)) + pad)
                    let y0 = max(0, Int(floor(cell.cy)) - pad)
                    let y1 = min(height - 1, Int(ceil(cell.cy)) + pad)

                    let cx = Float(cell.cx)
                    let cy = Float(cell.cy)
                    let invRx = Float(1.0 / cell.rx)
                    let invRy = Float(1.0 / cell.ry)
                    let cosT = Float(cell.cosT)
                    let sinT = Float(cell.sinT)

                    for y in y0...y1 {
                        let dy = Float(y) - cy
                        let rowOffset = y * width
                        for x in x0...x1 {
                            let dx = Float(x) - cx
                            let u = dx * cosT + dy * sinT
                            let v = -dx * sinT + dy * cosT
                            let nx = u * invRx
                            let ny = v * invRy
                            let r2 = nx * nx + ny * ny
                            if r2 > 1.35 { continue }
                            let r = sqrtf(r2)
                            let bScale = r > 1e-5
                                ? harmonicBoundaryScale(
                                    ux: nx / r, uy: ny / r,
                                    h2c: cell.h2c, h2s: cell.h2s, h3c: cell.h3c, h3s: cell.h3s
                                )
                                : 1.0
                            if r / bScale <= 1.0 {
                                if u < -0.75 {
                                    maskBase[rowOffset + x] = leftLabel
                                } else if u > 0.75 {
                                    maskBase[rowOffset + x] = rightLabel
                                }
                            }
                        }
                    }
                    continue
                }

                // Deliberate merge (#7 and #8): assigned identical Mask B label + connecting bridge
                let assignedLabel: UInt16
                let targetCX: Double
                let targetCY: Double
                let targetRx: Double
                let targetRy: Double

                if cell.id == 7 {
                    mergedLabel = nextLabel
                    nextLabel += 1
                    mergeCellA = cell
                    assignedLabel = mergedLabel
                    targetCX = cell.cx
                    targetCY = cell.cy
                    targetRx = cell.rx
                    targetRy = cell.ry
                } else if cell.id == 8 {
                    assignedLabel = mergedLabel
                    targetCX = cell.cx
                    targetCY = cell.cy
                    targetRx = cell.rx
                    targetRy = cell.ry
                } else {
                    assignedLabel = nextLabel
                    nextLabel += 1
                    targetCX = cell.cx + cell.shiftX
                    targetCY = cell.cy + cell.shiftY
                    targetRx = cell.rx * cell.scaleB
                    targetRy = cell.ry * cell.scaleB
                }

                let maxR = max(targetRx, targetRy)
                let pad = Int(ceil(maxR * 1.18)) + 3
                let x0 = max(0, Int(floor(targetCX)) - pad)
                let x1 = min(width - 1, Int(ceil(targetCX)) + pad)
                let y0 = max(0, Int(floor(targetCY)) - pad)
                let y1 = min(height - 1, Int(ceil(targetCY)) + pad)

                let cx = Float(targetCX)
                let cy = Float(targetCY)
                let invRx = Float(1.0 / targetRx)
                let invRy = Float(1.0 / targetRy)
                let cosT = Float(cell.cosT)
                let sinT = Float(cell.sinT)

                for y in y0...y1 {
                    let dy = Float(y) - cy
                    let rowOffset = y * width
                    for x in x0...x1 {
                        let dx = Float(x) - cx
                        let u = dx * cosT + dy * sinT
                        let v = -dx * sinT + dy * cosT
                        let nx = u * invRx
                        let ny = v * invRy
                        let r2 = nx * nx + ny * ny
                        if r2 > 1.35 { continue }
                        let r = sqrtf(r2)
                        let bScale = r > 1e-5
                            ? harmonicBoundaryScale(
                                ux: nx / r, uy: ny / r,
                                h2c: cell.h2c, h2s: cell.h2s, h3c: cell.h3c, h3s: cell.h3s
                            )
                            : 1.0
                        if r / bScale <= 1.0 {
                            maskBase[rowOffset + x] = assignedLabel
                        }
                    }
                }

                // Paint smooth neck connecting merged doublet (#7 + #8) into one contiguous object
                if cell.id == 8, let first = mergeCellA {
                    let midX = Float((first.cx + cell.cx) * 0.5)
                    let midY = Float((first.cy + cell.cy) * 0.5)
                    let brX: Float = 28.0
                    let brY: Float = 13.0
                    let invBrX: Float = 1.0 / brX
                    let invBrY: Float = 1.0 / brY
                    let bx0 = max(0, Int(midX - brX) - 1)
                    let bx1 = min(width - 1, Int(midX + brX) + 1)
                    let by0 = max(0, Int(midY - brY) - 1)
                    let by1 = min(height - 1, Int(midY + brY) + 1)
                    for y in by0...by1 {
                        let ny = (Float(y) - midY) * invBrY
                        let ny2 = ny * ny
                        let rowOffset = y * width
                        for x in bx0...bx1 {
                            let nx = (Float(x) - midX) * invBrX
                            if nx * nx + ny2 <= 1.0 {
                                maskBase[rowOffset + x] = mergedLabel
                            }
                        }
                    }
                }
            }
        }

        return (maskB, Int(nextLabel - 1))
    }

    private static func resamplePartnerImage(
        width w: Int,
        height h: Int,
        srcDAPI: [Float],
        srcMembrane: [Float],
        srcRNA: [Float],
        dstDAPI: inout [Float],
        dstMembrane: inout [Float],
        dstRNA: inout [Float]
    ) {
        let halfW = Float(w) * 0.5
        let halfH = Float(h) * 0.5
        // Subtle confocal modality offset: +3.6 px X, -2.4 px Y, +0.35 deg rotation
        let shiftX: Float = 3.6
        let shiftY: Float = -2.4
        let angleRad: Float = 0.35 * Float.pi / 180.0
        let cosA = cosf(angleRad)
        let sinA = sinf(angleRad)

        srcDAPI.withUnsafeBufferPointer { s0Buf in
            srcMembrane.withUnsafeBufferPointer { s1Buf in
                srcRNA.withUnsafeBufferPointer { s2Buf in
                    dstDAPI.withUnsafeMutableBufferPointer { d0Buf in
                        dstMembrane.withUnsafeMutableBufferPointer { d1Buf in
                            dstRNA.withUnsafeMutableBufferPointer { d2Buf in
                                let s0 = s0Buf.baseAddress!
                                let s1 = s1Buf.baseAddress!
                                let s2 = s2Buf.baseAddress!
                                let d0 = d0Buf.baseAddress!
                                let d1 = d1Buf.baseAddress!
                                let d2 = d2Buf.baseAddress!

                                for y in 0..<h {
                                    let ry = Float(y) - halfH - shiftY
                                    let rowOffset = y * w
                                    for x in 0..<w {
                                        let rx = Float(x) - halfW - shiftX
                                        let sx = halfW + rx * cosA + ry * sinA
                                        let sy = halfH - rx * sinA + ry * cosA
                                        let x0 = Int(sx.rounded(.down))
                                        let y0 = Int(sy.rounded(.down))
                                        let dstIdx = rowOffset + x
                                        if x0 < 0 || y0 < 0 || x0 >= w - 1 || y0 >= h - 1 {
                                            d0[dstIdx] = 0.0
                                            d1[dstIdx] = 0.0
                                            d2[dstIdx] = 0.0
                                            continue
                                        }
                                        let fx = sx - Float(x0)
                                        let fy = sy - Float(y0)
                                        let oneMinusFx = 1.0 - fx
                                        let oneMinusFy = 1.0 - fy
                                        let w00 = oneMinusFx * oneMinusFy
                                        let w10 = fx * oneMinusFy
                                        let w01 = oneMinusFx * fy
                                        let w11 = fx * fy

                                        let i00 = y0 * w + x0
                                        let i10 = i00 + 1
                                        let i01 = i00 + w
                                        let i11 = i01 + 1

                                        d0[dstIdx] = (w00 * s0[i00] + w10 * s0[i10] + w01 * s0[i01] + w11 * s0[i11]) * 0.93
                                        d1[dstIdx] = (w00 * s1[i00] + w10 * s1[i10] + w01 * s1[i01] + w11 * s1[i11]) * 1.07
                                        d2[dstIdx] = (w00 * s2[i00] + w10 * s2[i10] + w01 * s2[i01] + w11 * s2[i11]) * 0.94
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func writeComparisonImageTIFF(
        width w: Int,
        height h: Int,
        dapi: [UInt16],
        membrane: [UInt16],
        rna: [UInt16],
        to imageURL: URL,
        sourceDirectory: URL
    ) throws {
        let pixelCount = w * h
        let stubStats = ChannelStats(
            minValue: 0,
            maxValue: 65535,
            p001: 120,
            p01: 160,
            median: 220,
            p99: 24000,
            p999: 32000,
            clippedHighCount: 0,
            zeroCount: 0,
            totalPixels: pixelCount,
            displayBins: []
        )
        let specs: [(Int, String, Int, [UInt16], ChannelTint, UInt16, UInt16)] = [
            (0, "405 nm · DAPI", 405, dapi, .blue, 140, 29000),
            (1, "488 nm · Membrane", 488, membrane, .green, 140, 15000),
            (2, "637 nm · RNA-FISH", 637, rna, .magenta, 140, 14000),
        ]
        var channels: [LoadedChannel] = []
        channels.reserveCapacity(3)
        for spec in specs {
            let meta = TIFFMetadata(
                width: w,
                height: h,
                bitsPerSample: 16,
                samplesPerPixel: 1,
                compression: 1,
                photometricInterpretation: 1,
                isBigEndian: false,
                ifdOffset: 0,
                imageDescription: nil,
                pageIndex: spec.0,
                totalPages: 3,
                channelName: spec.1,
                physicalSizeXUm: physicalPixelSizeUm,
                physicalSizeYUm: physicalPixelSizeUm,
                fileFormat: "ImageJ"
            )
            let plane = TIFFPlane(url: imageURL, metadata: meta, pixels: spec.3)
            let display = ChannelDisplaySettings(
                blackPoint: spec.5,
                whitePoint: spec.6,
                gamma: 1.0,
                tint: spec.4
            )
            channels.append(LoadedChannel(
                index: spec.0,
                label: spec.1,
                wavelengthNm: spec.2,
                plane: plane,
                stats: stubStats,
                rawSiblingURL: nil,
                rawPlane: nil,
                display: display
            ))
        }
        let bundle = ChannelBundle(
            title: imageURL.lastPathComponent,
            sourceDirectory: sourceDirectory,
            width: w,
            height: h,
            channels: channels,
            physicalSizeXUm: physicalPixelSizeUm,
            physicalSizeYUm: physicalPixelSizeUm,
            fileFormat: "ImageJ",
            sourceURLs: [imageURL]
        )
        try HeadlessExporter.writeRaw16BitTIFF(
            bundle: bundle,
            to: imageURL,
            showRaw: false,
            preserveAllChannels: true
        )
    }

    private static func writeComparisonMaskTIFF(
        width w: Int,
        height h: Int,
        pixels: [UInt16],
        cellCount: Int,
        label: String,
        to maskURL: URL
    ) throws {
        let stubStats = ChannelStats(
            minValue: 0,
            maxValue: UInt16(max(1, cellCount)),
            p001: 0,
            p01: 0,
            median: 0,
            p99: UInt16(max(1, cellCount)),
            p999: UInt16(max(1, cellCount)),
            clippedHighCount: 0,
            zeroCount: 0,
            totalPixels: w * h,
            displayBins: []
        )
        let meta = TIFFMetadata(
            width: w,
            height: h,
            bitsPerSample: 16,
            samplesPerPixel: 1,
            compression: 1,
            photometricInterpretation: 1,
            isBigEndian: false,
            ifdOffset: 0,
            imageDescription: nil,
            pageIndex: 0,
            totalPages: 1,
            channelName: label,
            physicalSizeXUm: physicalPixelSizeUm,
            physicalSizeYUm: physicalPixelSizeUm,
            fileFormat: "ImageJ"
        )
        let plane = TIFFPlane(url: maskURL, metadata: meta, pixels: pixels)
        let ch = LoadedChannel(
            index: 0,
            label: label,
            wavelengthNm: nil,
            plane: plane,
            stats: stubStats,
            rawSiblingURL: nil,
            rawPlane: nil,
            display: ChannelDisplaySettings(
                blackPoint: 0,
                whitePoint: UInt16(max(1, cellCount)),
                gamma: 1.0,
                tint: .gray,
                lut: .grayscale
            )
        )
        let bundle = ChannelBundle(
            title: maskURL.lastPathComponent,
            sourceDirectory: maskURL.deletingLastPathComponent(),
            width: w,
            height: h,
            channels: [ch],
            physicalSizeXUm: physicalPixelSizeUm,
            physicalSizeYUm: physicalPixelSizeUm,
            fileFormat: "ImageJ",
            isLabelMask: true,
            maskCellCount: cellCount,
            sourceURLs: [maskURL]
        )
        try HeadlessExporter.writeRaw16BitTIFF(
            bundle: bundle,
            to: maskURL,
            showRaw: false,
            preserveAllChannels: true
        )
    }

    private static func writeComparisonSpotsCSV(spots: [ComparisonSpot], to csvURL: URL) throws {
        var lines: [String] = []
        lines.reserveCapacity(spots.count + 1)
        lines.append("x,y,prob,wavelength_nm,channel_label,intensity,x_um,y_um")
        for s in spots {
            let xUm = s.x * physicalPixelSizeUm
            let yUm = s.y * physicalPixelSizeUm
            lines.append(String(
                format: "%.3f,%.3f,%.4f,637,637 nm · RNA-FISH,%.1f,%.4f,%.4f",
                s.x,
                s.y,
                s.probability,
                s.amplitude,
                xUm,
                yUm
            ))
        }
        let csvText = lines.joined(separator: "\n") + "\n"
        try Data(csvText.utf8).write(to: csvURL, options: .atomic)
    }

    private static func isNonEmptyFile(_ url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular,
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value > 0
    }
}
