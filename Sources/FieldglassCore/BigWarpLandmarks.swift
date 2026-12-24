import Foundation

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
        scaleY: Double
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
    }

    /// Maps a moving-image coordinate into the fixed-image coordinate frame.
    public func transform(movingX x: Double, movingY y: Double) -> (x: Double, y: Double) {
        (a * x + b * y + tx, c * x + d * y + ty)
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

    /// Pure-Swift 3×3 normal-equations 2D affine least-squares solver on `active` landmarks (`>= 3`).
    /// Uses mean-centered coordinates with partial pivoting for full numerical stability even on 20k×20k slides.
    public static func fitAffine2D(landmarks: [BigWarpLandmark], pixelSizeUm: Double = 1.0) -> Affine2DFitResult? {
        let active = landmarks.filter {
            $0.active && $0.movingX.isFinite && $0.movingY.isFinite && $0.fixedX.isFinite && $0.fixedY.isFinite
        }
        let n = active.count
        guard n >= 3 else { return nil }
        let pxUm = (pixelSizeUm.isFinite && pixelSizeUm > 0) ? pixelSizeUm : 1.0

        // Center coordinates for conditioning.
        let invN = 1.0 / Double(n)
        var meanMX = 0.0, meanMY = 0.0, meanFX = 0.0, meanFY = 0.0
        for lm in active {
            meanMX += lm.movingX
            meanMY += lm.movingY
            meanFX += lm.fixedX
            meanFY += lm.fixedY
        }
        meanMX *= invN
        meanMY *= invN
        meanFX *= invN
        meanFY *= invN

        // Assemble 3x3 normal matrix A^T A and two right-hand sides A^T u, A^T v in centered space.
        var m = [[Double]](repeating: [Double](repeating: 0.0, count: 3), count: 3)
        var rhsU = [Double](repeating: 0.0, count: 3)
        var rhsV = [Double](repeating: 0.0, count: 3)

        for lm in active {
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

        var residualsPx: [Double] = []
        var residualsUm: [Double] = []
        residualsPx.reserveCapacity(n)
        residualsUm.reserveCapacity(n)
        var residualUmByID: [UUID: Double] = [:]
        residualUmByID.reserveCapacity(landmarks.count)

        for lm in landmarks {
            let predX = a * lm.movingX + b * lm.movingY + tx
            let predY = c * lm.movingX + d * lm.movingY + ty
            let rPx = hypot(predX - lm.fixedX, predY - lm.fixedY)
            let rUm = rPx * pxUm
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
            scaleY: scaleY
        )
    }

    // MARK: - Private Helpers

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
