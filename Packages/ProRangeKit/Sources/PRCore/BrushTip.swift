import Foundation
import simd

/// Image en niveaux de gris (carrée, valeurs dans [0, 1], blanc = peinture) : forme ou grain d'un pinceau.
/// Immuable, partagée par référence entre les réglages, les dabs et le cache de textures GPU.
public final class BrushTexture: Sendable, Hashable {
    public let name: String
    public let size: Int
    /// Lignes de haut en bas.
    public let values: [Float]
    /// Pyramide de réductions (mipmaps) : niveau 0 = `values`, puis moyenne de blocs 2 × 2 (côté divisé par deux, arrondi
    /// en dessous) jusqu'à 1 texel. Envoyée telle quelle au GPU : le CPU et le GPU filtrent les mêmes données.
    /// Sans elle, une image de 500 texels lue sur un tampon de 20 pixels scintille (bords hérissés, grain moucheté).
    public let levels: [[Float]]
    public let levelSizes: [Int]

    public init(name: String, size: Int, values: [Float]) {
        precondition(size > 0 && values.count == size * size)
        self.name = name
        self.size = size
        self.values = values
        var levels = [values]
        var sizes = [size]
        while sizes.last! > 1 {
            let n = sizes.last!, m = n / 2
            let src = levels.last!
            var dst = [Float](repeating: 0, count: m * m)
            for y in 0..<m {
                for x in 0..<m {
                    let i = 2 * y * n + 2 * x
                    dst[y * m + x] = (src[i] + src[i + 1] + src[i + n] + src[i + n + 1]) * 0.25
                }
            }
            levels.append(dst)
            sizes.append(m)
        }
        self.levels = levels
        levelSizes = sizes
    }

    public static func == (a: BrushTexture, b: BrushTexture) -> Bool { a === b }
    public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    /// Bilinéaire, coordonnées normalisées (centre du texel i en (i + 0,5) / taille) ; répétée si `wrap`, bornée sinon.
    /// Même convention que l'échantillonneur Metal.
    public func sample(_ u: Double, _ v: Double, wrap: Bool) -> Float {
        Self.bilinear(values, size, u, v, wrap)
    }

    /// Trilinéaire : bilinéaire dans les deux niveaux qui encadrent `lod`, mélangés (comme `level(lod)` en Metal).
    public func sample(_ u: Double, _ v: Double, wrap: Bool, lod: Float) -> Float {
        let top = Float(levels.count - 1)
        let l = min(top, max(0, lod))
        let l0 = Int(l)
        let f = l - Float(l0)
        let a = Self.bilinear(levels[l0], levelSizes[l0], u, v, wrap)
        guard f > 0, l0 + 1 < levels.count else { return a }
        let b = Self.bilinear(levels[l0 + 1], levelSizes[l0 + 1], u, v, wrap)
        return a + (b - a) * f
    }

    private static func bilinear(_ values: [Float], _ size: Int, _ u: Double, _ v: Double, _ wrap: Bool) -> Float {
        let x = u * Double(size) - 0.5
        let y = v * Double(size) - 0.5
        let x0f = floor(x)
        let y0f = floor(y)
        let fx = Float(x - x0f)
        let fy = Float(y - y0f)
        func index(_ i: Int) -> Int {
            wrap ? ((i % size) + size) % size : min(size - 1, max(0, i))
        }
        let x0 = index(Int(x0f)), x1 = index(Int(x0f) + 1)
        let y0 = index(Int(y0f)), y1 = index(Int(y0f) + 1)
        let top = values[y0 * size + x0] * (1 - fx) + values[y0 * size + x1] * fx
        let bottom = values[y1 * size + x0] * (1 - fx) + values[y1 * size + x1] * fx
        return top * (1 - fy) + bottom * fy
    }

    /// Niveau de réduction pour `texelsPerPixel` texels de l'image par pixel de la toile (0 = pleine résolution).
    public static func lod(texelsPerPixel: Double) -> Float {
        Float(max(0, log2(max(1, texelsPerPixel))))
    }

    /// Ramène une image en niveaux de gris quelconque à un carré de côté ≤ `maxSize` (recadrage central, moyenne de blocs),
    /// avec inversion éventuelle (formes noires sur fond blanc).
    public static func make(name: String, gray: [Float], width: Int, height: Int, maxSize: Int = 512, invert: Bool = false) -> BrushTexture {
        let side = min(width, height)
        let x0 = (width - side) / 2
        let y0 = (height - side) / 2
        let size = min(maxSize, side)
        var values = [Float](repeating: 0, count: size * size)
        let scale = Double(side) / Double(size)
        for y in 0..<size {
            let sy0 = Int(Double(y) * scale), sy1 = max(sy0 + 1, Int(Double(y + 1) * scale))
            for x in 0..<size {
                let sx0 = Int(Double(x) * scale), sx1 = max(sx0 + 1, Int(Double(x + 1) * scale))
                var sum: Float = 0
                for sy in sy0..<sy1 {
                    for sx in sx0..<sx1 { sum += gray[(y0 + sy) * width + x0 + sx] }
                }
                let v = min(1, max(0, sum / Float((sy1 - sy0) * (sx1 - sx0))))
                values[y * size + x] = invert ? 1 - v : v
            }
        }
        return BrushTexture(name: name, size: size, values: values)
    }
}

