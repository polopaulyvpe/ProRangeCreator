import Foundation
import simd

/// Un calque d'exemple : une couleur linéaire prémultipliée pour chaque direction. `cell` : taille d'un texel (radians).
public struct ExampleLayer: Sendable {
    public let name: String
    public let color: @Sendable (_ direction: SIMD3<Float>, _ cell: Float) -> SIMD4<Float>

    public init(name: String, color: @escaping @Sendable (SIMD3<Float>, Float) -> SIMD4<Float>) {
        self.name = name
        self.color = color
    }
}

/// Panoramas d'exemple, calculés par des formules (aucune image livrée, aucune IA) : un calque par élément, en HDR.
/// Tout est évalué en 3D dans la direction regardée : ni couture ni pôle déformé, à n'importe quelle résolution.
public enum ExampleScene: String, CaseIterable, Sendable {
    case dawnLake, aurora, oceanSunset, neonRoom, ringedPlanet

    /// De bas en haut.
    public var layers: [ExampleLayer] {
        switch self {
        case .dawnLake:
            [ExampleLayer(name: "Ciel") { d, c in Dawn.sky(d).opaque },
             ExampleLayer(name: "Nuages") { d, c in Dawn.clouds(d, c) },
             ExampleLayer(name: "Montagnes lointaines") { d, c in Dawn.mountain(d, c, 1).over(Dawn.mountain(d, c, 0)) },
             ExampleLayer(name: "Montagnes proches") { d, c in Dawn.mountain(d, c, 3).over(Dawn.mountain(d, c, 2)) },
             ExampleLayer(name: "Lac") { d, c in Dawn.lake(d, c) }]
        case .aurora:
            [ExampleLayer(name: "Ciel étoilé") { d, c in (Night.sky(d, c) + Night.stars(d, c)).opaque },
             ExampleLayer(name: "Aurore") { d, c in Night.aurora(d, c) },
             ExampleLayer(name: "Neige") { d, c in Night.snow(d, c) },
             ExampleLayer(name: "Sapins") { d, c in Night.pines(d, c) }]
        case .oceanSunset:
            [ExampleLayer(name: "Ciel") { d, c in Dusk.sky(d).opaque },
             ExampleLayer(name: "Nuages") { d, c in Dusk.clouds(d, c) },
             ExampleLayer(name: "Océan") { d, c in Dusk.ocean(d, c) }]
        case .neonRoom:
            [ExampleLayer(name: "Pièce") { d, c in Neon.room(from: Neon.eye, d, c, mirror: true, tubes: false).opaque },
             ExampleLayer(name: "Néons") { d, c in Neon.tubes(d, c) }]
        case .ringedPlanet:
            [ExampleLayer(name: "Ciel") { d, c in (Alien.sky(d) + Night.stars(d, c) * step(0.35, 0.9, d.y)).opaque },
             ExampleLayer(name: "Planète") { d, c in Alien.planet(d, c) },
             ExampleLayer(name: "Dunes") { d, c in Alien.dune(d, c).over(Alien.hill(d, c, 1).over(Alien.hill(d, c, 0))) }]
        }
    }

    /// Les calques aplatis pour une direction (aperçu).
    public static func flatten(_ layers: [ExampleLayer], _ direction: SIMD3<Float>, cell: Float) -> SIMD3<Float> {
        var result = SIMD4<Float>.zero
        for layer in layers { result = layer.color(direction, cell).over(result) }
        return SIMD3<Float>(result.x, result.y, result.z)
    }
}

// MARK: - Outils

private typealias RGB = SIMD3<Float>

private extension SIMD3 where Scalar == Float {
    var opaque: SIMD4<Float> { SIMD4<Float>(x, y, z, 1) }

    func premultiplied(_ a: Float) -> SIMD4<Float> { SIMD4<Float>(x * a, y * a, z * a, a) }
}

private extension SIMD4 where Scalar == Float {
    func over(_ below: SIMD4<Float>) -> SIMD4<Float> { self + below * (1 - w) }
}

private let degree = Float.pi / 180

private func clamp(_ x: Float, _ a: Float, _ b: Float) -> Float { min(b, max(a, x)) }

