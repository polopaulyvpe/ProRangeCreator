import Foundation
import simd

/// Tracé à main levée fermé, rempli sur la sphère.
///
/// Le lasso reste ouvert entre deux touchers et suit la vue : on peut tourner pendant qu'on le trace, jusqu'à faire le tour
/// complet de la sphère. Le remplir dans la vue où on le ferme ne marche pas : une partie du tracé est alors derrière la
/// caméra, ou de l'autre côté de la couture en vue dépliée, et la sélection était coupée au milieu (Paul, 2026-12-20).
/// On le remplit donc sur la sphère :
/// 1. l'axe : de préférence un axe dont le tracé fait le tour en revenant (bande), sinon un axe dont il ne fait pas le tour
///    (tracé ordinaire), sinon une boucle autour d'un pôle ; à rang égal, celui dont les pôles sont le plus loin du tracé
///    (l'axe vertical à égalité). Le seul éloignement ne suffit pas : pour une bande plus large que la moitié de la sphère,
///    l'axe le plus loin du tracé passe au milieu de la bande, et c'étaient les deux calottes qui étaient choisies ;
/// 2. le tracé est déroulé en longitude (continue, sans saut de 2π) et en latitude autour de cet axe ;
/// 3. si la longitude revient à son départ, c'est un polygone ordinaire : une bande qui fait le tour (aller par le haut,
///    retour par le bas), à l'horizontale comme à la verticale, fait 2π de large et se remplit sur tout le tour ;
/// 4. sinon le tracé tourne autour d'un pôle (une seule ligne autour de l'horizon, une boucle par-dessus le plafond) :
///    on le ferme par le pôle qui donne la plus petite zone.
/// Un point est dedans si l'une de ses copies (longitude + 2πk) l'est, par la règle pair-impair.
public struct SphericalLasso: Sendable {
    /// Axe du déroulé et repère de ses longitudes.
    public let axis: Vec3
    private let east: Vec3
    private let west: Vec3
    /// Longitudes (déroulées) où le contour coupe chaque rangée de latitude, triées.
    private let crossings: [[Double]]
    private let rowHeight: Double
    private let lowest: Double
    private let highest: Double
    /// Points du contour, à `step` radians au plus les uns des autres.
    public let outline: [Vec3]
    public let step: Double
    /// Tours autour de l'axe (0 : polygone ordinaire).
    public let winding: Int
    /// Pôle de l'axe par lequel le tracé est fermé (+1, −1), 0 s'il n'en fait pas le tour.
    private let closure: Double

