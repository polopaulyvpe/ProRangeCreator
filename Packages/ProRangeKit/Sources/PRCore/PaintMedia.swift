import Foundation
import simd

/// Médium d'un pinceau : la façon dont la matière se dépose, se superpose, se mélange et sèche.
/// Aucun = pinceau numérique classique (opacité, flux) ; l'aquarelle garde ses réglages propres (`waterStrength`).
public enum PaintMedium: String, CaseIterable, Codable, Sendable {
    case none
    case watercolor
    case oil
    case acrylic
    case graphite

    public var label: String {
        switch self {
        case .none: return tr("Aucun")
        case .watercolor: return tr("Aquarelle")
        case .oil: return tr("Huile")
        case .acrylic: return tr("Acrylique")
        case .graphite: return tr("Graphite")
        }
    }

    /// Peinture à poils (huile, acrylique).
    public var isPaint: Bool { self == .oil || self == .acrylic }
}

/// Ce que le tampon d'un pinceau à médium porte en plus d'un dab ordinaire (voir `MediumStamp` et le kernel `stampMedium`).
/// Le graphite n'en a pas : ses tampons sont ordinaires, seul son dépôt diffère (`MediumStyle.graphite`).
public struct DabMedium: Sendable, Equatable {
    public enum Kind: Int, Sendable {
        case watercolor = 1
        case paint = 2
    }

    public var kind: Kind
    /// Poils (peinture) ; nil = tampon rond.
    public var bristles: BristleTip?
    /// Aquarelle : la tache s'étale d'autant (fraction du rayon) là où le papier est encore mouillé.
    public var spread: Float
    /// Aquarelle : force du pigment, gardée par texel (couches de forces différentes dans la même nappe).
    public var strength: Float
    /// Aquarelle : auréoles quand l'eau arrive sur un lavis à moitié sec.
    public var backruns: Float
    /// Horloge de la toile au moment du trait, en secondes (lecture de la carte d'humidité).
    public var clock: Float

    public init(kind: Kind, bristles: BristleTip? = nil, spread: Float = 0, strength: Float = 1, backruns: Float = 0,
                clock: Float = 0) {
        self.kind = kind
        self.bristles = bristles
        self.spread = spread
        self.strength = strength
        self.backruns = backruns
        self.clock = clock
    }

    /// Facteur maximal d'étalement du rayon (portée du tampon).
    public var reachScale: Float { kind == .watercolor ? 1 + max(0, spread) * WetSurface.maxFingers : 1 }
}

/// Pinceau à poils (brosse plate ou ronde) : en travers du pinceau, des touffes plus ou moins épaisses laissent des
/// sillons ; chacune a sa charge de peinture, qui s'épuise le long du trait et revient par à-coups.
/// Référence CPU de `bristleTexel` (Metal).
public struct BristleTip: Sendable, Equatable {
    /// Angle du trait dans le plan tangent (radians depuis l'est local).
    public var rotation: Double
    /// Nombre de touffes en travers du pinceau.
    public var count: Float
    /// Brosse plate (sinon ronde).
    public var flat: Bool
    /// Peinture restante, dans [0, 1].
    public var load: Float
    /// Distance parcourue depuis le début du trait, en rayons × 1,5 (variation de la charge des touffes).
    public var travel: Float
    /// Tirage du trait (entier).
    public var seed: Float
    /// Visibilité des poils : 0 = pinceau lisse, 1 = sillons marqués.
    public var strength: Float

    public init(rotation: Double, count: Float = 24, flat: Bool = true, load: Float = 1, travel: Float = 0, seed: Float = 0,
                strength: Float = 1) {
        self.rotation = rotation
        self.count = max(2, count)
        self.flat = flat
        self.load = load
        self.travel = travel
        self.seed = seed
        self.strength = strength
    }

    /// Pas plus d'une touffe pour 2,2 texels : plus fins, les sillons crénelaient le trait (effet pixelisé). Calculé une
    /// fois sur le CPU, pour le CPU comme pour le GPU.
    public func resolved(radiusTexels: Double) -> BristleTip {
        var tip = self
        tip.count = max(2, min(count, Float(radiusTexels * 0.45)))
        return tip
    }

    /// Épaisseur relative du pinceau dans le sens du trait (une brosse plate est mince).
    public var depth: Float { flat ? 0.32 : 0.75 }

