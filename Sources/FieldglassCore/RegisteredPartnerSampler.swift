import Foundation
import simd

// MARK: - Partner Coordinate Mapping & Quantitative Resampling
//
// Deterministic, pure-Swift partner coordinate mapper and bilinear resampler matching
// the Metal GPU display transform (`SpatialManualNudge`, `Affine2DFitResult`, and
// `WarpDisplacementField` for Live TPS / Fiji `bUnwarpJ`). Strictly tracks out-of-field
// pixels via `validMask` so quantitative engines (ROI Measure, Colocalization) never
// contaminate measurements with zero-padded out-of-bounds pixels.

public enum PartnerSamplingTransform: Equatable, Sendable {
    case identity
    case manualNudge(SpatialManualNudge)
    case affine(Affine2DFitResult)
    case warpField(WarpDisplacementField, label: String)

    public var isIdentity: Bool {
        switch self {
        case .identity:
            return true
        case .manualNudge(let nudge):
            return nudge.isIdentity
        case .affine, .warpField:
            return false
        }
    }

    public var summaryDescription: String {
        switch self {
        case .identity:
            return "Identity"
        case .manualNudge(let n):
            if n.isIdentity { return "Manual Nudge (identity)" }
            let fx = n.flipX ? ", flipX" : ""
            let fy = n.flipY ? ", flipY" : ""
            return String(
                format: "Manual Nudge (dx=%.2f, dy=%.2f, θ=%.2f°, s=%.3f%@%@)",
                n.dxPx, n.dyPx, n.dthetaDeg, n.dscale, fx, fy
            )
        case .affine(let fit):
            return String(
                format: "Affine (%d pts, θ=%.2f°, s=%.3f×%.3f)",
                fit.activeCount, fit.rotationDeg, fit.scaleX, fit.scaleY
            )
        case .warpField(let field, let label):
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? field.sourceLabel : trimmed
        }
    }
}

public struct ResampledPartnerPlane: Sendable, Equatable {
    public let width: Int
    public let height: Int
    /// Resampled UInt16 pixel values in Primary image coordinates (out-of-bounds pixels are 0 and marked `false` in `validMask`).
    public let pixels: [UInt16]
    /// Exact bilinear-interpolated physical values (with `plane.intensityCalibration` applied) for quantitative engines.
    public let physicalValues: [Double]
    /// `true` iff the transformed coordinate landed strictly within the moving Partner image bounds `[-0.5, pW - 0.5] × [-0.5, pH - 0.5]`.
    public let validMask: [Bool]
    public let validPixelCount: Int
    public let intensityCalibration: IntensityCalibration
    public let transformSummary: String

    public init(
        width: Int,
        height: Int,
        pixels: [UInt16],
        physicalValues: [Double],
        validMask: [Bool],
        validPixelCount: Int,
        intensityCalibration: IntensityCalibration,
        transformSummary: String
    ) {
        self.width = width
        self.height = height
        self.pixels = pixels
        self.physicalValues = physicalValues
        self.validMask = validMask
        self.validPixelCount = validPixelCount
        self.intensityCalibration = intensityCalibration
        self.transformSummary = transformSummary
    }
}

public enum RegisteredPartnerSampler {

