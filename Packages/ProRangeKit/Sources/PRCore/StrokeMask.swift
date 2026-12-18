import simd

/// Rendu d'un trait (Atelier > Rendu). Le trait est d'abord accumulé dans un masque (voir `StrokeMask`),
/// puis posé sur le calque en une fois : un glacis ne s'assombrit pas là où le trait repasse sur lui-même.
/// Les noms affichés sont les nôtres ; les valeurs enregistrées n'ont pas changé, pour relire les anciens pinceaux :
/// - glacis léger : le trait plafonne à l'opacité de chaque tampon, le flux le fait monter vers ce plafond ;
/// - glacis uniforme : idem, flux sans effet de la pression ;
/// - glacis intense : les tampons s'accumulent sans plafond (le comportement d'avant le masque) ;
/// - glacis épais : accumulation, flux renforcé (racine carrée) ;
/// - mélanges uniforme et intense : comme les glacis du même nom tant que le mélange humide n'existe pas.
public enum BrushRendering: String, CaseIterable, Codable, Sendable {
    case lightGlaze, uniformGlaze, intenseGlaze, heavyGlaze, uniformBlending, intenseBlending

    public var label: String {
        switch self {
        case .lightGlaze: tr("Voile léger")
        case .uniformGlaze: tr("Voile régulier")
        case .intenseGlaze: tr("Couches")
        case .heavyGlaze: tr("Couches épaisses")
        case .uniformBlending: tr("Voile frais")
        case .intenseBlending: tr("Couches fraîches")
        }
    }

    /// Le trait plafonne à l'opacité des tampons.
    public var capsOpacity: Bool {
        switch self {
        case .lightGlaze, .uniformGlaze, .uniformBlending: true
        case .intenseGlaze, .heavyGlaze, .intenseBlending: false
        }
    }

    /// La pression ne change pas le flux.
    public var uniformFlow: Bool { self == .uniformGlaze || self == .uniformBlending }

    /// Flux effectif pour un flux réglé `flow`.
    public func flow(_ flow: Double) -> Double {
        self == .heavyGlaze ? flow.squareRoot() : flow
    }
}

/// Combinaison du pinceau principal et du pinceau secondaire d'un pinceau double (codes Procreate entre parenthèses).
/// P = couverture du principal, S = celle du secondaire, toutes deux dans [0, 1].
public enum DualBlendMode: String, CaseIterable, Codable, Sendable {
    case multiply, darken, overlay, colorDodge, colorBurn, linearBurn, hardMix, subtract
    // Ajoutés d'après ProCraft (MIT, voir NOTICE.md) ; à la fin pour garder les index du kernel.
    case normal, lighten, difference, divide, height, linearHeight

    public var label: String {
        switch self {
        case .multiply: tr("Produit")
        case .darken: tr("Obscurcir")
        case .overlay: tr("Incrustation")
        case .colorDodge: tr("Densité couleur −")
        case .colorBurn: tr("Densité couleur +")
        case .linearBurn: tr("Densité linéaire +")
        case .hardMix: tr("Mélange maximal")
        case .subtract: tr("Soustraction")
        case .normal: tr("Normal")
        case .lighten: tr("Éclaircir")
        case .difference: tr("Différence")
        case .divide: tr("Division")
        case .height: tr("Hauteur")
        case .linearHeight: tr("Hauteur linéaire")
        }
    }

    /// Code de mode de fusion d'un fichier de pinceau (`dualBlendMode`, `grainBlendMode`, numérotation des modes de calque ;
    /// 27 et 28 : les deux modes « hauteur » de ProCraft) ; inconnu → produit.
    public init(procreateCode code: Int) {
        switch code {
        case 0: self = .normal
        case 1: self = .multiply
        case 4: self = .lighten
        case 6: self = .difference
        case 26: self = .divide
        case 27: self = .height
        case 28: self = .linearHeight
        case 34: self = .darken
        case 7: self = .subtract
        case 8: self = .linearBurn
        case 9: self = .colorDodge
        case 10: self = .colorBurn
        case 11: self = .overlay
        case 19: self = .darken
        case 20: self = .hardMix
        default: self = .multiply
        }
    }

