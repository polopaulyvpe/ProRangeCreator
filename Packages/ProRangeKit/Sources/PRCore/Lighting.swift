import Foundation
import simd

// Outils d'éclairage pour la 3D : température de couleur, sources de lumière, ciel physique, mesures et aperçu.
// Toutes les valeurs sont des radiances en RGB linéaire (primaires sRGB / Rec. 709), sans limite haute.

/// Luminance et exposition.
public enum Photometry {
    /// Luminance relative (Rec. 709) d'une couleur linéaire.
    public static func luminance(_ c: SIMD3<Float>) -> Float { 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z }

    /// Exposition en EV (log₂ de la luminance) ; nil pour le noir.
    public static func ev(_ c: SIMD3<Float>) -> Double? {
        let y = luminance(c)
        return y > 0 ? log2(Double(y)) : nil
    }
}

/// Température de couleur (corps noir) ↔ RGB linéaire.
public enum ColorTemperature {
    public static let range: ClosedRange<Double> = 1000...20000

    /// Point du lieu de Planck (Kim et al. 2002, valable de 1 667 K à 25 000 K).
    static func chromaticity(_ kelvin: Double) -> SIMD2<Double> {
        let t: Double = Swift.min(25000, Swift.max(1667, kelvin))
        let k: Double = 1000 / t
        // x = a·k³ + b·k² + c·k + d, avec k = 1000 / T.
        let x: Double
        if t <= 4000 {
            x = ((-0.2661239 * k - 0.2343589) * k + 0.8776956) * k + 0.179910
        } else {
            x = ((-3.0258469 * k + 2.1070379) * k + 0.2226347) * k + 0.240390
        }
        let y: Double
        if t <= 2222 {
            y = ((-1.1063814 * x - 1.34811020) * x + 2.18555832) * x - 0.20219683
        } else if t <= 4000 {
            y = ((-0.9549476 * x - 1.37418593) * x + 2.09137015) * x - 0.16748867
        } else {
            y = ((3.0817580 * x - 5.87338670) * x + 3.75112997) * x - 0.37001483
        }
        return SIMD2<Double>(x, y)
    }

    static func rgb(xy: SIMD2<Double>) -> SIMD3<Double> {
        let X = xy.x / xy.y, Y = 1.0, Z = (1 - xy.x - xy.y) / xy.y
        return [3.2404542 * X - 1.5371385 * Y - 0.4985314 * Z,
                -0.9692660 * X + 1.8760108 * Y + 0.0415560 * Z,
                0.0556434 * X - 0.2040259 * Y + 1.0572252 * Z]
    }

    private static let white = rgb(xy: chromaticity(6500))

    /// Couleur d'un corps noir à `kelvin`, équilibrée pour que 6 500 K soit blanc, de luminance 1.
    public static func linearRGB(kelvin: Double) -> SIMD3<Float> {
        var c = rgb(xy: chromaticity(kelvin)) / white
        c = simd_max(c, .zero)
        let y = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
        guard y > 0 else { return [1, 1, 1] }
        c /= y
        return SIMD3<Float>(Float(c.x), Float(c.y), Float(c.z))
    }

    /// Température proximale d'une couleur linéaire (McCamy, sur la même balance que `linearRGB`) ; nil si noire.
    public static func kelvin(of color: SIMD3<Float>) -> Double? {
        let c = SIMD3<Double>(Double(color.x), Double(color.y), Double(color.z)) * white
        let X = 0.4124 * c.x + 0.3576 * c.y + 0.1805 * c.z
        let Y = 0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
        let Z = 0.0193 * c.x + 0.1192 * c.y + 0.9505 * c.z
        let sum = X + Y + Z
        guard sum > 1e-9, Y > 0 else { return nil }
        let x = X / sum, y = Y / sum
        let n = (x - 0.3320) / (0.1858 - y)
        let cct: Double = ((449 * n + 3525) * n + 6823.3) * n + 5520.33
        return min(range.upperBound, max(range.lowerBound, cct))
    }
}

