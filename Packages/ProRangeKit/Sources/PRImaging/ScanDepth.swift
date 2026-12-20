import Foundation
import PRCore
import simd

/// Profondeur d'une photo du scan. Une estimation par image dit quels objets sont devant et lesquels sont derrière, mais à une
/// échelle inconnue ; les points suivis par ARKit, peu nombreux mais en mètres, donnent cette échelle. Ensemble, ils disent où
/// se trouve chaque point de la photo : elle peut alors être redessinée comme si elle avait été prise d'un autre endroit.
/// Démarche connue des panoramas à main levée (Hedman et Kopf, « Instant 3D Photography », 2018) ; code écrit pour l'app.
public struct ScanDepth: Sendable {
    public let width: Int
    public let height: Int
    /// Inverse de la profondeur (1/m) le long de l'axe de la caméra, ligne par ligne.
    public let values: [Float]
    /// Calée sur des points mesurés ; sinon l'échelle est supposée.
    public let isMeasured: Bool
    /// Valeur du milieu, et valeur des objets les plus proches.
    public let median: Float
    public let near: Float

    static let range: ClosedRange<Float> = 0.02...6
    /// Profondeur supposée sans aucune mesure : environ 2,2 m.
    static let usual: Float = 0.45

    public init(width: Int, height: Int, values: [Float], isMeasured: Bool = true) {
        precondition(values.count == width * height && width > 1 && height > 1)
        self.width = width
        self.height = height
        self.values = values
        self.isMeasured = isMeasured
        let some = stride(from: 0, to: values.count, by: Swift.max(1, values.count / 2000)).map { values[$0] }.sorted()
        median = some[some.count / 2]
        near = some[some.count * 98 / 100]
    }

    /// - Parameters:
    ///   - relative: estimation par image, plus grande pour ce qui est proche ; échelle et décalage quelconques.
    ///   - points: points mesurés : place dans la photo (0…1 en largeur, 0…1 du haut vers le bas) et inverse de la profondeur.
    public init(relative: [Float], width: Int, height: Int, points: [SIMD3<Double>]) {
        precondition(relative.count == width * height && width > 1 && height > 1)
        let known = points.filter { $0.x >= 0 && $0.x <= 1 && $0.y >= 0 && $0.y <= 1 && $0.z > 0.03 && $0.z < 10 }
        let pairs = known.map { p in
            SIMD2<Double>(Double(Self.smooth(relative, width, height, p.x, p.y)), p.z)
        }
        let isMeasured = pairs.count >= 12
        let (scale, shift) = isMeasured ? Self.fit(pairs) : Self.assumed(relative)
        var map = relative.map { Float(scale) * $0 + Float(shift) }
        if isMeasured { Self.bend(&map, width, height, toward: known) }
        map = Self.separated(map, width, height).map { Swift.min(Self.range.upperBound, Swift.max(Self.range.lowerBound, $0)) }
        self.init(width: width, height: height, values: map, isMeasured: isMeasured)
    }

    /// Même relief, à une autre échelle : pour une photo sans mesure, ramenée à la profondeur courante de la pièce.
    func scaled(toMedian target: Float) -> ScanDepth {
        let factor = target / Swift.max(1e-4, median)
        return ScanDepth(width: width, height: height, values: values.map {
            Swift.min(Self.range.upperBound, Swift.max(Self.range.lowerBound, $0 * factor))
        }, isMeasured: isMeasured)
    }

    /// Inverse de la profondeur en un point (parts de la photo). Au bord d'un objet, celle du côté le plus proche : une moyenne
    /// inventerait un point flottant entre l'objet et le fond.
    @inline(__always)
    func sample(_ u: Double, _ v: Double) -> Float {
        let x = Swift.min(Double(width - 1), Swift.max(0, u * Double(width) - 0.5))
        let y = Swift.min(Double(height - 1), Swift.max(0, v * Double(height) - 0.5))
        let x0 = Swift.min(width - 2, Int(x)), y0 = Swift.min(height - 2, Int(y))
        let i = y0 * width + x0
        let a = values[i], b = values[i + 1], c = values[i + width], d = values[i + width + 1]
        let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
        let high = Swift.max(Swift.max(a, b), Swift.max(c, d)), low = Swift.min(Swift.min(a, b), Swift.min(c, d))
        if high - low > 0.5 * Self.edge * high {
            return values[(fy < 0.5 ? y0 : y0 + 1) * width + (fx < 0.5 ? x0 : x0 + 1)]
        }
        return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy
    }