    /// Largeur du bord du tampon, en rayons : un texel et demi quelle que soit la taille (bord net, sans flou), entre 0,02
    /// et 0,14 (petit pinceau : bord d'origine). Même calcul que `stampMedium`.
    @inline(__always)
    public static func edge(radius: Float, pixel: Float) -> Float {
        min(0.14, max(0.02, 1.5 * pixel / max(radius, 1e-9)))
    }

    /// Ce qu'un tampon dépose en un point du plan tangent (`x`, `y` en rayons).
    public struct Texel: Sendable, Equatable {
        /// Couverture (touffes et charge comprises).
        public var coverage: Float
        /// Contact du pinceau, sans les touffes.
        public var contact: Float
        /// Crête de la touffe × sa charge.
        public var ridge: Float
        /// Éclairage du relief des poils, dans [-1, 1] (lumière en haut à gauche).
        public var shade: Float
        /// Poids de ce tampon dans le relief final (le dernier passage fait la surface).
        public var weight: Float

        public init(coverage: Float, contact: Float, ridge: Float, shade: Float, weight: Float) {
            self.coverage = coverage
            self.contact = contact
            self.ridge = ridge
            self.shade = shade
            self.weight = weight
        }
    }

    @inline(__always)
    static func unit(_ a: Int32, _ b: Int32, _ c: Int32) -> Float { Float(SpaceNoise.hash(a, b, c)) / 4_294_967_296 }

    @inline(__always)
    static func smooth(_ x: Float) -> Float { x * x * (3 - 2 * x) }

    @inline(__always)
    static func step(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// Crête de la touffe en travers (`v` dans [-1, 1]).
    func ridge(_ v: Float) -> Float {
        let bi = (v + 1) * 0.5 * count
        let i = bi.rounded(.down)
        let f = bi - i
        let s = Int32(seed)
        let ii = Int32(i)
        let b = Self.unit(ii, 7, s) + (Self.unit(ii &+ 1, 7, s) - Self.unit(ii, 7, s)) * Self.smooth(f)
        let groove = 0.5 + 0.5 * cos(2 * Float.pi * bi)
        let raw = min(1, max(0, 0.35 + 0.65 * b * (0.55 + 0.45 * groove)))
        return 0.8 + (raw - 0.8) * strength
    }

    /// Charge de la touffe en `v`, à la distance `travel`.
    func charge(_ v: Float) -> Float {
        let t = Int32(((v + 1) * 0.25 * count).rounded(.down))
        let k = travel.rounded(.down)
        let f = travel - k
        let s = Int32(seed)
        let kk = Int32(k)
        let a = Self.unit(t, kk &* 7 &+ 11, s), b = Self.unit(t, kk &* 7 &+ 18, s)
        return a + (b - a) * Self.smooth(f)
    }

    /// `soft` : largeur du bord en rayons (voir `edge(radius:pixel:)`).
    public func texel(x: Float, y: Float, soft: Float = 0.14) -> Texel? {
        let c = Float(cos(rotation)), s = Float(sin(rotation))
        let u = x * c + y * s
        let v = -x * s + y * c
        let footprint: Float
        if flat {
            if abs(v) >= 1 || abs(u) >= depth { return nil }
            footprint = Self.step(1, 1 - soft, abs(v)) * Self.step(depth, depth - min(soft, depth * 0.45), abs(u))
        } else {
            let e = ((u / depth) * (u / depth) + v * v).squareRoot()
            if e >= 1 { return nil }
            footprint = Self.step(1, 1 - 1.4 * soft, e)
        }
        guard footprint > 0 else { return nil }
        let amount = min(1, max(0, (load + 0.35 - (1 - charge(v)) * 0.6 * strength) * 2.2))
        guard amount > 0 else { return nil }
        let crest = ridge(v)
        let e: Float = 0.6 / count
        // Bourrelet : la peinture chassée sur les côtés du pinceau forme une crête le long du bord du trait, éclairée
        // d'un côté et dans l'ombre de l'autre (plus marquée quand le pinceau est chargé, même sans poils visibles).
        let q = (abs(v) - 0.84) / 0.1
        let side: Float = v < 0 ? -1 : 1
        let lip = 0.035 * min(1, load * 1.5) * (-2 * q) * exp(-q * q) / 0.1 * side
        let slope = (ridge(v + e) - ridge(v - e)) / (2 * e) / count + lip
        // Pente en travers, vue par une lumière venant du nord-ouest du plan tangent.
        let shade = min(1, max(-1, -slope * (0.62 * s + 0.78 * c) * 2.2))
        return Texel(coverage: footprint * amount * (0.6 + 0.4 * crest), contact: footprint, ridge: crest * amount,
                     shade: shade, weight: footprint * amount)
    }
}

/// Humidité de la peinture posée : la carte d'humidité garde, par texel (demi-résolution), l'instant où il sera sec.
/// Elle n'est ni enregistrée ni annulée : annuler, changer de calque ou d'outil la sèche d'un coup.
public enum WetSurface {
    /// Secondes pendant lesquelles une peinture passe de mouillée à sèche (à la fin de son séchage).
    public static let ramp: Float = 8
    /// Étalement maximal d'une tache dans le mouillé (doigts compris), en fraction de `DabMedium.spread`.
    public static let maxFingers: Float = 1.65