/// Source de lumière d'un calque de lumière : ses pixels en sont tirés, et on peut la modifier à tout moment.
public struct LightSource: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case sun, disc, rectangle, sky, ring

        public var label: String {
            switch self {
            case .sun: tr("Soleil")
            case .disc: tr("Disque")
            case .rectangle: tr("Softbox")
            case .sky: tr("Ciel physique")
            case .ring: tr("Anneau")
            }
        }
    }

    public var kind: Kind
    /// Centre (radians) : longitude (0 face à -Z) et latitude (+π/2 au zénith). Pour le ciel : position du soleil.
    public var longitude: Double
    public var latitude: Double
    /// Diamètre angulaire (soleil, disque, soleil du ciel) ou largeur (softbox), en radians.
    public var size: Double
    /// Hauteur angulaire de la softbox (radians).
    public var height: Double
    /// Rotation de la softbox autour de son axe (radians).
    public var rotation: Double
    /// Part du rayon adoucie au bord (0 = bord net).
    public var softness: Double
    /// Couleur : température (K) si `usesKelvin`, sinon `color` (RGB linéaire).
    public var usesKelvin: Bool
    public var kelvin: Double
    public var color: SIMD3<Double>
    /// Intensité en EV. Avec `constantEnergy`, c'est l'éclairement reçu de face (2^EV), qui ne change pas avec la taille ;
    /// sinon la radiance de la source. Pour le ciel : luminance du zénith.
    public var ev: Double
    public var constantEnergy: Bool
    /// Ciel : trouble de l'air (2 = très clair, 10 = brumeux), albédo du sol, soleil intégré (EV d'éclairement, nil = sans).
    public var turbidity: Double
    public var groundAlbedo: Double
    public var sunEV: Double?
    /// Anneau : rayon intérieur / rayon extérieur (0…0,95). Absent des projets anciens.
    public var innerRatio: Double?
    /// Cache (drapeau noir) : la forme est noire et opaque, elle retire la lumière de ce qu'elle couvre.
    public var isBlocker: Bool?
    /// Softbox en dégradé : intensité qui baisse du haut (1) vers le bas (1 − gradient), 0…1.
    public var gradient: Double?

    /// La source est un cache (noire, opaque).
    public var blocks: Bool { isBlocker == true }

    public init(kind: Kind, longitude: Double = 0, latitude: Double = 0.5) {
        self.kind = kind
        self.longitude = longitude
        self.latitude = latitude
        switch kind {
        case .sun: size = 0.53 * .pi / 180
        case .disc: size = 20 * .pi / 180
        case .ring: size = 30 * .pi / 180
        case .rectangle: size = 30 * .pi / 180
        case .sky: size = 0.53 * .pi / 180
        }
        height = 20 * .pi / 180
        rotation = 0
        softness = kind == .sun ? 0.1 : 0.25
        usesKelvin = true
        kelvin = kind == .sun || kind == .sky ? 5500 : 6500
        color = [1, 1, 1]
        ev = kind == .sun ? 1.5 : kind == .sky ? -1.5 : 2
        constantEnergy = kind != .sky
        turbidity = 3
        groundAlbedo = 0.25
        sunEV = kind == .sky ? 1.5 : nil
        innerRatio = kind == .ring ? 0.7 : nil
    }

    public var center: Vec3 { Equirect.direction(latitude: latitude, longitude: longitude) }

    /// Couleur de base (luminance 1 en mode température).
    public var baseColor: SIMD3<Float> {
        usesKelvin ? ColorTemperature.linearRGB(kelvin: kelvin) : SIMD3<Float>(Float(color.x), Float(color.y), Float(color.z))
    }

    /// Angle solide de la source (stéradians), bord adouci compté à mi-largeur.
    public var solidAngle: Double {
        switch kind {
        case .sun, .disc, .sky:
            let r = max(1e-6, size / 2 * (1 - softness / 2))
            return 2 * .pi * (1 - cos(r))
        case .rectangle:
            let shrink: Double = 1 - softness / 2
            let a: Double = Swift.max(1e-6, size / 2 * shrink), b: Double = Swift.max(1e-6, height / 2 * shrink)
            return 4 * asin(sin(a) * sin(b))
        case .ring:
            let radii = ringRadii
            let outer: Double = Swift.max(1e-6, radii.outer - radii.band / 2)
            let inner: Double = Swift.min(outer, radii.inner + radii.band / 2)
            return Swift.max(1e-9, 2 * .pi * (cos(inner) - cos(outer)))
        }
    }

    /// Anneau : rayon extérieur, rayon du trou, largeur des bords adoucis (radians).
    var ringRadii: (outer: Double, inner: Double, band: Double) {
        let outer = size / 2
        let band = softness * outer * 0.5
        let ratio: Double = Swift.min(0.95, Swift.max(0, innerRatio ?? 0.7))
        let inner: Double = Swift.min(outer * ratio, outer - 2 * band)
        return (outer, Swift.max(0, inner), band)
    }

    /// Part du dégradé de la softbox (0 = uniforme).
    var gradientAmount: Double { kind == .rectangle ? Swift.min(1, Swift.max(0, gradient ?? 0)) : 0 }

    /// Radiance d'une source locale là où elle est pleine (au haut d'une softbox en dégradé). Nulle pour un cache.
    public var radiance: SIMD3<Float> {
        guard !blocks else { return .zero }
        var scale = exp2(ev)
        // Énergie constante : le dégradé baisse la moyenne de moitié de son amplitude, on la rend.
        if constantEnergy { scale /= solidAngle * (1 - gradientAmount / 2) }
        return baseColor * Float(scale)
    }

    /// Plus grande valeur gardée dans un calque 16 bits (demi-flottant, max 65 504) : au-delà, la source est écrêtée.
    public static let halfFloatLimit: Float = 65000

    /// Soleil d'un ciel physique (disque à énergie constante), nil pour les autres sources ou un ciel sans soleil.
    public var skySun: LightSource? {
        guard kind == .sky, let sunEV else { return nil }
        var disc = LightSource(kind: .sun, longitude: longitude, latitude: latitude)
        disc.size = size
        disc.softness = 0.1
        disc.kelvin = kelvin
        disc.usesKelvin = usesKelvin
        disc.color = color
        disc.ev = sunEV
        disc.constantEnergy = true
        return disc
    }

    /// Source qui émet la radiance la plus forte : elle-même, ou le soleil du ciel.
    public var emitter: LightSource? { kind == .sky ? skySun : self }

    /// Radiance la plus forte de la source (pour le ciel : celle de son soleil).
    public var peakRadiance: Float { emitter?.radiance.max() ?? 0 }

    /// Radiance retirée par l'écrêtage des calques 16 bits (nulle si la source tient) : rendue à l'export flottant.
    public var clippedExcess: SIMD3<Float> {
        guard let emitter else { return .zero }
        let r = emitter.radiance
        return r - pointwiseMin(r, SIMD3<Float>(repeating: Self.halfFloatLimit))
    }

    /// Vrai si la source dépasse ce qu'un calque 16 bits peut garder : l'agrandir ou baisser son intensité.
    public var exceedsHalfFloat: Bool { peakRadiance > Self.halfFloatLimit }

    /// Rayon angulaire au-delà duquel la source n'a plus rien (radians).
    public var reach: Double {
        switch kind {
        case .sun, .disc, .ring: return size / 2
        case .rectangle:
            let tx: Double = tan(Swift.min(1.5, size / 2))
            let ty: Double = tan(Swift.min(1.5, height / 2))
            return atan((tx * tx + ty * ty).squareRoot())
        case .sky: return .pi
        }
    }

    /// Couverture (0…1) d'une source locale dans la direction `d`.
    public func coverage(_ d: Vec3) -> Double {
        switch kind {
        case .sun, .disc, .sky:
            let r = size / 2
            let a = Sphere.angle(d, center)
            return edge(a, r, softness * r)
        case .rectangle:
            let c = center
            let cosine = simd_dot(d, c)
            guard cosine > 1e-6 else { return 0 }
            let (east, north) = Self.frame(c)
            var x = simd_dot(d, east) / cosine
            var y = simd_dot(d, north) / cosine
            let (s, k) = (sin(rotation), cos(rotation))
            (x, y) = (x * k + y * s, -x * s + y * k)
            let hx = tan(min(1.5, size / 2)), hy = tan(min(1.5, height / 2))
            return edge(abs(x), hx, softness * hx) * edge(abs(y), hy, softness * hy)
        case .ring:
            let radii = ringRadii
            let a = Sphere.angle(d, center)
            let outer = edge(a, radii.outer, radii.band)
            let hole = radii.inner > 0 ? edge(a, radii.inner + radii.band, radii.band) : 0
            return outer * (1 - hole)
        }
    }

    /// Intensité relative (0…1) dans la direction `d` : 1 partout, sauf la softbox en dégradé (1 en haut, 1 − gradient en bas).
    public func intensity(_ d: Vec3) -> Double {
        let amount = gradientAmount
        guard amount > 0 else { return 1 }
        let c = center
        let cosine = simd_dot(d, c)
        guard cosine > 1e-6 else { return 1 }
        let (east, north) = Self.frame(c)
        let x = simd_dot(d, east) / cosine
        let y = simd_dot(d, north) / cosine
        let (s, k) = (sin(rotation), cos(rotation))
        let local: Double = -x * s + y * k
        let hy: Double = tan(Swift.min(1.5, height / 2))
        // local = +hy en haut, −hy en bas.
        let t: Double = Swift.min(1, Swift.max(0, (hy - local) / Swift.max(1e-9, 2 * hy)))
        return 1 - amount * t
    }

    /// 1 en deçà de `limit - band`, 0 au-delà de `limit`, raccord doux entre les deux.
    private func edge(_ value: Double, _ limit: Double, _ band: Double) -> Double {
        guard band > 1e-9 else { return value <= limit ? 1 : 0 }
        let t = min(1, max(0, (limit - value) / band))
        return t * t * (3 - 2 * t)
    }

    /// Repère tangent (est, nord) en une direction.
    static func frame(_ c: Vec3) -> (Vec3, Vec3) {
        let up: Vec3 = abs(c.y) > 0.999 ? [0, 0, -1] : [0, 1, 0]
        let east = simd_normalize(simd_cross(c, up))
        return (east, simd_cross(east, c))
    }
}