    // MARK: Calage

    /// Écart de profondeur qui sépare deux objets, en part du plus proche.
    private static let edge: Float = 0.12

    private static func smooth(_ map: [Float], _ width: Int, _ height: Int, _ u: Double, _ v: Double) -> Float {
        let x = Swift.min(Double(width - 1), Swift.max(0, u * Double(width) - 0.5))
        let y = Swift.min(Double(height - 1), Swift.max(0, v * Double(height) - 0.5))
        let x0 = Swift.min(width - 2, Int(x)), y0 = Swift.min(height - 2, Int(y))
        let i = y0 * width + x0
        let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
        let top = map[i] * (1 - fx) + map[i + 1] * fx
        let bottom = map[i + width] * (1 - fx) + map[i + width + 1] * fx
        return top * (1 - fy) + bottom * fy
    }

    private static func assumed(_ relative: [Float]) -> (Double, Double) {
        let some = stride(from: 0, to: relative.count, by: Swift.max(1, relative.count / 2000)).map { relative[$0] }.sorted()
        let middle = some[some.count / 2]
        return middle > 1e-4 ? (Double(usual / middle), 0) : (0, Double(usual))
    }

    /// Échelle et décalage : `mesure = échelle × estimation + décalage`. Les points mal suivis sont nombreux : essais sur deux
    /// points tirés au hasard (toujours le même tirage), puis moindres carrés qui ignorent les points trop éloignés.
    private static func fit(_ pairs: [SIMD2<Double>]) -> (Double, Double) {
        let depths = pairs.map(\.y).sorted(), estimates = pairs.map(\.x).sorted()
        let depth = depths[depths.count / 2], estimate = estimates[estimates.count / 2]
        // Repli : la profondeur du milieu est juste, le relief est proportionnel.
        let plain = estimate > 1e-4 ? (depth / estimate, 0.0) : (0.0, depth)
        let extent = estimates[estimates.count * 95 / 100] - estimates[estimates.count * 5 / 100]
        guard extent > 1e-5 else { return (0, depth) }

        func cost(_ s: Double, _ t: Double) -> Double {
            pairs.reduce(0.0) { $0 + Swift.min(0.12, abs(s * $1.x + t - $1.y) / (0.3 + $1.y)) }
        }
        var best = (cost: Double.infinity, scale: plain.0, shift: plain.1)
        var seed: UInt64 = 1
        func next() -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((seed >> 33) % UInt64(pairs.count))
        }
        for _ in 0..<200 {
            let a = pairs[next()], b = pairs[next()]
            guard abs(a.x - b.x) > 0.05 * extent else { continue }
            let s = (a.y - b.y) / (a.x - b.x)
            guard s > 0 else { continue }
            let t = a.y - s * a.x
            let e = cost(s, t)
            if e < best.cost { best = (e, s, t) }
        }
        guard best.cost.isFinite else { return plain }
        var (s, t) = (best.scale, best.shift)
        for _ in 0..<6 {
            var a = 1e-6, b = 0.0, c = 1e-6, d = 0.0, e = 0.0
            for p in pairs {
                let r = (s * p.x + t - p.y) / (0.3 + p.y)
                let excess: Double = r / 0.05, size: Double = 0.3 + p.y
                let w = 1 / ((1 + excess * excess) * size * size)
                a += w * p.x * p.x
                b += w * p.x
                c += w
                d += w * p.x * p.y
                e += w * p.y
            }
            let determinant = a * c - b * b
            guard determinant > 1e-12 else { break }
            let scale = (d * c - b * e) / determinant
            guard scale > 0 else { break }
            s = scale
            t = (a * e - b * d) / determinant
        }
        let agreeing = pairs.filter { abs(s * $0.x + t - $0.y) / (0.3 + $0.y) < 0.15 }.count
        return agreeing * 3 >= pairs.count ? (s, t) : plain
    }

    /// L'estimation dérive lentement d'un bord à l'autre de la photo : les écarts aux points mesurés, étalés en douceur, la corrigent.
    private static func bend(_ map: inout [Float], _ width: Int, _ height: Int, toward points: [SIMD3<Double>]) {
        let columns = 7, rows = 6
        var grid = [Float](repeating: 0, count: columns * rows)
        let gaps = points.map { p -> Double in
            let f = Double(smooth(map, width, height, p.x, p.y))
            return (p.z - f) / Swift.max(0.1, 0.3 + f)
        }
        for j in 0..<rows {
            for i in 0..<columns {
                var sum = 0.0, weights = 2.0
                for (p, gap) in zip(points, gaps) {
                    let dx: Double = (p.x - (Double(i) + 0.5) / Double(columns)) * 4 / 3
                    let dy: Double = p.y - (Double(j) + 0.5) / Double(rows)
                    let closeness: Double = exp(-(dx * dx + dy * dy) / 0.0512)
                    let excess: Double = gap / 0.08
                    let w = closeness / (1 + excess * excess)
                    sum += w * gap
                    weights += w
                }
                grid[j * columns + i] = Float(sum / weights)
            }
        }
        for y in 0..<height {
            for x in 0..<width {
                let f = map[y * width + x]
                let gap = smooth(grid, columns, rows, (Double(x) + 0.5) / Double(width), (Double(y) + 0.5) / Double(height))
                map[y * width + x] = f + (0.3 + f) * gap
            }
        }
    }

    /// Bords francs : près d'un contour, chaque point rejoint l'objet de devant ou le fond, jamais l'entre-deux. La fenêtre
    /// (7 × 7) couvre la pente que l'estimation laisse au bord des objets : sinon des points restent entre les deux et le rendu
    /// les étire en traînées (vélo du scan de Paul du 2026-12-20).
    private static func separated(_ map: [Float], _ width: Int, _ height: Int) -> [Float] {
        var result = map
        for y in 0..<height {
            for x in 0..<width {
                var low = Float.infinity, high = -Float.infinity
                for v in Swift.max(0, y - 3)...Swift.min(height - 1, y + 3) {
                    for u in Swift.max(0, x - 3)...Swift.min(width - 1, x + 3) {
                        let value = map[v * width + u]
                        low = Swift.min(low, value)
                        high = Swift.max(high, value)
                    }
                }
                guard high - low > edge * high else { continue }
                let value = map[y * width + x]
                result[y * width + x] = value - low < high - value ? low : high
            }
        }
        return result
    }
}

/// Photo remise debout : l'iPad tenu en portrait donne des images couchées, que l'estimation de profondeur lit mal.
public enum ScanUpright: Sendable {
    case none, half, left, right

    public init(_ pose: ScanPose) {
        // Où se trouve le haut de la pièce dans l'image.
        if abs(pose.up.y) >= abs(pose.right.y) {
            self = pose.up.y >= 0 ? .none : .half
        } else {
            self = pose.right.y > 0 ? .right : .left
        }
    }

    /// Point de la photo (parts) pour un point de l'image debout.
    public func photo(_ a: Double, _ b: Double) -> SIMD2<Double> {
        switch self {
        case .none: [a, b]
        case .half: [1 - a, 1 - b]
        case .right: [1 - b, a]
        case .left: [b, 1 - a]
        }
    }

    /// Point de l'image debout pour un point de la photo.
    public func upright(_ u: Double, _ v: Double) -> SIMD2<Double> {
        switch self {
        case .none: [u, v]
        case .half: [1 - u, 1 - v]
        case .right: [v, 1 - u]
        case .left: [1 - v, u]
        }
    }
}
