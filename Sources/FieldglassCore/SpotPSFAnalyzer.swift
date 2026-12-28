import CoreGraphics
import Foundation

// MARK: - Subpixel 2D Gaussian PSF & Spot Size Analyzer

/// Result of fitting a rotated 2D elliptical Gaussian PSF model
/// `I(x, y) = background + amplitude * exp(-0.5 * ((x'/sigmaX)^2 + (y'/sigmaY)^2))`
/// to raw 16-bit fluorescence pixels around a detected spot.
public struct SpotPSFFit: Sendable, Equatable {
    public static let sigmaToFWHM: Double = 2.3548200450309493 // 2 * sqrt(2 * ln 2)

    public let spotID: Int
    public let layerID: String?
    public let channelLabel: String
    public let wavelengthNm: Int?
    public let halfRadiusPx: Int

    /// Refined subpixel center in image pixel coordinates.
    public let centerX: Double
    public let centerY: Double

    /// Major and minor Gaussian standard deviations (in pixels) along principal axes.
    public let sigmaMajorPx: Double
    public let sigmaMinorPx: Double
    /// Principal axis angle (radians, major axis relative to +X).
    public let thetaRad: Double
    /// Apparent standard deviations projected along image X and Y axes (in pixels).
    public let sigmaXPx: Double
    public let sigmaYPx: Double
    /// Effective isotropic sigma = sqrt(sigmaMajor * sigmaMinor) in pixels.
    public let sigmaXYPx: Double

    /// Full Width at Half Maximum along image X, image Y, and isotropic effective width (pixels).
    public let fwhmXPx: Double
    public let fwhmYPx: Double
    public let fwhmXYPx: Double
    public let fwhmMajorPx: Double
    public let fwhmMinorPx: Double

    /// Physical calibration in µm/px (nil when uncalibrated).
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public var effectivePhysicalSizeYUm: Double? { physicalSizeYUm ?? physicalSizeXUm }
    public var fwhmXNm: Double? { physicalSizeXUm.map { fwhmXPx * $0 * 1000.0 } }
    public var fwhmYNm: Double? { effectivePhysicalSizeYUm.map { fwhmYPx * $0 * 1000.0 } }
    public var fwhmXYNm: Double? {
        guard let sx = physicalSizeXUm, let sy = effectivePhysicalSizeYUm else { return nil }
        return fwhmXYPx * sqrt(sx * sy) * 1000.0
    }
    public var sigmaXYNm: Double? {
        guard let sx = physicalSizeXUm, let sy = effectivePhysicalSizeYUm else { return nil }
        return sigmaXYPx * sqrt(sx * sy) * 1000.0
    }

    /// Major/minor aspect ratio (>= 1.0; ~1.0 for circular diffraction-limited PSF).
    public let ellipticity: Double
    /// Fitted peak amplitude above background (raw intensity units).
    public let amplitude: Double
    /// Fitted local background level (raw intensity units).
    public let background: Double
    /// Robust local annular background noise (1.4826 * MAD).
    public let backgroundNoise: Double
    /// Local signal-to-noise ratio (amplitude / backgroundNoise).
    public let snr: Double
    /// Goodness of fit R^2 in [0, 1].
    public let rSquared: Double
    /// Analytical 2D Gaussian integrated flux above background: 2 * pi * A * sigmaMajor * sigmaMinor.
    public let integratedFlux: Double

    /// Sampled raw cross-sections through the refined center at integer offsets [-halfRadiusPx ... +halfRadiusPx].
    public let profileOffsetsPx: [Double]
    public let xProfileRaw: [Double]
    public let yProfileRaw: [Double]

    /// Dense smooth fitted Gaussian curves along X and Y through the refined center.
    public let curveOffsetsPx: [Double]
    public let xProfileFit: [Double]
    public let yProfileFit: [Double]

    /// Azimuthally averaged radial profile I(r) and isotropic Gaussian model fit.
    public let radialOffsetsPx: [Double]
    public let radialRaw: [Double]
    public let radialFit: [Double]

    /// True when the fit converged cleanly with reasonable physical width and R^2.
    public var isReliable: Bool {
        rSquared >= 0.55 && sigmaXYPx.isFinite && sigmaXYPx >= 0.35 && sigmaXYPx <= Double(halfRadiusPx) * 1.15 && amplitude > 0
    }

    public init(
        spotID: Int,
        layerID: String?,
        channelLabel: String,
        wavelengthNm: Int?,
        halfRadiusPx: Int,
        centerX: Double,
        centerY: Double,
        sigmaMajorPx: Double,
        sigmaMinorPx: Double,
        thetaRad: Double,
        sigmaXPx: Double,
        sigmaYPx: Double,
        sigmaXYPx: Double,
        fwhmXPx: Double,
        fwhmYPx: Double,
        fwhmXYPx: Double,
        fwhmMajorPx: Double,
        fwhmMinorPx: Double,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        ellipticity: Double,
        amplitude: Double,
        background: Double,
        backgroundNoise: Double,
        snr: Double,
        rSquared: Double,
        integratedFlux: Double,
        profileOffsetsPx: [Double],
        xProfileRaw: [Double],
        yProfileRaw: [Double],
        curveOffsetsPx: [Double],
        xProfileFit: [Double],
        yProfileFit: [Double],
        radialOffsetsPx: [Double],
        radialRaw: [Double],
        radialFit: [Double]
    ) {
        self.spotID = spotID
        self.layerID = layerID
        self.channelLabel = channelLabel
        self.wavelengthNm = wavelengthNm
        self.halfRadiusPx = halfRadiusPx
        self.centerX = centerX
        self.centerY = centerY
        self.sigmaMajorPx = sigmaMajorPx
        self.sigmaMinorPx = sigmaMinorPx
        self.thetaRad = thetaRad
        self.sigmaXPx = sigmaXPx
        self.sigmaYPx = sigmaYPx
        self.sigmaXYPx = sigmaXYPx
        self.fwhmXPx = fwhmXPx
        self.fwhmYPx = fwhmYPx
        self.fwhmXYPx = fwhmXYPx
        self.fwhmMajorPx = fwhmMajorPx
        self.fwhmMinorPx = fwhmMinorPx
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.ellipticity = ellipticity
        self.amplitude = amplitude
        self.background = background
        self.backgroundNoise = backgroundNoise
        self.snr = snr
        self.rSquared = rSquared
        self.integratedFlux = integratedFlux
        self.profileOffsetsPx = profileOffsetsPx
        self.xProfileRaw = xProfileRaw
        self.yProfileRaw = yProfileRaw
        self.curveOffsetsPx = curveOffsetsPx
        self.xProfileFit = xProfileFit
        self.yProfileFit = yProfileFit
        self.radialOffsetsPx = radialOffsetsPx
        self.radialRaw = radialRaw
        self.radialFit = radialFit
    }
}