/// Ciel clair de Preetham (1999) : luminance et chromaticité selon la turbidité et la position du soleil.
public struct PhysicalSky: Sendable {
    public let light: LightSource
    private let sun: Vec3
    private let thetaS: Double
    private let coefficients: [(Double, Double, Double, Double, Double)]
    private let zenith: SIMD3<Double>
    private let normalization: [Double]
    /// Radiance du sol (lambertien éclairé par le ciel).
    public private(set) var ground: SIMD3<Float> = .zero
    /// Soleil intégré au ciel et sa radiance (précalculés).
    private var sunDisc: LightSource?
    private var sunRadiance: SIMD3<Float> = .zero

    public init(_ light: LightSource) {
        self.light = light
        let minimumLatitude: Double = 0.5 * Double.pi / 180
        let latitude = Swift.max(minimumLatitude, light.latitude)
        sun = Equirect.direction(latitude: latitude, longitude: light.longitude)
        thetaS = Double.pi / 2 - latitude
        let t: Double = Swift.min(12, Swift.max(1.7, light.turbidity))
        func line(_ a: Double, _ b: Double) -> Double { a * t + b }
        coefficients = [
            (line(0.1787, -1.4630), line(-0.3554, 0.4275), line(-0.0227, 5.3251), line(0.1206, -2.5771), line(-0.0670, 0.3703)),
            (line(-0.0193, -0.2592), line(-0.0665, 0.0008), line(-0.0004, 0.2125), line(-0.0641, -0.8989), line(-0.0033, 0.0452)),
            (line(-0.0167, -0.2608), line(-0.0950, 0.0092), line(-0.0079, 0.2102), line(-0.0441, -1.6537), line(-0.0109, 0.0529)),
        ]
        let s: Double = thetaS
        func cubic(_ a: Double, _ b: Double, _ c: Double, _ d: Double) -> Double { ((a * s + b) * s + c) * s + d }
        let chiA: Double = 4.0 / 9 - t / 120
        let chi: Double = chiA * (Double.pi - 2 * s)
        let yz: Double = line(4.0453, -4.9710) * tan(chi) - 0.2155 * t + 2.4192
        let xz: Double = t * t * cubic(0.00166, -0.00375, 0.00209, 0) + t * cubic(-0.02903, 0.06377, -0.03202, 0.00394)
            + cubic(0.11693, -0.21196, 0.06052, 0.25886)
        let yzc: Double = t * t * cubic(0.00275, -0.00610, 0.00317, 0) + t * cubic(-0.04214, 0.08970, -0.04153, 0.00516)
            + cubic(0.15346, -0.26756, 0.06670, 0.26688)
        zenith = [max(0.01, yz), xz, yzc]
        normalization = coefficients.map { Self.perez($0, theta: 0, gamma: s) }
        // Sol : éclairement du ciel (pondéré par le cosinus) × albédo / π.
        var irradiance = SIMD3<Double>.zero
        let steps = 24
        for i in 0..<steps {
            for j in 0..<(steps * 2) {
                let elevation: Double = (Double(i) + 0.5) / Double(steps) * (Double.pi / 2)
                let azimuth: Double = (Double(j) + 0.5) / Double(steps * 2) * (2 * Double.pi) - Double.pi
                let d = Equirect.direction(latitude: elevation, longitude: azimuth)
                let cell: Double = (Double.pi / 2 / Double(steps)) * (2 * Double.pi / Double(steps * 2))
                let weight: Double = sin(elevation) * cos(elevation) * cell
                let value = skyRadiance(d)
                irradiance += SIMD3<Double>(Double(value.x), Double(value.y), Double(value.z)) * weight
            }
        }
        let g = irradiance * (light.groundAlbedo / Double.pi)
        ground = SIMD3<Float>(Float(g.x), Float(g.y), Float(g.z))
        if let disc = light.skySun {
            sunDisc = disc
            sunRadiance = pointwiseMin(disc.radiance, SIMD3<Float>(repeating: LightSource.halfFloatLimit))
        }
    }