private func step(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = clamp((x - a) / (b - a), 0, 1)
    return t * t * (3 - 2 * t)
}

private func mix(_ a: RGB, _ b: RGB, _ t: Float) -> RGB { a + (b - a) * t }

private func gauss(_ x: Float) -> Float { exp(-x * x) }

private func aim(_ longitude: Float, _ latitude: Float) -> RGB {
    let a = longitude * degree, b = latitude * degree
    return RGB(cos(b) * sin(a), sin(b), -cos(b) * cos(a))
}

/// Direction ramenée à l'horizon.
private func level(_ d: RGB) -> RGB {
    let l = max(1e-6, (d.x * d.x + d.z * d.z).squareRoot())
    return RGB(d.x / l, 0, d.z / l)
}

private func elevation(_ d: RGB) -> Float { asin(clamp(d.y, -1, 1)) / degree }

/// Angle en degrés entre deux directions.
private func angle(_ a: RGB, _ b: RGB) -> Float { acos(clamp(simd_dot(a, b), -1, 1)) / degree }

private func glow(_ d: RGB, _ s: RGB, _ width: Float) -> Float { exp(-angle(d, s) / width) }

private func disc(_ d: RGB, _ s: RGB, _ size: Float) -> Float { 1 - step(size * 0.8, size * 1.2, angle(d, s)) }

private func fbm(_ p: RGB, _ scale: Float, _ offset: Float, _ octaves: Int, _ cell: Float) -> Float {
    SpaceNoise.fbm(p, scale: scale, offset: offset, octaves: octaves, cell: cell)
}

/// Bruit à crêtes vives : chaque octave se pose surtout sur les crêtes de la précédente (roche, dunes).
private func ridges(_ p: RGB, _ scale: Float, _ offset: Float, _ octaves: Int, _ cell: Float) -> Float {
    var q = p
    var amplitude: Float = 1, f = scale, sum: Float = 0, total: Float = 0, previous: Float = 1
    for o in 0..<octaves {
        let k = Float(o)
        let keep = clamp(0.5 / max(cell * f, 1e-6) - 1, 0, 1)
        let shift = RGB(offset + k * 19.1, offset * 1.7 + k * 7.3, -k * 11.9)
        var n: Float = max(0, 1 - abs(SpaceNoise.noise(q * f + shift)) * 1.5)
        n *= n
        n = 0.35 + (n - 0.35) * keep
        sum += amplitude * n * previous
        total += amplitude
        previous = clamp(n * 1.6, 0, 1)
        amplitude *= 0.5
        f *= 2.07
        let x: Float = 0.8 * q.y + 0.6 * q.z
        let y: Float = -0.8 * q.x + 0.36 * q.y - 0.48 * q.z
        let z: Float = -0.6 * q.x - 0.48 * q.y + 0.64 * q.z
        q = RGB(x, y, z)
    }
    return sum / total
}

/// Nappe de nuages vue en perspective : les nuages se resserrent vers l'horizon. Bruit brut, à seuiller.
private func cloudNoise(_ d: RGB, _ scale: Float, _ offset: Float, _ cell: Float) -> Float {
    let k = 1 / (d.y + 0.12)
    let p = RGB(d.x * k, offset * 0.1, d.z * k)
    let w = fbm(p, scale * 0.6, offset + 50, 2, cell * k * k) * 0.25
    return fbm(p + RGB(w, 0, w), scale, offset, 6, cell * k * k)
}

// MARK: - Lac de montagne à l'aube

private enum Dawn {
    static let sun = aim(28, 5)
    static let sunLevel = level(sun)

    static func sky(_ d: RGB) -> RGB {
        let h = clamp(d.y, 0, 1)
        let near = 0.5 + 0.5 * simd_dot(level(d), sunLevel)
        var c = mix(RGB(0.95, 0.5, 0.3), RGB(0.12, 0.25, 0.55), step(0, 0.42, h + 0.12 * (1 - near)))
        c = mix(c, RGB(0.05, 0.11, 0.32), step(0.25, 1, h))
        c += RGB(1.6, 0.75, 0.3) * (glow(d, sun, 26) * 1.1)
        return c + RGB(1, 0.72, 0.42) * (900 * disc(d, sun, 0.9))
    }