/// Forme et grain d'un dab, avec leur placement.
public struct DabTip: Sendable, Equatable {
    /// Forme étendue sur le carré [-rayon, rayon]² du plan tangent ; nil = rond (dureté).
    public var shape: BrushTexture?
    /// Grain fixé à la sphère (projection triplanaire de la direction) ; nil = pas de grain.
    public var grain: BrushTexture?
    /// Angle de la forme par rapport à l'est local, en radians (sens direct).
    public var rotation: Double
    /// Taille angulaire d'un motif de grain, en radians.
    public var grainScale: Double
    /// Profondeur du grain dans [0, 1] : 0 = sans effet, 1 = la peinture ne passe que sur le blanc du grain.
    public var grainDepth: Double
    /// Forme retournée (miroir horizontal, après la rotation).
    public var flipX: Bool
    /// Rondeur : 1 = forme telle quelle, moins = écrasée dans le sens de sa hauteur.
    public var roundness: Double
    /// Grain mobile : lu dans le repère du tampon (il suit chaque dab), sinon fixé à la sphère.
    public var grainMoving: Bool
    public var grainRotation: Double
    /// Décalage du grain mobile, en motifs.
    public var grainOffset: SIMD2<Double>
    /// Mode de fusion du grain avec la forme (Atelier > Grain > Mode de fusion) ; produit = l'effet classique.
    public var grainBlend: DualBlendMode
    /// Largeur de la forme : 1 = telle quelle, moins = écrasée dans le sens de sa largeur (variation de rondeur horizontale).
    public var width: Double

    public init(shape: BrushTexture? = nil, grain: BrushTexture? = nil, rotation: Double = 0,
                grainScale: Double = 0.05, grainDepth: Double = 1, flipX: Bool = false, roundness: Double = 1,
                grainMoving: Bool = false, grainRotation: Double = 0, grainOffset: SIMD2<Double> = .zero,
                grainBlend: DualBlendMode = .multiply, width: Double = 1) {
        self.grainBlend = grainBlend
        self.width = width
        self.roundness = roundness
        self.grainMoving = grainMoving
        self.grainRotation = grainRotation
        self.grainOffset = grainOffset
        self.shape = shape
        self.grain = grain
        self.rotation = rotation
        self.grainScale = grainScale
        self.grainDepth = grainDepth
        self.flipX = flipX
    }

    /// Valeur du grain. Texturé : dans la direction `d`, mélange des trois projections planes, poids |d|⁴ (sans couture).
    /// Mobile : au point `p` du plan tangent du dab (radians), tourné et décalé.
    public func grainValue(at d: Vec3, local p: SIMD2<Double> = .zero, lod: Float = 0) -> Float {
        guard let grain else { return 1 }
        let s = 1 / grainScale
        if grainMoving {
            let c = cos(grainRotation), sn = sin(grainRotation)
            let u = (p.x * c + p.y * sn) * s + grainOffset.x
            let v = (-p.x * sn + p.y * c) * s + grainOffset.y
            return grain.sample(u, v, wrap: true, lod: lod)
        }
        var w = simd_abs(d)
        w = w * w
        w = w * w
        w /= w.x + w.y + w.z
        let gx = grain.sample(d.y * s, d.z * s, wrap: true, lod: lod)
        let gy = grain.sample(d.x * s, d.z * s, wrap: true, lod: lod)
        let gz = grain.sample(d.x * s, d.y * s, wrap: true, lod: lod)
        return Float(w.x) * gx + Float(w.y) * gy + Float(w.z) * gz
    }

    /// Niveaux de réduction pour une toile dont un pixel couvre `pixelAngle` radians (filtrage amélioré) :
    /// la forme couvre 2 × rayon, un motif de grain `grainScale`.
    public func shapeLOD(radius: Double, pixelAngle: Double) -> Float {
        guard let shape else { return 0 }
        return BrushTexture.lod(texelsPerPixel: Double(shape.size) * pixelAngle / (2 * radius))
    }

    public func grainLOD(pixelAngle: Double) -> Float {
        guard let grain else { return 0 }
        return BrushTexture.lod(texelsPerPixel: Double(grain.size) * pixelAngle / grainScale)
    }

    /// Couverture `base` de la forme combinée au grain `g` : le grain, atténué par la profondeur, est fusionné à la forme.
    /// En produit, c'est `base × (1 − profondeur × (1 − g))` ; en densité linéaire +, le grain creuse la forme (bords cassés).
    @inline(__always)
    public func applyGrain(_ base: Float, _ g: Float) -> Float {
        grainBlend.grainCombine(base, g, depth: Float(grainDepth))
    }

    /// Couverture de la forme au point `p` du plan tangent (radians), pour un rayon donné ; nil si hors du carré.
    public func shapeValue(at p: SIMD2<Double>, radius: Double, lod: Float = 0) -> Float? {
        guard let shape else { return nil }
        let c = cos(rotation), s = sin(rotation)
        let rotatedX = (p.x * c + p.y * s) / radius / max(0.05, width)
        let x = flipX ? -rotatedX : rotatedX
        let y = (-p.x * s + p.y * c) / radius / max(0.05, roundness)
        guard abs(x) <= 1, abs(y) <= 1 else { return 0 }
        return shape.sample((x + 1) / 2, (1 - y) / 2, wrap: false, lod: lod)
    }
}