    private static func perez(_ c: (Double, Double, Double, Double, Double), theta: Double, gamma: Double) -> Double {
        let cosTheta = max(0.02, cos(theta))
        let cosGamma: Double = cos(gamma)
        let first: Double = 1 + c.0 * exp(c.1 / cosTheta)
        let second: Double = 1 + c.2 * exp(c.3 * gamma) + c.4 * cosGamma * cosGamma
        return first * second
    }

    /// Radiance du ciel seul (sans sol ni soleil) dans la direction `d`, luminance du zénith = 2^EV.
    public func skyRadiance(_ d: Vec3) -> SIMD3<Float> {
        let up = max(0.0, d.y)
        let theta = acos(min(1, up))
        let gamma = Sphere.angle(d, sun)
        let Y = zenith.x * Self.perez(coefficients[0], theta: theta, gamma: gamma) / normalization[0]
        let x = zenith.y * Self.perez(coefficients[1], theta: theta, gamma: gamma) / normalization[1]
        let y = max(1e-4, zenith.z * Self.perez(coefficients[2], theta: theta, gamma: gamma) / normalization[2])
        let X = x / y * Y, Z = (1 - x - y) / y * Y
        var rgb = SIMD3<Double>(3.2404542 * X - 1.5371385 * Y - 0.4985314 * Z,
                                -0.9692660 * X + 1.8760108 * Y + 0.0415560 * Z,
                                0.0556434 * X - 0.2040259 * Y + 1.0572252 * Z)
        rgb = simd_max(rgb, .zero) / zenith.x * exp2(light.ev)
        return SIMD3<Float>(Float(rgb.x), Float(rgb.y), Float(rgb.z))
    }