    static func clouds(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        guard d.y > 0.005 else { return .zero }
        let n = cloudNoise(d, 1.05, 3, c), fade = step(0.005, 0.12, d.y)
        let cover = step(-0.02, 0.42, n) * fade, core = step(0.1, 0.6, n) * fade
        guard cover > 0 else { return .zero }
        let color = mix(RGB(1, 0.62, 0.55), RGB(0.34, 0.33, 0.5), core) + RGB(2.2, 0.95, 0.45) * glow(d, sun, 45)
        return color.premultiplied(cover * 0.9)
    }

    private static let base: [Float] = [8, 4.5, 1.5, -0.2]
    private static let height: [Float] = [34, 27, 17, 9]
    private static let scale: [Float] = [1.7, 2.3, 3.1, 5]
    private static let mistHeight: [Float] = [9, 6, 3.5, 1.6]
    private static let mistAmount: [Float] = [0.85, 0.75, 0.6, 0.35]
    private static let haze: [Float] = [0.3, 0.12, 0, 0]

    /// Une chaîne de montagnes ; `i` : 0 au loin … 3 au bord du lac.
    static func mountain(_ d: RGB, _ c: Float, _ i: Int) -> SIMD4<Float> {
        let y = elevation(d)
        guard y > -1.2, y < base[i] + height[i] * 0.8 else { return .zero }
        let f = level(d), px = c / degree, offset = 20 + Float(i) * 13
        let top = base[i] + height[i] * (ridges(f, scale[i], offset, 6, c) - 0.33)
        let cover = step(-px, px, top - y)
        guard cover > 0 else { return .zero }

        // Relief éclairé : différence de hauteur vers le soleil.
        let p = RGB(f.x, y * degree * 1.15, f.z)
        let side = RGB(-f.z, 0, f.x)
        let toward: Float = simd_dot(side, sunLevel) < 0 ? -0.012 : 0.012
        let h0 = ridges(p, scale[i] * 2.2, offset + 4, 6, c)
        let h1 = ridges(p + side * toward + RGB(0, 0.0096, 0), scale[i] * 2.2, offset + 4, 6, c)
        let lit = clamp(0.45 + (h0 - h1) * 5, 0, 1)
        let high = clamp((y - base[i]) / height[i] * 2.1, 0, 1.3)
        let snow: Float = i < 3 ? step(0.18, 0.5, high + 0.5 * (h0 - 0.35)) : 0
        var color = mix(RGB(0.02, 0.026, 0.045), RGB(0.3, 0.2, 0.17), lit)
        color = mix(color, mix(RGB(0.13, 0.17, 0.34), RGB(1.15, 0.62, 0.5), lit), snow * 0.92)

        let mist = clamp(exp(-max(0, y + 0.5) / mistHeight[i]) * mistAmount[i] + haze[i], 0, 1)
        color = mix(color, RGB(0.42, 0.36, 0.46) + RGB(1.3, 0.55, 0.22) * glow(d, sun, 42), mist)
        return color.premultiplied(cover * step(-1.2, -0.9, y))
    }

    /// Le lac reflète tout ce qui est au-dessus.
    static func lake(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        let y = -d.y
        guard y >= 0 else { return .zero }
        let k = 1 / (y + 0.02)
        let p = RGB(d.x * k, 0, d.z * k), cell = c * k * k
        let wave = fbm(p, 2.2, 80, 4, cell) * step(0, 0.1, y) + 0.35 * fbm(p, 9, 90, 3, cell)
        let bounced = simd_normalize(RGB(d.x, y + wave * 0.045 * (0.25 + y), d.z))
        let m = RGB(bounced.x, max(0.002, bounced.y), bounced.z)
        var seen = clouds(m, c).over(sky(m).opaque)
        for i in 0..<4 { seen = mountain(m, c, i).over(seen) }
        let fresnel = 0.12 + 0.88 * pow(1 - y, 4)
        let mirror = simd_min(RGB(seen.x, seen.y, seen.z), RGB(repeating: 40))
        return (mirror * (fresnel * 0.85) + RGB(0.02, 0.05, 0.07) * (1 - fresnel)).opaque
    }
}

// MARK: - Aurore boréale