    /// Maps fixed-image pixel-center coordinate `(fx, fy)` (where pixel `(x, y)` sits at `(Double(x), Double(y))`,
    /// corresponding to continuous canvas center `(x + 0.5, y + 0.5)`) into moving-partner pixel-center coordinates
    /// `(mx, my)`. Returns `nil` when the mapped coordinate lands outside the partner field of view
    /// (`mx < -0.5 || my < -0.5 || mx > Double(partnerWidth) - 0.5 || my > Double(partnerHeight) - 0.5`).
    public static func movingCoord(
        forFixedX fx: Double,
        fixedY fy: Double,
        fixedWidth: Int,
        fixedHeight: Int,
        partnerWidth: Int,
        partnerHeight: Int,
        transform: PartnerSamplingTransform
    ) -> (mx: Double, my: Double)? {
        guard fixedWidth > 0, fixedHeight > 0, partnerWidth > 0, partnerHeight > 0,
              fx.isFinite, fy.isFinite else {
            return nil
        }

        let mx: Double
        let my: Double

        switch transform {
        case .identity:
            // Center mismatched-dimension partners identically to GPU `SpatialManualNudge.identity.inverseMatrixRows`
            // (`mx = fx + (pW - fW) * 0.5`, reducing to exact `(fx, fy)` when dimensions match).
            mx = fx + Double(partnerWidth - fixedWidth) * 0.5
            my = fy + Double(partnerHeight - fixedHeight) * 0.5

        case .manualNudge(let nudge):
            let (r0, r1, r2) = nudge.inverseMatrixRows(
                fixedWidth: Double(fixedWidth),
                fixedHeight: Double(fixedHeight),
                partnerWidth: Double(partnerWidth),
                partnerHeight: Double(partnerHeight)
            )
            // Pixel index (fx, fy) has continuous canvas center (fx + 0.5, fy + 0.5) matching MetalCompositorView.
            let cx = fx + 0.5
            let cy = fy + 0.5
            var px = Double(r0.x) * cx + Double(r0.y) * cy + Double(r0.z)
            var py = Double(r1.x) * cx + Double(r1.y) * cy + Double(r1.z)
            let pw = Double(r2.x) * cx + Double(r2.y) * cy + Double(r2.z)
            if abs(pw) > 1e-6 && abs(pw - 1.0) > 1e-6 {
                px /= pw
                py /= pw
            }
            mx = px - 0.5
            my = py - 0.5

        case .affine(let fit):
            guard let inv = fit.inverseTransform(fixedX: fx, fixedY: fy) else {
                return nil
            }
            mx = inv.x
            my = inv.y

        case .warpField(let field, _):
            let sx: Double = (fixedWidth > 1 && field.fixedWidth != fixedWidth)
                ? fx * Double(field.fixedWidth - 1) / Double(fixedWidth - 1)
                : fx
            let sy: Double = (fixedHeight > 1 && field.fixedHeight != fixedHeight)
                ? fy * Double(field.fixedHeight - 1) / Double(fixedHeight - 1)
                : fy
            let pt = field.sampleMovingCoord(fixedX: sx, fixedY: sy)
            mx = pt.x
            my = pt.y
        }

        guard mx.isFinite, my.isFinite else { return nil }
        if mx < -0.5 || my < -0.5 || mx > Double(partnerWidth) - 0.5 || my > Double(partnerHeight) - 0.5 {
            return nil
        }
        return (mx, my)
    }

    /// Bilinearly interpolates `plane` at moving pixel-center coordinates `(mx, my)` in physical intensity space
    /// (applying `plane.intensityCalibration.physicalValue(forUInt16:)`). Clamps `(mx, my)` strictly inside
    /// `[0, width - 1] × [0, height - 1]` after the caller's in-bounds check.
    @inline(__always)
    public static func sampleBilinear(
        plane: TIFFPlane,
        movingX mx: Double,
        movingY my: Double
    ) -> Double {
        let w = plane.width
        let h = plane.height
        guard w > 0, h > 0, plane.pixels.count >= w * h else { return 0.0 }
        let cx = min(max(mx, 0.0), Double(w - 1))
        let cy = min(max(my, 0.0), Double(h - 1))
        let x0 = Int(floor(cx))
        let y0 = Int(floor(cy))
        let x1 = min(w - 1, x0 + 1)
        let y1 = min(h - 1, y0 + 1)
        let wx = cx - Double(x0)
        let wy = cy - Double(y0)

        let cal = plane.intensityCalibration
        let r0 = y0 * w
        let r1 = y1 * w
        let v00 = cal.physicalValue(forUInt16: plane.pixels[r0 + x0])
        let v10 = cal.physicalValue(forUInt16: plane.pixels[r0 + x1])
        let v01 = cal.physicalValue(forUInt16: plane.pixels[r1 + x0])
        let v11 = cal.physicalValue(forUInt16: plane.pixels[r1 + x1])
        let top = v00 + (v10 - v00) * wx
        let bot = v01 + (v11 - v01) * wx
        return top + (bot - top) * wy
    }

    /// Bilinearly interpolates raw UInt16 counts in `plane` at moving pixel-center coordinates `(mx, my)`.
    @inline(__always)
    public static func sampleBilinearRawUInt16(
        plane: TIFFPlane,
        movingX mx: Double,
        movingY my: Double
    ) -> UInt16 {
        sampleBilinearWithRaw(plane: plane, movingX: mx, movingY: my).rawUInt16
    }

