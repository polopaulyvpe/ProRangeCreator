import simd

/// Forme parfaite reconnue dans un trait à main levée, en points d'écran : on trace, on garde le stylet posé, le trait
/// devient une forme nette. Reconnue à l'écran (et non sur la sphère) pour être droite ou ronde là où on la voit.
public enum ScreenShape: Sendable, Equatable {
    case line(SIMD2<Double>, SIMD2<Double>)
    /// Ellipse : centre, demi-axes, angle du premier axe (radians, repère de l'écran).
    case ellipse(center: SIMD2<Double>, radii: SIMD2<Double>, angle: Double)
    /// Ligne brisée ou polygone fermé (triangle, rectangle…).
    case polygon([SIMD2<Double>], closed: Bool)

    public var label: String {
        switch self {
        case .line: "ligne"
        case .ellipse(_, let r, _): abs(r.x - r.y) < 1e-6 ? "cercle" : "ellipse"
        case .polygon(let p, let closed):
            closed ? (p.count == 3 ? "triangle" : p.count == 4 ? "quadrilatère" : "polygone") : "ligne brisée"
        }
    }

    // MARK: - Reconnaissance

    /// Forme la plus proche du trait (points d'écran dans l'ordre du tracé), ou nil si le trait n'en est pas une.
    public static func fit(_ raw: [SIMD2<Double>]) -> ScreenShape? {
        var points: [SIMD2<Double>] = []
        for p in raw where points.last.map({ simd_distance($0, p) > 0.5 }) ?? true { points.append(p) }
        guard points.count >= 4 else { return nil }
        let length = zip(points, points.dropFirst()).reduce(0.0) { $0 + simd_distance($1.0, $1.1) }
        guard length > 24 else { return nil }
        let a = points.first!, b = points.last!
        let chord = simd_distance(a, b)

        // Ligne : presque aussi longue que le trait, et rien ne s'en écarte beaucoup.
        if chord > 0.75 * length {
            let deviation = points.map { distance($0, segment: a, b) }.max() ?? 0
            if deviation <= max(6, 0.07 * chord) { return .line(a, b) }
        }

        let lower = points.reduce(SIMD2<Double>(repeating: .infinity)) { simd_min($0, $1) }
        let upper = points.reduce(SIMD2<Double>(repeating: -.infinity)) { simd_max($0, $1) }
        let diagonal = simd_distance(lower, upper)
        let closed = chord < max(0.2 * length, 0.25 * diagonal)
        let tolerance = max(5, 0.05 * diagonal)
        let corners = Self.corners(closed ? points + [points[0]] : points, tolerance: tolerance, closed: closed)

        if closed {
            let ellipse = fitEllipse(points)
            let error = ellipseError(points, ellipse)
            if (3...8).contains(corners.count), error > 0.06 { return .polygon(corners, closed: true) }
            if error < 0.14 {
                // Presque ronde : un cercle.
                if case .ellipse(let c, let r, let angle) = ellipse, min(r.x, r.y) / max(r.x, r.y) > 0.9 {
                    return .ellipse(center: c, radii: SIMD2(repeating: (r.x + r.y) / 2), angle: angle)
                }
                return ellipse
            }
            return (3...8).contains(corners.count) ? .polygon(corners, closed: true) : nil
        }
        // Ouvert et anguleux : une ligne brisée, si chaque coin tourne franchement (une courbe reste à main levée).
        guard (3...10).contains(corners.count) else { return nil }
        for i in 1..<(corners.count - 1) {
            let u = simd_normalize(corners[i] - corners[i - 1]), v = simd_normalize(corners[i + 1] - corners[i])
            if acos(min(1, max(-1, simd_dot(u, v)))) < 70 * .pi / 180 { return nil }
        }
        return .polygon(corners, closed: false)
    }

    /// Distance d'un point au segment [a, b].
    static func distance(_ p: SIMD2<Double>, segment a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let ab = b - a
        let t = simd_length_squared(ab) > 1e-12 ? min(1, max(0, simd_dot(p - a, ab) / simd_length_squared(ab))) : 0
        return simd_distance(p, a + t * ab)
    }

    /// Sommets du tracé (Ramer-Douglas-Peucker), sans les sommets presque alignés.
    static func corners(_ points: [SIMD2<Double>], tolerance: Double, closed: Bool) -> [SIMD2<Double>] {
        func simplify(_ range: ClosedRange<Int>) -> [Int] {
            guard range.count > 2 else { return [range.lowerBound, range.upperBound] }
            let a = points[range.lowerBound], b = points[range.upperBound]
            var worst = range.lowerBound, worstDistance = -1.0
            for i in (range.lowerBound + 1)..<range.upperBound {
                let d = distance(points[i], segment: a, b)
                if d > worstDistance { worstDistance = d; worst = i }
            }
            guard worstDistance > tolerance else { return [range.lowerBound, range.upperBound] }
            return Array(simplify(range.lowerBound...worst).dropLast()) + simplify(worst...range.upperBound)
        }
        var kept = simplify(0...(points.count - 1)).map { points[$0] }
        if closed { kept.removeLast() } // le premier point, répété à la fin
        // Sommets où le tracé ne tourne presque pas (moins de 25°) : retirés.
        var changed = true
        while changed, kept.count > (closed ? 3 : 2) {
            changed = false
            let count = kept.count
            for i in 0..<count {
                if !closed, i == 0 || i == count - 1 { continue }
                let previous = kept[(i - 1 + count) % count], here = kept[i], next = kept[(i + 1) % count]
                let u = here - previous, v = next - here
                guard simd_length(u) > 1e-9, simd_length(v) > 1e-9 else { continue }
                let turn = acos(min(1, max(-1, simd_dot(simd_normalize(u), simd_normalize(v)))))
                if turn < 25 * .pi / 180 {
                    kept.remove(at: i)
                    changed = true
                    break
                }
            }
        }
        return kept
    }