private enum Night {
    /// Perpendiculaire au plan de la Voie lactée.
    private static let pole = simd_normalize(RGB(0.42, 0.55, -0.72))

    static func sky(_ d: RGB, _ c: Float) -> RGB {
        let b = simd_dot(d, pole)
        let w = fbm(d, 3.2, 7, 6, c)
        let q = b + 0.08 * w
        let band = exp(-q * q / 0.022)
        let dust = step(-0.05, 0.4, fbm(d, 5, 31, 6, c) + 0.35 * w - abs(b) * 1.5)
        var color = mix(RGB(0.02, 0.05, 0.085), RGB(0.004, 0.008, 0.028), step(0, 0.6, clamp(d.y, 0, 1)))
        color += RGB(0.11, 0.1, 0.14) * (band * (0.55 + 0.6 * w) * (1 - 0.75 * dust))
        color += RGB(0.12, 0.06, 0.05) * (exp(-b * b / 0.004) * step(0.1, 0.6, w) * 0.5)
        return simd_max(color, .zero)
    }

    private static let fields: [(scale: Float, share: Float, power: Float)] = [(38, 0.16, 4), (85, 0.16, 1.2), (150, 0.22, 0.5)]

    static func stars(_ d: RGB, _ c: Float) -> RGB {
        guard d.y > -0.05 else { return .zero }
        var sum = RGB.zero
        let r = max(0.0009, c * 0.42)
        for field in fields {
            let p = d * field.scale
            let i = RGB(p.x.rounded(.down), p.y.rounded(.down), p.z.rounded(.down))
            let h = SpaceNoise.hash(Int32(i.x) &+ 7, Int32(i.y), Int32(i.z))
            guard Float(h & 1023) / 1023 <= field.share else { continue }
            func part(_ shift: UInt32) -> Float { 0.3 + 0.4 * Float((h >> shift) & 127) / 127 }
            let star = simd_normalize(i + RGB(part(10), part(17), part(24)))
            let t = simd_distance(d, star) / r
            guard t < 4 else { continue }
            let size = pow(Float((h >> 3) & 255) / 255, 4) * field.power * 8 * pow(0.0009 / r, 1.2)
            let tint = Float((h >> 20) & 15) / 15
            sum += mix(RGB(1, 0.8, 0.6), RGB(0.7, 0.85, 1), tint) * (gauss(t) * size)
        }
        return sum
    }

    private static let curtains: [Float] = [1, 0.75, 0.5]

    static func aurora(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        let y = elevation(d)
        guard y > 0 else { return .zero }
        let f = level(d)
        var sum = RGB.zero
        for i in 0..<3 {
            let k = Float(i)
            let foot = 13 + k * 9 + 9 * fbm(f, 1.3, 100 + k * 17, 3, c)
            let t = y - foot
            guard t > -5 else { continue }
            let fold = RGB(f.x + 0.12 * fbm(f, 5, 140 + k, 2, c), 0, f.z)
            let ray = 0.55 + 0.75 * fbm(fold, 22, 120 + k * 7, 3, c) + 0.35 * fbm(fold, 70, 160 + k, 2, c)
            let band = step(-0.45, 0.35, fbm(f, 1.1, 180 + k * 23, 2, c) + 0.12)
            let fall = step(-5, 4, t) * exp(-max(0, t) / max(4, 12 + 9 * ray))
            let strength = fall * max(0, ray) * band * curtains[i] * 1.5
            sum += mix(RGB(0.12, 1.05, 0.45), RGB(0.55, 0.16, 0.75), step(6, 30, t)) * strength
        }
        // Les rideaux se resserrent au zénith : ils s'y fondent.
        sum *= 1 - step(62, 86, y)
        let cover = clamp(max(sum.x, max(sum.y, sum.z)) * 0.55, 0, 0.85)
        return SIMD4<Float>(sum.x, sum.y, sum.z, cover)
    }

    static func snow(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        let y = elevation(d)
        guard y < 0.3 else { return .zero }
        let k = 1 / (max(0.01, -d.y) + 0.05)
        let p = RGB(d.x * k, 0, d.z * k), cell = c * k * k
        let light = 0.4 + 0.6 * fbm(p, 1.1, 220, 5, cell) + 0.25 * fbm(p, 4, 230, 4, cell)
        return mix(RGB(0.012, 0.03, 0.06), RGB(0.07, 0.17, 0.2), clamp(light, 0, 1)).premultiplied(1 - step(-0.1, 0.3, y))
    }

