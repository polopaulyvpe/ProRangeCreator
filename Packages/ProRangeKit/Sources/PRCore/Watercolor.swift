import Foundation
import simd

/// Bruit de gradient 3D évalué directement dans l'espace, sans texture : il n'a pas de période, donc aucun motif ne se
/// répète sur la sphère. Hachage entier sur 32 bits, identique sur le CPU et dans le kernel Metal (`waterNoise`).
public enum SpaceNoise {
    @inline(__always)
    static func hash(_ x: Int32, _ y: Int32, _ z: Int32) -> UInt32 {
        var h = UInt32(bitPattern: x) &* 374_761_393
        h = h &+ UInt32(bitPattern: y) &* 668_265_263
        h = h &+ UInt32(bitPattern: z) &* 1_440_662_683
        h = (h ^ (h >> 13)) &* 1_274_126_177
        return h ^ (h >> 16)
    }

    @inline(__always)
    private static func gradient(_ h: UInt32, _ x: Float, _ y: Float, _ z: Float) -> Float {
        let k = h & 15
        let u = k < 8 ? x : y
        let v = k < 4 ? y : (k == 12 || k == 14 ? x : z)
        return ((k & 1) == 0 ? u : -u) + ((k & 2) == 0 ? v : -v)
    }

    /// Bruit dans [-1, 1] environ.
    public static func noise(_ p: SIMD3<Float>) -> Float {
        let cell = SIMD3<Float>(p.x.rounded(.down), p.y.rounded(.down), p.z.rounded(.down))
        let f = p - cell
        let ix = Int32(cell.x), iy = Int32(cell.y), iz = Int32(cell.z)
        func fade(_ t: Float) -> Float { t * t * t * (t * (t * 6 - 15) + 10) }
        let u = fade(f.x), v = fade(f.y), w = fade(f.z)
        func corner(_ i: Int32, _ j: Int32, _ k: Int32) -> Float {
            gradient(hash(ix &+ i, iy &+ j, iz &+ k), f.x - Float(i), f.y - Float(j), f.z - Float(k))
        }
        func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }
        let near = lerp(lerp(corner(0, 0, 0), corner(1, 0, 0), u), lerp(corner(0, 1, 0), corner(1, 1, 0), u), v)
        let far = lerp(lerp(corner(0, 0, 1), corner(1, 0, 1), u), lerp(corner(0, 1, 1), corner(1, 1, 1), u), v)
        return lerp(near, far, w)
    }

    /// Rotation entre deux octaves : leurs grilles ne s'alignent jamais.
    @inline(__always)
    private static func turned(_ p: SIMD3<Float>) -> SIMD3<Float> {
        let x: Float = 0.8 * p.y + 0.6 * p.z
        let y: Float = -0.8 * p.x + 0.36 * p.y - 0.48 * p.z
        let z: Float = -0.6 * p.x - 0.48 * p.y + 0.64 * p.z
        return SIMD3<Float>(x, y, z)
    }

    /// Somme d'octaves centrée sur 0. `cell` : taille d'un texel dans l'unité de `p`. Les octaves plus fines que deux
    /// texels s'effacent (pas de scintillement sur une petite toile).
    public static func fbm(_ p: SIMD3<Float>, scale: Float, offset: Float, octaves: Int, cell: Float) -> Float {
        var q = turned(p)
        var sum: Float = 0, amplitude: Float = 1, total: Float = 0, f = scale
        for o in 0..<octaves {
            let keep = min(1, max(0, 0.5 / max(cell * f, 1e-6) - 1))
            if keep > 0 {
                let k = Float(o)
                let shift = SIMD3<Float>(offset + k * 19.1, offset * 1.7 + k * 7.3, offset * 0.6 - k * 11.9)
                sum += amplitude * keep * noise(q * f + shift)
            }
            total += amplitude
            amplitude *= 0.5
            f *= 2.03
            q = turned(q)
        }
        return sum / total * 1.6
    }
}