    /// Humidité dans [0, 1] d'un texel sec à l'instant `until`, à l'instant `now`.
    @inline(__always)
    public static func wetness(until: Float, now: Float) -> Float {
        min(1, max(0, (until - now) / ramp))
    }

    /// Nouvel instant de séchage d'un texel qui reçoit `water` (couverture du trait) à l'instant `now`.
    @inline(__always)
    public static func committed(_ until: Float, water: Float, now: Float, dryTime: Float) -> Float {
        guard water > 0.02 else { return until }
        return max(until, now + dryTime * min(1, max(0.3, water * 1.5)))
    }

    /// Le texel est-il entre mouillé et sec (une goutte y fait une auréole) ? 0 sec ou trempé, 1 au milieu.
    @inline(__always)
    public static func dampness(_ wet: Float) -> Float {
        guard wet > 0, wet < 0.75 else { return 0 }
        return sin(Float.pi * min(1, wet / 0.75))
    }

    /// Facteur d'étalement d'une tache d'aquarelle là où le papier est mouillé : doigts irréguliers (bruit à l'échelle
    /// du rayon `radius`), nul au sec.
    public static func spreadFactor(wetness: Float, spread: Float, at d: SIMD3<Float>, radius: Float, pixel: Float) -> Float {
        guard wetness > 0, spread > 0 else { return 1 }
        let scale = 2.5 / max(radius, 1e-6)
        let fingers = min(maxFingers, max(0, 0.35 + 1.3 * SpaceNoise.fbm(d * scale, scale: 1, offset: 59, octaves: 4,
                                                                           cell: pixel * scale)))
        return 1 + spread * wetness * fingers
    }
}

/// Supports : grain du papier à dessin et tissage de la toile, fixés à la sphère (les mêmes pour tous les traits).
public enum PaintSurface {
    /// Grain du papier à dessin dans [0, 1], jusqu'à l'échelle du texel (pas d'atténuation : le grain est du bruit).
    public static func tooth(_ d: SIMD3<Float>, scale: Float) -> Float {
        let p = d / max(scale, 1e-6)
        let a = SpaceNoise.noise(p + SIMD3<Float>(1.3, -0.91, 1.17))
        let b = SpaceNoise.noise(p * 2 + SIMD3<Float>(7.1, -4.97, 2.97))
        let c = SpaceNoise.noise(p * (1.0 / 3.0) + SIMD3<Float>(3.7, -2.59, 1.92))
        return min(1, max(0, 0.5 + 0.5 * a + 0.32 * b + 0.28 * c))
    }