    private static let rows: [(spacing: Float, height: Float, seed: Int32)] = [(2.4, 5.5, 1), (1.5, 3.6, 2), (0.9, 2.6, 3)]

    static func pines(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        let y = elevation(d)
        guard y > -3.5, y < 13 else { return .zero }
        let longitude = atan2(d.x, -d.z) / degree
        let ground = 1.6 + 2.4 * fbm(level(d), 2.1, 201, 3, c)
        var best: Float = -9
        for row in rows {
            let j = Int32((longitude / row.spacing).rounded()), n = Int32((360 / row.spacing).rounded())
            for k in Int32(-1)...1 {
                let id = (((j + k) % n) + n) % n
                let h = SpaceNoise.hash(id, row.seed, 5)
                let center = (Float(j + k) + (Float(h & 255) / 255 - 0.5) * 0.8) * row.spacing
                let tall = row.height * (0.45 + 0.75 * Float((h >> 8) & 255) / 255)
                let t = (ground + tall - y) / tall
                guard t >= 0, t <= 1.3 else { continue }
                let tier = (t * 7 + Float((h >> 16) & 7) / 7).truncatingRemainder(dividingBy: 1)
                best = max(best, tall * 0.17 * t * (0.55 + 0.45 * tier) - abs(longitude - center))
            }
        }
        let px = c / degree
        let cover = max(step(-px, px, best), step(-px, px, ground - y)) * step(-3.5, -3, y)
        return RGB(0.003, 0.006, 0.009).premultiplied(cover)
    }
}

// MARK: - Coucher de soleil sur l'océan

private enum Dusk {
    static let sun = aim(-12, 3.2)
    static let sunLevel = level(sun)

    static func sky(_ d: RGB) -> RGB {
        let h = clamp(d.y, 0, 1)
        let near = 0.5 + 0.5 * simd_dot(level(d), sunLevel)
        let horizon = mix(RGB(0.55, 0.28, 0.33), RGB(1.5, 0.55, 0.14), near * near)
        var c = mix(horizon, RGB(0.28, 0.2, 0.42), step(0, 0.3, h))
        c = mix(c, RGB(0.04, 0.07, 0.2), step(0.18, 0.95, h))
        c += RGB(3.2, 1.2, 0.3) * glow(d, sun, 11) + RGB(0.7, 0.245, 0.084) * glow(d, sun, 38)
        return c + RGB(1, 0.55, 0.2) * (260 * disc(d, sun, 1.5))
    }

    static func clouds(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        guard d.y > 0.005 else { return .zero }
        let n = cloudNoise(d, 0.85, 11, c), fade = step(0.005, 0.12, d.y)
        let cover = step(-0.05, 0.45, n) * fade, core = step(0.12, 0.7, n) * fade
        let low = step(0.08, 0.5, fbm(RGB(d.x, d.y * 3.2, d.z), 3.2, 70, 6, c)) * step(0, 0.05, d.y) * (1 - step(0.12, 0.3, d.y))
        let alpha = clamp(cover * 0.85 + low * 0.8, 0, 0.95)
        guard alpha > 0 else { return .zero }
        let warm = RGB(2.6, 0.85, 0.22) * (glow(d, sun, 50) * (1 - 0.7 * core))
        return (mix(RGB(1.15, 0.42, 0.28), RGB(0.13, 0.09, 0.17), core) + warm).premultiplied(alpha)
    }