    @inline(__always)
    public func combine(_ p: Float, _ s: Float) -> Float {
        let r: Float
        switch self {
        case .multiply: r = p * s
        case .darken: r = min(p, s)
        case .overlay: r = p < 0.5 ? 2 * p * s : 1 - 2 * (1 - p) * (1 - s)
        case .colorDodge: r = s >= 1 ? (p > 0 ? 1 : 0) : p / (1 - s)
        case .colorBurn: r = s <= 0 ? 0 : 1 - (1 - p) / s
        case .linearBurn: r = p + s - 1
        // Seuil : plein là où les deux couvertures dépassent 1 ensemble, rien ailleurs (bord adouci sur 0,1).
        case .hardMix: r = (p + s - 1) / 0.1
        case .subtract: r = p - s
        // Normal : le secondaire (ou le grain) se montre là où le principal n'est pas.
        case .normal: r = p + (1 - p) * s
        case .lighten: r = max(p, s)
        case .difference: r = abs(p - s)
        case .divide: r = min(1, p / max(s, Self.leastDivisor))
        case .height, .linearHeight: r = Self.dualHeight(p, s)
        }
        return min(1, max(0, r))
    }

    /// Plus petit diviseur (le plus petit demi-flottant normal), comme ProCraft : rien reste rien.
    static let leastDivisor: Float = 0.00006103515625

    /// Pinceau double en mode hauteur (ProCraft `dual_height`) : le secondaire creuse le principal comme un relief.
    @inline(__always)
    public static func dualHeight(_ amount: Float, _ b: Float) -> Float {
        let a = min(1, max(0, amount))
        let mid = 2 * (0.5 - abs(a - 0.5))
        func sixth(_ x: Float) -> Float { let x2 = x * x; return x2 * x2 * x2 }
        let rise = 40 * max(0.2 - b, 0) * (sixth(a) + sixth(mid))
        return min(1, max(0, max(rise + 0.5 * a, (rise - a) * b + 2 * a)))
    }

    /// Grain `g` combiné à la couverture `a` d'un tampon, aussi profond que `depth` (ProCraft `grain_combine`) :
    /// les deux modes hauteur relèvent la couverture douze fois puis ôtent le grain ; les autres mélangent `a` et le
    /// mode appliqué, selon la profondeur. Rien reste rien.
    @inline(__always)
    public func grainCombine(_ a: Float, _ g: Float, depth: Float) -> Float {
        guard a > 0 else { return 0 }
        let h = 12 * a * depth
        switch self {
        case .height: return min(1, max(0, h - g))
        case .linearHeight: return min(1, max(0, max(h * (1 - g), min(1, max(0, h - g)))))
        default:
            let blended = combine(a, g)
            return min(1, max(0, a + depth * (blended - a)))
        }
    }

    /// Index pour le kernel Metal (même ordre que `allCases`).
    public var index: Int { Self.allCases.firstIndex(of: self)! }
}

/// Grain texturé appliqué une fois au trait entier (comme ProCraft, MIT, voir NOTICE.md) : fixé à la sphère, il garde
/// sa netteté là où les tampons se superposent, au lieu d'être moyenné tampon après tampon.
public struct StrokeGrain: Sendable, Equatable {
    public let texture: BrushTexture
    /// Taille angulaire d'un motif, en radians.
    public let scale: Double
    public let depth: Float
    public let mode: DualBlendMode
    private let tip: DabTip

    public init(texture: BrushTexture, scale: Double, depth: Float, mode: DualBlendMode) {
        self.texture = texture
        self.scale = max(1e-6, scale)
        self.depth = min(1, max(0, depth))
        self.mode = mode
        tip = DabTip(grain: texture, grainScale: max(1e-6, scale))
    }

    /// Niveau de réduction pour une toile dont un texel couvre `pixelAngle` radians.
    public func lod(pixelAngle: Double) -> Float { tip.grainLOD(pixelAngle: pixelAngle) }

    /// Valeur du grain dans la direction `d` (trois projections planes, comme un grain texturé de tampon).
    @inline(__always)
    public func value(at d: Vec3, lod: Float) -> Float { tip.grainValue(at: d, lod: lod) }
}