    /// Armure toile dans un plan : à chaque croisement, le fil du dessus fait une bosse allongée dans son sens, en damier.
    public static func weave(_ u: Float, _ v: Float, plane: Float) -> Float {
        let i = u.rounded(.down), j = v.rounded(.down)
        let dx = u - i - 0.5, dy = v - j - 0.5
        func profile(_ d: Float) -> Float {
            // Fils larges : ils se touchent presque, comme sur une vraie toile (plus étroits, la peinture cassée
            // dessinait une grille de points).
            let t = 1 - (2.15 * d) * (2.15 * d)
            return t > 0 ? t.squareRoot() : 0
        }
        func arch(_ d: Float) -> Float { pow(max(1e-6, cos(Float.pi * d)), 0.35) }
        let warpOver = (Int32(i) &+ Int32(j)) & 1 == 0
        let warp = 0.8 + 0.3 * SpaceNoise.noise(SIMD3<Float>(i * 1.37 + 0.5, v * 0.21, 5.1 + plane * 13))
        let weft = 0.8 + 0.3 * SpaceNoise.noise(SIMD3<Float>(u * 0.19, j * 1.29 + 0.5, 9.7 + plane * 13))
        // Chaque croisement a sa hauteur : une peinture mince accroche des sommets épars, pas une grille régulière.
        let knot = 0.55 + 0.6 * BristleTip.unit(Int32(i), Int32(j), Int32(plane) &+ 91)
        let top = (warpOver ? profile(dx) * arch(dy) * warp : profile(dy) * arch(dx) * weft) * knot
        let under = warpOver ? profile(dy) * 0.4 * weft : profile(dx) * 0.4 * warp
        let fuzz = 0.07 * SpaceNoise.noise(SIMD3<Float>(u * 4.4, v * 4.4, 2.2 + plane * 13))
        return min(1, max(0, max(top, under) * 0.9 + fuzz + 0.05))
    }

    /// Hauteur de la toile dans [0, 1] : trois projections planes, mélangées seulement près de leurs limites.
    public static func canvas(_ d: SIMD3<Float>, pitch: Float) -> Float {
        var w = simd_abs(d)
        w = w * w
        w = w * w
        w = w * w
        w /= (w.x + w.y + w.z)
        let s = 1 / max(pitch, 1e-6)
        var h: Float = 0
        if w.x > 0.01 { h += w.x * weave(d.z * s, d.y * s, plane: 0) }
        if w.y > 0.01 { h += w.y * weave(d.x * s, d.z * s, plane: 1) }
        if w.z > 0.01 { h += w.z * weave(d.x * s, d.y * s, plane: 2) }
        let kept = (w.x > 0.01 ? w.x : 0) + (w.y > 0.01 ? w.y : 0) + (w.z > 0.01 ? w.z : 0)
        return h / max(kept, 1e-6)
    }
}

/// Réglages d'un trait de peinture (huile, acrylique) ou de graphite, et leur dépôt : référence CPU des branches
/// correspondantes du kernel `applyStroke`.
public struct MediumStyle: Sendable, Equatable {
    public enum Kind: Int, Sendable {
        case paint = 2
        case graphite = 3
    }

    public var kind: Kind
    /// Peinture : quantité posée (1 = couvre la toile en une passe ; moins, elle n'accroche que les crêtes).
    public var body: Float
    /// Peinture : force du pigment (opacité du curseur ; un glacis est transparent).
    public var opacity: Float
    /// Peinture : mélange avec la peinture encore fraîche dessous.
    public var pickup: Float
    /// Peinture : relief des poils et brillance.
    public var relief: Float
    public var gloss: Float
    /// Peinture : pas du tissage de la toile (radians) et sa marque, dans [0, 1].
    public var canvas: Float
    public var canvasDepth: Float
    /// Graphite : dureté de la mine, 0 = dure (2H), 1 = tendre (8B).
    public var grade: Float
    /// Graphite : taille du grain du papier, en radians.
    public var tooth: Float
    /// Graphite : rayon du trait, en radians (0 = inconnu). Un grain qui n'est pas nettement plus fin que le trait est
    /// atténué : sinon le trait se casse en taches.
    public var lead: Float

    public init(kind: Kind, body: Float = 1.2, opacity: Float = 1, pickup: Float = 0.6, relief: Float = 0.6, gloss: Float = 0.5,
                canvas: Float = 0.0078, canvasDepth: Float = 0.8, grade: Float = 0.4, tooth: Float = 0.0037, lead: Float = 0) {
        self.kind = kind
        self.body = body
        self.opacity = opacity
        self.pickup = pickup
        self.relief = relief
        self.gloss = gloss
        self.canvas = max(1e-5, canvas)
        self.canvasDepth = canvasDepth
        self.grade = grade
        self.tooth = max(1e-5, tooth)
        self.lead = max(0, lead)
    }

    /// Noirceur maximale de la mine (un 2H ne fonce jamais comme un 8B).
    public var darkest: Float { 0.55 + 0.37 * min(1, max(0, grade)) }

    @inline(__always)
    static func step(_ a: Float, _ b: Float, _ x: Float) -> Float {
        let t = min(1, max(0, (x - a) / (b - a)))
        return t * t * (3 - 2 * t)
    }

