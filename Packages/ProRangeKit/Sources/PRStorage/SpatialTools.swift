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

    /// Espace de travail d'un événement (plusieurs dabs) : écrit ces valeurs dans la copie décodée de la tuile, sans
    /// toucher au calque. Les lectures suivantes voient ces valeurs.
    func write(_ coord: TileCoord, _ changes: [(index: Int, value: SIMD4<Float>)]) {
        // Plus aucune autre référence à la tuile : modifiée sur place.
        lastCoord = TileCoord(x: -1, y: -1)
        lastTile = []
        if cache[coord] == nil { cache[coord] = layer.isStored(coord) ? layer.tileFloatPixels(coord) : zeroTile }
        for change in changes { cache[coord]![change.index] = change.value }
    }

    /// Tuile décodée (et modifiée par `write`), nil si elle n'a pas été lue.
    func decoded(_ coord: TileCoord) -> [SIMD4<Float>]? { cache[coord] }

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
    /// Ressemblance décidée d'abord tuile par tuile, en parallèle : une tuile vide ou d'une couleur l'est d'un coup, seules les
    /// tuiles détaillées sont lues pixel par pixel. Puis remplissage par travées (une graine par suite de pixels à remplir des
    /// rangées voisines). Même zone que pixel par pixel (référence dans les tests).
    public func floodMask(from seed: Vec3, threshold: Float) -> [Bool] {
        let w = width, h = height
        let start = Equirect.pixel(from: seed, width: w, height: h)
        let sx = min(w - 1, max(0, Int(start.x)))
        let sy = min(h - 1, max(0, Int(start.y)))
        let side = TileSize.side
        let across = tilesAcross
        let count = across * tilesDown
        @Sendable func key(_ p: SIMD4<Float>) -> SIMD4<Float> {
            guard p.w > 0 else { return .zero }
            let e = ColorTransfer.toEncoded(SIMD3<Float>(p.x, p.y, p.z) / p.w)
            return SIMD4<Float>(e.x, e.y, e.z, p.w)
        }
        let referencePixel = pixel(x: sx, y: sy)
        let reference = key(referencePixel)
        @Sendable func matches(_ p: SIMD4<Float>) -> Bool {
            let d = key(p) - reference
            return max(max(abs(d.x), abs(d.y)), max(abs(d.z), abs(d.w))) <= threshold
        }
        // Réponses connues d'avance (même résultat, sans puissances) : pixel transparent, pixel égal à celui de la graine.
        let transparentMatches = matches(.zero)
        let referenceMatches = matches(referencePixel)
        @Sendable func resembles(_ p: SIMD4<Float>) -> Bool {
            if p.w <= 0 { return transparentMatches }
            if p == referencePixel { return referenceMatches }
            return matches(p)
        }
        // 0 : ne ressemble pas, 1 : ressemble, pas encore rempli, 2 : rempli.
        var state = [UInt8](repeating: 0, count: w * h)
        state.withUnsafeMutableBufferPointer { out in
            let base = out.baseAddress!
            DispatchQueue.concurrentPerform(iterations: count) { t in
                let coord = TileCoord(x: t % across, y: t / across)
                let x0 = coord.x * side, y0 = coord.y * side
                let x1 = min(w, x0 + side), y1 = min(h, y0 + side)
                let constant: SIMD4<Float>? = isStored(coord) ? uniformPixel(at: coord) : SIMD4<Float>.zero
                if let constant {
                    guard matches(constant) else { return }
                    for y in y0..<y1 { (base + y * w + x0).update(repeating: 1, count: x1 - x0) }
                    return
                }
                let pixels = tileFloatPixels(coord)
                for y in y0..<y1 {
                    for x in x0..<x1 where resembles(pixels[(y - y0) * side + x - x0]) { base[y * w + x] = 1 }
                }
            }
        }
        state.withUnsafeMutableBufferPointer { s in
            var seeds = [(sx, sy)]
            // Une graine par suite de pixels à remplir parmi `length` pixels de la rangée `row`, depuis `from` (bouclé).
            func seed(row: Int, from: Int, length: Int) {
                var inRun = false
                var x = from
                for _ in 0..<length {
                    if s[row * w + x] == 1 {
                        if !inRun { seeds.append((x, row)) }
                        inRun = true
                    } else {
                        inRun = false
                    }
                    x = x == w - 1 ? 0 : x + 1
                }
            }
            while let (x, y) = seeds.popLast() {
                let row = y * w
                guard s[row + x] == 1 else { continue }
                // Travée horizontale, avec bouclage sur la couture (au plus une rangée entière).
                var left = x
                var length = 1
                while length < w {
                    let next = left == 0 ? w - 1 : left - 1
                    guard s[row + next] == 1 else { break }
                    left = next
                    length += 1
                }
                var right = x
                while length < w {
                    let next = right == w - 1 ? 0 : right + 1
                    guard s[row + next] == 1 else { break }
                    right = next
                    length += 1
                }
                var cx = left
                for _ in 0..<length {
                    s[row + cx] = 2
                    cx = cx == w - 1 ? 0 : cx + 1
                }
                // Rangées voisines ; à travers le pôle : même rangée, longitude opposée.
                if y > 0 { seed(row: y - 1, from: left, length: length) } else { seed(row: y, from: (left + w / 2) % w, length: length) }
                if y < h - 1 { seed(row: y + 1, from: left, length: length) } else { seed(row: y, from: (left + w / 2) % w, length: length) }
            }
        }
        // Zone rendue en booléens, une rangée par tâche (8K : 33 millions de pixels).
        return [Bool](unsafeUninitializedCapacity: w * h) { out, count in
            let target = out.baseAddress!
            state.withUnsafeBufferPointer { s in
                let source = s.baseAddress!
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in (y * w)..<((y + 1) * w) { (target + x).initialize(to: source[x] == 2) }
                }
            }
            count = w * h
        }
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

    /// Clonage de tous les dabs d'un événement, l'un après l'autre, sur une copie décodée des tuiles : chaque tuile
    /// touchée est décodée puis réencodée une seule fois (au lieu d'une fois par dab).
    @discardableResult
    public func clone(_ dabs: [SphericalDab], from source: LayerSampler, rotation: simd_double3x3) -> Set<TileCoord> {
        let workspace = LayerSampler(self)
        var touched = Set<TileCoord>()
        for dab in dabs {
            touched.formUnion(transfer(dab, source: source, sourceCenter: rotation * dab.center, workspace: workspace,
                                       sample: { sampler, d, _ in sampler.sample(direction: rotation * d) }) { dst, src, a in
                let sa = a * dab.color.w
                return src * sa + dst * (1 - sa)
            })
        }
        commit(workspace, touched)
        return touched
    }

    // MARK: - Liquify

    /// Déforme localement les pixels sous le dab (lit l'état courant, donc les déformations s'accumulent le long du trait).
    /// La couverture du dab (dureté comprise) sert de fondu : aucun déplacement au bord, donc pas de couture visible.
    @discardableResult
    public func liquify(_ dab: SphericalDab, mode: LiquifyMode, from previous: Vec3, strength: Float) -> Set<TileCoord> {
        transfer(dab, map: Self.liquifyMap(dab, mode: mode, from: previous, strength: strength))
    }

    /// Déformation de tous les dabs d'un événement, l'un après l'autre (chacun lit l'état laissé par le précédent), sur une
    /// copie décodée des tuiles : chaque tuile touchée est décodée puis réencodée une seule fois.
    @discardableResult
    public func liquify(_ steps: [(dab: SphericalDab, previous: Vec3)], mode: LiquifyMode, strength: Float) -> Set<TileCoord> {
        let workspace = LayerSampler(self)
        var touched = Set<TileCoord>()
        for step in steps {
            let map = Self.liquifyMap(step.dab, mode: mode, from: step.previous, strength: strength)
            touched.formUnion(transfer(step.dab, source: workspace, sourceCenter: step.dab.center, workspace: workspace,
                                       sample: { sampler, d, a in sampler.sample(direction: map(d, a)) }) { _, src, _ in src })
        }
        commit(workspace, touched)
        return touched
    }

    /// Direction source d'un texel déformé (couverture `a` du dab), pour un dab de déformation.
    private static func liquifyMap(_ dab: SphericalDab, mode: LiquifyMode, from previous: Vec3,
                                   strength: Float) -> (Vec3, Float) -> Vec3 {
        let center = dab.center
        let frame = TangentFrame(center: center)
        let stepAxis = simd_cross(center, previous)
        let stepAngle = Sphere.angle(center, previous)
        let k = Double(strength)
        return { d, a in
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
        }
    }

    /// Range dans le calque les tuiles modifiées dans l'espace de travail (réencodées une fois chacune).
    private func commit(_ workspace: LayerSampler, _ tiles: Set<TileCoord>) {
        for coord in tiles.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) {
            if let pixels = workspace.decoded(coord) { replaceTile(coord, withPixels: pixels) }
        }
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
                          workspace: LayerSampler? = nil,
                          sample: (LayerSampler, Vec3, Float) -> SIMD4<Float>,
                          blend: (SIMD4<Float>, SIMD4<Float>, Float) -> SIMD4<Float>) -> Set<TileCoord> {
        let evaluator = DabEvaluator(dab, pixelAngle: geometry.pixelAngle)
        let span = evaluator.span(in: geometry)
        let geometry = geometry
        let side = TileSize.side
        // Lecteur de l'état d'avant le dab : l'espace de travail de l'événement s'il y en a un, sinon la source elle-même
        // si elle lit ce calque (doigt, liquéfier).
        let sharesSource = source.layer === self
        let reader = workspace ?? (sharesSource ? source : LayerSampler(self))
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
        if let workspace {
            // Dabs suivants de l'événement : ils liront ces valeurs ; le calque est écrit une fois à la fin.
            for (coord, changes) in updates { workspace.write(coord, changes) }
            return Set(updates.keys)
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
    /// Applique `edit` aux pixels du masque. Une rangée de tuiles à la fois : calcul en parallèle (lecture seule du calque),
    /// écriture ensuite. Une tuile vide ou d'une couleur entièrement couverte reste d'une couleur, sans calcul pixel par pixel
    /// (même contenu : tous ses pixels donneraient la même valeur).
    private func applyMask(_ mask: [Bool], _ edit: (inout SIMD4<Float>) -> Void) -> Set<TileCoord> {
        var touched = Set<TileCoord>()
        let side = TileSize.side
        let w = width, h = height
        let across = tilesAcross
        enum TileResult { case untouched, uniform(SIMD4<Float>), bytes([UInt8]) }
        let format = format
        let bytesPerTile = format.bytesPerTile
        // `edit` ne dépend que du pixel : un pixel transparent donne toujours le même résultat, calculé une fois.
        var transparent = SIMD4<Float>.zero
        edit(&transparent)
        let transparentResult = transparent
        for ty in 0..<tilesDown {
            var results = [TileResult](repeating: .untouched, count: across)
            results.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: across) { tx in
                    let coord = TileCoord(x: tx, y: ty)
                    let x0 = tx * side, y0 = ty * side
                    let x1 = min(w, x0 + side), y1 = min(h, y0 + side)
                    var any = false
                    var all = x1 - x0 == side && y1 - y0 == side
                    for y in y0..<y1 {
                        for x in x0..<x1 {
                            if mask[y * w + x] { any = true } else { all = false }
                        }
                    }
                    guard any else { return }
                    let constant: SIMD4<Float>? = isStored(coord) ? uniformPixel(at: coord) : SIMD4<Float>.zero
                    if all, var value = constant {
                        edit(&value)
                        out[tx] = .uniform(value)
                        return
                    }
                    var pixels = tileFloatPixels(coord)
                    for y in y0..<y1 {
                        for x in x0..<x1 where mask[y * w + x] {
                            let i = (y - y0) * side + x - x0
                            if pixels[i] == .zero { pixels[i] = transparentResult } else { edit(&pixels[i]) }
                        }
                    }
                    // Encodé ici, en parallèle, plutôt qu'à l'écriture.
                    var bytes = [UInt8](repeating: 0, count: bytesPerTile)
                    bytes.withUnsafeMutableBytes { raw in
                        for i in pixels.indices { TiledLayer.write(raw.baseAddress!, i, pixels[i], format) }
                    }
                    out[tx] = .bytes(bytes)
                }
            }
            // États d'avant (annulation) compressés en parallèle, puis écritures.
            recordBeforeStates(results.indices.compactMap { tx -> TileCoord? in
                if case .untouched = results[tx] { return nil }
                return TileCoord(x: tx, y: ty)
            })
            for (tx, result) in results.enumerated() {
                let coord = TileCoord(x: tx, y: ty)
                switch result {
                case .untouched: continue
                case .uniform(let value): replaceTile(coord, withUniform: value)
                case .bytes(let bytes): replaceTile(coord, with: bytes)
                }
                touched.insert(coord)
            }
        }
        return touched
    }
}
