import Foundation
import simd

// MARK: - Fiji BigWarp 2D / 3D Landmark Model

/// Cross-tool landmark correspondence compatible with Fiji BigWarp CSV (2D 6-column and 3D 8-column),
/// Python `dips_spatial.bigwarp`, Fieldglass Web, and native macOS Fieldglass.
public struct BigWarpLandmark: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public var name: String
    public var active: Bool
    public var movingX: Double
    public var movingY: Double
    public var movingZ: Double?
    public var fixedX: Double
    public var fixedY: Double
    public var fixedZ: Double?
    public var is3D: Bool

    public var displacementPx: Double {
        hypot(fixedX - movingX, fixedY - movingY)
    }

    public init(
        id: UUID = UUID(),
        name: String,
        active: Bool = true,
        movingX: Double,
        movingY: Double,
        movingZ: Double? = nil,
        fixedX: Double,
        fixedY: Double,
        fixedZ: Double? = nil,
        is3D: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.active = active
        self.movingX = movingX
        self.movingY = movingY
        self.movingZ = movingZ
        self.fixedX = fixedX
        self.fixedY = fixedY
        self.fixedZ = fixedZ
        self.is3D = is3D ?? (movingZ != nil || fixedZ != nil)
    }
}

// MARK: - 2D Affine Least-Squares Fit Result

/// Instant interactive 2D affine least-squares fit (`moving -> fixed`) computed purely in Swift
/// over active BigWarp landmarks (`>= 3`).
public struct Affine2DFitResult: Sendable, Equatable {
    /// Affine row 0: `x_fixed = a * x_moving + b * y_moving + tx`
    public let a: Double
    public let b: Double
    public let tx: Double
    /// Affine row 1: `y_fixed = c * x_moving + d * y_moving + ty`
    public let c: Double
    public let d: Double
    public let ty: Double

    /// Number of active landmarks used in the least-squares solve.
    public let activeCount: Int
    /// Per-active-landmark Euclidean residual in pixels (in active-landmark order).
    public let residualsPx: [Double]
    /// Per-active-landmark Euclidean residual in micrometres (in active-landmark order).
    public let residualsUm: [Double]
    /// Per-landmark residual in micrometres keyed by `BigWarpLandmark.id` (computed for all landmarks, including inactive).
    public let residualUmByID: [UUID: Double]
    /// Median residual (µm) across active landmarks.
    public let medianResidualUm: Double
    /// 95th-percentile residual (µm) across active landmarks.
    public let p95ResidualUm: Double
    /// Extracted rotation angle in degrees (`atan2(c, a)`).
    public let rotationDeg: Double
    /// Extracted X-axis scale factor (`hypot(a, c)`).
    public let scaleX: Double
    /// Extracted Y-axis scale factor (`hypot(b, d)`).
    public let scaleY: Double
    /// Leave-One-Out (LOO) cross-validation RMSE in pixels (`nil` when `activeCount <= 3` due to 0 DOF).
    public let leaveOneOutErrorPx: Double?
    /// Leave-One-Out (LOO) cross-validation RMSE in micrometres (`nil` when `activeCount <= 3` due to 0 DOF).
    public let leaveOneOutErrorUm: Double?
    /// Leave-One-Out (LOO) median prediction error in pixels (`nil` when `activeCount <= 3` due to 0 DOF).
    public let leaveOneOutMedianErrorPx: Double?
    /// Leave-One-Out (LOO) median prediction error in micrometres (`nil` when `activeCount <= 3` due to 0 DOF).
    public let leaveOneOutMedianErrorUm: Double?
    /// Per-active-landmark Leave-One-Out Euclidean prediction errors in pixels (`nil` when `activeCount <= 3`).
    public let leaveOneOutResidualsPx: [Double]?

    public var matrix: (Double, Double, Double, Double, Double, Double) {
        (a, b, tx, c, d, ty)
    }

    public init(
        a: Double,
        b: Double,
        tx: Double,
        c: Double,
        d: Double,
        ty: Double,
        activeCount: Int,
        residualsPx: [Double],
        residualsUm: [Double],
        residualUmByID: [UUID: Double],
        medianResidualUm: Double,
        p95ResidualUm: Double,
        rotationDeg: Double,
        scaleX: Double,
        scaleY: Double,
        leaveOneOutErrorPx: Double? = nil,
        leaveOneOutErrorUm: Double? = nil,
        leaveOneOutMedianErrorPx: Double? = nil,
        leaveOneOutMedianErrorUm: Double? = nil,
        leaveOneOutResidualsPx: [Double]? = nil
    ) {
        self.a = a
        self.b = b
        self.tx = tx
        self.c = c
        self.d = d
        self.ty = ty
        self.activeCount = activeCount
        self.residualsPx = residualsPx
        self.residualsUm = residualsUm
        self.residualUmByID = residualUmByID
        self.medianResidualUm = medianResidualUm
        self.p95ResidualUm = p95ResidualUm
        self.rotationDeg = rotationDeg
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.leaveOneOutErrorPx = leaveOneOutErrorPx
        self.leaveOneOutErrorUm = leaveOneOutErrorUm
        self.leaveOneOutMedianErrorPx = leaveOneOutMedianErrorPx
        self.leaveOneOutMedianErrorUm = leaveOneOutMedianErrorUm
        self.leaveOneOutResidualsPx = leaveOneOutResidualsPx
    }