    /// `points` : le tracé, sans répéter le premier point à la fin. nil s'il a moins de trois points.
    public init?(_ points: [Vec3], rows: Int = 4096) {
        let clean = points.filter { simd_length($0) > 1e-9 && $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }
            .map { simd_normalize($0) }
        guard clean.count >= 3 else { return nil }

        // Contour fermé, découpé en arcs de grand cercle d'un demi-degré au plus.
        let maxStep = 0.5 * Double.pi / 180
        var dense: [Vec3] = []
        dense.reserveCapacity(clean.count * 2)
        for i in clean.indices {
            let a = clean[i], b = clean[(i + 1) % clean.count]
            let n = max(1, Int((Sphere.angle(a, b) / maxStep).rounded(.up)))
            for k in 0..<n { dense.append(k == 0 ? a : Sphere.slerp(a, b, Double(k) / Double(n))) }
        }
        outline = dense
        step = maxStep

        // Axe (voir plus haut). Éloignement : plus grand |cos| entre l'axe et les points du tracé.
        let probeStride = max(1, dense.count / 600)
        let probe = stride(from: 0, to: dense.count, by: probeStride).map { dense[$0] }
        func reach(_ a: Vec3) -> Double {
            var worst = 0.0
            for p in probe { worst = Swift.max(worst, abs(simd_dot(p, a))) }
            return worst
        }
        // Rang : 0 bande (fait le tour et revient), 1 tracé ordinaire, 2 boucle autour d'un pôle ; nil si un pôle est à moins
        // de 15° du tracé (longitude trop instable).
        let limit = cos(15 * Double.pi / 180)
        func rank(_ a: Vec3, _ r: Double) -> Int? {
            guard r <= limit else { return nil }
            let (u, v) = Self.frame(a)
            var raw = atan2(simd_dot(probe[0], v), simd_dot(probe[0], u))
            var x = 0.0, low = 0.0, high = 0.0
            for i in 1...probe.count {
                let p = probe[i % probe.count]
                let lon = atan2(simd_dot(p, v), simd_dot(p, u))
                var delta = lon - raw
                delta -= 2 * .pi * (delta / (2 * .pi)).rounded()
                x += delta
                raw = lon
                low = Swift.min(low, x)
                high = Swift.max(high, x)
            }
            if Int((x / (2 * .pi)).rounded()) != 0 { return 2 }
            return high - low > 2 * .pi - 0.35 ? 0 : 1
        }
        var best = Vec3(0, 1, 0)
        var bestRank = 3
        var bestReach = Double.infinity
        var farthest = Vec3(0, 1, 0)
        var farthestReach = Double.infinity
        func consider(_ a: Vec3, bias: Double) {
            let r = reach(a)
            if r - bias < farthestReach {
                farthest = a
                farthestReach = r - bias
            }
            guard let k = rank(a, r) else { return }
            if k < bestRank || (k == bestRank && r - bias < bestReach) {
                best = a
                bestRank = k
                bestReach = r - bias
            }
        }
        consider([0, 1, 0], bias: 0.02)
        let candidates = 1200
        for i in 0..<candidates {
            // Fibonacci sur une demi-sphère : un axe et son opposé sont le même.
            let z = 1 - (Double(i) + 0.5) / Double(candidates)
            let r = (1 - z * z).squareRoot()
            let phi = Double(i) * 2.399963229728653
            consider(Vec3(r * cos(phi), z, r * sin(phi)), bias: 0)
        }
        // Aucun axe assez loin du tracé (gribouillis sur toute la sphère) : le plus loin.
        if bestRank == 3 { best = farthest }
        axis = best
        let (e1, e2) = Self.frame(best)
        east = e1
        west = e2

        // Déroulé : longitude continue le long du tracé.
        func longitude(_ p: Vec3) -> Double { atan2(simd_dot(p, e2), simd_dot(p, e1)) }
        func latitude(_ p: Vec3) -> Double { asin(Swift.min(1, Swift.max(-1, simd_dot(p, best)))) }
        func wrapped(_ x: Double) -> Double { x - 2 * .pi * (x / (2 * .pi)).rounded() }
        var polygon: [SIMD2<Double>] = []
        polygon.reserveCapacity(dense.count + 3)
        var raw = longitude(dense[0])
        polygon.append([raw, latitude(dense[0])])
        for p in dense.dropFirst() {
            let lon = longitude(p)
            polygon.append([polygon[polygon.count - 1].x + wrapped(lon - raw), latitude(p)])
            raw = lon
        }
        let back = polygon[polygon.count - 1].x + wrapped(longitude(dense[0]) - raw)
        let turns = Int(((back - polygon[0].x) / (2 * .pi)).rounded())
        winding = turns
        var pole = 0.0
        if turns != 0 {
            // Fermeture par un pôle : celui qui donne la plus petite zone.
            let start = polygon[0]
            func closed(_ pole: Double) -> [SIMD2<Double>] {
                let tail: [SIMD2<Double>] = [SIMD2<Double>(back, start.y), SIMD2<Double>(back, pole), SIMD2<Double>(start.x, pole)]
                return polygon + tail
            }
            let north = closed(.pi / 2), south = closed(-.pi / 2)
            let up = Self.area(north) <= Self.area(south)
            polygon = up ? north : south
            pole = up ? 1 : -1
        }
        closure = pole

        // Table des coupes par rangée de latitude.
        let h = Double.pi / Double(rows)
        var table = [[Double]](repeating: [], count: rows)
        var low = Double.infinity, high = -Double.infinity
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            low = Swift.min(low, a.x)
            high = Swift.max(high, a.x)
            let bottom = Swift.min(a.y, b.y), top = Swift.max(a.y, b.y)
            guard top > bottom else { continue }
            // Rangées dont le centre est dans [bottom, top).
            let first = Swift.max(0, Int(((bottom + .pi / 2) / h - 0.5).rounded(.up)))
            let last = Swift.min(rows - 1, Int(((top + .pi / 2) / h - 0.5).rounded(.up)) - 1)
            guard first <= last else { continue }
            for r in first...last {
                let lat = -.pi / 2 + (Double(r) + 0.5) * h
                table[r].append(a.x + (lat - a.y) / (b.y - a.y) * (b.x - a.x))
            }
        }
        crossings = table.map { $0.sorted() }
        rowHeight = h
        lowest = low
        highest = high
    }

    /// Repère du plan perpendiculaire à l'axe `a` (longitude 0 et 90°).
    private static func frame(_ a: Vec3) -> (Vec3, Vec3) {
        let helper: Vec3 = abs(a.y) < 0.9 ? [0, 1, 0] : [1, 0, 0]
        let e1 = simd_normalize(simd_cross(helper, a))
        return (e1, simd_cross(a, e1))
    }

    /// Aire sur la sphère (stéradians) d'un polygone en (longitude, latitude) : |∮ −sin φ dλ|, côtés droits dans ce plan.
    static func area(_ polygon: [SIMD2<Double>]) -> Double {
        var sum = 0.0
        for i in polygon.indices {
            let a = polygon[i], b = polygon[(i + 1) % polygon.count]
            let dl = b.x - a.x
            let dp = b.y - a.y
            if abs(dp) < 1e-12 {
                sum -= sin(a.y) * dl
            } else {
                sum -= dl * (cos(a.y) - cos(b.y)) / dp
            }
        }
        return abs(sum)
    }

    /// Vrai si la direction `d` est dans le lasso.
    public func contains(_ d: Vec3) -> Bool {
        let s = simd_dot(d, axis)
        // Sur un pôle de l'axe, la longitude n'a pas de sens : il est dedans si le tracé est fermé par lui.
        if abs(s) > 1 - 1e-12 { return closure != 0 && (s > 0) == (closure > 0) }
        let lat = asin(Swift.min(1, Swift.max(-1, s)))
        let lon = atan2(simd_dot(d, west), simd_dot(d, east))
        let r = Swift.min(crossings.count - 1, Swift.max(0, Int((lat + .pi / 2) / rowHeight)))
        let row = crossings[r]
        guard !row.isEmpty else { return false }
        // Copies de la longitude dans l'étendue du polygone (un point sur sa couture est vu des deux côtés).
        var x = lon + 2 * .pi * ((lowest - 1e-9 - lon) / (2 * .pi)).rounded(.up)
        while x <= highest + 1e-9 {
            var lo = 0, hi = row.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if row[mid] < x { lo = mid + 1 } else { hi = mid }
            }
            if lo % 2 == 1 { return true }
            x += 2 * .pi
        }
        return false
    }

    /// Angle (radians) entre `d` et le point du contour le plus proche.
    public func distance(to d: Vec3) -> Double {
        var nearest = -1.0
        for p in outline { nearest = Swift.max(nearest, simd_dot(p, d)) }
        return acos(Swift.min(1, Swift.max(-1, nearest)))
    }
}