    /// Opacité du graphite déposé sur `before`. Masque : x = frottement accumulé, y = pression la plus forte.
    /// La mine accroche les crêtes du papier ; plus on appuie, plus elle descend dans les creux. Repasser fonce jusqu'à
    /// la noirceur de la mine, sans la dépasser (le papier est saturé, la mine glisse).
    /// `pixel` : taille d'un texel ; le grain n'est jamais plus fin que deux texels et demi (sinon il crénèle).
    ///
    /// Comme une vraie mine (Paul, 2026-12-20 : « je n'aime pas du tout le feeling des crayons ») : une pression ordinaire
    /// donne déjà un ton franc (une mine tendre fonce vite), le grain ne domine qu'en effleurant, et un grain aussi gros que
    /// le trait (petit trait, toile peu définie) est atténué au profit du ton moyen qu'il aurait donné.
    public func graphite(before: SIMD4<Float>, mask m: SIMD4<Float>, color c: SIMD3<Float>, at d: SIMD3<Float>,
                         pixel: Float = 0) -> (alpha: Float, sheen: Float) {
        let soft = min(1, max(0, grade))
        let scale = max(tooth, 2.5 * pixel)
        let height = PaintSurface.tooth(d, scale: scale)
        let a0 = before.w
        var same: Float = 0
        if a0 > 0.01 {
            let u = SIMD3<Float>(before.x, before.y, before.z) / a0
            same = min(1, max(0, 1 - 4 * simd_length(u - c)))
        }
        let held = a0 * same
        let level = 0.92 - m.y * (0.5 + 0.4 * soft) - 0.35 * held
        let grained = Self.step(level - 0.22, level + 0.22, height)
        // Part du grain que le même niveau couvrirait en moyenne.
        let even = Self.step(level - 0.4, level + 0.4, 0.5)
        let contrast: Float = lead > 0 ? 0.3 + 0.7 * Self.step(1.5, 4, lead / scale) : 1
        let peaks = even + (grained - even) * contrast
        let valley = 0.1 * soft * m.y
        let rub = 1 - exp(-m.x * (2.2 + 2.8 * soft))
        let cover = (peaks + valley * (1 - peaks)) * rub * (0.7 + 0.25 * soft)
        let room = max(0, darkest - held) / max(1e-3, 1 - held)
        let alpha = min(1, max(0, cover * room))
        let sheen = 1 + 0.25 * Self.step(0.6, 0.95, held + alpha)
        return (alpha, sheen)
    }