    /// Maps a moving-image coordinate into the fixed-image coordinate frame.
    public func transform(movingX x: Double, movingY y: Double) -> (x: Double, y: Double) {
        (a * x + b * y + tx, c * x + d * y + ty)
    }

    /// Maps a fixed-image pixel coordinate `(fx, fy)` back into moving-image pixel space `(mx, my)`.
    public func inverseTransform(fixedX x: Double, fixedY y: Double) -> (x: Double, y: Double)? {
        let det = a * d - b * c
        guard det.isFinite, abs(det) > 1e-12 else { return nil }
        let inv00 = d / det
        let inv01 = -b / det
        let inv10 = -c / det
        let inv11 = a / det
        let dx = x - tx
        let dy = y - ty
        let mx = inv00 * dx + inv01 * dy
        let my = inv10 * dx + inv11 * dy
        guard mx.isFinite, my.isFinite else { return nil }
        return (mx, my)
    }

    /// 3×3 inverse affine rows (`fixed (fx, fy, 1) -> moving (mx, my, 1)`) in pixel-index space.
    public var inverseMatrix3x3: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)? {
        let det = a * d - b * c
        guard det.isFinite, abs(det) > 1e-12 else { return nil }
        let inv00 = d / det
        let inv01 = -b / det
        let inv10 = -c / det
        let inv11 = a / det
        let invTx = -(inv00 * tx + inv01 * ty)
        let invTy = -(inv10 * tx + inv11 * ty)
        guard inv00.isFinite, inv01.isFinite, invTx.isFinite,
              inv10.isFinite, inv11.isFinite, invTy.isFinite else { return nil }
        return (
            SIMD4<Float>(Float(inv00), Float(inv01), Float(invTx), 0),
            SIMD4<Float>(Float(inv10), Float(inv11), Float(invTy), 0),
            SIMD4<Float>(0, 0, 1, 0)
        )
    }

    /// 3×3 inverse affine rows conjugated into continuous pixel-center canvas coordinates
    /// (`fixed (fx + 0.5, fy + 0.5, 1) -> moving (mx + 0.5, my + 0.5, 1)`) so Metal GPU shaders
    /// (`fg_nudgePartnerCoord` + `fg_sample_partner`) match `inverseTransform(fixedX:fixedY:)`
    /// and `RegisteredPartnerSampler` to sub-pixel machine precision across rotations, scales, and shears.
    public var inverseMatrix3x3PixelCenter: (SIMD4<Float>, SIMD4<Float>, SIMD4<Float>)? {
        let det = a * d - b * c
        guard det.isFinite, abs(det) > 1e-12 else { return nil }
        let inv00 = d / det
        let inv01 = -b / det
        let inv10 = -c / det
        let inv11 = a / det
        let invTx = -(inv00 * tx + inv01 * ty)
        let invTy = -(inv10 * tx + inv11 * ty)
        let gpuTx = invTx + 0.5 - 0.5 * (inv00 + inv01)
        let gpuTy = invTy + 0.5 - 0.5 * (inv10 + inv11)
        guard inv00.isFinite, inv01.isFinite, gpuTx.isFinite,
              inv10.isFinite, inv11.isFinite, gpuTy.isFinite else { return nil }
        return (
            SIMD4<Float>(Float(inv00), Float(inv01), Float(gpuTx), 0),
            SIMD4<Float>(Float(inv10), Float(inv11), Float(gpuTy), 0),
            SIMD4<Float>(0, 0, 1, 0)
        )
    }
}

public typealias BigWarpAffineFit = Affine2DFitResult

// MARK: - GPU-Ready 2D Dense Warp Displacement Field (TPS / Affine / Fiji bUnwarpJ)

/// Dense lattice mapping fixed-image coordinates `(fx, fy)` covering `[0, fixedWidth - 1] × [0, fixedHeight - 1]`
/// directly to moving-image pixel coordinates `(mx, my)` stored as packed `RG32Float` pairs for 60 fps Metal sampling.
public struct WarpDisplacementField: Sendable, Equatable {
    public let gridWidth: Int
    public let gridHeight: Int
    public let fixedWidth: Int
    public let fixedHeight: Int
    public let movingWidth: Int
    public let movingHeight: Int
    public let sourceLabel: String
    /// `gridWidth * gridHeight * 2` floats storing interleaved `(movingX_px, movingY_px)` in row-major `(gy, gx)` order.
    public let packedRG32: [Float]

    public init(
        gridWidth: Int,
        gridHeight: Int,
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        sourceLabel: String,
        packedRG32: [Float]
    ) {
        self.gridWidth = gridWidth
        self.gridHeight = gridHeight
        self.fixedWidth = fixedWidth
        self.fixedHeight = fixedHeight
        self.movingWidth = movingWidth
        self.movingHeight = movingHeight
        self.sourceLabel = sourceLabel
        self.packedRG32 = packedRG32
    }