    /// Combined physical + raw UInt16 bilinear sampler (single corner lookup).
    @inline(__always)
    internal static func sampleBilinearWithRaw(
        plane: TIFFPlane,
        movingX mx: Double,
        movingY my: Double
    ) -> (physical: Double, rawUInt16: UInt16) {
        let w = plane.width
        let h = plane.height
        guard w > 0, h > 0, plane.pixels.count >= w * h else { return (0.0, 0) }
        let cx = min(max(mx, 0.0), Double(w - 1))
        let cy = min(max(my, 0.0), Double(h - 1))
        let x0 = Int(floor(cx))
        let y0 = Int(floor(cy))
        let x1 = min(w - 1, x0 + 1)
        let y1 = min(h - 1, y0 + 1)
        let wx = cx - Double(x0)
        let wy = cy - Double(y0)

        let r0 = y0 * w
        let r1 = y1 * w
        let u00 = plane.pixels[r0 + x0]
        let u10 = plane.pixels[r0 + x1]
        let u01 = plane.pixels[r1 + x0]
        let u11 = plane.pixels[r1 + x1]

        let rawTop = Double(u00) + (Double(u10) - Double(u00)) * wx
        let rawBot = Double(u01) + (Double(u11) - Double(u01)) * wx
        let rawVal = rawTop + (rawBot - rawTop) * wy
        let rawU16 = UInt16(clamping: Int(rawVal.rounded()))

        let cal = plane.intensityCalibration
        if cal.isIdentity {
            return (rawVal, rawU16)
        }
        let v00 = cal.physicalValue(forUInt16: u00)
        let v10 = cal.physicalValue(forUInt16: u10)
        let v01 = cal.physicalValue(forUInt16: u01)
        let v11 = cal.physicalValue(forUInt16: u11)
        let top = v00 + (v10 - v00) * wx
        let bot = v01 + (v11 - v01) * wx
        return (top + (bot - top) * wy, rawU16)
    }

    /// Fast per-pixel helper sampling a single fixed-image coordinate `(fixedX, fixedY)` in physical intensity space.
    /// Returns `nil` when the mapped partner coordinate falls outside the partner field of view.
    public static func samplePoint(
        plane: TIFFPlane,
        fixedX: Double,
        fixedY: Double,
        fixedWidth: Int,
        fixedHeight: Int,
        transform: PartnerSamplingTransform
    ) -> Double? {
        guard let mc = movingCoord(
            forFixedX: fixedX,
            fixedY: fixedY,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            partnerWidth: plane.width,
            partnerHeight: plane.height,
            transform: transform
        ) else {
            return nil
        }
        return sampleBilinear(plane: plane, movingX: mc.mx, movingY: mc.my)
    }

    /// Internal fast per-pixel helper returning both physical bilinear value and raw UInt16.
    internal static func samplePointWithRaw(
        plane: TIFFPlane,
        fixedX: Double,
        fixedY: Double,
        fixedWidth: Int,
        fixedHeight: Int,
        transform: PartnerSamplingTransform
    ) -> (physical: Double, rawUInt16: UInt16)? {
        guard let mc = movingCoord(
            forFixedX: fixedX,
            fixedY: fixedY,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            partnerWidth: plane.width,
            partnerHeight: plane.height,
            transform: transform
        ) else {
            return nil
        }
        return sampleBilinearWithRaw(plane: plane, movingX: mc.mx, movingY: mc.my)
    }