    static func ocean(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        let y = -d.y
        guard y >= 0 else { return .zero }
        let k = 1 / (y + 0.004)
        let p = RGB(d.x * k, 0, d.z * k), cell = c * k * k
        let w1 = fbm(p, 0.9, 300, 5, cell), w2 = fbm(p + RGB(40, 0, 0), 0.9, 310, 5, cell)
        let slope = 0.13 * step(0, 0.06, y) + 0.03
        let e = simd_normalize(RGB(d.x + w1 * slope, y + abs(w2) * slope * 0.9 + 0.015, d.z + w2 * slope))
        let m = RGB(e.x, max(0.003, e.y), e.z)
        let above = clouds(m, 0.02).over(simd_min(sky(m), RGB(repeating: 2.5)).opaque)
        let fresnel = 0.05 + 0.95 * pow(1 - clamp(y + 0.12 * w1, 0, 1), 5)
        var color = RGB(above.x, above.y, above.z) * fresnel + RGB(0.01, 0.035, 0.06) * max(0, 1 + 0.8 * w1)
        // Traînée du soleil, brisée par les vagues.
        let a = level(d)
        if simd_dot(a, sunLevel) > 0 {
            let aside = (a.x * sunLevel.z - a.z * sunLevel.x) / (0.035 + 0.22 * y)
            let broken = step(0.02, 0.45, w2 + 0.55 * w1 + 0.18 - y * 0.25) * (1 - step(0.3, 0.95, y))
            color += RGB(6, 2.4, 0.7) * (gauss(aside) * broken * (0.25 + 1.2 * exp(-y * 7)))
        }
        return color.opaque
    }
}

// MARK: - Pièce éclairée au néon (8 × 3,4 × 8 m)

private enum Neon {
    static let eye = RGB(0, 1.5, 0)
    private static let low = RGB(-4, 0, -4), high = RGB(4, 3.4, 4)

    private struct Tube: Sendable {
        let a: RGB, b: RGB, color: RGB
    }

    private static let tubeList: [Tube] = {
        let pink = RGB(1, 0.08, 0.55), cyan = RGB(0.06, 0.75, 1), violet = RGB(0.5, 0.2, 1), orange = RGB(1, 0.45, 0.08)
        return [Tube(a: RGB(-3.98, 0.3, -2.2), b: RGB(-3.98, 2.5, -2.2), color: pink),
                Tube(a: RGB(-3.98, 0.3, -1.5), b: RGB(-3.98, 2.5, -1.5), color: pink),
                Tube(a: RGB(3.98, 2.1, -3), b: RGB(3.98, 2.1, 2.5), color: cyan),
                Tube(a: RGB(3.98, 1.5, -3), b: RGB(3.98, 1.5, 2.5), color: cyan),
                Tube(a: RGB(-2.6, 2.3, -3.98), b: RGB(2.6, 2.3, -3.98), color: violet),
                Tube(a: RGB(-2.6, 0.5, -3.98), b: RGB(-2.6, 2.3, -3.98), color: violet),
                Tube(a: RGB(2.6, 0.5, -3.98), b: RGB(2.6, 2.3, -3.98), color: violet),
                Tube(a: RGB(-1.5, 1.5, 3.98), b: RGB(1.5, 1.5, 3.98), color: orange)]
    }()

    private static func distance(_ p: RGB, _ t: Tube) -> Float {
        let along = t.b - t.a, v = p - t.a
        return simd_length(v - along * clamp(simd_dot(v, along) / simd_dot(along, along), 0, 1))
    }

    /// Point touché par le rayon, axe de la paroi et distance.
    private static func hit(_ o: RGB, _ d: RGB) -> (point: RGB, axis: Int, distance: Float) {
        var nearest = Float.greatestFiniteMagnitude, axis = 0
        for i in 0..<3 where abs(d[i]) > 1e-6 {
            let t = ((d[i] > 0 ? high[i] : low[i]) - o[i]) / d[i]
            if t < nearest {
                nearest = t
                axis = i
            }
        }
        return (o + d * nearest, axis, nearest)
    }

    private static func bar(_ s: Float, _ cell: Float) -> Float { 1 - step(0.028, 0.028 + max(0.008, cell), s) }

    /// Les tubes seuls, sur leur propre calque.
    static func tubes(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        let wall = hit(eye, d)
        guard wall.axis != 1 else { return .zero }
        var sum = SIMD4<Float>.zero
        for tube in tubeList {
            let cover = bar(distance(wall.point, tube), c * wall.distance)
            if cover > 0 { sum = (mix(tube.color, RGB(1, 1, 1), 0.55) * 22).premultiplied(cover).over(sum) }
        }
        return sum
    }