    /// Bilinearly evaluates `(movingX, movingY)` at fixed-image coordinates `(fixedX, fixedY)`,
    /// matching the Metal `fg_sampleWarpField` shader bit-for-bit.
    public func sampleMovingCoord(fixedX: Double, fixedY: Double) -> (x: Double, y: Double) {
        guard gridWidth >= 2, gridHeight >= 2, packedRG32.count >= gridWidth * gridHeight * 2 else {
            return (fixedX, fixedY)
        }
        let nx = fixedWidth > 1 ? min(max(fixedX / Double(fixedWidth - 1), 0.0), 1.0) : 0.0
        let ny = fixedHeight > 1 ? min(max(fixedY / Double(fixedHeight - 1), 0.0), 1.0) : 0.0
        let gx = nx * Double(gridWidth - 1)
        let gy = ny * Double(gridHeight - 1)
        let x0 = min(max(0, Int(floor(gx))), gridWidth - 1)
        let y0 = min(max(0, Int(floor(gy))), gridHeight - 1)
        let x1 = min(gridWidth - 1, x0 + 1)
        let y1 = min(gridHeight - 1, y0 + 1)
        let fx = gx - Double(x0)
        let fy = gy - Double(y0)

        let i00 = (y0 * gridWidth + x0) * 2
        let i10 = (y0 * gridWidth + x1) * 2
        let i01 = (y1 * gridWidth + x0) * 2
        let i11 = (y1 * gridWidth + x1) * 2

        let mx0 = Double(packedRG32[i00]) * (1.0 - fx) + Double(packedRG32[i10]) * fx
        let mx1 = Double(packedRG32[i01]) * (1.0 - fx) + Double(packedRG32[i11]) * fx
        let my0 = Double(packedRG32[i00 + 1]) * (1.0 - fx) + Double(packedRG32[i10 + 1]) * fx
        let my1 = Double(packedRG32[i01 + 1]) * (1.0 - fx) + Double(packedRG32[i11 + 1]) * fx
        return (mx0 * (1.0 - fy) + mx1 * fy, my0 * (1.0 - fy) + my1 * fy)
    }
}

/// Fitted exact 2D Thin-Plate Spline inverse map `fixed (fx, fy) -> moving (mx, my)`.
public struct ThinPlateSpline2D: Sendable, Equatable {
    public let meanFixedX: Double
    public let meanFixedY: Double
    public let coordScale: Double
    public let controlNormX: [Double]
    public let controlNormY: [Double]
    public let weightsX: [Double]
    public let weightsY: [Double]
    public let affineX: (Double, Double, Double) // (a0, ax, ay) in normalized fixed coords
    public let affineY: (Double, Double, Double)
    public let activeCount: Int

    public static func == (lhs: ThinPlateSpline2D, rhs: ThinPlateSpline2D) -> Bool {
        lhs.meanFixedX == rhs.meanFixedX
            && lhs.meanFixedY == rhs.meanFixedY
            && lhs.coordScale == rhs.coordScale
            && lhs.controlNormX == rhs.controlNormX
            && lhs.controlNormY == rhs.controlNormY
            && lhs.weightsX == rhs.weightsX
            && lhs.weightsY == rhs.weightsY
            && lhs.affineX == rhs.affineX
            && lhs.affineY == rhs.affineY
            && lhs.activeCount == rhs.activeCount
    }

    @inline(__always)
    static func kernel(_ r2: Double) -> Double {
        guard r2 > 1e-24 else { return 0.0 }
        return r2 * log(r2 + 1e-12)
    }

    /// Evaluates the exact fitted TPS inverse mapping `fixed (fx, fy) -> moving (mx, my)`.
    public func evaluate(fixedX: Double, fixedY: Double) -> (x: Double, y: Double) {
        let nx = (fixedX - meanFixedX) / coordScale
        let ny = (fixedY - meanFixedY) / coordScale
        var mx = affineX.0 + affineX.1 * nx + affineX.2 * ny
        var my = affineY.0 + affineY.1 * nx + affineY.2 * ny
        let n = controlNormX.count
        for i in 0..<n {
            let dx = nx - controlNormX[i]
            let dy = ny - controlNormY[i]
            let u = Self.kernel(dx * dx + dy * dy)
            mx += weightsX[i] * u
            my += weightsY[i] * u
        }
        return (mx, my)
    }

