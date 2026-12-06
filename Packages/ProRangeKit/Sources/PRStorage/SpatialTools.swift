import Foundation
import PRCore
import simd

/// Lecture bilinéaire d'un calque en n'importe quelle direction (longitude bouclée, latitude bornée).
/// Garde les tuiles décodées en cache : à utiliser sur un calque qui ne change pas pendant la lecture (instantané).
public final class LayerSampler {
    public let layer: TiledLayer
    private var cache: [TileCoord: [SIMD4<Float>]] = [:]
    private let zeroTile = [SIMD4<Float>](repeating: .zero, count: TileSize.pixelCount)
    // Dernière tuile lue : les accès successifs tombent presque toujours dans la même.
    private var lastCoord = TileCoord(x: -1, y: -1)
    private var lastTile: [SIMD4<Float>] = []

    public init(_ layer: TiledLayer) {
        self.layer = layer
    }

    /// Décode d'avance ces tuiles, en parallèle (lecture seule du calque). À faire avant de partager le lecteur entre fils
    /// avec `copy`.
    public func prefetch(_ coords: some Sequence<TileCoord>) {
        let missing = Array(Set(coords).filter { cache[$0] == nil })
        guard !missing.isEmpty else { return }
        let source = layer
        let zero = zeroTile
        var decoded = [[SIMD4<Float>]](repeating: [], count: missing.count)
        decoded.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: missing.count) { i in
                out[i] = source.isStored(missing[i]) ? source.tileFloatPixels(missing[i]) : zero
            }
        }
        for (i, coord) in missing.enumerated() { cache[coord] = decoded[i] }
    }

    /// Lecteur indépendant qui partage les tuiles déjà décodées (copie à la demande) : un par fil de calcul.
    public func copy() -> LayerSampler {
        let other = LayerSampler(layer)
        other.cache = cache
        return other
    }

    public func texel(_ x: Int, _ y: Int) -> SIMD4<Float> {
        let w = layer.width
        let xx = ((x % w) + w) % w
        let yy = min(layer.height - 1, max(0, y))
        let coord = TileCoord.containing(x: xx, y: yy)
        if coord != lastCoord {
            if let cached = cache[coord] {
                lastTile = cached
            } else {
                lastTile = layer.isStored(coord) ? layer.tileFloatPixels(coord) : zeroTile
                cache[coord] = lastTile
            }
            lastCoord = coord
        }
        return lastTile[(yy % TileSize.side) * TileSize.side + xx % TileSize.side]
    }

    /// Valeur bilinéaire en coordonnées pixel continues (centre du texel (x, y) = (x + 0,5, y + 0,5)).
    public func sample(pixel p: SIMD2<Double>) -> SIMD4<Float> {
        let fx = p.x - 0.5
        let fy = p.y - 0.5
        let x0 = Int(floor(fx))
        let y0 = Int(floor(fy))
        let tx = Float(fx - Double(x0))
        let ty = Float(fy - Double(y0))
        let top = texel(x0, y0) * (1 - tx) + texel(x0 + 1, y0) * tx
        let bottom = texel(x0, y0 + 1) * (1 - tx) + texel(x0 + 1, y0 + 1) * tx
        return top * (1 - ty) + bottom * ty
    }

    public func sample(direction d: Vec3) -> SIMD4<Float> {
        sample(pixel: Equirect.pixel(from: d, width: layer.width, height: layer.height))
    }
}

extension TiledLayer {
    // MARK: - Remplissage (ColorDrop)

    /// Remplit la zone connexe autour de `seed` dont les pixels ressemblent à celui de départ (écart encodé ≤ `threshold`, alpha compris).
    /// Voisinage : 4 voisins, longitude bouclée, et à travers les pôles (première et dernière rangées).
    /// `reference` : calque dont les contours guident la zone (calque de référence), au lieu de ce calque.
    /// Renvoie les tuiles modifiées (enregistrées dans l'opération en cours s'il y en a une).
    @discardableResult
    public func floodFill(from seed: Vec3, color: SIMD4<Float>, threshold: Float, space: BlendSpace,
                          reference: TiledLayer? = nil) -> Set<TileCoord> {
        let filled = (reference ?? self).floodMask(from: seed, threshold: threshold)
        let dab = SphericalDab(center: [0, 0, -1], radius: 1, hardness: 1, color: color)
        return applyMask(filled) { pixel in SphericalRasterizer.apply(dab, coverage: 1, to: &pixel, space: space) }
    }