/// Population PSF / spot-size summary for a single fluorescence channel in the active scope.
public struct SpotPSFChannelSummary: Identifiable, Sendable, Equatable {
    public var id: String { channelLabel }
    public let channelLabel: String
    public let wavelengthNm: Int?
    public let attemptedCount: Int
    public let fittedCount: Int
    public let reliableCount: Int

    public let medianFWHMPx: Double
    public let iqrLowFWHMPx: Double
    public let iqrHighFWHMPx: Double
    public let medianSigmaPx: Double
    public let medianEllipticity: Double
    public let medianRSquared: Double
    public let medianSNR: Double
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?

    public var effectivePhysicalSizeYUm: Double? { physicalSizeYUm ?? physicalSizeXUm }
    private var effectiveGeoPxUm: Double? {
        guard let sx = physicalSizeXUm, let sy = effectivePhysicalSizeYUm else { return nil }
        return sqrt(sx * sy)
    }

    public var medianFWHMNm: Double? { effectiveGeoPxUm.map { medianFWHMPx * $0 * 1000.0 } }
    public var iqrLowFWHMNm: Double? { effectiveGeoPxUm.map { iqrLowFWHMPx * $0 * 1000.0 } }
    public var iqrHighFWHMNm: Double? { effectiveGeoPxUm.map { iqrHighFWHMPx * $0 * 1000.0 } }

    /// Individual reliable FWHM values (px) for distribution histograms and TSV/CSV export.
    public let fwhmValuesPx: [Double]
    /// Subpixel-aligned, background-subtracted, peak-normalized ensemble average PSF patch (patchSize x patchSize).
    public let meanPatch: [Float]
    public let patchSize: Int
    /// Gaussian fit to the high-SNR ensemble average PSF patch itself (when available).
    public let ensemblePatchFit: SpotPSFFit?

    public init(
        channelLabel: String,
        wavelengthNm: Int?,
        attemptedCount: Int,
        fittedCount: Int,
        reliableCount: Int,
        medianFWHMPx: Double,
        iqrLowFWHMPx: Double,
        iqrHighFWHMPx: Double,
        medianSigmaPx: Double,
        medianEllipticity: Double,
        medianRSquared: Double,
        medianSNR: Double,
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        fwhmValuesPx: [Double],
        meanPatch: [Float],
        patchSize: Int,
        ensemblePatchFit: SpotPSFFit?
    ) {
        self.channelLabel = channelLabel
        self.wavelengthNm = wavelengthNm
        self.attemptedCount = attemptedCount
        self.fittedCount = fittedCount
        self.reliableCount = reliableCount
        self.medianFWHMPx = medianFWHMPx
        self.iqrLowFWHMPx = iqrLowFWHMPx
        self.iqrHighFWHMPx = iqrHighFWHMPx
        self.medianSigmaPx = medianSigmaPx
        self.medianEllipticity = medianEllipticity
        self.medianRSquared = medianRSquared
        self.medianSNR = medianSNR
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.fwhmValuesPx = fwhmValuesPx
        self.meanPatch = meanPatch
        self.patchSize = patchSize
        self.ensemblePatchFit = ensemblePatchFit
    }
}

/// Complete multi-channel PSF & spot-size ensemble analysis for the active investigation scope.
public struct SpotPSFEnsembleSummary: Sendable, Equatable {
    public let physicalSizeXUm: Double?
    public let physicalSizeYUm: Double?
    public let channels: [SpotPSFChannelSummary]
    public let totalFitted: Int
    public let totalReliable: Int
    public let overallMedianFWHMPx: Double
    public let overallIQRLowFWHMPx: Double
    public let overallIQRHighFWHMPx: Double
    public let histMinPx: Double
    public let histMaxPx: Double
    public let histBins: Int
    public let overallHistogram: [Int]
    public let perChannelHistograms: [String: [Int]]
    public let elapsedMs: Double

    public var effectivePhysicalSizeYUm: Double? { physicalSizeYUm ?? physicalSizeXUm }
    private var effectiveGeoPxUm: Double? {
        guard let sx = physicalSizeXUm, let sy = effectivePhysicalSizeYUm else { return nil }
        return sqrt(sx * sy)
    }

    public var overallMedianFWHMNm: Double? { effectiveGeoPxUm.map { overallMedianFWHMPx * $0 * 1000.0 } }
    public var overallIQRLowFWHMNm: Double? { effectiveGeoPxUm.map { overallIQRLowFWHMPx * $0 * 1000.0 } }
    public var overallIQRHighFWHMNm: Double? { effectiveGeoPxUm.map { overallIQRHighFWHMPx * $0 * 1000.0 } }

    public init(
        physicalSizeXUm: Double?,
        physicalSizeYUm: Double? = nil,
        channels: [SpotPSFChannelSummary],
        totalFitted: Int,
        totalReliable: Int,
        overallMedianFWHMPx: Double,
        overallIQRLowFWHMPx: Double,
        overallIQRHighFWHMPx: Double,
        histMinPx: Double,
        histMaxPx: Double,
        histBins: Int,
        overallHistogram: [Int],
        perChannelHistograms: [String: [Int]],
        elapsedMs: Double
    ) {
        self.physicalSizeXUm = physicalSizeXUm
        self.physicalSizeYUm = physicalSizeYUm
        self.channels = channels
        self.totalFitted = totalFitted
        self.totalReliable = totalReliable
        self.overallMedianFWHMPx = overallMedianFWHMPx
        self.overallIQRLowFWHMPx = overallIQRLowFWHMPx
        self.overallIQRHighFWHMPx = overallIQRHighFWHMPx
        self.histMinPx = histMinPx
        self.histMaxPx = histMaxPx
        self.histBins = histBins
        self.overallHistogram = overallHistogram
        self.perChannelHistograms = perChannelHistograms
        self.elapsedMs = elapsedMs
    }
}