    /// Radiance complète : ciel au-dessus de l'horizon, sol dessous (raccord sur un demi-degré), soleil par-dessus.
    public func radiance(_ d: Vec3) -> SIMD3<Float> {
        let blend = Float(min(1, max(0, (d.y + 0.0044) / 0.0088)))
        var c = skyRadiance(d) * blend + ground * (1 - blend)
        if let disc = sunDisc {
            let coverage = Float(disc.coverage(d))
            if coverage > 0 { c = c * (1 - coverage) + sunRadiance * coverage }
        }
        return c
    }
}

/// Harmoniques sphériques d'ordre 2 d'un panorama : éclairement diffus (Ramamoorthi et Hanrahan 2001).
public struct SphericalHarmonics9: Sendable {
    public private(set) var coefficients = [SIMD3<Float>](repeating: .zero, count: 9)

    static func basis(_ d: Vec3) -> [Float] {
        let x = Float(d.x), y = Float(d.y), z = Float(d.z)
        let b4: Float = 1.092548 * x * y, b5: Float = 1.092548 * y * z
        let b6: Float = 0.315392 * (3 * z * z - 1), b7: Float = 1.092548 * x * z
        let b8: Float = 0.546274 * (x * x - y * y)
        return [0.282095, 0.488603 * y, 0.488603 * z, 0.488603 * x, b4, b5, b6, b7, b8]
    }