    private static func wrapped(_ x: Float, _ period: Float) -> Float { (x + 20).truncatingRemainder(dividingBy: period) }

    static func room(from o: RGB, _ d: RGB, _ c: Float, mirror: Bool, tubes: Bool) -> RGB {
        let (p, axis, far) = hit(o, d)
        let cell = c * far
        let rough = fbm(p, 3, 400, 4, cell)
        var color = RGB(0.012, 0.012, 0.018)
        for tube in tubeList {
            let s = distance(p, tube)
            color += tube.color * (0.16 * (1 + 0.5 * rough) / (0.12 + s * s * 1.1))
            if tubes, axis != 1 { color += mix(tube.color, RGB(1, 1, 1), 0.55) * (22 * bar(s, cell)) }
        }
        if axis == 1 {
            guard d.y < 0, mirror else { return color * 0.5 }
            // Sol carrelé et brillant : il reflète la pièce.
            let ripple = 0.02 * fbm(p, 6, 420, 3, cell)
            let up = RGB(d.x + ripple, -d.y, d.z + ripple)
            let seen = simd_min(room(from: RGB(p.x, 0.001, p.z), up, c, mirror: false, tubes: true), RGB(repeating: 12))
            let shine = 0.18 + 0.8 * pow(1 + d.y, 3)
            let tile = step(0, 0.012, min(wrapped(p.x, 1), wrapped(p.z, 1)))
            return color * 0.25 + seen * (shine * (0.35 + 0.65 * tile) * (1 - 0.35 * step(-0.1, 0.6, rough)))
        }
        // Panneaux des murs.
        let joint = min(wrapped(axis == 0 ? p.z : p.x, 1.333), abs(p.y - 1.1))
        return color * (0.45 + 0.55 * step(0, 0.015, joint))
    }
}

// MARK: - Désert sous une planète aux anneaux

private enum Alien {
    static let star = aim(-75, 32)
    static let starLevel = level(star)
    private static let planetAim = aim(20, 24)
    private static let dust = RGB(0.6, 0.36, 0.31)

    static func sky(_ d: RGB) -> RGB {
        let h = clamp(d.y, 0, 1)
        var c = mix(RGB(0.62, 0.36, 0.3), RGB(0.1, 0.16, 0.3), step(0, 0.45, h))
        c = mix(c, RGB(0.02, 0.035, 0.1), step(0.3, 1, h))
        c += RGB(1.2, 0.8, 0.5) * glow(d, star, 16)
        return c + RGB(1, 0.9, 0.75) * (1500 * disc(d, star, 0.7))
    }

    static func planet(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        let radius = 19 * degree
        let cosine = simd_dot(d, planetAim)
        guard cosine > cos(radius * 2.4) else { return .zero }
        // Repère plan autour de la planète, en rayons.
        let right = simd_normalize(RGB(-planetAim.z, 0, planetAim.x))
        let up = simd_cross(right, planetAim)
        let sx = simd_dot(d, right), sy = simd_dot(d, up)
        let away = acos(clamp(cosine, -1, 1)) / radius / max(1e-6, (sx * sx + sy * sy).squareRoot())
        let u = sx * away, v = sy * away, q = u * u + v * v, px = c / radius
        let ca = cos(Float(0.42)), sa = sin(Float(0.42))
        let bx = u * ca + v * sa, by = v * ca - u * sa
        var color = RGB.zero, cover: Float = 0
        if q < 1.03 {
            let z = max(0, 1 - q).squareRoot()
            let swirl = fbm(RGB(bx * 1.5, by * 5, z * 1.5), 2.2, 500, 5, px * 3)
            let bands = 0.5 + 0.5 * sin(by * 15 + swirl * 3.2)
            var ground = mix(RGB(0.85, 0.5, 0.28), RGB(0.95, 0.82, 0.62), bands)
            ground = mix(ground, RGB(0.5, 0.22, 0.14), step(0.35, 0.75, fbm(RGB(bx, by * 7, z), 1.6, 520, 4, px * 5)))
            let lit = step(-0.08, 0.75, -0.72 * u + 0.45 * v + 0.53 * z)
            let shadow = 1 - 0.6 * gauss((by + 0.12) / 0.06)
            cover = 1 - step(1 - px * 1.5, 1 + px * 1.5, q.squareRoot())
            color = mix(ground * ((0.02 + 1.25 * lit) * shadow), RGB(0.3, 0.35, 0.5), 0.22) * cover
        }
        // Anneaux, derrière puis devant la planète.
        let ry = by / 0.24
        let rr = (bx * bx + ry * ry).squareRoot()
        if rr > 1.28, rr < 2.35, ry < 0 || q >= 1 {
            let grain = 0.5 + 0.5 * fbm(RGB(rr * 9, 0, 0), 2.4, 540, 5, px * 20)
            let edges = step(1.28, 1.36, rr) * (1 - step(2.25, 2.35, rr))
            let ring = clamp(edges * (0.35 + 0.6 * grain) * (1 - 0.85 * gauss((rr - 1.86) / 0.035)), 0, 1)
            let shade: Float = ry >= 0 && bx > 0 && bx < 1.3 ? 0.35 : 1
            let tone = RGB(0.95, 0.8, 0.62) * (0.85 * shade * (0.7 + 0.4 * grain))
            color = color * (1 - ring) + tone * ring
            cover += ring - cover * ring
        }
        let fade = step(-1, 3, elevation(d))
        return SIMD4<Float>(color.x * fade, color.y * fade, color.z * fade, cover * fade)
    }