public enum SpotPSFAnalyzer {
    /// Resolves the loaded image channel matching `spot` by wavelength or exact channel label.
    /// Returns `nil` when no loaded channel matches (NEVER silently falls back to `channels.first`).
    public static func matchingChannel(for spot: SpotiflowSpot, in channels: [LoadedChannel]) -> LoadedChannel? {
        channels.first(where: { SpotiflowReader.spotMatchesChannel(spot, channel: $0) })
    }

    /// Fits a rotated 2D elliptical Gaussian PSF to a single spot by resolving its matching channel in `channels`.
    /// Returns `nil` cleanly when the spot's channel does not match any loaded channel (never falls back to `channels.first`).
    public static func fitSpot(
        in channels: [LoadedChannel],
        spot: SpotiflowSpot,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        halfRadiusPx: Int = 7,
        layerID: String? = nil
    ) -> SpotPSFFit? {
        guard let ch = matchingChannel(for: spot, in: channels) else { return nil }
        return fitSpot(
            plane: ch.plane,
            spot: spot,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            halfRadiusPx: halfRadiusPx,
            layerID: layerID
        )
    }

    /// Forwarding overload accepting `pixelSizeYUm` explicitly alongside `physicalSizeXUm`.
    public static func fitSpot(
        in channels: [LoadedChannel],
        spot: SpotiflowSpot,
        physicalSizeXUm: Double? = nil,
        pixelSizeYUm: Double?,
        halfRadiusPx: Int = 7,
        layerID: String? = nil
    ) -> SpotPSFFit? {
        fitSpot(
            in: channels,
            spot: spot,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: pixelSizeYUm,
            halfRadiusPx: halfRadiusPx,
            layerID: layerID
        )
    }

    /// Fits a rotated 2D elliptical Gaussian PSF to a single spot on a raw 16-bit channel plane.
    /// Executes in < 0.1 ms per spot with zero external dependencies.
    public static func fitSpot(
        plane: TIFFPlane,
        spot: SpotiflowSpot,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        halfRadiusPx: Int = 7,
        layerID: String? = nil
    ) -> SpotPSFFit? {
        fitPatch(
            plane: plane,
            spotID: spot.id,
            channelLabel: spot.channelLabel,
            wavelengthNm: spot.wavelengthNm,
            seedX: spot.xPx,
            seedY: spot.yPx,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: physicalSizeYUm,
            halfRadiusPx: halfRadiusPx,
            layerID: layerID
        )
    }

    /// Forwarding overload accepting `pixelSizeYUm` explicitly alongside `physicalSizeXUm`.
    public static func fitSpot(
        plane: TIFFPlane,
        spot: SpotiflowSpot,
        physicalSizeXUm: Double? = nil,
        pixelSizeYUm: Double?,
        halfRadiusPx: Int = 7,
        layerID: String? = nil
    ) -> SpotPSFFit? {
        fitSpot(
            plane: plane,
            spot: spot,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: pixelSizeYUm,
            halfRadiusPx: halfRadiusPx,
            layerID: layerID
        )
    }