    /// Projection d'un panorama équirectangulaire de radiances (ligne par ligne, du zénith au nadir).
    public init(environment: [SIMD3<Float>], width: Int, height: Int) {
        guard width > 0, height > 0, environment.count == width * height else { return }
        let dPhi = 2 * Double.pi / Double(width), dTheta = Double.pi / Double(height)
        for y in 0..<height {
            let theta = (Double(y) + 0.5) * dTheta
            let weight = Float(sin(theta) * dPhi * dTheta)
            for x in 0..<width {
                let d = Equirect.direction(x: x, y: y, width: width, height: height)
                let b = Self.basis(d)
                let c = environment[y * width + x] * weight
                for k in 0..<9 { coefficients[k] += c * b[k] }
            }
        }
    }

    /// Éclairement reçu par une surface de normale `n`.
    public func irradiance(_ n: Vec3) -> SIMD3<Float> {
        let third: Float = 2 * Float.pi / 3, quarter: Float = Float.pi / 4
        let a: [Float] = [Float.pi, third, third, third, quarter, quarter, quarter, quarter, quarter]
        let b = Self.basis(n)
        var e = SIMD3<Float>.zero
        for k in 0..<9 { e += coefficients[k] * (a[k] * b[k]) }
        return simd_max(e, .zero)
    }
}

/// Aperçu d'éclairage : sphères d'essai éclairées par le panorama, vues depuis la caméra.
public struct LightingPreview: Sendable {
    public enum Material: String, CaseIterable, Sendable {
        case chrome, gray, white

        public var label: String {
            switch self {
            case .chrome: tr("Chrome")
            case .gray: tr("Gris 18 %")
            case .white: tr("Blanc mat")
            }
        }
    }

    public let width: Int
    public let height: Int
    public let environment: [SIMD3<Float>]
    public let harmonics: SphericalHarmonics9

    public init(environment: [SIMD3<Float>], width: Int, height: Int) {
        self.width = width
        self.height = height
        self.environment = environment
        harmonics = SphericalHarmonics9(environment: environment, width: width, height: height)
    }

    /// Radiance du panorama dans une direction (bilinéaire, longitude bouclée).
    public func sample(_ d: Vec3) -> SIMD3<Float> {
        guard width > 0, height > 0, !environment.isEmpty else { return .zero }
        let p = Equirect.pixel(from: d, width: width, height: height) - 0.5
        let x0 = Int(floor(p.x)), y0 = Int(floor(p.y))
        let fx = Float(p.x - floor(p.x)), fy = Float(p.y - floor(p.y))
        func texel(_ x: Int, _ y: Int) -> SIMD3<Float> {
            let xx = ((x % width) + width) % width
            let yy = min(height - 1, max(0, y))
            return environment[yy * width + xx]
        }
        let top = texel(x0, y0) * (1 - fx) + texel(x0 + 1, y0) * fx
        let bottom = texel(x0, y0 + 1) * (1 - fx) + texel(x0 + 1, y0 + 1) * fx
        return top * (1 - fy) + bottom * fy
    }