    /// Resamples `plane` into the fixed image frame `(fixedWidth × fixedHeight)` under `transform`.
    /// Out-of-field pixels are set to `0` / `0.0` and marked `false` in `validMask`.
    public static func resample(
        plane: TIFFPlane,
        toFixedWidth fixedWidth: Int,
        fixedHeight: Int,
        transform: PartnerSamplingTransform
    ) -> ResampledPartnerPlane {
        let cal = plane.intensityCalibration
        let summary = transform.summaryDescription
        guard fixedWidth > 0, fixedHeight > 0 else {
            return ResampledPartnerPlane(
                width: max(0, fixedWidth),
                height: max(0, fixedHeight),
                pixels: [],
                physicalValues: [],
                validMask: [],
                validPixelCount: 0,
                intensityCalibration: cal,
                transformSummary: summary
            )
        }

        let count = fixedWidth * fixedHeight
        let pW = plane.width
        let pH = plane.height
        guard pW > 0, pH > 0, plane.pixels.count >= pW * pH else {
            return ResampledPartnerPlane(
                width: fixedWidth,
                height: fixedHeight,
                pixels: [UInt16](repeating: 0, count: count),
                physicalValues: [Double](repeating: 0.0, count: count),
                validMask: [Bool](repeating: false, count: count),
                validPixelCount: 0,
                intensityCalibration: cal,
                transformSummary: summary
            )
        }

        // Fast lossless identity path when dimensions match exactly.
        if transform == .identity && pW == fixedWidth && pH == fixedHeight {
            var phys = [Double](repeating: 0.0, count: count)
            plane.pixels.withUnsafeBufferPointer { src in
                phys.withUnsafeMutableBufferPointer { dst in
                    guard let s = src.baseAddress, let d = dst.baseAddress else { return }
                    if cal.isIdentity {
                        for i in 0..<count { d[i] = Double(s[i]) }
                    } else {
                        for i in 0..<count { d[i] = cal.physicalValue(forUInt16: s[i]) }
                    }
                }
            }
            return ResampledPartnerPlane(
                width: fixedWidth,
                height: fixedHeight,
                pixels: Array(plane.pixels.prefix(count)),
                physicalValues: phys,
                validMask: [Bool](repeating: true, count: count),
                validPixelCount: count,
                intensityCalibration: cal,
                transformSummary: summary
            )
        }

        var outPixels = [UInt16](repeating: 0, count: count)
        var outPhys = [Double](repeating: 0.0, count: count)
        var outValid = [Bool](repeating: false, count: count)
        var validCount = 0

        let maxMX = Double(pW) - 0.5
        let maxMY = Double(pH) - 0.5
        let maxIdxX = Double(pW - 1)
        let maxIdxY = Double(pH - 1)
        let calIsIdentity = cal.isIdentity

        // Precompute per-transform linear parameters outside the pixel loop.
        let nudgeRows: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)? = {
            if case .manualNudge(let nudge) = transform {
                return nudge.inverseMatrixRows(
                    fixedWidth: Double(fixedWidth),
                    fixedHeight: Double(fixedHeight),
                    partnerWidth: Double(pW),
                    partnerHeight: Double(pH)
                )
            }
            return nil
        }()
        let affineInv: (Double, Double, Double, Double, Double, Double)? = {
            if case .affine(let fit) = transform {
                let det = fit.a * fit.d - fit.b * fit.c
                guard det.isFinite, abs(det) > 1e-12 else { return nil }
                let inv00 = fit.d / det
                let inv01 = -fit.b / det
                let inv10 = -fit.c / det
                let inv11 = fit.a / det
                let invTx = -(inv00 * fit.tx + inv01 * fit.ty)
                let invTy = -(inv10 * fit.tx + inv11 * fit.ty)
                guard inv00.isFinite, inv01.isFinite, invTx.isFinite,
                      inv10.isFinite, inv11.isFinite, invTy.isFinite else { return nil }
                return (inv00, inv01, invTx, inv10, inv11, invTy)
            }
            return nil
        }()

        // If affine transform is singular, all pixels remain invalid.
        if case .affine = transform, affineInv == nil {
            return ResampledPartnerPlane(
                width: fixedWidth,
                height: fixedHeight,
                pixels: outPixels,
                physicalValues: outPhys,
                validMask: outValid,
                validPixelCount: 0,
                intensityCalibration: cal,
                transformSummary: summary
            )
        }

        let identityOffsetX = Double(pW - fixedWidth) * 0.5
        let identityOffsetY = Double(pH - fixedHeight) * 0.5