    /// Couleur et opacité de la peinture déposée sur `before`. Masque : x = épaisseur posée, y = contact du pinceau,
    /// z = crête des poils, w = éclairage du relief. `wetness` : humidité de la peinture dessous (carte d'humidité).
    /// `canvasHeight` : hauteur de la toile déjà connue (aperçus à plat) ; nil = celle de la sphère en `d`.
    public func paint(before: SIMD4<Float>, mask m: SIMD4<Float>, color c: SIMD3<Float>, at d: SIMD3<Float>, wetness: Float,
                      pixel: Float, canvasHeight: Float? = nil) -> (color: SIMD3<Float>, alpha: Float) {
        let thick = m.x * body
        guard m.x > 0.002 else { return (c, 0) }
        // Fils de la toile jamais plus fins que quatre texels : plus fins, ils crénelaient le trait.
        let pitch = max(canvas, 4 * pixel)
        // Tissage montré en entier seulement s'il couvre au moins douze texels : plus serré, ses croisements dessinaient
        // de petits carrés réguliers (effet pixelisé). Il cède alors la place à un grain fin et irrégulier.
        let weaveGain: Float = pixel > 0 ? min(1, max(0, (pitch / pixel - 4) / 8)) : 1
        let grain = PaintSurface.tooth(d, scale: max(0.5 * pitch, 2.5 * pixel))
        let woven = weaveGain > 0 ? (canvasHeight ?? PaintSurface.canvas(d, pitch: pitch)) : grain
        let height = grain + (woven - grain) * weaveGain
        // Pression irrégulière du pinceau : la toile ne ressort pas partout pareil.
        let patchScale = 3 * pitch
        let patch = SpaceNoise.fbm(d / patchScale, scale: 1, offset: 71, octaves: 3, cell: pixel / patchScale)
        let level = 1 - 1.2 * thick + 0.3 * patch
        // La peinture accroche la toile et les crêtes des poils : un pinceau qui se vide laisse des traînées dans le sens
        // du geste, cassées par le tissage.
        let surface = 0.5 + (height - 0.5) * canvasDepth * 0.55 + 0.7 * (m.z - 0.72)
        let cover = Self.step(level - 0.3, level + 0.3, surface) * m.y
        // Mince, la peinture reste un peu transparente ; le ton suit l'épaisseur posée (traînées, fins de trait).
        let alpha = min(1, max(0, cover * (1 - exp(-3.5 * thick)))) * opacity
        var color = c
        let a0 = before.w
        if pickup > 0, a0 > 0.01, wetness > 0 {
            let under = SIMD3<Float>(before.x, before.y, before.z) / a0
            let k = min(0.9, max(0, pickup * wetness * a0 * (0.5 + 0.9 * (1 - m.z)) * (1 - 0.6 * min(1, thick))))
            color = PigmentMix.mix(color, under, k)
        }
        if relief > 0 {
            let shade = m.w * relief
            let x = min(1, max(0, m.w))
            let x3 = x * x * x
            let lit = x3 * x3 * gloss * relief
            color = color * min(1.5, max(0.55, 1 + 0.45 * shade)) + SIMD3<Float>(repeating: lit * 0.3)
        }
        return (color, alpha)
    }
}

/// Tampon d'un pinceau à médium sur le masque du trait : référence CPU du kernel `stampMedium`.
///
/// Masque du trait : aquarelle x = pigment posé (avec le flux), y = eau (couverture maximale), z = eau arrivée sur un lavis
/// à moitié sec (auréole), w = somme des flux ; couleur : RGB mélangé par masse de pigment (`PigmentMix`), w = masse.
/// Peinture x = épaisseur posée, y = contact du pinceau, z = crête des poils, w = éclairage du relief ; couleur : RGB.
public struct MediumStamp: Sendable {
    /// Le dab tel que rendu (agrandi s'il est plus petit qu'un texel), et son médium (touffes limitées à sa taille).
    public let dab: SphericalDab
    public let medium: DabMedium
    public let frame: TangentFrame
    public let pixelAngle: Double
    /// Portée (rayon étalé dans le mouillé, plus un texel).
    public let reach: Double
    private let cosReach: Double

    /// Nil pour un tampon sans médium, et pour ceux d'un pinceau secondaire (posés comme des tampons ordinaires).
    public init?(_ input: SphericalDab, pixelAngle: Double) {
        guard var medium = input.medium, !input.secondary else { return nil }
        let dab = input.resolved(pixelAngle: pixelAngle)
        if let tip = medium.bristles { medium.bristles = tip.resolved(radiusTexels: dab.radius / pixelAngle) }
        self.dab = dab
        self.medium = medium
        frame = TangentFrame(center: dab.center)
        self.pixelAngle = pixelAngle
        reach = dab.radius * Double(medium.reachScale) + pixelAngle
        cosReach = cos(reach)
    }

    public func span(in geometry: EquirectGeometry) -> EquirectSpan {
        EquirectSpan(center: frame.center, radius: reach, width: geometry.width, height: geometry.height)
    }

    /// Tampon rond (même calcul que `SphericalRasterizer.coverage` et que le kernel `coverage`), en Float.
    @inline(__always)
    public static func round(distance: Float, radius: Float, hardness: Float, pixel: Float) -> Float {
        let rho = distance / radius
        let e = pixel / radius
        let edge = min(1, max(0, (1 - rho) / e + 0.5))
        if hardness >= 1 || rho <= hardness { return edge }
        let t = min(1, (rho - hardness) / (1 - hardness))
        return edge * (1 - t * t * (3 - 2 * t))
    }