    /// Bakes this TPS onto a `gridSize × gridSize` lattice covering `[0, fixedWidth - 1] × [0, fixedHeight - 1]`.
    public func bakeField(
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int = 96,
        sourceLabel: String? = nil
    ) -> WarpDisplacementField {
        let gw = max(2, gridSize)
        let gh = max(2, gridSize)
        var packed = [Float](repeating: 0, count: gw * gh * 2)
        let maxFX = Double(max(0, fixedWidth - 1))
        let maxFY = Double(max(0, fixedHeight - 1))
        let invScale = 1.0 / coordScale
        let n = controlNormX.count

        // Precompute normalized X column coords once.
        var colNormX = [Double](repeating: 0.0, count: gw)
        for gx in 0..<gw {
            let fx = Double(gx) * maxFX / Double(gw - 1)
            colNormX[gx] = (fx - meanFixedX) * invScale
        }

        for gy in 0..<gh {
            let fy = Double(gy) * maxFY / Double(gh - 1)
            let ny = (fy - meanFixedY) * invScale
            let rowOff = gy * gw
            let baseAffineX = affineX.0 + affineX.2 * ny
            let baseAffineY = affineY.0 + affineY.2 * ny

            for gx in 0..<gw {
                let nx = colNormX[gx]
                var mx = baseAffineX + affineX.1 * nx
                var my = baseAffineY + affineY.1 * nx
                for i in 0..<n {
                    let dx = nx - controlNormX[i]
                    let dy = ny - controlNormY[i]
                    let r2 = dx * dx + dy * dy
                    if r2 > 1e-24 {
                        let u = r2 * log(r2 + 1e-12)
                        mx += weightsX[i] * u
                        my += weightsY[i] * u
                    }
                }
                let outIdx = (rowOff + gx) * 2
                packed[outIdx] = Float(mx)
                packed[outIdx + 1] = Float(my)
            }
        }

        return WarpDisplacementField(
            gridWidth: gw,
            gridHeight: gh,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            movingWidth: movingWidth,
            movingHeight: movingHeight,
            sourceLabel: sourceLabel ?? "Live TPS (\(activeCount) pts)",
            packedRG32: packed
        )
    }
}

// MARK: - Fiji BigWarp CSV Parser, Serializer & 2D Affine Solver