/// Aquarelle : le masque du trait est lu comme une couche d'eau chargée de pigment, et non comme une opacité.
///
/// Effets reproduits, d'après la description des vraies aquarelles par Curtis et al. (« Computer-Generated Watercolor »,
/// SIGGRAPH 1997) ; le calcul, lui, est le nôtre (aucune simulation de fluide : tout est évalué en une passe) :
/// - bord foncé : en séchant, l'eau porte le pigment vers le contour du trait ;
/// - contour irrégulier : l'eau suit les fibres du papier ;
/// - pigment promené par l'eau : plages claires et foncées au hasard ;
/// - auréoles : une goutte repousse le pigment et laisse une ligne au contour net ;
/// - granulation : le pigment se dépose dans les creux du papier ;
/// - pinceau sec : seules les crêtes du papier sont touchées ;
/// - glacis : les couches se multiplient (voir `blendMultiply`) et l'épaisseur sature la couleur.
///
/// Les motifs viennent de `SpaceNoise` : ils ne se répètent jamais, et `seed` change à chaque trait. Le papier, lui, est
/// le même pour tous les traits. Référence CPU de la fonction Metal `waterDeposit`.
public struct WatercolorStyle: Sendable, Equatable {
    /// Rayon du pinceau à pleine pression, en radians : échelle du contour, des plages et des auréoles.
    public var radius: Float
    /// Tirage du trait.
    public var seed: SIMD3<Float>
    /// Force du pigment, dans [0, 1].
    public var strength: Float
    public var edge: Float
    public var flow: Float
    public var granulation: Float
    public var blooms: Float
    /// Mouillé sur mouillé : contour qui fuse.
    public var softness: Float
    public var wobble: Float
    /// Pinceau sec.
    public var dryness: Float
    /// Taille du grain du papier, en radians.
    public var paper: Float

    public init(radius: Float, seed: SIMD3<Float> = .zero, strength: Float = 0.5, edge: Float = 0.7, flow: Float = 0.7,
                granulation: Float = 0.35, blooms: Float = 0.3, softness: Float = 0, wobble: Float = 0.5, dryness: Float = 0,
                paper: Float = 0.0055) {
        self.radius = max(1e-5, radius)
        self.seed = seed
        self.strength = strength
        self.edge = edge
        self.flow = flow
        self.granulation = granulation
        self.blooms = blooms
        self.softness = softness
        self.wobble = wobble
        self.dryness = dryness
        self.paper = max(1e-5, paper)
    }

    /// Même pinceau (hors taille, force et tirage) : un trait peut prolonger le lavis encore mouillé de l'autre.
    public func sameWash(as other: WatercolorStyle) -> Bool {
        edge == other.edge && flow == other.flow && granulation == other.granulation && blooms == other.blooms
            && softness == other.softness && wobble == other.wobble && dryness == other.dryness && paper == other.paper
    }