    /// Pose le tampon dans la direction `d` : `m` masque du trait, `c` couleur du texel, `until` instant de séchage lu dans
    /// la carte d'humidité, `scale` limite de la sélection. Renvoie faux si le texel n'est pas touché (rien n'est modifié).
    public func apply(at d: Vec3, until: Float, scale: Float = 1, mask m: inout SIMD4<Float>, color c: inout SIMD4<Float>) -> Bool {
        if simd_dot(d, frame.center) < cosReach { return false }
        let p = frame.project(d)
        let distance = Float(simd_length(p))
        let r = Float(dab.radius), pixel = Float(pixelAngle), o = dab.color.w * scale, flow = dab.flow
        let brush = SIMD3<Float>(dab.color.x, dab.color.y, dab.color.z)
        switch medium.kind {
        case .watercolor:
            let df = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
            let wet = medium.spread > 0 || medium.backruns > 0 ? WetSurface.wetness(until: until, now: medium.clock) : 0
            let spread = WetSurface.spreadFactor(wetness: wet, spread: medium.spread, at: df, radius: r, pixel: pixel)
            let a = Self.round(distance: distance, radius: r * spread, hardness: Float(dab.hardness) * (1 - wet), pixel: pixel)
            guard a > 0 else { return false }
            let contact = a * o
            let f = contact * flow
            if f > 0 {
                // Texel vierge (aucun flux encore) : l'ancienne couleur n'est pas lue.
                var col = m.w > 0 ? c : SIMD4<Float>(brush.x, brush.y, brush.z, 0)
                let add = f * medium.strength
                if add > 0 {
                    let mixed = PigmentMix.mix(SIMD3<Float>(col.x, col.y, col.z), brush, add / (col.w + add))
                    col = SIMD4<Float>(mixed.x, mixed.y, mixed.z, col.w + add)
                }
                c = col
            }
            m.x += f * (1 - m.x)
            m.y = max(m.y, contact)
            if medium.backruns > 0 { m.z = max(m.z, contact * WetSurface.dampness(wet) * medium.backruns) }
            m.w += f
            return true
        case .paint:
            let t: BristleTip.Texel
            if let tip = medium.bristles {
                guard let texel = tip.texel(x: Float(p.x) / r, y: Float(p.y) / r, soft: BristleTip.edge(radius: r, pixel: pixel))
                else { return false }
                t = texel
            } else {
                let a = Self.round(distance: distance, radius: r, hardness: Float(dab.hardness), pixel: pixel)
                guard a > 0 else { return false }
                t = BristleTip.Texel(coverage: a, contact: a, ridge: 0.8, shade: 0, weight: a)
            }
            let load = medium.bristles?.load ?? 1
            let f = t.coverage * o * flow * load
            if f > 0 {
                var rgb = SIMD3<Float>(c.x, c.y, c.z)
                StrokeMask.depositColor(&rgb, mask: m, coverage: t.coverage, opacity: o, flow: flow * load, color: brush)
                c = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 0)
            }
            m.x += f * (1 - m.x)
            m.y = max(m.y, t.contact * o)
            m.z = max(m.z, t.ridge)
            m.w += (t.shade - m.w) * min(1, t.weight * 0.5)
            return true
        }
    }
}

extension StrokeMask {
    /// Pixel d'un trait à médium (aquarelle, peinture, graphite) : l'original `before`, le masque `m`, la couleur du texel
    /// (`color`, nil sans couleur par texel ; w = masse de pigment de l'aquarelle). Référence CPU des branches du kernel
    /// `applyStroke`. Renvoie nil pour un trait sans médium.
    public static func mediumPixel(_ before: SIMD4<Float>, mask m: SIMD4<Float>, color: SIMD4<Float>?, style: StrokeStyle,
                                   at d: SIMD3<Float>, wetness: Float, pixel: Float, space: BlendSpace,
                                   alphaLock: Bool) -> SIMD4<Float>? {
        let rgb = color.map { SIMD3<Float>($0.x, $0.y, $0.z) } ?? style.color
        if let water = style.watercolor {
            // Force du pigment du texel : masse / flux (les couches d'un même lavis peuvent être de forces différentes).
            var strength: Float?
            if let color, m.w > 1e-6 { strength = color.w / m.w }
            let laid = water.deposit(water: m.y, load: m.x, at: d, pixel: pixel, bloom: m.z, strength: strength)
            return composite(before, alpha: laid.alpha, style: style, space: space, alphaLock: alphaLock,
                             color: WatercolorStyle.tinted(rgb, tone: laid.tone))
        }
        guard let medium = style.medium, style.mode == .paint else { return nil }
        switch medium.kind {
        case .paint:
            let laid = medium.paint(before: before, mask: m, color: rgb, at: d, wetness: wetness, pixel: pixel)
            return composite(before, alpha: laid.alpha, style: style, space: space, alphaLock: alphaLock, color: laid.color)
        case .graphite:
            let laid = medium.graphite(before: before, mask: m, color: rgb, at: d, pixel: pixel)
            return composite(before, alpha: laid.alpha, style: style, space: space, alphaLock: alphaLock, color: rgb * laid.sheen)
        }
    }
}