    /// Radiance renvoyée par la sphère vers la caméra, pour la normale `n` et la direction de visée `view` (unitaire).
    public func shade(_ material: Material, normal n: Vec3, view: Vec3) -> SIMD3<Float> {
        switch material {
        case .chrome:
            let r = view - 2 * simd_dot(view, n) * n
            return sample(simd_normalize(r)) * 0.9
        case .gray:
            return harmonics.irradiance(n) * (0.18 / .pi)
        case .white:
            return harmonics.irradiance(n) * (0.8 / .pi)
        }
    }

    /// Direction du monde que reflète la sphère chrome au point (sx, sy) de son image (−1…1, y vers le haut) :
    /// c'est là qu'il faut placer une lumière pour voir son reflet à cet endroit. nil hors de la sphère.
    public static func reflectedDirection(sx: Double, sy: Double, rotation: simd_double3x3) -> Vec3? {
        let r2 = sx * sx + sy * sy
        guard r2 < 1 else { return nil }
        let right = rotation.columns.0, up = rotation.columns.1, back = rotation.columns.2
        let n = simd_normalize(right * sx + up * sy + back * sqrt(1 - r2))
        let view = -back
        return simd_normalize(view - 2 * simd_dot(view, n) * n)
    }

    /// Image RGBA 8 bits (non prémultipliée, fond transparent) d'une sphère de `side` pixels, vue selon `rotation`
    /// (caméra → monde : colonnes droite, haut, arrière), avec la transformation d'affichage de l'app.
    public func renderSphere(_ material: Material, side: Int, rotation: simd_double3x3, display: DisplayTransform) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: side * side * 4)
        let right = rotation.columns.0, up = rotation.columns.1, back = rotation.columns.2
        let view = -back
        let radius = Double(side) / 2
        for py in 0..<side {
            for px in 0..<side {
                let sx = (Double(px) + 0.5 - radius) / radius
                let sy = (radius - Double(py) - 0.5) / radius
                let r2 = sx * sx + sy * sy
                guard r2 < 1 else { continue }
                let n = simd_normalize(right * sx + up * sy + back * sqrt(1 - r2))
                let c = shade(material, normal: n, view: view)
                let alpha = Float(min(1, max(0, (1 - sqrt(r2)) * radius)))
                let e = display.encode(SIMD4<Float>(c.x, c.y, c.z, 1))
                let o = (py * side + px) * 4
                out[o] = UInt8(min(255, max(0, e.x * 255 + 0.5)))
                out[o + 1] = UInt8(min(255, max(0, e.y * 255 + 0.5)))
                out[o + 2] = UInt8(min(255, max(0, e.z * 255 + 0.5)))
                out[o + 3] = UInt8(alpha * 255)
            }
        }
        return out
    }
}

/// Mesures d'un panorama de radiances : histogramme des luminances (en EV, pondéré par l'angle solide), extrêmes,
/// part écrêtée à l'affichage.
public struct LuminanceStats: Sendable {
    public static let evRange: ClosedRange<Double> = -10...20
    public static let binWidth = 0.5
    public private(set) var bins: [Double]
    public private(set) var minEV: Double?
    public private(set) var maxEV: Double?
    /// Part de la sphère (0…1) dont la luminance exposée atteint 1.
    public private(set) var clippedFraction = 0.0
    /// Éclairement d'un sol horizontal (hémisphère du haut, cosinus).
    public private(set) var groundIrradiance = 0.0

    public var dynamicRange: Double? {
        guard let minEV, let maxEV else { return nil }
        return maxEV - minEV
    }