    /// Ellipse des moindres moments : centre = moyenne, axes = directions principales, demi-axes = √(2 × variance)
    /// (exact pour des points répartis régulièrement sur une ellipse).
    static func fitEllipse(_ points: [SIMD2<Double>]) -> ScreenShape {
        let n = Double(points.count)
        let c = points.reduce(.zero, +) / n
        var xx = 0.0, yy = 0.0, xy = 0.0
        for p in points {
            let d = p - c
            xx += d.x * d.x
            yy += d.y * d.y
            xy += d.x * d.y
        }
        xx /= n; yy /= n; xy /= n
        let angle = 0.5 * atan2(2 * xy, xx - yy)
        let mid = (xx + yy) / 2, spread = ((xx - yy) * (xx - yy) / 4 + xy * xy).squareRoot()
        let major = (2 * (mid + spread)).squareRoot(), minor = (2 * max(0, mid - spread)).squareRoot()
        return .ellipse(center: c, radii: [max(major, 1), max(minor, 1)], angle: angle)
    }

    /// Écart moyen des points à l'ellipse, en part de son rayon.
    static func ellipseError(_ points: [SIMD2<Double>], _ shape: ScreenShape) -> Double {
        guard case .ellipse(let c, let r, let angle) = shape else { return .infinity }
        let cs = cos(angle), sn = sin(angle)
        let total = points.reduce(0.0) { sum, p in
            let d = p - c
            let local = SIMD2(d.x * cs + d.y * sn, -d.x * sn + d.y * cs) / r
            return sum + abs(simd_length(local) - 1)
        }
        return total / Double(points.count)
    }

    // MARK: - Tracé et réglage

    /// Points du contour, à peu près tous les `step` points d'écran.
    public func outline(step: Double) -> [SIMD2<Double>] {
        let step = max(0.5, step)
        func along(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> [SIMD2<Double>] {
            let n = max(1, Int((simd_distance(a, b) / step).rounded(.up)))
            return (0..<n).map { a + (b - a) * (Double($0) / Double(n)) }
        }
        switch self {
        case .line(let a, let b):
            return along(a, b) + [b]
        case .ellipse(let c, let r, let angle):
            let perimeter = 2 * Double.pi * ((r.x * r.x + r.y * r.y) / 2).squareRoot()
            let n = max(16, Int((perimeter / step).rounded(.up)))
            let cs = cos(angle), sn = sin(angle)
            return (0...n).map { k in
                let t = 2 * Double.pi * Double(k) / Double(n)
                let x = r.x * cos(t), y = r.y * sin(t)
                return c + SIMD2(x * cs - y * sn, x * sn + y * cs)
            }
        case .polygon(let p, let closed):
            var out: [SIMD2<Double>] = []
            let edges = closed ? p.count : p.count - 1
            for i in 0..<edges { out += along(p[i], p[(i + 1) % p.count]) }
            out.append(closed ? p[0] : p[p.count - 1])
            return out
        }
    }

    /// La forme réglée en gardant le stylet posé et en le déplaçant de `start` à `now` : la ligne suit le stylet par son
    /// extrémité, les autres formes grandissent et tournent autour de leur centre. `constrained` (un doigt posé) : ligne
    /// calée tous les 15°, ellipse rendue parfaitement ronde.
    public func adjusted(from start: SIMD2<Double>, to now: SIMD2<Double>, constrained: Bool) -> ScreenShape {
        switch self {
        case .line(let a, _):
            var b = now
            if constrained {
                let d = now - a
                let step = Double.pi / 12
                let angle = (atan2(d.y, d.x) / step).rounded() * step
                b = a + simd_length(d) * SIMD2(cos(angle), sin(angle))
            }
            return .line(a, b)
        case .ellipse(let c, let r, let angle):
            let (scale, turn) = Self.scaleAndTurn(around: c, from: start, to: now)
            var radii = r * scale
            if constrained { radii = SIMD2(repeating: (radii.x + radii.y) / 2) }
            return .ellipse(center: c, radii: simd_max(radii, SIMD2(repeating: 1)), angle: angle + turn)
        case .polygon(let p, let closed):
            let c = p.reduce(.zero, +) / Double(p.count)
            let (scale, turn) = Self.scaleAndTurn(around: c, from: start, to: now)
            let cs = cos(turn), sn = sin(turn)
            return .polygon(p.map { q in
                let d = (q - c) * scale
                return c + SIMD2(d.x * cs - d.y * sn, d.x * sn + d.y * cs)
            }, closed: closed)
        }
    }

    static func scaleAndTurn(around c: SIMD2<Double>, from start: SIMD2<Double>, to now: SIMD2<Double>) -> (Double, Double) {
        let v0 = start - c, v1 = now - c
        guard simd_length(v0) > 2, simd_length(v1) > 0 else { return (1, 0) }
        return (simd_length(v1) / simd_length(v0), atan2(v1.y, v1.x) - atan2(v0.y, v0.x))
    }
}