        plane.pixels.withUnsafeBufferPointer { srcBuf in
            outPixels.withUnsafeMutableBufferPointer { dstPixBuf in
                outPhys.withUnsafeMutableBufferPointer { dstPhysBuf in
                    outValid.withUnsafeMutableBufferPointer { dstValidBuf in
                        guard let src = srcBuf.baseAddress,
                              let dstPix = dstPixBuf.baseAddress,
                              let dstPhys = dstPhysBuf.baseAddress,
                              let dstValid = dstValidBuf.baseAddress else { return }

                        for y in 0..<fixedHeight {
                            let fy = Double(y)
                            let rowOff = y * fixedWidth
                            for x in 0..<fixedWidth {
                                let fx = Double(x)
                                let mx: Double
                                let my: Double

                                switch transform {
                                case .identity:
                                    mx = fx + identityOffsetX
                                    my = fy + identityOffsetY

                                case .manualNudge:
                                    let (r0, r1, r2) = nudgeRows!
                                    let cx = fx + 0.5
                                    let cy = fy + 0.5
                                    var px = Double(r0.x) * cx + Double(r0.y) * cy + Double(r0.z)
                                    var py = Double(r1.x) * cx + Double(r1.y) * cy + Double(r1.z)
                                    let pw = Double(r2.x) * cx + Double(r2.y) * cy + Double(r2.z)
                                    if abs(pw) > 1e-6 && abs(pw - 1.0) > 1e-6 {
                                        px /= pw
                                        py /= pw
                                    }
                                    mx = px - 0.5
                                    my = py - 0.5

                                case .affine:
                                    let inv = affineInv!
                                    mx = inv.0 * fx + inv.1 * fy + inv.2
                                    my = inv.3 * fx + inv.4 * fy + inv.5

                                case .warpField(let field, _):
                                    let sx: Double = (fixedWidth > 1 && field.fixedWidth != fixedWidth)
                                        ? fx * Double(field.fixedWidth - 1) / Double(fixedWidth - 1)
                                        : fx
                                    let sy: Double = (fixedHeight > 1 && field.fixedHeight != fixedHeight)
                                        ? fy * Double(field.fixedHeight - 1) / Double(fixedHeight - 1)
                                        : fy
                                    let pt = field.sampleMovingCoord(fixedX: sx, fixedY: sy)
                                    mx = pt.x
                                    my = pt.y
                                }

                                guard mx.isFinite, my.isFinite,
                                      mx >= -0.5, my >= -0.5,
                                      mx <= maxMX, my <= maxMY else {
                                    continue
                                }

                                let cx = min(max(mx, 0.0), maxIdxX)
                                let cy = min(max(my, 0.0), maxIdxY)
                                let x0 = Int(floor(cx))
                                let y0 = Int(floor(cy))
                                let x1 = min(pW - 1, x0 + 1)
                                let y1 = min(pH - 1, y0 + 1)
                                let wx = cx - Double(x0)
                                let wy = cy - Double(y0)

                                let r0 = y0 * pW
                                let r1 = y1 * pW
                                let u00 = src[r0 + x0]
                                let u10 = src[r0 + x1]
                                let u01 = src[r1 + x0]
                                let u11 = src[r1 + x1]

                                let rawTop = Double(u00) + (Double(u10) - Double(u00)) * wx
                                let rawBot = Double(u01) + (Double(u11) - Double(u01)) * wx
                                let rawVal = rawTop + (rawBot - rawTop) * wy

                                let idx = rowOff + x
                                dstPix[idx] = UInt16(clamping: Int(rawVal.rounded()))
                                if calIsIdentity {
                                    dstPhys[idx] = rawVal
                                } else {
                                    let v00 = cal.physicalValue(forUInt16: u00)
                                    let v10 = cal.physicalValue(forUInt16: u10)
                                    let v01 = cal.physicalValue(forUInt16: u01)
                                    let v11 = cal.physicalValue(forUInt16: u11)
                                    let pTop = v00 + (v10 - v00) * wx
                                    let pBot = v01 + (v11 - v01) * wx
                                    dstPhys[idx] = pTop + (pBot - pTop) * wy
                                }
                                dstValid[idx] = true
                                validCount += 1
                            }
                        }
                    }
                }
            }
        }

        return ResampledPartnerPlane(
            width: fixedWidth,
            height: fixedHeight,
            pixels: outPixels,
            physicalValues: outPhys,
            validMask: outValid,
            validPixelCount: validCount,
            intensityCalibration: cal,
            transformSummary: summary
        )
    }
}