    /// Zone connexe autour de `seed` (un booléen par pixel, ligne par ligne) : sert au remplissage et à la sélection automatique.
    public func floodMask(from seed: Vec3, threshold: Float) -> [Bool] {
        let w = width, h = height
        let sampler = LayerSampler(self)
        let start = Equirect.pixel(from: seed, width: w, height: h)
        let sx = min(w - 1, max(0, Int(start.x)))
        let sy = min(h - 1, max(0, Int(start.y)))
        func key(_ p: SIMD4<Float>) -> SIMD4<Float> {
            guard p.w > 0 else { return .zero }
            let e = ColorTransfer.toEncoded(SIMD3<Float>(p.x, p.y, p.z) / p.w)
            return SIMD4<Float>(e.x, e.y, e.z, p.w)
        }
        let reference = key(sampler.texel(sx, sy))
        func matches(_ x: Int, _ y: Int) -> Bool {
            let d = key(sampler.texel(x, y)) - reference
            return max(max(abs(d.x), abs(d.y)), max(abs(d.z), abs(d.w))) <= threshold
        }

        var filled = [Bool](repeating: false, count: w * h)
        var stack = [(sx, sy)]
        // Remplissage par segments horizontaux (scanline), avec bouclage sur la couture.
        while let (x, y) = stack.popLast() {
            if filled[y * w + x] || !matches(x, y) { continue }
            var left = x
            var count = 1
            while count < w {
                let next = (left - 1 + w) % w
                if filled[y * w + next] || !matches(next, y) { break }
                left = next
                count += 1
            }
            var right = x
            while count < w {
                let next = (right + 1) % w
                if filled[y * w + next] || !matches(next, y) { break }
                right = next
                count += 1
            }
            var cx = left
            for _ in 0..<count {
                filled[y * w + cx] = true
                for ny in [y - 1, y + 1] {
                    if ny >= 0 && ny < h {
                        if !filled[ny * w + cx] { stack.append((cx, ny)) }
                    } else {
                        // À travers le pôle : même rangée, longitude opposée.
                        let opposite = (cx + w / 2) % w
                        if !filled[y * w + opposite] { stack.append((opposite, y)) }
                    }
                }
                cx = (cx + 1) % w
            }
        }
        return filled
    }

    // MARK: - Dégradé