    /// Low-level 2D elliptical Gaussian fitter operating at arbitrary subpixel coordinates on a `TIFFPlane`.
    public static func fitPatch(
        plane: TIFFPlane,
        spotID: Int,
        channelLabel: String,
        wavelengthNm: Int?,
        seedX: Double,
        seedY: Double,
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        halfRadiusPx: Int = 7,
        layerID: String? = nil
    ) -> SpotPSFFit? {
        let w = plane.width
        let h = plane.height
        let r = max(4, min(14, halfRadiusPx))
        guard w >= 2 * r + 1, h >= 2 * r + 1 else { return nil }
        guard seedX.isFinite, seedY.isFinite else { return nil }

        let ix0 = Int(seedX.rounded())
        let iy0 = Int(seedY.rounded())
        guard ix0 >= 1, ix0 < w - 1, iy0 >= 1, iy0 < h - 1 else { return nil }

        let side = 2 * r + 1
        var patch = [Double](repeating: 0, count: side * side)
        var ringValues: [Double] = []
        ringValues.reserveCapacity(side * 4)

        let px = plane.pixels
        let cal = plane.intensityCalibration
        let noiseFloor = max(abs(cal.scale), 1e-6)
        let innerRing = Double(r) - 1.35
        for dy in -r...r {
            let py = max(0, min(h - 1, iy0 + dy))
            let rowOff = py * w
            let pRow = (dy + r) * side
            for dx in -r...r {
                let pxCoord = max(0, min(w - 1, ix0 + dx))
                let v = calibratedSignal(px[rowOff + pxCoord], calibration: cal)
                patch[pRow + (dx + r)] = v
                let dist = hypot(Double(dx), Double(dy))
                if dist >= innerRing {
                    ringValues.append(v)
                }
            }
        }

        // Robust local background + noise from outer annulus (floored relative to physical intensity quantum)
        let bgInit = medianOf(ringValues)
        let ringAbsDev = ringValues.map { abs($0 - bgInit) }
        let bgNoise = max(noiseFloor, medianOf(ringAbsDev) * 1.4826)

        // Find local intensity-weighted center and second moments within inner core (rCore = min(r-1, 4))
        let rCore = min(r - 1, 4)
        var sumW = 0.0
        var sumX = 0.0
        var sumY = 0.0
        var peakVal = -Double.infinity
        var peakDx = 0
        var peakDy = 0
        for dy in -rCore...rCore {
            for dx in -rCore...rCore {
                let v = patch[(dy + r) * side + (dx + r)]
                if abs(dx) <= 2 && abs(dy) <= 2 && v > peakVal {
                    peakVal = v
                    peakDx = dx
                    peakDy = dy
                }
                let excess = max(0.0, v - bgInit)
                sumW += excess
                sumX += excess * Double(dx)
                sumY += excess * Double(dy)
            }
        }

        let ampInit = max(noiseFloor, peakVal - bgInit)
        let weightEps = min(1e-6, noiseFloor * 1e-3)
        var cx = sumW > weightEps ? max(-2.5, min(2.5, sumX / sumW)) : Double(peakDx)
        var cy = sumW > weightEps ? max(-2.5, min(2.5, sumY / sumW)) : Double(peakDy)

        // Initial second-moment covariance estimate around (cx, cy)
        var mxx = 0.0
        var myy = 0.0
        var mxy = 0.0
        var mw = 0.0
        for dy in -rCore...rCore {
            for dx in -rCore...rCore {
                let v = patch[(dy + r) * side + (dx + r)]
                let excess = max(0.0, v - bgInit - 0.12 * ampInit)
                guard excess > 0 else { continue }
                let rx = Double(dx) - cx
                let ry = Double(dy) - cy
                mw += excess
                mxx += excess * rx * rx
                myy += excess * ry * ry
                mxy += excess * rx * ry
            }
        }

        let varX = mw > weightEps ? max(0.35, min(Double(r * r) * 0.5, mxx / mw)) : 1.5
        let varY = mw > weightEps ? max(0.35, min(Double(r * r) * 0.5, myy / mw)) : 1.5
        var covXY = mw > weightEps ? mxy / mw : 0.0
        let maxCov = 0.85 * sqrt(varX * varY)
        covXY = max(-maxCov, min(maxCov, covXY))

        // Parameterize inverse covariance (precision matrix) directly for smooth, unconstrained LM optimization:
        // model(dx, dy) = B + A * exp(-0.5 * (a * ux^2 + 2 * b * ux * uy + c * uy^2))
        // where params = [B, A, cx, cy, a, b, c] and a > 0, c > 0, a*c - b^2 > 0
        let det0 = max(1e-4, varX * varY - covXY * covXY)
        var pB = bgInit
        var pA = ampInit
        var pa = max(0.02, min(4.0, varY / det0))
        var pb = max(-2.0, min(2.0, -covXY / det0))
        var pc = max(0.02, min(4.0, varX / det0))
        if pa * pc - pb * pb <= 1e-4 { pb = 0 }

        // Damped Levenberg-Marquardt on the 7-parameter 2D elliptical Gaussian (8-12 iterations, ~40 µs)
        var lambda = 1e-2
        var currentLoss = evaluateLoss(patch: patch, side: side, r: r, pB: pB, pA: pA, cx: cx, cy: cy, pa: pa, pb: pb, pc: pc)

        for _ in 0..<14 {
            // Accumulate 7x7 normal equations J^T J and J^T r
            var jtj = [Double](repeating: 0, count: 49)
            var jtr = [Double](repeating: 0, count: 7)
            var grad = [Double](repeating: 0, count: 7)

            for dy in -r...r {
                let uy = Double(dy) - cy
                let rowOff = (dy + r) * side
                for dx in -r...r {
                    let ux = Double(dx) - cx
                    let q = pa * ux * ux + 2.0 * pb * ux * uy + pc * uy * uy
                    let e = q > 40.0 ? 0.0 : exp(-0.5 * q)
                    let pred = pB + pA * e
                    let res = patch[rowOff + (dx + r)] - pred

                    let ae = pA * e
                    grad[0] = 1.0
                    grad[1] = e
                    grad[2] = ae * (pa * ux + pb * uy)
                    grad[3] = ae * (pb * ux + pc * uy)
                    grad[4] = -0.5 * ae * ux * ux
                    grad[5] = -ae * ux * uy
                    grad[6] = -0.5 * ae * uy * uy

                    for i in 0..<7 {
                        let gi = grad[i]
                        jtr[i] += gi * res
                        let rowI = i * 7
                        for j in i..<7 {
                            jtj[rowI + j] += gi * grad[j]
                        }
                    }
                }
            }
            let diagFloor = min(1e-6, max(1e-18, ampInit * ampInit * 1e-10))
            for i in 0..<7 {
                for j in 0..<i { jtj[i * 7 + j] = jtj[j * 7 + i] }
                let diag = jtj[i * 7 + i]
                jtj[i * 7 + i] = diag + lambda * max(diag, diagFloor)
            }

            guard let delta = solveLinearSystem7(jtj, jtr) else {
                lambda *= 10.0
                continue
            }

            let ampFloor = min(1e-3, noiseFloor * 0.1)
            let candB = pB + delta[0]
            let candA = max(ampFloor, pA + delta[1])
            let candCx = max(-3.0, min(3.0, cx + delta[2]))
            let candCy = max(-3.0, min(3.0, cy + delta[3]))
            let candAInv = max(0.008, min(6.25, pa + delta[4])) // sigma in [0.4, 11.2] px
            let candCInv = max(0.008, min(6.25, pc + delta[6]))
            let maxBInv = 0.92 * sqrt(candAInv * candCInv)
            let candBInv = max(-maxBInv, min(maxBInv, pb + delta[5]))

            let candLoss = evaluateLoss(patch: patch, side: side, r: r, pB: candB, pA: candA, cx: candCx, cy: candCy, pa: candAInv, pb: candBInv, pc: candCInv)
            if candLoss < currentLoss {
                let relImprove = (currentLoss - candLoss) / max(currentLoss, 1e-18)
                pB = candB
                pA = candA
                cx = candCx
                cy = candCy
                pa = candAInv
                pb = candBInv
                pc = candCInv
                currentLoss = candLoss
                lambda = max(1e-5, lambda * 0.35)
                if relImprove < 1e-6 { break }
            } else {
                lambda = min(1e6, lambda * 4.0)
            }
        }

        // Convert precision matrix [[pa, pb], [pb, pc]] back to covariance & principal axes
        let pDet = max(1e-8, pa * pc - pb * pb)
        let covXX = pc / pDet
        let covYY = pa / pDet
        let covXYFinal = -pb / pDet

        let trace = covXX + covYY
        let disc = sqrt(max(0.0, (covXX - covYY) * (covXX - covYY) + 4.0 * covXYFinal * covXYFinal))
        let eigMajor = max(0.09, 0.5 * (trace + disc))
        let eigMinor = max(0.09, 0.5 * (trace - disc))
        let sigmaMajor = sqrt(eigMajor)
        let sigmaMinor = sqrt(eigMinor)
        let theta = 0.5 * atan2(2.0 * covXYFinal, covXX - covYY)

        // Half-maximum width along image X (uy=0: 0.5*pa*ux^2 = ln 2) and Y (ux=0: 0.5*pc*uy^2 = ln 2)
        let sigmaX = 1.0 / sqrt(max(1e-6, pa))
        let sigmaY = 1.0 / sqrt(max(1e-6, pc))
        let sigmaXY = sqrt(sigmaMajor * sigmaMinor)

        let fwhmX = sigmaX * SpotPSFFit.sigmaToFWHM
        let fwhmY = sigmaY * SpotPSFFit.sigmaToFWHM
        let fwhmMajor = sigmaMajor * SpotPSFFit.sigmaToFWHM
        let fwhmMinor = sigmaMinor * SpotPSFFit.sigmaToFWHM
        let fwhmXY = sigmaXY * SpotPSFFit.sigmaToFWHM

        // Compute R^2 over the patch
        let meanPatch = patch.reduce(0.0, +) / Double(patch.count)
        var ssTot = 0.0
        for v in patch {
            let d = v - meanPatch
            ssTot += d * d
        }
        let ssTotFloor = min(1e-9, max(1e-18, noiseFloor * noiseFloor * 1e-6))
        let rSquared = ssTot > ssTotFloor ? max(0.0, min(1.0, 1.0 - currentLoss / ssTot)) : 0.0

        let refinedX = Double(ix0) + cx
        let refinedY = Double(iy0) + cy
        let flux = 2.0 * Double.pi * pA * sigmaMajor * sigmaMinor

        // Sample raw X and Y cross-sections through the refined subpixel center (bilinear interpolation)
        let profileOffsets = (-r...r).map { Double($0) }
        var xRaw: [Double] = []
        var yRaw: [Double] = []
        xRaw.reserveCapacity(side)
        yRaw.reserveCapacity(side)
        for off in profileOffsets {
            xRaw.append(sampleBilinear(patch: patch, side: side, r: r, dx: cx + off, dy: cy))
            yRaw.append(sampleBilinear(patch: patch, side: side, r: r, dx: cx, dy: cy + off))
        }

        // Dense 65-point smooth fitted Gaussian curves along X and Y
        let curveSteps = 64
        var curveOffsets: [Double] = []
        var xFit: [Double] = []
        var yFit: [Double] = []
        curveOffsets.reserveCapacity(curveSteps + 1)
        xFit.reserveCapacity(curveSteps + 1)
        yFit.reserveCapacity(curveSteps + 1)
        for k in 0...curveSteps {
            let off = -Double(r) + Double(2 * r) * Double(k) / Double(curveSteps)
            curveOffsets.append(off)
            xFit.append(pB + pA * exp(-0.5 * pa * off * off))
            yFit.append(pB + pA * exp(-0.5 * pc * off * off))
        }

        // Azimuthally averaged radial profile I(r) in 0.5-px rings
        let radialBins = r * 2
        var radSum = [Double](repeating: 0, count: radialBins + 1)
        var radCnt = [Int](repeating: 0, count: radialBins + 1)
        for dy in -r...r {
            let uy = Double(dy) - cy
            let rowOff = (dy + r) * side
            for dx in -r...r {
                let ux = Double(dx) - cx
                let dist = hypot(ux, uy)
                let bin = Int((dist * 2.0).rounded())
                if bin <= radialBins {
                    radSum[bin] += patch[rowOff + (dx + r)]
                    radCnt[bin] += 1
                }
            }
        }
        var radialOffsets: [Double] = []
        var radialRaw: [Double] = []
        var radialFit: [Double] = []
        for b in 0...radialBins where radCnt[b] > 0 {
            let radPx = Double(b) * 0.5
            radialOffsets.append(radPx)
            radialRaw.append(radSum[b] / Double(radCnt[b]))
            radialFit.append(pB + pA * exp(-0.5 * (radPx * radPx) / max(1e-6, sigmaXY * sigmaXY)))
        }

        let calXUm: Double? = {
            guard let x = physicalSizeXUm, x.isFinite, x > 0 else { return nil }
            return x
        }()
        let calYUm: Double? = {
            if let y = physicalSizeYUm, y.isFinite, y > 0 { return y }
            return calXUm
        }()
        return SpotPSFFit(
            spotID: spotID,
            layerID: layerID,
            channelLabel: channelLabel,
            wavelengthNm: wavelengthNm,
            halfRadiusPx: r,
            centerX: refinedX,
            centerY: refinedY,
            sigmaMajorPx: sigmaMajor,
            sigmaMinorPx: sigmaMinor,
            thetaRad: theta,
            sigmaXPx: sigmaX,
            sigmaYPx: sigmaY,
            sigmaXYPx: sigmaXY,
            fwhmXPx: fwhmX,
            fwhmYPx: fwhmY,
            fwhmXYPx: fwhmXY,
            fwhmMajorPx: fwhmMajor,
            fwhmMinorPx: fwhmMinor,
            physicalSizeXUm: calXUm,
            physicalSizeYUm: calYUm,
            ellipticity: sigmaMajor / max(1e-6, sigmaMinor),
            amplitude: pA,
            background: pB,
            backgroundNoise: bgNoise,
            snr: pA / bgNoise,
            rSquared: rSquared,
            integratedFlux: flux,
            profileOffsetsPx: profileOffsets,
            xProfileRaw: xRaw,
            yProfileRaw: yRaw,
            curveOffsetsPx: curveOffsets,
            xProfileFit: xFit,
            yProfileFit: yFit,
            radialOffsetsPx: radialOffsets,
            radialRaw: radialRaw,
            radialFit: radialFit
        )
    }