    /// Reliefs à l'horizon ; `i` : 0 au loin, 1 plus près.
    static func hill(_ d: RGB, _ c: Float, _ i: Int) -> SIMD4<Float> {
        let y = elevation(d)
        guard y < 7 else { return .zero }
        let f = level(d), px = c / degree, k = Float(i)
        let top = (i == 0 ? 2.2 : 0.8) + (i == 0 ? 6 : 4) * (ridges(f, i == 0 ? 2.2 : 3, 600 + k * 9, 3, c) - 0.33)
        let cover = step(-px, px, top - y)
        guard cover > 0 else { return .zero }
        let side = RGB(-f.z, 0, f.x)
        let toward: Float = simd_dot(side, starLevel) < 0 ? -0.02 : 0.02
        let p = RGB(f.x, y * 0.05, f.z), scale: Float = i == 0 ? 5 : 6
        let rise = ridges(p, scale, 640 + k, 3, c) - ridges(p + side * toward + RGB(0, 0.01, 0), scale, 640 + k, 3, c)
        let rock = mix(RGB(0.2, 0.1, 0.12), RGB(0.85, 0.42, 0.24), clamp(0.5 + rise * 4, 0, 1))
        return mix(rock, dust, i == 0 ? 0.62 : 0.35).premultiplied(cover)
    }

    private static func sand(_ p: RGB, _ cell: Float) -> Float {
        let w = fbm(p, 0.35, 600, 2, cell)
        let crest = ridges(RGB(p.x * 0.8 + w * 0.9, 0, p.z * 1.5 + w * 0.5), 0.33, 610, 3, cell)
        return crest * 1.5 + 0.25 * fbm(p, 0.5, 620, 2, cell)
    }

    /// Le sol : dunes éclairées par l'étoile, ridées par le vent.
    static func dune(_ d: RGB, _ c: Float) -> SIMD4<Float> {
        guard d.y <= 0 else { return .zero }
        let k = 1.5 / max(0.004, -d.y)
        let p = RGB(d.x * k, 0, d.z * k), cell = c * k * max(1, k * 0.5)
        let e = 0.12 + cell
        var light = 0.42 + (sand(p, cell) - sand(p + starLevel * e, cell)) / e * 0.85
        let keep = clamp(0.35 / (cell * 3.2) - 1, 0, 1)
        if keep > 0 {
            let phase = simd_dot(p, starLevel) * 20 + fbm(p, 0.8, 660, 3, cell) * 7
            light += 0.13 * sin(phase) * keep * step(0.1, 0.5, light)
        }
        light += 0.05 * fbm(p, 30, 670, 2, cell)
        let color = mix(RGB(0.05, 0.026, 0.05), RGB(1.15, 0.52, 0.22), clamp(light, 0, 1))
        return mix(color, dust, exp(d.y * 22) * 0.75).opaque
    }
}