    /// Peint un dégradé de `from` vers `to` (couleurs droites linéaires, alpha = opacité) sur tout le calque.
    @discardableResult
    public func applyGradient(_ gradient: SphericalGradient, from: SIMD4<Float>, to: SIMD4<Float>,
                              space: BlendSpace) -> Set<TileCoord> {
        var touched = Set<TileCoord>()
        let side = TileSize.side
        let geometry = geometry
        let width = width, height = height
        // Une rangée de tuiles à la fois : calcul en parallèle (lecture seule du calque), écriture séquentielle.
        for ty in 0..<tilesDown {
            let coords = (0..<tilesAcross).map { TileCoord(x: $0, y: ty) }
            let sources = coords.map { tileFloatPixels($0) }
            var results = [[SIMD4<Float>]](repeating: [], count: coords.count)
            results.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: coords.count) { i in
                    var pixels = sources[i]
                    let coord = coords[i]
                    for y in 0..<side {
                        for x in 0..<side {
                            let gx = coord.x * side + x, gy = coord.y * side + y
                            guard gx < width, gy < height else { continue }
                            let t = Float(gradient.parameter(at: geometry.direction(x: gx, y: gy)))
                            let dab = SphericalDab(center: [0, 0, -1], radius: 1, hardness: 1, color: from + (to - from) * t)
                            SphericalRasterizer.apply(dab, coverage: 1, to: &pixels[y * side + x], space: space)
                        }
                    }
                    out[i] = pixels
                }
            }
            for (i, coord) in coords.enumerated() {
                replaceTile(coord, withPixels: results[i])
                touched.insert(coord)
            }
        }
        return touched
    }

    // MARK: - Doigt et clonage

    /// Doigt : chaque texel du dab reçoit la couleur transportée depuis le dab précédent (rotation `previous` → `dab.center`),
    /// mélangée selon `strength` × couverture. Lit l'état courant du calque : la couleur s'étale le long du trait.
    /// `blur` (0 à 1) : la couleur reprise est la moyenne d'un disque autour du point source, de rayon `blur` × la moitié
    /// du rayon du dab (la peinture se fond au lieu de garder ses détails, comme le flou du doigt de ProCraft).
    /// `keepCoverage` : le doigt déplace la couleur sans jamais rendre la peinture plus transparente qu'elle n'était
    /// (tirer du vide sur de la peinture ne l'efface pas).
    @discardableResult
    public func smudge(_ dab: SphericalDab, from previous: Vec3, strength: Float, blur: Float = 0,
                       keepCoverage: Bool = false) -> Set<TileCoord> {
        let back = Sphere.rotation(from: dab.center, to: previous)
        let reach = Double(min(1, max(0, blur))) * dab.radius * 0.5
        let taps: [SIMD2<Double>] = reach > 0
            ? [.zero] + (0..<6).map { k -> SIMD2<Double> in
                let angle = Double(k) * .pi / 3
                return [cos(angle) * reach, sin(angle) * reach]
            }
            : [.zero]
        return transfer(dab, source: LayerSampler(self), sourceCenter: previous, sourceMargin: reach,
                        sample: { sampler, d, _ in
            let source = back * d
            guard taps.count > 1 else { return sampler.sample(direction: source) }
            let frame = TangentFrame(center: source)
            let sum = taps.reduce(SIMD4<Float>.zero) { $0 + sampler.sample(direction: frame.unproject($1)) }
            return sum / Float(taps.count)
        }) { dst, src, a in
            let mixed = dst + (src - dst) * (a * strength)
            guard keepCoverage, mixed.w < dst.w else { return mixed }
            // Même couleur, couverture d'avant (prémultiplié : on remet à l'échelle).
            guard mixed.w > 1e-6 else { return dst }
            let rgb = SIMD3(mixed.x, mixed.y, mixed.z) * (dst.w / mixed.w)
            return SIMD4(rgb.x, rgb.y, rgb.z, dst.w)
        }
    }

    /// Clonage : chaque texel du dab reçoit la couleur de `source` lue à travers `rotation` (direction peinte → direction source).
    @discardableResult
    public func clone(_ dab: SphericalDab, from source: LayerSampler, rotation: simd_double3x3) -> Set<TileCoord> {
        transfer(dab, source: source, sourceCenter: rotation * dab.center,
                 sample: { sampler, d, _ in sampler.sample(direction: rotation * d) }) { dst, src, a in
            let sa = a * dab.color.w
            return src * sa + dst * (1 - sa)
        }
    }

    // MARK: - Liquify

    /// Déforme localement les pixels sous le dab (lit l'état courant, donc les déformations s'accumulent le long du trait).
    /// La couverture du dab (dureté comprise) sert de fondu : aucun déplacement au bord, donc pas de couture visible.
    @discardableResult
    public func liquify(_ dab: SphericalDab, mode: LiquifyMode, from previous: Vec3, strength: Float) -> Set<TileCoord> {
        let center = dab.center
        let frame = TangentFrame(center: center)
        let stepAxis = simd_cross(center, previous)
        let stepAngle = Sphere.angle(center, previous)
        let k = Double(strength)
        return transfer(dab, map: { d, a in
            let w = Double(a) * k
            switch mode {
            case .push:
                // Le contenu est poussé dans le sens du trait : on lit en arrière, vers le dab précédent.
                guard simd_length(stepAxis) > 1e-12 else { return d }
                return simd_double3x3(simd_quatd(angle: stepAngle * w, axis: simd_normalize(stepAxis))) * d
            case .twirl:
                return simd_double3x3(simd_quatd(angle: 0.5 * w, axis: center)) * d
            case .pinch:
                return frame.unproject(frame.project(d) * (1 + 0.5 * w))
            case .expand:
                return frame.unproject(frame.project(d) * (1 - 0.5 * w))
            }
        })
    }

    /// Variante de `transfer` pour les déformations : le texel prend la valeur lue à la direction source donnée par `map`.
    private func transfer(_ dab: SphericalDab, map: (Vec3, Float) -> Vec3) -> Set<TileCoord> {
        transfer(dab, source: LayerSampler(self), sourceCenter: dab.center,
                 sample: { sampler, d, a in sampler.sample(direction: map(d, a)) }) { _, src, _ in src }
    }

    // MARK: - Pose d'une image (texte, image plate)

    /// Pose une image plate (RGBA linéaire prémultiplié, lignes de haut en bas) comme une photo tenue face à `center` :
    /// projection rectiligne, largeur angulaire `angularWidth`, rotation `roll` dans le plan. Composée par-dessus le calque.
    @discardableResult
    public func placeImage(_ pixels: [SIMD4<Float>], width imageWidth: Int, height imageHeight: Int,
                           center: Vec3, angularWidth: Double, roll: Double = 0) -> Set<TileCoord> {
        let frame = TangentFrame(center: center)
        let halfW = tan(min(angularWidth, 2.8) / 2)
        let halfH = halfW * Double(imageHeight) / Double(imageWidth)
        let reach = atan((halfW * halfW + halfH * halfH).squareRoot()) + geometry.pixelAngle
        let span = EquirectSpan(center: frame.center, radius: reach, width: width, height: height)
        func image(_ x: Int, _ y: Int) -> SIMD4<Float> {
            pixels[min(imageHeight - 1, max(0, y)) * imageWidth + min(imageWidth - 1, max(0, x))]
        }
        var updates: [TileCoord: [(index: Int, value: SIMD4<Float>)]] = [:]
        let reader = LayerSampler(self)
        for y in span.rows {
            for columns in span.columns {
                for x in columns {
                    guard let g = frame.gnomonic(geometry.direction(x: x, y: y)) else { continue }
                    let gx = g.x * cos(-roll) - g.y * sin(-roll)
                    let gy = g.x * sin(-roll) + g.y * cos(-roll)
                    let u = (gx / halfW + 1) / 2 * Double(imageWidth) - 0.5
                    let v = (1 - gy / halfH) / 2 * Double(imageHeight) - 0.5
                    guard u > -1, v > -1, u < Double(imageWidth), v < Double(imageHeight) else { continue }
                    let x0 = Int(floor(u)), y0 = Int(floor(v))
                    let tx = Float(u - Double(x0)), ty = Float(v - Double(y0))
                    // Hors de l'image : transparent (bord antialiasé).
                    func at(_ ix: Int, _ iy: Int) -> SIMD4<Float> {
                        (ix < 0 || iy < 0 || ix >= imageWidth || iy >= imageHeight) ? .zero : image(ix, iy)
                    }
                    let top = at(x0, y0) * (1 - tx) + at(x0 + 1, y0) * tx
                    let bottom = at(x0, y0 + 1) * (1 - tx) + at(x0 + 1, y0 + 1) * tx
                    let src = top * (1 - ty) + bottom * ty
                    guard src.w > 0 else { continue }
                    let dst = reader.texel(x, y)
                    let coord = TileCoord.containing(x: x, y: y)
                    updates[coord, default: []].append(((y % TileSize.side) * TileSize.side + x % TileSize.side, src + dst * (1 - src.w)))
                }
            }
        }
        for (coord, changes) in updates {
            var tile = tileFloatPixels(coord)
            for change in changes { tile[change.index] = change.value }
            replaceTile(coord, withPixels: tile)
        }
        return Set(updates.keys)
    }

    /// Calcule d'abord toutes les nouvelles valeurs (lecture), puis écrit : un dab ne lit jamais ce qu'il vient d'écrire.
    /// Le calcul est réparti par bandes de rangées sur tous les cœurs : chaque bande a ses lecteurs (copies de `source`
    /// et du lecteur de ce calque, tuiles décodées d'avance et partagées), l'écriture reste sur le fil appelant.
    /// `sample` lit la couleur source du texel de direction d avec le lecteur donné ; `sourceCenter` et `sourceMargin`
    /// situent la zone lue (pour décoder ses tuiles d'avance).
    private func transfer(_ dab: SphericalDab, source: LayerSampler, sourceCenter: Vec3, sourceMargin: Double = 0,
                          sample: (LayerSampler, Vec3, Float) -> SIMD4<Float>,
                          blend: (SIMD4<Float>, SIMD4<Float>, Float) -> SIMD4<Float>) -> Set<TileCoord> {
        let evaluator = DabEvaluator(dab, pixelAngle: geometry.pixelAngle)
        let span = evaluator.span(in: geometry)
        let geometry = geometry
        let side = TileSize.side
        // Lecteur de l'état d'avant le dab : la source elle-même si elle lit ce calque (doigt, liquéfier).
        let sharesSource = source.layer === self
        let reader = sharesSource ? source : LayerSampler(self)
        let sourceSpan = EquirectSpan(center: sourceCenter, radius: evaluator.reach + sourceMargin, width: width, height: height)
        reader.prefetch(Self.spanTiles(span))
        source.prefetch(Self.spanTiles(sourceSpan))
        let rows = Array(span.rows)
        let bands = max(1, min(rows.count / 16, ProcessInfo.processInfo.activeProcessorCount))
        typealias Change = (coord: TileCoord, index: Int, value: SIMD4<Float>)
        var results = [[Change]](repeating: [], count: bands)
        results.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: bands) { band in
                let localReader = reader.copy()
                let localSource = sharesSource ? localReader : source.copy()
                var changes: [Change] = []
                for y in rows[(rows.count * band / bands)..<(rows.count * (band + 1) / bands)] {
                    for columns in span.columns {
                        for x in columns {
                            let d = geometry.direction(x: x, y: y)
                            let a = evaluator.coverage(at: d)
                            guard a > 0 else { continue }
                            let value = blend(localReader.texel(x, y), sample(localSource, d, a), a)
                            changes.append((TileCoord.containing(x: x, y: y), (y % side) * side + x % side, value))
                        }
                    }
                }
                out[band] = changes
            }
        }
        var updates: [TileCoord: [(index: Int, value: SIMD4<Float>)]] = [:]
        for band in results {
            for change in band { updates[change.coord, default: []].append((change.index, change.value)) }
        }
        for (coord, changes) in updates {
            var pixels = tileFloatPixels(coord)
            for change in changes { pixels[change.index] = change.value }
            replaceTile(coord, withPixels: pixels)
        }
        return Set(updates.keys)
    }

    /// Tuiles couvertes par une zone équirectangulaire.
    private static func spanTiles(_ span: EquirectSpan) -> Set<TileCoord> {
        let side = TileSize.side
        var tiles = Set<TileCoord>()
        for ty in (span.rows.lowerBound / side)...(span.rows.upperBound / side) {
            for columns in span.columns {
                for tx in (columns.lowerBound / side)...(columns.upperBound / side) { tiles.insert(TileCoord(x: tx, y: ty)) }
            }
        }
        return tiles
    }

    // MARK: - Rotation (référence CPU)

    /// Tourne tout le contenu : le texel de direction d prend la valeur de la source en Rᵀ·d (bilinéaire).
    /// Référence pour le kernel GPU ; lent sur une grande toile.
    @discardableResult
    public func rotateContent(_ rotation: simd_double3x3) -> Set<TileCoord> {
        let source = LayerSampler(duplicate())
        let inverse = rotation.transpose
        var touched = Set<TileCoord>()
        let side = TileSize.side
        for ty in 0..<tilesDown {
            for tx in 0..<tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                var pixels = [SIMD4<Float>](repeating: .zero, count: TileSize.pixelCount)
                for y in 0..<side {
                    for x in 0..<side {
                        let gx = tx * side + x, gy = ty * side + y
                        guard gx < width, gy < height else { continue }
                        pixels[y * side + x] = source.sample(direction: inverse * geometry.direction(x: gx, y: gy))
                    }
                }
                if isStored(coord) || pixels.contains(where: { $0.w > 0 || $0.x != 0 }) {
                    replaceTile(coord, withPixels: pixels)
                    touched.insert(coord)
                }
            }
        }
        return touched
    }

    /// Applique `edit` aux pixels marqués dans un masque plein-calque (une valeur par pixel).
    private func applyMask(_ mask: [Bool], _ edit: (inout SIMD4<Float>) -> Void) -> Set<TileCoord> {
        var touched = Set<TileCoord>()
        let side = TileSize.side
        for ty in 0..<tilesDown {
            for tx in 0..<tilesAcross {
                var any = false
                outer: for y in (ty * side)..<min(height, ty * side + side) {
                    for x in (tx * side)..<min(width, tx * side + side) where mask[y * width + x] {
                        any = true
                        break outer
                    }
                }
                guard any else { continue }
                let coord = TileCoord(x: tx, y: ty)
                var pixels = tileFloatPixels(coord)
                for y in 0..<side {
                    for x in 0..<side {
                        let gx = tx * side + x, gy = ty * side + y
                        if gx < width, gy < height, mask[gy * width + gx] { edit(&pixels[y * side + x]) }
                    }
                }
                replaceTile(coord, withPixels: pixels)
                touched.insert(coord)
            }
        }
        return touched
    }
}