    /// Forwarding overload of `fitPatch` accepting `pixelSizeYUm` explicitly alongside `physicalSizeXUm`.
    public static func fitPatch(
        plane: TIFFPlane,
        spotID: Int,
        channelLabel: String,
        wavelengthNm: Int?,
        seedX: Double,
        seedY: Double,
        physicalSizeXUm: Double? = nil,
        pixelSizeYUm: Double?,
        halfRadiusPx: Int = 7,
        layerID: String? = nil
    ) -> SpotPSFFit? {
        fitPatch(
            plane: plane,
            spotID: spotID,
            channelLabel: channelLabel,
            wavelengthNm: wavelengthNm,
            seedX: seedX,
            seedY: seedY,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: pixelSizeYUm,
            halfRadiusPx: halfRadiusPx,
            layerID: layerID
        )
    }

    /// Computes a population PSF & spot-size distribution across up to `maxSpotsPerChannel`
    /// highest-probability spots per channel, plus subpixel-aligned ensemble average PSFs.
    public static func analyzeEnsemble(
        spots: [SpotiflowSpot],
        channels: [LoadedChannel],
        physicalSizeXUm: Double? = nil,
        physicalSizeYUm: Double? = nil,
        maxSpotsPerChannel: Int = 200,
        halfRadiusPx: Int = 7
    ) -> SpotPSFEnsembleSummary {
        let t0 = CFAbsoluteTimeGetCurrent()
        let calXUm: Double? = {
            guard let x = physicalSizeXUm, x.isFinite, x > 0 else { return nil }
            return x
        }()
        let calYUm: Double? = {
            if let y = physicalSizeYUm, y.isFinite, y > 0 { return y }
            return calXUm
        }()
        let r = max(4, min(10, halfRadiusPx))
        let patchSide = 2 * r + 1

        // Group spots by channelLabel preserving channel encounter order
        var order: [String] = []
        var grouped: [String: [SpotiflowSpot]] = [:]
        for s in spots {
            if grouped[s.channelLabel] == nil { order.append(s.channelLabel) }
            grouped[s.channelLabel, default: []].append(s)
        }

        var summaries: [SpotPSFChannelSummary] = []
        var allReliableFWHMs: [Double] = []
        var totalFitted = 0
        var totalReliable = 0

        for label in order {
            guard let chSpots = grouped[label], !chSpots.isEmpty else { continue }
            guard let firstSpot = chSpots.first,
                  let ch = matchingChannel(for: firstSpot, in: channels) else {
                continue
            }

            // Pick top-N spots by probability (breaking ties by peak intensity) for representative high-SNR ensemble
            let sample: [SpotiflowSpot]
            if chSpots.count <= maxSpotsPerChannel {
                sample = chSpots
            } else {
                sample = Array(chSpots.sorted {
                    if $0.probability != $1.probability { return $0.probability > $1.probability }
                    return ($0.peakIntensity ?? 0) > ($1.peakIntensity ?? 0)
                }.prefix(maxSpotsPerChannel))
            }

            var fittedCount = 0
            var fwhms: [Double] = []
            var sigmas: [Double] = []
            var ellips: [Double] = []
            var r2s: [Double] = []
            var snrs: [Double] = []
            fwhms.reserveCapacity(sample.count)

            var meanAccum = [Double](repeating: 0, count: patchSide * patchSide)
            var meanCount = 0
            let minEnsembleAmp = max(abs(ch.plane.intensityCalibration.scale), 1e-6)

            for sp in sample {
                guard let fit = fitSpot(plane: ch.plane, spot: sp, physicalSizeXUm: calXUm, physicalSizeYUm: calYUm, halfRadiusPx: r) else { continue }
                fittedCount += 1
                guard fit.isReliable else { continue }
                fwhms.append(fit.fwhmXYPx)
                sigmas.append(fit.sigmaXYPx)
                ellips.append(fit.ellipticity)
                r2s.append(fit.rSquared)
                snrs.append(fit.snr)

                // Accumulate subpixel-centered, background-subtracted, peak-normalized patch for high-R^2 spots
                if fit.rSquared >= 0.72 && fit.amplitude > minEnsembleAmp {
                    accumulateSubpixelPatch(
                        plane: ch.plane,
                        centerX: fit.centerX,
                        centerY: fit.centerY,
                        background: fit.background,
                        amplitude: fit.amplitude,
                        r: r,
                        into: &meanAccum
                    )
                    meanCount += 1
                }
            }

            // If no spot cleared 0.72 R^2, fall back to all reliable spots for the mean patch
            if meanCount == 0 && !fwhms.isEmpty {
                for sp in sample.prefix(60) {
                    guard let fit = fitSpot(plane: ch.plane, spot: sp, physicalSizeXUm: calXUm, physicalSizeYUm: calYUm, halfRadiusPx: r),
                          fit.isReliable, fit.amplitude > minEnsembleAmp else { continue }
                    accumulateSubpixelPatch(
                        plane: ch.plane,
                        centerX: fit.centerX,
                        centerY: fit.centerY,
                        background: fit.background,
                        amplitude: fit.amplitude,
                        r: r,
                        into: &meanAccum
                    )
                    meanCount += 1
                }
            }

            var meanPatch = [Float](repeating: 0, count: patchSide * patchSide)
            var ensembleFit: SpotPSFFit? = nil
            if meanCount > 0 {
                let invN = 1.0 / Double(meanCount)
                var maxV = 0.0
                for i in 0..<meanAccum.count {
                    meanAccum[i] *= invN
                    if meanAccum[i] > maxV { maxV = meanAccum[i] }
                }
                let norm = maxV > 1e-6 ? 1.0 / maxV : 1.0
                var u16 = [UInt16](repeating: 0, count: patchSide * patchSide)
                for i in 0..<meanAccum.count {
                    let v = max(0.0, min(1.0, meanAccum[i] * norm))
                    meanPatch[i] = Float(v)
                    u16[i] = UInt16((v * 50000.0 + 1000.0).rounded())
                }
                let syntheticPlane = TIFFPlane(
                    url: URL(fileURLWithPath: "/tmp/mean_psf.tif"),
                    metadata: TIFFMetadata(
                        width: patchSide,
                        height: patchSide,
                        bitsPerSample: 16,
                        samplesPerPixel: 1,
                        compression: 1,
                        photometricInterpretation: 1,
                        isBigEndian: false,
                        ifdOffset: UInt64(0),
                        imageDescription: nil
                    ),
                    pixels: u16
                )
                ensembleFit = fitPatch(
                    plane: syntheticPlane,
                    spotID: 0,
                    channelLabel: label,
                    wavelengthNm: firstSpot.wavelengthNm,
                    seedX: Double(r),
                    seedY: Double(r),
                    physicalSizeXUm: calXUm,
                    physicalSizeYUm: calYUm,
                    halfRadiusPx: r - 1
                )
            }

            let sortedFWHM = fwhms.sorted()
            totalFitted += fittedCount
            totalReliable += fwhms.count
            allReliableFWHMs.append(contentsOf: fwhms)

            summaries.append(SpotPSFChannelSummary(
                channelLabel: label,
                wavelengthNm: firstSpot.wavelengthNm,
                attemptedCount: sample.count,
                fittedCount: fittedCount,
                reliableCount: fwhms.count,
                medianFWHMPx: percentile(sortedFWHM, 0.50),
                iqrLowFWHMPx: percentile(sortedFWHM, 0.25),
                iqrHighFWHMPx: percentile(sortedFWHM, 0.75),
                medianSigmaPx: medianOf(sigmas),
                medianEllipticity: medianOf(ellips),
                medianRSquared: medianOf(r2s),
                medianSNR: medianOf(snrs),
                physicalSizeXUm: calXUm,
                physicalSizeYUm: calYUm,
                fwhmValuesPx: fwhms,
                meanPatch: meanPatch,
                patchSize: patchSide,
                ensemblePatchFit: ensembleFit
            ))
        }

        let sortedAll = allReliableFWHMs.sorted()
        let histBins = 24
        let rawMin = sortedAll.first ?? 1.0
        let rawP98 = percentile(sortedAll, 0.98)
        let histMin = max(0.5, floor(rawMin * 4.0) / 4.0)
        let histMax = max(histMin + 1.0, ceil(max(rawP98, rawMin + 1.0) * 4.0) / 4.0)
        let span = max(1e-6, histMax - histMin)

        var overallHist = [Int](repeating: 0, count: histBins)
        var perChannelHist: [String: [Int]] = [:]
        for chSum in summaries {
            var h = [Int](repeating: 0, count: histBins)
            for v in chSum.fwhmValuesPx {
                let norm = (v - histMin) / span
                let idx = max(0, min(histBins - 1, Int(norm * Double(histBins))))
                h[idx] += 1
                overallHist[idx] += 1
            }
            perChannelHist[chSum.channelLabel] = h
        }

        return SpotPSFEnsembleSummary(
            physicalSizeXUm: calXUm,
            physicalSizeYUm: calYUm,
            channels: summaries,
            totalFitted: totalFitted,
            totalReliable: totalReliable,
            overallMedianFWHMPx: percentile(sortedAll, 0.50),
            overallIQRLowFWHMPx: percentile(sortedAll, 0.25),
            overallIQRHighFWHMPx: percentile(sortedAll, 0.75),
            histMinPx: histMin,
            histMaxPx: histMax,
            histBins: histBins,
            overallHistogram: overallHist,
            perChannelHistograms: perChannelHist,
            elapsedMs: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
        )
    }