/// Coulures : sous les endroits gorgés de peinture, un filet descend vers le bas de la sphère (le nadir), s'amincit et
/// finit par une goutte. Chaque coulure est une suite de tampons, posés au fil d'une courte animation après le lever.
/// Volontairement très discrètes (demande de Paul) : rares, courtes, fines et pâles, même au réglage maximal.
public enum DripPlanner {
    /// `dabs` : tampons du trait dans l'ordre ; `amount` : réglage Coulures dans [0, 1] ; `radius` : rayon du pinceau à
    /// pleine pression (radians) ; `pixelAngle` : taille d'un texel ; `seed` : tirage du trait. Au plus `limit` coulures.
    public static func drips(for dabs: [SphericalDab], amount: Double, radius: Double, pixelAngle: Double, seed: UInt64,
                             limit: Int = 4) -> [[SphericalDab]] {
        guard amount > 0, radius > 0, dabs.count > 1 else { return [] }
        var random = StrokeRandom(seed: seed)
        var out: [[SphericalDab]] = []
        var pool = 0.0
        var previous = dabs[0].center
        for dab in dabs where !dab.secondary && dab.mode == .paint {
            let step = Sphere.angle(previous, dab.center)
            previous = dab.center
            // Pression : la taille et l'opacité du tampon par rapport au pinceau.
            let p = min(1, dab.radius / radius) * Double(min(1, dab.color.w))
            pool += amount * p * p * step / radius * (0.6 + 0.8 * random.next())
            guard pool >= 9 else { continue }
            pool = 0
            out.append(run(below: dab, radius: radius, pixelAngle: pixelAngle, random: &random))
            if out.count >= limit { break }
        }
        return out
    }

    /// Une coulure sous `dab` : filet plus large au départ, qui ondule un peu et s'amincit, puis une goutte.
    static func run(below dab: SphericalDab, radius: Double, pixelAngle: Double, random: inout StrokeRandom) -> [SphericalDab] {
        let r = dab.radius
        let length = radius * (0.4 + 1.2 * pow(random.next(), 2))
        let x0 = (random.next() - 0.5) * r * 1.2
        let y0 = -r * 0.35
        let w0 = max(pixelAngle, r * (0.05 + 0.06 * random.next()))
        let wobbleSeed = Float(random.next() * 977)
        let frame = TangentFrame(center: dab.center)
        var template = dab
        template.tip = nil
        template.squash = nil
        if var medium = template.medium {
            medium.bristles = nil
            medium.spread = 0
            medium.backruns = 0
            template.medium = medium
        }
        var drops: [SphericalDab] = []
        var s = 0.0
        var x = x0
        while s < length {
            let t = s / length
            var w = w0 * (1 - 0.35 * t)
            if t < 0.15 { w *= 1.5 + (1 - 1.5) * (t / 0.15) }
            x = x0 + w0 * 0.8 * Double(SpaceNoise.noise(SIMD3<Float>(wobbleSeed, Float(s / (40 * pixelAngle)), 1.7)))
            var drop = template
            drop.center = frame.unproject([x, y0 - s])
            drop.radius = w
            drop.flow = min(1, dab.flow * Float(1.5 + 0.5 * t))
            drops.append(drop)
            s += max(0.7 * pixelAngle, w * 0.25)
        }
        var bead = template
        bead.center = frame.unproject([x, y0 - s - w0 * 0.3])
        bead.radius = w0 * 1.1
        bead.flow = min(1, dab.flow * 2)
        drops.append(bead)
        return drops
    }
}

/// Réserve de peinture d'un pinceau à huile : elle se salit de la peinture fraîche qu'elle traverse et revient peu à peu
/// à sa couleur (mélange pigmentaire, voir `PigmentMix`).
public struct PaintReservoir: Sendable {
    public private(set) var color: SIMD3<Float>
    public let original: SIMD3<Float>

    public init(color: SIMD3<Float>) {
        self.color = color
        original = color
    }

    /// `under` : couleur moyenne de la peinture fraîche sous le tampon ; `share` : part du tampon qui en est couverte.
    public mutating func pick(_ under: SIMD3<Float>, share: Float, pickup: Float) {
        guard share > 0, pickup > 0 else { return }
        color = PigmentMix.mix(color, under, min(1, pickup * 0.1 * share))
        color = PigmentMix.mix(color, original, 0.015)
    }
}