    @inline(__always)
    private static func step(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    @inline(__always)
    private static func lerp(_ a: Float, _ b: Float, _ t: Float) -> Float { a + (b - a) * t }

    /// Dépôt en un texel : opacité du pigment et `tone` (exposant de la couleur, plus grand là où la couche est épaisse).
    /// `water` : couverture maximale des tampons (0 au bord, 1 au centre) ; `load` : pigment accumulé ; `d` : direction
    /// sur la sphère ; `pixel` : taille angulaire d'un texel. `bloom` : eau arrivée sur un lavis à moitié sec (canal z du
    /// masque, voir `WetSurface.dampness`) ; `strength` : force du pigment de ce texel (nil = celle du trait).
    public func deposit(water: Float, load: Float, at d: SIMD3<Float>, pixel: Float, bloom: Float = 0,
                        strength: Float? = nil) -> (alpha: Float, tone: Float) {
        guard water > 0.004 else { return (0, 1) }
        let strength = strength ?? self.strength
        let p = d / radius + seed
        let cell = pixel / radius
        let filled = min(1, max(0, load / max(water, 0.02)))

        // Contour : la limite de l'eau est déplacée par le papier, surtout près du bord.
        let big = SpaceNoise.fbm(p, scale: 0.9, offset: 3, octaves: 3, cell: cell)
        let fine = SpaceNoise.fbm(p, scale: 5, offset: 41, octaves: 3, cell: cell)
        let push = wobble * (1.5 * big + 0.8 * fine) * (1 - 0.55 * water)
        let level = water * max(0.05, 1 + push)
        let low: Float = 0.2 * (1 - 0.9 * softness)
        let high = low + max(Self.lerp(0.035, 0.75, softness), 2 * cell)
        let wet = Self.step(low, high, level)
        // Halo : au-delà du bord net, l'eau gagne un peu les fibres du papier et y laisse un voile pâle, effiloché
        // (bords francs seulement : un lavis flou n'en a pas besoin).
        var halo: Float = 0
        if softness < 1, level < high {
            let fibers = SpaceNoise.fbm(p, scale: 7, offset: 487, octaves: 2, cell: cell)
            halo = (1 - softness) * Self.step(low * 0.3, low, level) * min(1, max(0, 0.5 + 1.2 * fibers))
        }
        guard wet > 0 || halo > 0 else { return (0, 1) }

        // Bord foncé : le pigment s'est accumulé sur un liseré, inégal le long du contour.
        let inward = max(0, level - high)
        let uneven = min(1.8, max(0.1, 0.75 + 1.1 * SpaceNoise.fbm(p, scale: 1.6, offset: 97, octaves: 2, cell: cell)))
        let rim: Float = 1.15 * exp(-inward / 0.035) + 0.35 * exp(-inward / 0.2)
        let ring = rim * uneven * (1 - 0.75 * softness)

        // Pigment promené par l'eau.
        let bend = SpaceNoise.fbm(p, scale: 1.4, offset: 151, octaves: 2, cell: cell)
        let carried = p + SIMD3<Float>(0.5, -0.4, 0.35) * bend
        let drift = SpaceNoise.fbm(carried, scale: 0.75, offset: 211, octaves: 4, cell: cell)
        // Lavis calme (vidéo de Paul) : le pigment promené ne fait que de légères marbrures, le ton reste uni.
        var density = Self.lerp(0.55, 1.05, filled) * (1 + flow * 0.5 * drift) * (1 - 0.35 * edge) + edge * 0.95 * ring

        // Eau neuve sur un lavis à moitié sec : elle repousse le pigment jusqu'à un front en chou-fleur, plus foncé.
        if bloom > 0.01 {
            let g = bloom * (1 + 0.8 * SpaceNoise.fbm(p, scale: 1.3, offset: 401, octaves: 5, cell: cell))
            let inside = Self.step(0.45, 0.6, g)
            let front: Float = g < 0.5 ? exp((g - 0.5) / 0.12) : exp(-(g - 0.5) / 0.04)
            density = density * (1 - 0.35 * inside) + 1.3 * front * Self.step(0.1, 0.25, bloom)
        }

        // Auréoles : plage délavée d'un côté, ligne de pigment repoussé de l'autre.
        if blooms > 0 {
            let broad = SpaceNoise.fbm(carried, scale: 0.5, offset: 307, octaves: 2, cell: cell)
            let jagged = SpaceNoise.fbm(p, scale: 4, offset: 331, octaves: 3, cell: cell)
            let b = broad + 0.1 * jagged
            let front: Float = 0.2
            let line = b < front ? exp((b - front) / 0.07) : 1 - Self.step(front, front + 0.02, b)
            density *= 1 - 0.5 * blooms * Self.step(front - 0.02, front + 0.3, b)
            density += blooms * 0.45 * line * wet * Self.step(0.35, 0.8, water)
        }

        // Papier : le pigment tombe dans les creux.
        let onPaper = d / paper
        let paperCell = pixel / paper
        let height = min(1, max(0, 0.5 + 0.75 * SpaceNoise.fbm(onPaper, scale: 1, offset: 11, octaves: 3, cell: paperCell)))
        if granulation > 0 {
            let clumps = SpaceNoise.fbm(onPaper, scale: 0.31, offset: 13, octaves: 2, cell: paperCell)
            // Grain fin comme du sable (vidéo de référence) : pas de grumeaux sombres ni de trous.
            density *= max(0.25, 1 + granulation * (1.7 * (0.5 - height) + 0.3 * clumps))
        }
        var cover = wet
        if dryness > 0 {
            let coarse = SpaceNoise.fbm(onPaper, scale: 0.23, offset: 17, octaves: 3, cell: paperCell)
            let threshold = dryness * (1.02 - 0.8 * level)
            let crest = Self.step(threshold - 0.05, threshold + 0.05, height * 0.75 + 0.125 + 0.35 * coarse)
            cover *= Self.lerp(1, crest, min(1, dryness * 1.5))
        }
        density = max(0, density)
        let left: Float = pow(1 - min(0.97, max(0, strength)), density)
        let tone = min(1.7, max(0.6, 0.7 + 0.35 * density))
        let veil = halo * 0.22 * min(0.97, max(0, strength)) * (1 - min(1, dryness * 1.5))
        return (max(cover * (1 - left), veil), tone)
    }

    /// Couleur d'une couche plus ou moins épaisse : mince, elle s'éclaircit ; épaisse, elle se sature. La part HDR (au-delà
    /// de 1) est gardée telle quelle.
    @inline(__always)
    public static func tinted(_ color: SIMD3<Float>, tone: Float) -> SIMD3<Float> {
        func channel(_ c: Float) -> Float { c <= 0 ? 0 : pow(min(c, 1), tone) * max(c, 1) }
        return SIMD3<Float>(channel(color.x), channel(color.y), channel(color.z))
    }
}