/// Façon de poser un trait sur le calque : couleur, peindre ou effacer, rendu des deux pinceaux, combinaison.
public struct StrokeStyle: Sendable, Equatable {
    /// RGB linéaire non prémultiplié.
    public var color: SIMD3<Float>
    public var mode: DabMode
    public var capsPrimary: Bool
    public var capsSecondary: Bool
    /// Combinaison avec le pinceau secondaire ; nil = pinceau simple.
    public var dual: DualBlendMode?
    /// Chaque tampon apporte sa couleur (dynamique de couleur, mélange humide) : le trait garde une couleur par texel
    /// (voir `StrokeMask.depositColor`) au lieu de `color`.
    public var varyingColor: Bool
    /// Mode de fusion Multiplier (Atelier > Rendu > Mode de fusion) ; sinon Normal.
    public var multiply: Bool
    /// Bords humides (aquarelle), dans [0, 1] : voir `StrokeMask.wetEdged`.
    public var wetEdges: Float
    /// Grain texturé du pinceau principal, appliqué au trait entier (nil : grain de tampon, ou aucun).
    public var grain: StrokeGrain?
    /// Aquarelle : le masque est lu comme une couche d'eau (voir `WatercolorStyle`) ; nil pour les autres pinceaux.
    public var watercolor: WatercolorStyle?
    /// Peinture (huile, acrylique) ou graphite : dépôt propre au médium (voir `MediumStyle`) ; nil pour les autres.
    public var medium: MediumStyle?
    /// Horloge de la toile au début du trait, en secondes, et temps de séchage de ce qu'il pose (0 = sec aussitôt) :
    /// voir `WetMap`.
    public var clock: Float = 0
    public var dryTime: Float = 0

    public init(color: SIMD3<Float>, mode: DabMode = .paint, capsPrimary: Bool = true, capsSecondary: Bool = true,
                dual: DualBlendMode? = nil, varyingColor: Bool = false, multiply: Bool = false, wetEdges: Float = 0,
                grain: StrokeGrain? = nil, watercolor: WatercolorStyle? = nil) {
        self.watercolor = watercolor
        self.wetEdges = wetEdges
        self.grain = grain
        self.color = color
        self.mode = mode
        self.capsPrimary = capsPrimary
        self.capsSecondary = capsSecondary
        self.dual = dual
        self.varyingColor = varyingColor
        self.multiply = multiply
    }
}

/// Masque d'un trait, par texel : x = couverture accumulée du principal (avec le flux), y = son plafond (opacité maximale
/// des tampons), z et w = la même chose pour le secondaire. Référence CPU du kernel `stampMask` / `applyStroke`.
public enum StrokeMask {
    /// Ajoute un tampon de couverture `coverage` (forme × grain), d'opacité `opacity` et de flux `flow`.
    @inline(__always)
    /// `ceiling` : couverture avant le grain (nil : la même que `coverage`), qui fixe le plafond.
    public static func accumulate(_ m: inout SIMD4<Float>, coverage: Float, opacity: Float, flow: Float, secondary: Bool,
                                  ceiling: Float? = nil) {
        let a = coverage * opacity
        let cap = (ceiling ?? coverage) * opacity
        let f = a * flow
        if secondary {
            m.z += f * (1 - m.z)
            m.w = max(m.w, cap)
        } else {
            m.x += f * (1 - m.x)
            m.y = max(m.y, cap)
        }
    }

    /// Couleur du trait en ce texel quand chaque tampon a la sienne (`StrokeStyle.varyingColor`), à appeler avant
    /// `accumulate` avec le masque d'avant le tampon (principal seulement). Le tampon remplace la couleur en proportion de
    /// ce qu'il ajoute au masque, et au moins de sa propre opacité × flux : sur un texel vierge il la pose telle quelle,
    /// sur un glacis déjà plein il la recouvre selon sa force (une variation de couleur reste visible).
    @inline(__always)
    public static func depositColor(_ c: inout SIMD3<Float>, mask m: SIMD4<Float>, coverage: Float, opacity: Float, flow: Float,
                                    color: SIMD3<Float>) {
        let f = coverage * opacity * flow
        guard f > 0 else { return }
        let added = f * (1 - m.x)
        let w = min(1, max(added / max(m.x + added, 1e-6), f))
        c = w >= 1 ? color : c + (color - c) * w
    }