    public init(environment: [SIMD3<Float>], width: Int, height: Int, exposure: Double) {
        let count = Int((Self.evRange.upperBound - Self.evRange.lowerBound) / Self.binWidth)
        bins = [Double](repeating: 0, count: count)
        guard width > 0, height > 0, environment.count == width * height else { return }
        let scale = exp2(exposure)
        var total = 0.0
        for y in 0..<height {
            let theta: Double = (Double(y) + 0.5) / Double(height) * Double.pi
            let weight = sin(theta)
            for x in 0..<width {
                let c = environment[y * width + x]
                let lum = Double(Photometry.luminance(c))
                total += weight
                if lum * scale >= 1 { clippedFraction += weight }
                if cos(theta) > 0 { groundIrradiance += lum * cos(theta) * weight }
                guard lum > 0 else { continue }
                let ev = log2(lum)
                minEV = min(minEV ?? ev, ev)
                maxEV = max(maxEV ?? ev, ev)
                let low: Double = Self.evRange.lowerBound, high: Double = Self.evRange.upperBound - 1e-9
                let clamped: Double = Swift.min(high, Swift.max(low, ev))
                let index = Int((clamped - low) / Self.binWidth)
                bins[min(count - 1, max(0, index))] += weight
            }
        }
        if total > 0 {
            bins = bins.map { $0 / total }
            clippedFraction /= total
        }
        let pixelArea: Double = (2 * Double.pi / Double(width)) * (Double.pi / Double(height))
        groundIrradiance *= pixelArea
    }
}

/// Lumières préréglées du panneau : les sortes de base et des réglages de studio courants (bande, dégradé, caches).
public struct LightPreset: Identifiable, Sendable {
    public var id: String
    public var name: String
    public var symbol: String
    public var light: LightSource

    public static func standard(_ kind: LightSource.Kind) -> LightPreset {
        let symbol: String
        switch kind {
        case .sun: symbol = "sun.max.fill"
        case .disc: symbol = "circle.fill"
        case .rectangle: symbol = "rectangle.fill"
        case .sky: symbol = "cloud.sun.fill"
        case .ring: symbol = "circle.circle"
        }
        return LightPreset(id: kind.rawValue, name: kind.label, symbol: symbol, light: LightSource(kind: kind))
    }

    /// Bande lumineuse verticale (reflets longs sur les objets brillants).
    public static var strip: LightPreset {
        var light = LightSource(kind: .rectangle)
        light.size = 8 * .pi / 180
        light.height = 70 * .pi / 180
        light.softness = 0.15
        return LightPreset(id: "strip", name: "Bande", symbol: "rectangle.portrait.fill", light: light)
    }

    /// Softbox en dégradé (forte en haut, faible en bas), comme un panneau diffuseur incliné.
    public static var gradientBox: LightPreset {
        var light = LightSource(kind: .rectangle)
        light.size = 40 * .pi / 180
        light.height = 40 * .pi / 180
        light.gradient = 0.85
        return LightPreset(id: "gradient", name: "Dégradé", symbol: "square.tophalf.filled", light: light)
    }

    /// Cache noir rectangulaire : retire la lumière (reflets sombres, contraste).
    public static var flag: LightPreset {
        var light = LightSource(kind: .rectangle)
        light.size = 40 * .pi / 180
        light.height = 50 * .pi / 180
        light.softness = 0.1
        light.isBlocker = true
        return LightPreset(id: "flag", name: "Cache", symbol: "rectangle.slash", light: light)
    }

    /// Cache noir rond.
    public static var roundFlag: LightPreset {
        var light = LightSource(kind: .disc)
        light.size = 40 * .pi / 180
        light.softness = 0.2
        light.isBlocker = true
        return LightPreset(id: "roundFlag", name: "Cache rond", symbol: "circle.slash", light: light)
    }

    /// Tous les préréglages, dans l'ordre du panneau.
    public static var all: [LightPreset] {
        LightSource.Kind.allCases.map(standard) + [strip, gradientBox, flag, roundFlag]
    }
}