    /// Forwarding overload of `analyzeEnsemble` accepting `pixelSizeYUm` explicitly alongside `physicalSizeXUm`.
    public static func analyzeEnsemble(
        spots: [SpotiflowSpot],
        channels: [LoadedChannel],
        physicalSizeXUm: Double? = nil,
        pixelSizeYUm: Double?,
        maxSpotsPerChannel: Int = 200,
        halfRadiusPx: Int = 7
    ) -> SpotPSFEnsembleSummary {
        analyzeEnsemble(
            spots: spots,
            channels: channels,
            physicalSizeXUm: physicalSizeXUm,
            physicalSizeYUm: pixelSizeYUm,
            maxSpotsPerChannel: maxSpotsPerChannel,
            halfRadiusPx: halfRadiusPx
        )
    }

    /// Renders a normalized ensemble mean PSF patch (`patchSize x patchSize`, values in `[0, 1]`)
    /// upscaled by `pixelScale` into a crisp darkroom CGImage with the channel tint.
    public static func renderMeanPSFCGImage(
        patch: [Float],
        patchSize: Int,
        tint: ChannelTint,
        pixelScale: Int = 10
    ) -> CGImage? {
        guard patchSize > 0, patch.count == patchSize * patchSize else { return nil }
        let outSide = patchSize * max(1, pixelScale)
        var rgba = [UInt8](repeating: 0, count: outSide * outSide * 4)

        for py in 0..<patchSize {
            for px in 0..<patchSize {
                let raw = Double(max(0, min(1, patch[py * patchSize + px])))
                // Gentle gamma 0.78 reveals Airy side-lobes without washing out the core
                let v = pow(raw, 0.78)
                // Add subtle hot-white highlight above 0.85 so PSF peak core reads cleanly
                let whiteBoost = max(0.0, (v - 0.82) / 0.18) * 0.55
                let r8 = UInt8(max(0, min(255, ((Double(tint.r) * v + whiteBoost) * 255.0).rounded())))
                let g8 = UInt8(max(0, min(255, ((Double(tint.g) * v + whiteBoost) * 255.0).rounded())))
                let b8 = UInt8(max(0, min(255, ((Double(tint.b) * v + whiteBoost) * 255.0).rounded())))

                for sy in 0..<pixelScale {
                    let rowBase = ((py * pixelScale + sy) * outSide + px * pixelScale) * 4
                    for sx in 0..<pixelScale {
                        let o = rowBase + sx * 4
                        rgba[o] = r8
                        rgba[o + 1] = g8
                        rgba[o + 2] = b8
                        rgba[o + 3] = 255
                    }
                }
            }
        }

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: outSide,
            height: outSide,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: outSide * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )
    }

    // MARK: - Math Internals

    /// Maps stored 16-bit texture counts into exact calibrated physical intensity units in
    /// signal-ascending orientation (flipping `WhiteIsZero` planes around `physicalValue(0)` so bright
    /// spots remain positive peaks with exact physical amplitude, flux, and SNR).
    @inline(__always)
    private static func calibratedSignal(_ raw: UInt16, calibration cal: IntensityCalibration) -> Double {
        if cal.isInverted {
            return cal.physicalValue(forUInt16: 0) - cal.physicalValue(forUInt16: raw)
        }
        return cal.physicalValue(forUInt16: raw)
    }

    private static func evaluateLoss(
        patch: [Double], side: Int, r: Int,
        pB: Double, pA: Double, cx: Double, cy: Double,
        pa: Double, pb: Double, pc: Double
    ) -> Double {
        var loss = 0.0
        for dy in -r...r {
            let uy = Double(dy) - cy
            let rowOff = (dy + r) * side
            for dx in -r...r {
                let ux = Double(dx) - cx
                let q = pa * ux * ux + 2.0 * pb * ux * uy + pc * uy * uy
                let e = q > 40.0 ? 0.0 : exp(-0.5 * q)
                let err = patch[rowOff + (dx + r)] - (pB + pA * e)
                loss += err * err
            }
        }
        return loss
    }

    private static func sampleBilinear(patch: [Double], side: Int, r: Int, dx: Double, dy: Double) -> Double {
        let fx = max(0.0, min(Double(side - 1), dx + Double(r)))
        let fy = max(0.0, min(Double(side - 1), dy + Double(r)))
        let x0 = Int(floor(fx))
        let y0 = Int(floor(fy))
        let x1 = min(side - 1, x0 + 1)
        let y1 = min(side - 1, y0 + 1)
        let tx = fx - Double(x0)
        let ty = fy - Double(y0)
        let v00 = patch[y0 * side + x0]
        let v10 = patch[y0 * side + x1]
        let v01 = patch[y1 * side + x0]
        let v11 = patch[y1 * side + x1]
        return (1 - ty) * ((1 - tx) * v00 + tx * v10) + ty * ((1 - tx) * v01 + tx * v11)
    }

    private static func accumulateSubpixelPatch(
        plane: TIFFPlane,
        centerX: Double,
        centerY: Double,
        background: Double,
        amplitude: Double,
        r: Int,
        into accum: inout [Double]
    ) {
        let w = plane.width
        let h = plane.height
        let px = plane.pixels
        let cal = plane.intensityCalibration
        let side = 2 * r + 1
        let invA = 1.0 / max(1e-12, amplitude)

        for dy in -r...r {
            let fy = max(0.0, min(Double(h - 1), centerY + Double(dy)))
            let y0 = Int(floor(fy))
            let y1 = min(h - 1, y0 + 1)
            let ty = fy - Double(y0)
            let row0 = y0 * w
            let row1 = y1 * w
            let dstRow = (dy + r) * side

            for dx in -r...r {
                let fx = max(0.0, min(Double(w - 1), centerX + Double(dx)))
                let x0 = Int(floor(fx))
                let x1 = min(w - 1, x0 + 1)
                let tx = fx - Double(x0)
                let v00 = calibratedSignal(px[row0 + x0], calibration: cal)
                let v10 = calibratedSignal(px[row0 + x1], calibration: cal)
                let v01 = calibratedSignal(px[row1 + x0], calibration: cal)
                let v11 = calibratedSignal(px[row1 + x1], calibration: cal)
                let val = (1 - ty) * ((1 - tx) * v00 + tx * v10) + ty * ((1 - tx) * v01 + tx * v11)
                accum[dstRow + (dx + r)] += max(0.0, (val - background) * invA)
            }
        }
    }

    /// Gaussian elimination with partial pivoting for a 7x7 dense linear system.
    private static func solveLinearSystem7(_ aIn: [Double], _ bIn: [Double]) -> [Double]? {
        var a = aIn
        var b = bIn
        let n = 7
        for col in 0..<n {
            var pivotRow = col
            var pivotAbs = abs(a[col * n + col])
            for row in (col + 1)..<n {
                let v = abs(a[row * n + col])
                if v > pivotAbs {
                    pivotAbs = v
                    pivotRow = row
                }
            }
            if pivotAbs < 1e-24 || !pivotAbs.isFinite { return nil }
            if pivotRow != col {
                for k in col..<n {
                    a.swapAt(col * n + k, pivotRow * n + k)
                }
                b.swapAt(col, pivotRow)
            }
            let piv = a[col * n + col]
            for row in (col + 1)..<n {
                let f = a[row * n + col] / piv
                if f == 0 { continue }
                for k in (col + 1)..<n {
                    a[row * n + k] -= f * a[col * n + k]
                }
                b[row] -= f * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<n {
                sum -= a[row * n + k] * x[k]
            }
            let denom = a[row * n + row]
            guard abs(denom) > 1e-12 else { return nil }
            let val = sum / denom
            guard val.isFinite else { return nil }
            x[row] = val
        }
        return x
    }

    private static func medianOf(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        return percentile(values.sorted(), 0.5)
    }

    private static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        if sorted.count == 1 { return sorted[0] }
        let idx = max(0.0, min(Double(sorted.count - 1), p * Double(sorted.count - 1)))
        let lo = Int(floor(idx))
        let hi = min(sorted.count - 1, lo + 1)
        let frac = idx - Double(lo)
        return sorted[lo] * (1.0 - frac) + sorted[hi] * frac
    }
}