    /// Opacité finale du trait en ce texel, dans l'ordre de ProCraft : bords humides, grain texturé (`grain` : sa valeur
    /// en ce texel), puis pinceau secondaire.
    @inline(__always)
    public static func alpha(_ m: SIMD4<Float>, style: StrokeStyle, grain g: Float? = nil) -> Float {
        var p = wetEdged(style.capsPrimary ? min(m.x, m.y) : m.x, amount: style.wetEdges)
        if let grain = style.grain, let g, p > 0 {
            let laid = p
            p = grain.mode.grainCombine(p, g, depth: grain.depth)
            if style.dual == nil { p = riseHeld(p, laid: laid) }
        }
        guard let dual = style.dual else { return p }
        let s = style.capsSecondary ? min(m.z, m.w) : m.z
        return dual.combine(p, s)
    }

    /// Un grain qui relève la couverture ne la relève pleinement qu'à partir de 1/63,75 de peinture posée (ProCraft
    /// `rise_held`) : là où rien n'a été posé, rien n'apparaît.
    @inline(__always)
    public static func riseHeld(_ x: Float, laid: Float) -> Float {
        guard x > laid else { return x }
        return laid + min(laid / 0.015686275, 1) * (x - laid)
    }

    /// Bords humides, d'après ProCraft (`pooled_over`, MIT, voir NOTICE.md) : la peinture « s'accumule » au bord du trait.
    /// L'opacité accumulée `a` passe par 1 − |sin(4,5 a) / (4,5 a)| : vers 0,7 (le bord adouci d'un trait) elle devient
    /// pleine, alors qu'un trait plein retombe à 0,78. Le bord ressort plus foncé que le centre, comme une aquarelle
    /// qui sèche. `amount` mélange cet effet à l'opacité d'origine.
    @inline(__always)
    public static func wetEdged(_ a: Float, amount: Float) -> Float {
        guard amount > 0, a > 0 else { return a }
        let x = 4.5 * a
        let pooled: Float
        if x < 0.5 {
            let x2 = x * x
            pooled = x2 * (1.0 / 6 - x2 / 120 + x2 * x2 / 5040)
        } else {
            pooled = 1 - abs(sin(x) / x)
        }
        return min(1, max(0, a + min(1, amount) * (pooled - a)))
    }

    /// Pixel du calque (RGBA linéaire prémultiplié) : l'original d'avant le trait, avec le trait posé d'opacité `alpha`,
    /// de la couleur du style ou de `color` (couleur du texel, pinceau à couleur variable).
    @inline(__always)
    public static func composite(_ original: SIMD4<Float>, alpha: Float, style: StrokeStyle, space: BlendSpace,
                                 alphaLock: Bool, color texel: SIMD3<Float>? = nil) -> SIMD4<Float> {
        guard alpha > 0 else { return original }
        var dst = original
        switch style.mode {
        case .erase:
            dst *= 1 - alpha
        case .paint:
            let rgb = texel ?? style.color
            if style.multiply {
                SphericalRasterizer.blendMultiply(rgb, coverage: alpha, into: &dst, perceptual: space == .perceptual)
                break
            }
            let color = SIMD4<Float>(rgb.x, rgb.y, rgb.z, 1)
            switch space {
            case .linear: SphericalRasterizer.blend(color, coverage: alpha, into: &dst)
            case .perceptual: SphericalRasterizer.blendPerceptual(color, coverage: alpha, into: &dst)
            }
        }
        guard alphaLock else { return dst }
        if original.w > 0, dst.w > 0 {
            let rgb = SIMD3<Float>(dst.x, dst.y, dst.z) / dst.w * original.w
            return SIMD4<Float>(rgb.x, rgb.y, rgb.z, original.w)
        }
        return original
    }
}