public enum BigWarpCSV {
    /// Parses Fiji BigWarp CSV text (no header row; quoted or unquoted name & boolean `"true"`/`"false"`).
    /// Supports both 6-column 2D (`name,active,mov_x,mov_y,fix_x,fix_y`) and 8-column 3D
    /// (`name,active,mov_x,mov_y,mov_z,fix_x,fix_y,fix_z`) rows, ignoring blank/comment/header lines.
    public static func parse(_ text: String) -> [BigWarpLandmark] {
        var landmarks: [BigWarpLandmark] = []
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let fields = parseCSVLine(line)
            guard fields.count == 6 || fields.count == 8 else { continue }
            let name = fields[0].trimmingCharacters(in: .whitespaces)
            let activeRaw = fields[1].trimmingCharacters(in: .whitespaces).lowercased()
            let active: Bool
            switch activeRaw {
            case "true", "1", "yes":
                active = true
            case "false", "0", "no":
                active = false
            default:
                // Skip non-boolean header rows gracefully.
                continue
            }

            if fields.count == 6 {
                guard let mx = parseFiniteDouble(fields[2]),
                      let my = parseFiniteDouble(fields[3]),
                      let fx = parseFiniteDouble(fields[4]),
                      let fy = parseFiniteDouble(fields[5]) else { continue }
                landmarks.append(BigWarpLandmark(
                    name: name.isEmpty ? "Pt-\(landmarks.count)" : name,
                    active: active,
                    movingX: mx,
                    movingY: my,
                    movingZ: nil,
                    fixedX: fx,
                    fixedY: fy,
                    fixedZ: nil,
                    is3D: false
                ))
            } else {
                guard let mx = parseFiniteDouble(fields[2]),
                      let my = parseFiniteDouble(fields[3]),
                      let mz = parseFiniteDouble(fields[4]),
                      let fx = parseFiniteDouble(fields[5]),
                      let fy = parseFiniteDouble(fields[6]),
                      let fz = parseFiniteDouble(fields[7]) else { continue }
                landmarks.append(BigWarpLandmark(
                    name: name.isEmpty ? "Pt-\(landmarks.count)" : name,
                    active: active,
                    movingX: mx,
                    movingY: my,
                    movingZ: mz,
                    fixedX: fx,
                    fixedY: fy,
                    fixedZ: fz,
                    is3D: true
                ))
            }
        }
        return landmarks
    }

    /// Serializes landmarks in exact Fiji BigWarp CSV format (no header row; quoted name & `"true"`/`"false"`).
    /// Emits 6 columns (`"Pt-0","true",mov_x,mov_y,fix_x,fix_y`) for 2D and 8 columns for 3D landmarks.
    public static func serialize(_ landmarks: [BigWarpLandmark]) -> String {
        guard !landmarks.isEmpty else { return "" }
        let any3D = landmarks.contains { $0.is3D }
        var lines: [String] = []
        lines.reserveCapacity(landmarks.count)
        for lm in landmarks {
            let escapedName = lm.name.replacingOccurrences(of: "\"", with: "\"\"")
            let activeStr = lm.active ? "true" : "false"
            if any3D || lm.is3D {
                let mz = lm.movingZ ?? 0.0
                let fz = lm.fixedZ ?? 0.0
                lines.append(
                    "\"\(escapedName)\",\"\(activeStr)\",\(formatCoord(lm.movingX)),\(formatCoord(lm.movingY)),\(formatCoord(mz)),\(formatCoord(lm.fixedX)),\(formatCoord(lm.fixedY)),\(formatCoord(fz))"
                )
            } else {
                lines.append(
                    "\"\(escapedName)\",\"\(activeStr)\",\(formatCoord(lm.movingX)),\(formatCoord(lm.movingY)),\(formatCoord(lm.fixedX)),\(formatCoord(lm.fixedY))"
                )
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func load(from url: URL) throws -> [BigWarpLandmark] {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw FieldglassError.fileUnreadable(url, error.localizedDescription)
        }
        return parse(text)
    }

    public static func save(_ landmarks: [BigWarpLandmark], to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let csv = serialize(landmarks)
        try csv.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Solves raw 2D affine least-squares coefficients `(a, b, tx, c, d, ty)` in mean-centered coordinates.
    private static func solveAffineRaw(
        _ active: [BigWarpLandmark],
        excluding skipIndex: Int? = nil
    ) -> (a: Double, b: Double, tx: Double, c: Double, d: Double, ty: Double, normalMatrix: [[Double]], meanMX: Double, meanMY: Double)? {
        let count = skipIndex == nil ? active.count : (active.count - 1)
        guard count >= 3 else { return nil }

        let invN = 1.0 / Double(count)
        var meanMX = 0.0, meanMY = 0.0, meanFX = 0.0, meanFY = 0.0
        for (idx, lm) in active.enumerated() {
            if idx == skipIndex { continue }
            meanMX += lm.movingX
            meanMY += lm.movingY
            meanFX += lm.fixedX
            meanFY += lm.fixedY
        }
        meanMX *= invN
        meanMY *= invN
        meanFX *= invN
        meanFY *= invN

        var m = [[Double]](repeating: [Double](repeating: 0.0, count: 3), count: 3)
        var rhsU = [Double](repeating: 0.0, count: 3)
        var rhsV = [Double](repeating: 0.0, count: 3)

        for (idx, lm) in active.enumerated() {
            if idx == skipIndex { continue }
            let x = lm.movingX - meanMX
            let y = lm.movingY - meanMY
            let u = lm.fixedX - meanFX
            let v = lm.fixedY - meanFY
            let row = [x, y, 1.0]
            for r in 0..<3 {
                rhsU[r] += row[r] * u
                rhsV[r] += row[r] * v
                for col in 0..<3 {
                    m[r][col] += row[r] * row[col]
                }
            }
        }

        guard let solU = solve3x3(m, rhsU),
              let solV = solve3x3(m, rhsV) else {
            return nil
        }

        let a = solU[0]
        let b = solU[1]
        let tx = solU[2] + meanFX - a * meanMX - b * meanMY
        let c = solV[0]
        let d = solV[1]
        let ty = solV[2] + meanFY - c * meanMX - d * meanMY

        guard a.isFinite && b.isFinite && tx.isFinite && c.isFinite && d.isFinite && ty.isFinite else {
            return nil
        }
        return (a, b, tx, c, d, ty, m, meanMX, meanMY)
    }

    /// Pure-Swift 3×3 normal-equations 2D affine least-squares solver on `active` landmarks (`>= 3`).
    /// Uses mean-centered coordinates with partial pivoting for full numerical stability even on 20k×20k slides,
    /// and computes exact Leave-One-Out (LOO) cross-validation error whenever `activeCount >= 4`.
    public static func fitAffine2D(
        landmarks: [BigWarpLandmark],
        pixelSizeUm: Double = 1.0,
        pixelSizeYUm: Double? = nil
    ) -> Affine2DFitResult? {
        let active = landmarks.filter {
            $0.active && $0.movingX.isFinite && $0.movingY.isFinite && $0.fixedX.isFinite && $0.fixedY.isFinite
        }
        let n = active.count
        guard n >= 3 else { return nil }
        let sx = (pixelSizeUm.isFinite && pixelSizeUm > 0) ? pixelSizeUm : 1.0
        let sy: Double = {
            if let py = pixelSizeYUm, py.isFinite, py > 0 { return py }
            return sx
        }()

        guard let fullFit = solveAffineRaw(active) else {
            return nil
        }
        let a = fullFit.a
        let b = fullFit.b
        let tx = fullFit.tx
        let c = fullFit.c
        let d = fullFit.d
        let ty = fullFit.ty

        var residualsPx: [Double] = []
        var residualsUm: [Double] = []
        residualsPx.reserveCapacity(n)
        residualsUm.reserveCapacity(n)
        var residualUmByID: [UUID: Double] = [:]
        residualUmByID.reserveCapacity(landmarks.count)

        for lm in landmarks {
            let predX = a * lm.movingX + b * lm.movingY + tx
            let predY = c * lm.movingX + d * lm.movingY + ty
            let dx = predX - lm.fixedX
            let dy = predY - lm.fixedY
            let rPx = hypot(dx, dy)
            let rUm = hypot(dx * sx, dy * sy)
            residualUmByID[lm.id] = rUm
            if lm.active {
                residualsPx.append(rPx)
                residualsUm.append(rUm)
            }
        }

        let sortedUm = residualsUm.sorted()
        let medianUm: Double
        if sortedUm.count % 2 == 1 {
            medianUm = sortedUm[sortedUm.count / 2]
        } else {
            medianUm = 0.5 * (sortedUm[sortedUm.count / 2 - 1] + sortedUm[sortedUm.count / 2])
        }
        let p95Pos = 0.95 * Double(sortedUm.count - 1)
        let lo = Int(floor(p95Pos))
        let hi = min(sortedUm.count - 1, lo + 1)
        let frac = p95Pos - Double(lo)
        let p95Um = sortedUm[lo] * (1.0 - frac) + sortedUm[hi] * frac

        // Exact Leave-One-Out (LOO) cross-validation error when degrees of freedom > 0 (activeCount >= 4).
        // With 3 landmarks an affine fit has 0 DOF so LOO is strictly nil (never pretend ~1e-13 training residual is accuracy).
        var looErrorPx: Double? = nil
        var looErrorUm: Double? = nil
        var looMedianPx: Double? = nil
        var looMedianUm: Double? = nil
        var looResidualsPx: [Double]? = nil

        if n >= 4 {
            var heldOutErrorsPx: [Double] = []
            var heldOutErrorsUm: [Double] = []
            heldOutErrorsPx.reserveCapacity(n)
            heldOutErrorsUm.reserveCapacity(n)

            if n <= 500 {
                // Direct exact LOO refit holding each active landmark out in turn.
                for i in 0..<n {
                    guard let subFit = solveAffineRaw(active, excluding: i) else { continue }
                    let lm = active[i]
                    let predX = subFit.a * lm.movingX + subFit.b * lm.movingY + subFit.tx
                    let predY = subFit.c * lm.movingX + subFit.d * lm.movingY + subFit.ty
                    let dx = predX - lm.fixedX
                    let dy = predY - lm.fixedY
                    let errPx = hypot(dx, dy)
                    let errUm = hypot(dx * sx, dy * sy)
                    if errPx.isFinite && errUm.isFinite {
                        heldOutErrorsPx.append(errPx)
                        heldOutErrorsUm.append(errUm)
                    }
                }
            } else {
                // Algebraically identical exact OLS PRESS leverage identity: e_LOO_i = e_i / (1 - h_ii).
                if let invCol0 = solve3x3(fullFit.normalMatrix, [1.0, 0.0, 0.0]),
                   let invCol1 = solve3x3(fullFit.normalMatrix, [0.0, 1.0, 0.0]),
                   let invCol2 = solve3x3(fullFit.normalMatrix, [0.0, 0.0, 1.0]) {
                    let invM = [
                        [invCol0[0], invCol1[0], invCol2[0]],
                        [invCol0[1], invCol1[1], invCol2[1]],
                        [invCol0[2], invCol1[2], invCol2[2]],
                    ]
                    for (i, lm) in active.enumerated() {
                        let x = lm.movingX - fullFit.meanMX
                        let y = lm.movingY - fullFit.meanMY
                        let row = [x, y, 1.0]
                        var h = 0.0
                        for r in 0..<3 {
                            var tmp = 0.0
                            for col in 0..<3 { tmp += invM[r][col] * row[col] }
                            h += row[r] * tmp
                        }
                        let denom = 1.0 - h
                        guard denom > 1e-9 else { continue }
                        let errPx = residualsPx[i] / denom
                        let errUm = residualsUm[i] / denom
                        if errPx.isFinite && errUm.isFinite {
                            heldOutErrorsPx.append(errPx)
                            heldOutErrorsUm.append(errUm)
                        }
                    }
                }
            }

            if !heldOutErrorsPx.isEmpty {
                let sumSqPx = heldOutErrorsPx.reduce(0.0) { $0 + $1 * $1 }
                let rmsePx = sqrt(sumSqPx / Double(heldOutErrorsPx.count))
                let sortedLOOPx = heldOutErrorsPx.sorted()
                let midPx = sortedLOOPx.count / 2
                let medPx = sortedLOOPx.count % 2 == 1
                    ? sortedLOOPx[midPx]
                    : 0.5 * (sortedLOOPx[midPx - 1] + sortedLOOPx[midPx])

                let sumSqUm = heldOutErrorsUm.reduce(0.0) { $0 + $1 * $1 }
                let rmseUm = sqrt(sumSqUm / Double(heldOutErrorsUm.count))
                let sortedLOOUm = heldOutErrorsUm.sorted()
                let midUm = sortedLOOUm.count / 2
                let medUm = sortedLOOUm.count % 2 == 1
                    ? sortedLOOUm[midUm]
                    : 0.5 * (sortedLOOUm[midUm - 1] + sortedLOOUm[midUm])

                looErrorPx = rmsePx
                looErrorUm = rmseUm
                looMedianPx = medPx
                looMedianUm = medUm
                looResidualsPx = heldOutErrorsPx
            }
        }

        let scaleX = hypot(a, c)
        let scaleY = hypot(b, d)
        let rotationDeg = atan2(c, a) * 180.0 / Double.pi

        return Affine2DFitResult(
            a: a,
            b: b,
            tx: tx,
            c: c,
            d: d,
            ty: ty,
            activeCount: n,
            residualsPx: residualsPx,
            residualsUm: residualsUm,
            residualUmByID: residualUmByID,
            medianResidualUm: medianUm,
            p95ResidualUm: p95Um,
            rotationDeg: rotationDeg,
            scaleX: scaleX,
            scaleY: scaleY,
            leaveOneOutErrorPx: looErrorPx,
            leaveOneOutErrorUm: looErrorUm,
            leaveOneOutMedianErrorPx: looMedianPx,
            leaveOneOutMedianErrorUm: looMedianUm,
            leaveOneOutResidualsPx: looResidualsPx
        )
    }

    /// Pure-Swift 2D Thin-Plate Spline solver (`fixed -> moving`) on active landmarks (`>= 4`).
    /// Solves `(K + λ I) w + P a = v`, `P^T w = 0` with TPS kernel `U(r) = r² ln(r² + 1e-12)`
    /// via Gaussian elimination with partial pivoting in mean-centered, scale-normalized coordinates
    /// (algebraically equivalent to pixel-space `K + λ I` with rock-solid conditioning on 20k×20k slides).
    public static func fitTPS(
        landmarks: [BigWarpLandmark],
        regularization: Double = 1.0
    ) -> ThinPlateSpline2D? {
        let active = landmarks.filter {
            $0.active && $0.movingX.isFinite && $0.movingY.isFinite && $0.fixedX.isFinite && $0.fixedY.isFinite
        }
        let n = active.count
        guard n >= 4 else { return nil }

        let invN = 1.0 / Double(n)
        var meanFX = 0.0
        var meanFY = 0.0
        for lm in active {
            meanFX += lm.fixedX
            meanFY += lm.fixedY
        }
        meanFX *= invN
        meanFY *= invN

        var r2Sum = 0.0
        for lm in active {
            let dx = lm.fixedX - meanFX
            let dy = lm.fixedY - meanFY
            r2Sum += dx * dx + dy * dy
        }
        let coordScale = max(1.0, sqrt(r2Sum * invN))
        let invScale = 1.0 / coordScale

        var normX = [Double](repeating: 0.0, count: n)
        var normY = [Double](repeating: 0.0, count: n)
        for i in 0..<n {
            normX[i] = (active[i].fixedX - meanFX) * invScale
            normY[i] = (active[i].fixedY - meanFY) * invScale
        }

        // Scale-consistent λ: dividing pixel-space (K + λ I) w + P a = v by S² yields (K̃ + (λ/S²) I) w̃ + P̃ ã = v.
        let lambdaNorm = max(0.0, regularization) / (coordScale * coordScale)

        let dim = n + 3
        var mat = [[Double]](repeating: [Double](repeating: 0.0, count: dim), count: dim)
        var rhsX = [Double](repeating: 0.0, count: dim)
        var rhsY = [Double](repeating: 0.0, count: dim)

        for i in 0..<n {
            mat[i][i] = lambdaNorm
            for j in (i + 1)..<n {
                let dx = normX[i] - normX[j]
                let dy = normY[i] - normY[j]
                let u = ThinPlateSpline2D.kernel(dx * dx + dy * dy)
                mat[i][j] = u
                mat[j][i] = u
            }
            mat[i][n + 0] = 1.0
            mat[i][n + 1] = normX[i]
            mat[i][n + 2] = normY[i]
            mat[n + 0][i] = 1.0
            mat[n + 1][i] = normX[i]
            mat[n + 2][i] = normY[i]

            rhsX[i] = active[i].movingX
            rhsY[i] = active[i].movingY
        }

        guard let (solX, solY) = solveLinearSystem2RHS(mat, rhsX, rhsY) else {
            return nil
        }

        for v in solX where !v.isFinite { return nil }
        for v in solY where !v.isFinite { return nil }

        return ThinPlateSpline2D(
            meanFixedX: meanFX,
            meanFixedY: meanFY,
            coordScale: coordScale,
            controlNormX: normX,
            controlNormY: normY,
            weightsX: Array(solX[0..<n]),
            weightsY: Array(solY[0..<n]),
            affineX: (solX[n], solX[n + 1], solX[n + 2]),
            affineY: (solY[n], solY[n + 1], solY[n + 2]),
            activeCount: n
        )
    }

    /// Fits a 2D Thin-Plate Spline (`>= 4` active landmarks) and bakes the exact inverse map
    /// `fixed (fx, fy) -> moving (mx, my)` onto a `gridSize × gridSize` lattice covering
    /// `[0, fixedWidth - 1] × [0, fixedHeight - 1]` ready for 60 fps Metal GPU sampling.
    public static func fitTPSField(
        landmarks: [BigWarpLandmark],
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int = 96,
        regularization: Double = 1.0
    ) -> WarpDisplacementField? {
        guard fixedWidth > 0, fixedHeight > 0, movingWidth > 0, movingHeight > 0 else { return nil }
        guard let tps = fitTPS(landmarks: landmarks, regularization: regularization) else { return nil }
        return tps.bakeField(
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            movingWidth: movingWidth,
            movingHeight: movingHeight,
            gridSize: gridSize
        )
    }

    /// Bakes the inverse 2D affine (`>= 3` active landmarks) onto a `gridSize × gridSize` `WarpDisplacementField`.
    public static func fitAffineField(
        landmarks: [BigWarpLandmark],
        fixedWidth: Int,
        fixedHeight: Int,
        movingWidth: Int,
        movingHeight: Int,
        gridSize: Int = 96
    ) -> WarpDisplacementField? {
        guard fixedWidth > 0, fixedHeight > 0, movingWidth > 0, movingHeight > 0,
              let fit = fitAffine2D(landmarks: landmarks),
              let inv = fit.inverseMatrix3x3 else { return nil }
        let gw = max(2, gridSize)
        let gh = max(2, gridSize)
        var packed = [Float](repeating: 0, count: gw * gh * 2)
        let maxFX = Double(max(0, fixedWidth - 1))
        let maxFY = Double(max(0, fixedHeight - 1))
        let r0 = inv.0
        let r1 = inv.1
        for gy in 0..<gh {
            let fy = Double(gy) * maxFY / Double(gh - 1)
            let rowOff = gy * gw
            for gx in 0..<gw {
                let fx = Double(gx) * maxFX / Double(gw - 1)
                let mx = Double(r0.x) * fx + Double(r0.y) * fy + Double(r0.z)
                let my = Double(r1.x) * fx + Double(r1.y) * fy + Double(r1.z)
                let outIdx = (rowOff + gx) * 2
                packed[outIdx] = Float(mx)
                packed[outIdx + 1] = Float(my)
            }
        }
        return WarpDisplacementField(
            gridWidth: gw,
            gridHeight: gh,
            fixedWidth: fixedWidth,
            fixedHeight: fixedHeight,
            movingWidth: movingWidth,
            movingHeight: movingHeight,
            sourceLabel: "Live Affine (\(fit.activeCount) pts)",
            packedRG32: packed
        )
    }

    // MARK: - Private Helpers

    /// Solves `A x = b1` and `A y = b2` simultaneously via Gaussian elimination with partial pivoting.
    private static func solveLinearSystem2RHS(
        _ matrix: [[Double]],
        _ rhs1: [Double],
        _ rhs2: [Double]
    ) -> ([Double], [Double])? {
        let n = matrix.count
        guard n > 0, rhs1.count == n, rhs2.count == n else { return nil }
        var a = matrix
        var b1 = rhs1
        var b2 = rhs2

        for col in 0..<n {
            var pivotRow = col
            var maxVal = abs(a[col][col])
            for r in (col + 1)..<n {
                let v = abs(a[r][col])
                if v > maxVal {
                    maxVal = v
                    pivotRow = r
                }
            }
            guard maxVal > 1e-12 else { return nil }
            if pivotRow != col {
                a.swapAt(col, pivotRow)
                b1.swapAt(col, pivotRow)
                b2.swapAt(col, pivotRow)
            }
            let pivot = a[col][col]
            for r in (col + 1)..<n {
                let factor = a[r][col] / pivot
                if factor == 0.0 { continue }
                a[r][col] = 0.0
                for k in (col + 1)..<n {
                    a[r][k] -= factor * a[col][k]
                }
                b1[r] -= factor * b1[col]
                b2[r] -= factor * b2[col]
            }
        }

        var x1 = [Double](repeating: 0.0, count: n)
        var x2 = [Double](repeating: 0.0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s1 = b1[r]
            var s2 = b2[r]
            for k in (r + 1)..<n {
                let ark = a[r][k]
                s1 -= ark * x1[k]
                s2 -= ark * x2[k]
            }
            let diag = a[r][r]
            guard abs(diag) > 1e-12 else { return nil }
            x1[r] = s1 / diag
            x2[r] = s2 / diag
        }
        return (x1, x2)
    }

    private static func solve3x3(_ matrix: [[Double]], _ rhs: [Double]) -> [Double]? {
        var a = matrix
        var b = rhs
        for col in 0..<3 {
            var pivotRow = col
            var maxVal = abs(a[col][col])
            for r in (col + 1)..<3 {
                let v = abs(a[r][col])
                if v > maxVal {
                    maxVal = v
                    pivotRow = r
                }
            }
            guard maxVal > 1e-12 else { return nil }
            if pivotRow != col {
                a.swapAt(col, pivotRow)
                b.swapAt(col, pivotRow)
            }
            let pivot = a[col][col]
            for r in (col + 1)..<3 {
                let factor = a[r][col] / pivot
                a[r][col] = 0.0
                for k in (col + 1)..<3 {
                    a[r][k] -= factor * a[col][k]
                }
                b[r] -= factor * b[col]
            }
        }
        var x = [Double](repeating: 0.0, count: 3)
        for r in stride(from: 2, through: 0, by: -1) {
            var sum = b[r]
            for k in (r + 1)..<3 {
                sum -= a[r][k] * x[k]
            }
            guard abs(a[r][r]) > 1e-12 else { return nil }
            x[r] = sum / a[r][r]
        }
        return x
    }

    private static func parseCSVLine(_ line: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuotes = false
        let chars = Array(line)
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        current.append("\"")
                        i += 2
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    current.append(ch)
                }
            } else {
                if ch == "\"" {
                    inQuotes = true
                } else if ch == "," {
                    result.append(current)
                    current = ""
                } else {
                    current.append(ch)
                }
            }
            i += 1
        }
        result.append(current)
        return result
    }

    private static func parseFiniteDouble(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let val = Double(trimmed), val.isFinite else { return nil }
        return val
    }

    private static func formatCoord(_ value: Double) -> String {
        let clean = (value == 0.0) ? 0.0 : value
        return String(clean)
    }
}
