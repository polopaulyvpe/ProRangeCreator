import Foundation
import PRCore
import simd

// Assemblage du scan. Un iPad tenu à bout de bras se déplace en tournant : ce qui est proche glisse devant ce qui est loin, et
// aucune rotation ne peut raccorder deux photos. Chaque photo connaît donc sa profondeur (ScanDepth.swift) ; ses points sont
// portés à leur place dans la pièce, puis revus depuis un centre commun, comme si tout avait été pris sans bouger.
// Ensuite, dans l'ordre des logiciels de panorama : lumière égalisée entre les photos, recalage de toutes les photos ensemble,
// coupes placées là où deux photos disent la même chose (elles contournent les objets), fondu étroit.
// Sans profondeur, la pièce est vue comme une sphère à une distance commune. Rien n'est étiré : les murs restent droits.
// L'analyse se fait sur un petit panorama, le rendu relit les photos une à une.

/// Écriture partagée entre tâches : chacune écrit ses propres cases.
private struct SharedPointer<T>: @unchecked Sendable {
    let base: UnsafeMutablePointer<T>
}

/// Calcul réparti sur les cœurs, résultats dans l'ordre.
func parallelMap<T: Sendable>(_ count: Int, _ body: @Sendable (Int) -> T) -> [T] {
    guard count > 0 else { return [] }
    var results = [T?](repeating: nil, count: count)
    results.withUnsafeMutableBufferPointer { buffer in
        let out = SharedPointer(base: buffer.baseAddress!)
        DispatchQueue.concurrentPerform(iterations: count) { i in out.base[i] = body(i) }
    }
    return results.compactMap { $0 }
}

// MARK: - Plusieurs expositions au même endroit

extension ScanPhoto {
    /// Complète la photo avec celles prises juste après au même endroit : chaque point brûlé vient de la moins sombre qui ne
    /// l'est pas (une ampoule nue demande −8 EV, le plafond qu'elle éclaire −4 EV suffit et garde plus de détail), les zones
    /// bouchées de la plus claire. Les valeurs gardent l'échelle de cette photo et peuvent dépasser 1.
    /// Alpha : 1 si la valeur est fiable, 0 si elle reste brûlée.
    public func merged(with others: [ScanPhoto]) -> ScanPhoto {
        struct Source: Sendable {
            let photo: ScanPhoto
            let scale: Float
        }
        // Échelle mesurée sur les zones bien exposées des deux photos ; si la mesure contredit l'exposition annoncée, la photo
        // n'est pas utilisée.
        func source(_ other: ScanPhoto?) -> Source? {
            guard let other, let ratio = measuredRatio(to: other) else { return nil }
            return Source(photo: other, scale: Float(exposure / other.exposure) * ratio)
        }
        let darks = others.filter { $0.exposure < exposure }.sorted { $0.exposure > $1.exposure }.compactMap { source($0) }
        let bright = source(others.filter { $0.exposure > exposure }.max { $0.exposure < $1.exposure })
        let main = self
        let width = image.width
        let rows = parallelMap(image.height) { y -> [SIMD4<Float>] in
            var row = [SIMD4<Float>](repeating: .zero, count: width)
            for x in 0..<width {
                var c = main.image.pixels[y * width + x]
                let high = Swift.max(c.x, Swift.max(c.y, c.z))
                c.w = high >= HDRMerge.saturation ? 0 : 1
                let burnt = Swift.min(1, Swift.max(0, (high - 0.6) / 0.28))
                let blocked = Swift.min(1, Swift.max(0, (0.05 - high) / 0.035))
                var pick: (source: Source, value: SIMD4<Float>)?
                if burnt > 0 || blocked > 0 {
                    let direction = main.direction(Double(x) + 0.5, Double(y) + 0.5)
                    if burnt > 0 {
                        for candidate in darks {
                            guard let p = candidate.photo.project(direction) else { continue }
                            let sampled = candidate.photo.image.sample(p.x, p.y, wrap: false)
                            pick = (candidate, sampled)
                            if Swift.max(sampled.x, Swift.max(sampled.y, sampled.z)) < HDRMerge.saturation { break }
                        }
                    } else if let bright, let p = bright.photo.project(direction) {
                        pick = (bright, bright.photo.image.sample(p.x, p.y, wrap: false))
                    }
                }
                if let pick {
                    let used = pick.source
                    var o = pick.value
                    let peak = Swift.max(o.x, Swift.max(o.y, o.z))
                    let clipped = peak >= HDRMerge.saturation
                    o *= used.scale
                    o.w = clipped ? 0 : 1
                    // Garde-fou : la photo sombre ne peut pas assombrir un point brûlé, la claire ne peut pas éclaircir
                    // franchement un point sombre (taches blanches du scan du 2026-12-14).
                    let main3 = SIMD3<Float>(c.x, c.y, c.z)
                    var o3 = SIMD3<Float>(o.x, o.y, o.z)
                    o3 = burnt > 0 ? simd_max(o3, main3)
                                   : simd_clamp(o3, main3 * 0.5, main3 * 2 + SIMD3<Float>(repeating: 0.004))
                    o = SIMD4<Float>(o3, o.w)
                    // Une photo claire brûlée à cet endroit n'apprend rien.
                    if burnt > 0 || !clipped {
                        let t = Swift.max(burnt, blocked)
                        c = c * (1 - t) + o * t
                        c.w = (t < 0.5 ? high < HDRMerge.saturation : !clipped) ? 1 : 0
                    }
                }
                row[x] = c
            }
            return row
        }
        var copy = self
        copy.image = ImportedImage(width: width, height: image.height, pixels: Array(rows.joined()))
        return copy
    }

    /// Point de la photo où tombe une direction lointaine ; nil hors du cadre.
    func project(_ d: Vec3) -> SIMD2<Double>? {
        let depth = -simd_dot(d, pose.back)
        guard depth > 0.05 else { return nil }
        let x = center.x + focal.x * simd_dot(d, pose.right) / depth
        let y = center.y - focal.y * simd_dot(d, pose.up) / depth
        guard x > 0.5, y > 0.5, x < Double(image.width) - 0.5, y < Double(image.height) - 0.5 else { return nil }
        return [x, y]
    }

    /// Écart entre le rapport d'exposition annoncé et celui des images (la caméra applique sa propre courbe) : médiane.
    private func measuredRatio(to other: ScanPhoto) -> Float? {
        let nominal = Float(exposure / other.exposure)
        let step = Swift.max(1, Int((Double(image.pixels.count) / 4000).squareRoot()))
        var ratios: [Float] = []
        for y in stride(from: step / 2, to: image.height, by: step) {
            for x in stride(from: step / 2, to: image.width, by: step) {
                let c = image.pixels[y * image.width + x]
                guard HDRMerge.weight(c) > 0.05, let p = other.project(direction(Double(x) + 0.5, Double(y) + 0.5)) else { continue }
                let o = other.image.sample(p.x, p.y, wrap: false)
                guard HDRMerge.weight(o) > 0.05 else { continue }
                let a = Photometry.luminance(SIMD3<Float>(c.x, c.y, c.z))
                let b = Photometry.luminance(SIMD3<Float>(o.x, o.y, o.z)) * nominal
                if a > 0, b > 0 { ratios.append(a / b) }
            }
        }
        // Trop peu de points communs : l'exposition annoncée fait foi (les garde-fous de `merged` limitent les dégâts).
        guard ratios.count >= 40 else { return 1 }
        ratios.sort()
        let ratio = ratios[ratios.count / 2]
        return ratio > 0.4 && ratio < 2.5 ? ratio : nil
    }
}

// MARK: - Assemblage

public enum PanoramaAssembler {
    /// Assemble `count` photos ; `load` est appelé deux fois par photo (analyse, puis rendu).
    /// - Parameters:
    ///   - loadSmall: même photo en petit (au moins 2 fois la finesse de l'analyse), plus rapide à lire ; `load` sinon.
    ///   - referenceExposure: exposition qui vaut 1 dans le panorama.
    ///   - progress: avancement de 0 à 1 ; rendre faux arrête tout.
    /// - Returns: radiances, opaque là où une photo a vu, transparent ailleurs ; nil si arrêté ou sans photo.
    public static func assemble(count: Int, width: Int, referenceExposure: Double, analysisWidth: Int = 1024,
                                load: (Int) -> ScanPhoto?, loadSmall: ((Int) -> ScanPhoto?)? = nil,
                                progress: (Double) -> Bool = { _ in true }) -> ImportedImage? {
        let size = Swift.min(width, analysisWidth)
        var small: [ScanPhoto] = []
        var indices: [Int] = []
        for i in 0..<count {
            guard progress(0.2 * Double(i) / Double(count)) else { return nil }
            autoreleasepool {
                guard let photo = loadSmall.map({ $0(i) }) ?? load(i) else { return }
                small.append(reduced(photo, forWidth: size))
                indices.append(i)
            }
        }
        guard !small.isEmpty else { return nil }
        // Le recalage se fait sur un panorama plus petit que les coupes : plus rapide, et il voit de plus grands écarts.
        let coarse = Swift.min(size, 512)
        let geometry = ScanAnalysis(photos: small.map { reduced($0, forWidth: coarse) }, width: coarse, referenceExposure: referenceExposure)
        guard geometry.solveGeometry(progress: { progress(0.2 + 0.3 * $0) }) else { return nil }
        let analysis: ScanAnalysis
        if coarse == size {
            analysis = geometry
        } else {
            for i in small.indices {
                small[i].pose = geometry.photos[i].pose
            }
            analysis = ScanAnalysis(photos: small, width: size, referenceExposure: referenceExposure, inverseDistance: geometry.inverseDistance)
        }
        guard analysis.finish(refine: coarse != size, progress: { progress(0.5 + 0.15 * $0) }) else { return nil }

        var sums = [SIMD4<Float>](repeating: .zero, count: width * (width / 2))
        for (n, i) in indices.enumerated() {
            guard progress(0.65 + 0.35 * Double(n) / Double(indices.count)) else { return nil }
            guard let part = analysis.part(n) else { continue }
            autoreleasepool {
                guard var photo = load(i) else { return }
                photo.pose = analysis.photos[n].pose
                // Même profondeur que l'analyse (celle d'une photo sans mesure y est remise à l'échelle des autres).
                photo.depth = analysis.photos[n].depth
                render(reduced(photo, forWidth: width), part: part, analysis: analysis, into: &sums, width: width)
            }
        }
        finish(&sums, width: width, labels: analysis.labels, size: size)
        return ImportedImage(width: width, height: width / 2, pixels: sums)
    }

    /// Photo ramenée à peu près à la finesse du panorama, pour ne pas sauter de pixels (crénelage).
    private static func reduced(_ photo: ScanPhoto, forWidth width: Int) -> ScanPhoto {
        let perRadian = Double(width) / (2 * .pi)
        return photo.reduced(by: Swift.max(1, Int(photo.focal.x / perRadian)))
    }

    private static func render(_ photo: ScanPhoto, part: ScanAnalysis.Part, analysis: ScanAnalysis,
                               into sums: inout [SIMD4<Float>], width: Int) {
        let size = analysis.width, rows = size / 2
        let scale = width / size
        let height = width / 2
        let camera = ScanCamera(photo, origin: analysis.origin)
        let image = photo.image
        let depth = photo.depth
        let inverse = part.inverse
        let light = part.light
        let columns = (0..<width).map { x -> SIMD2<Double> in
            let a = ((Double(x) + 0.5) / Double(width) - 0.5) * 2 * .pi
            return [sin(a), cos(a)]
        }
        sums.withUnsafeMutableBufferPointer { buffer in
            let out = SharedPointer(base: buffer.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: rows) { cy in
                for cx in 0..<size where part.active[cy * size + cx] {
                    for y in (cy * scale)..<((cy + 1) * scale) {
                        let v = (Double(y) + 0.5) / Double(height)
                        let phi = (0.5 - v) * .pi
                        let cosPhi = cos(phi), sinPhi = sin(phi)
                        for x in (cx * scale)..<((cx + 1) * scale) {
                            let u = (Double(x) + 0.5) / Double(width)
                            let weight = ScanGrid.sample(part.feather, size, u, v)
                            guard weight > 1e-4 else { continue }
                            let d: Vec3 = [cosPhi * columns[x].x, sinPhi, -cosPhi * columns[x].y]
                            guard let q = ScanGrid.known(inverse, size, u, v) else { continue }
                            var projected = camera.project(d, Double(q), margin: 0.04)
                            // Au bord d'un objet, la grille ne dit pas de quel côté tombe ce point. Le centre voit la surface
                            // la plus proche : l'objet, si la profondeur fine de la photo le montre bien là où ce point tombe ;
                            // sinon le fond, s'il y est bien. Le bord suit alors l'objet au lieu des marches de la grille. Si la
                            // photo ne confirme ni l'un ni l'autre (caché par autre chose), la case la plus proche décide.
                            // (Choisir l'écart le plus petit ne marche pas : le fond, vu de côté, paraît souvent aussi juste.)
                            if let depth, let pair = ScanGrid.edge(inverse, size, u, v) {
                                let near = Double(pair.near), far = Double(pair.far)
                                let ratio: Double = camera.expectedInverse(d, near) / camera.expectedInverse(d, far)
                                let tolerance: Double = 0.5 * log(ratio)
                                if tolerance > 0,
                                   let seen = confirmed(camera, depth, d, near, tolerance) ?? confirmed(camera, depth, d, far, tolerance) {
                                    projected = seen
                                }
                            }
                            guard let p = projected else { continue }
                            let c = image.sample(p.x, p.y, wrap: false)
                            let slow = ScanGrid.sample(part.correction, size, u, v)
                            let ev = light.correction(camera.radiusSquared(p)) + SIMD3<Float>(slow.x, slow.y, slow.z)
                            let value = SIMD3<Float>(c.x * exp2(ev.x), c.y * exp2(ev.y), c.z * exp2(ev.z)) * weight
                            out.base[y * width + x] += SIMD4<Float>(value.x, value.y, value.z, weight)
                        }
                    }
                }
            }
        }
    }

    /// Point de la photo où tombe la direction `d` à l'inverse de distance `q`, si la profondeur fine de la photo y dit la
    /// même distance (à `tolerance` près, en logarithme) ; nil sinon.
    @inline(__always)
    private static func confirmed(_ camera: ScanCamera, _ depth: ScanDepth, _ d: Vec3, _ q: Double,
                                  _ tolerance: Double) -> SIMD2<Double>? {
        guard let seen = camera.project(d, q, margin: 0.04) else { return nil }
        let measured: Double = Double(depth.sample(seen.x / camera.width, seen.y / camera.height))
        let expected: Double = camera.expectedInverse(d, q)
        let gap: Double = abs(log(Swift.max(1e-4, measured) / expected))
        return gap < tolerance ? seen : nil
    }

    /// Divise par les poids, puis bouche les points qu'une coupe attribuait à une photo qui ne les voit pas, et les petits trous
    /// fermés (derrière un objet proche, aucune photo ne voyait le fond). Les grands vides, jamais filmés, restent transparents.
    static func finish(_ pixels: inout [SIMD4<Float>], width: Int, labels: [Int16], size: Int) {
        let height = width / 2, scale = width / size
        var isHole = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let p = pixels[i]
                if p.w > 1e-4 {
                    pixels[i] = SIMD4<Float>(p.x / p.w, p.y / p.w, p.z / p.w, 1)
                } else {
                    pixels[i] = .zero
                    if labels[(y / scale) * size + x / scale] >= 0 { isHole[i] = true }
                }
            }
        }
        // Morceaux de vide d'un seul tenant (le panorama se referme à gauche et à droite).
        let smallest = width * height / 400
        var visited = [Bool](repeating: false, count: width * height)
        var piece: [Int] = []
        for start in 0..<(width * height) where pixels[start].w == 0 && !visited[start] {
            piece.removeAll(keepingCapacity: true)
            piece.append(start)
            visited[start] = true
            var k = 0
            while k < piece.count {
                let i = piece[k]
                k += 1
                let y = i / width, x = i % width
                func visit(_ j: Int) {
                    if !visited[j], pixels[j].w == 0 {
                        visited[j] = true
                        piece.append(j)
                    }
                }
                visit(y * width + (x + 1) % width)
                visit(y * width + (x + width - 1) % width)
                if y > 0 { visit(i - width) }
                if y < height - 1 { visit(i + width) }
            }
            if piece.count <= smallest { for i in piece { isHole[i] = true } }
        }
        var holes = isHole.indices.filter { isHole[$0] }
        for _ in 0..<(width / 16) where !holes.isEmpty {
            var filled: [(Int, SIMD4<Float>)] = []
            var left: [Int] = []
            for i in holes {
                let y = i / width, x = i % width
                var sum = pixels[y * width + (x + 1) % width] + pixels[y * width + (x + width - 1) % width]
                if y > 0 { sum += pixels[i - width] }
                if y < height - 1 { sum += pixels[i + width] }
                if sum.w > 0 { filled.append((i, sum / sum.w)) } else { left.append(i) }
            }
            if filled.isEmpty { break }
            for (i, value) in filled { pixels[i] = value }
            holes = left
        }
    }
}

// MARK: - Outils

/// Photo vue comme une caméra placée : position relative au centre du panorama.
struct ScanCamera: Sendable {
    let right: Vec3, up: Vec3, back: Vec3
    let offset: Vec3
    let focal: SIMD2<Double>, center: SIMD2<Double>
    let width: Double, height: Double

    init(_ photo: ScanPhoto, origin: Vec3) {
        right = photo.pose.right
        up = photo.pose.up
        back = photo.pose.back
        offset = photo.position - origin
        focal = photo.focal
        center = photo.center
        width = Double(photo.image.width)
        height = Double(photo.image.height)
    }

    /// Point de la photo où tombe le point situé dans la direction `d`, à la distance 1/`q` du centre du panorama.
    /// `margin` : part de la photo dont on peut dépasser le bord (le bord est alors répété).
    @inline(__always)
    func project(_ d: Vec3, _ q: Double, margin: Double = 0) -> SIMD2<Double>? {
        let v: Vec3 = d - offset * q
        let depth = -simd_dot(v, back)
        guard depth > 0.05 else { return nil }
        let x = center.x + focal.x * simd_dot(v, right) / depth
        let y = center.y - focal.y * simd_dot(v, up) / depth
        let mx = margin * width, my = margin * height
        guard x > 0.5 - mx, y > 0.5 - my, x < width - 0.5 + mx, y < height - 0.5 + my else { return nil }
        return [Swift.min(width - 0.5, Swift.max(0.5, x)), Swift.min(height - 0.5, Swift.max(0.5, y))]
    }

    /// Inverse de la profondeur, le long de l'axe de la photo, du point situé dans la direction `d` à la distance 1/`q` du
    /// centre du panorama (ce que la carte de profondeur de la photo devrait dire en ce point).
    @inline(__always)
    func expectedInverse(_ d: Vec3, _ q: Double) -> Double {
        let along: Vec3 = d - offset * q
        return q / Swift.max(0.05, -simd_dot(along, back))
    }

    /// Carré de la distance au centre : 0 au milieu, 1 dans les coins.
    @inline(__always)
    func radiusSquared(_ p: SIMD2<Double>) -> Float {
        let dx = p.x - width / 2, dy = p.y - height / 2
        return Float((dx * dx + dy * dy) / ((width * width + height * height) / 4))
    }

    /// Distance au bord le plus proche, en part de la photo (0…0,5).
    @inline(__always)
    func edge(_ p: SIMD2<Double>) -> Float {
        let x = p.x / width, y = p.y / height
        return Float(Swift.min(Swift.min(x, 1 - x), Swift.min(y, 1 - y)))
    }
}

/// Grilles 2:1 bouclées en largeur.
enum ScanGrid {
    @inline(__always)
    private static func cells(_ width: Int, _ u: Double, _ v: Double) -> (Int, Int, Int, Int, Float, Float) {
        let height = width / 2
        let x = u * Double(width) - 0.5
        let y = Swift.min(Double(height - 1), Swift.max(0, v * Double(height) - 0.5))
        let fx0 = floor(x)
        let x0 = ((Int(fx0) % width) + width) % width
        let y0 = Int(y)
        let top = y0 * width, bottom = Swift.min(height - 1, y0 + 1) * width
        let x1 = (x0 + 1) % width
        return (top + x0, top + x1, bottom + x0, bottom + x1, Float(x - fx0), Float(y - Double(y0)))
    }

    /// Bilinéaire ; NaN si l'un des quatre voisins l'est.
    @inline(__always)
    static func sample(_ map: [Float], _ width: Int, _ u: Double, _ v: Double) -> Float {
        let (a, b, c, d, fx, fy) = cells(width, u, v)
        let top = map[a] * (1 - fx) + map[b] * fx
        let bottom = map[c] * (1 - fx) + map[d] * fx
        return top * (1 - fy) + bottom * fy
    }

    @inline(__always)
    static func sample(_ map: [SIMD4<Float>], _ width: Int, _ u: Double, _ v: Double) -> SIMD4<Float> {
        let (a, b, c, d, fx, fy) = cells(width, u, v)
        let top = map[a] * (1 - fx) + map[b] * fx
        let bottom = map[c] * (1 - fx) + map[d] * fx
        return top * (1 - fy) + bottom * fy
    }

    /// Bilinéaire entre les cases connues (valeurs négatives ignorées) ; nil si aucune ne l'est.
    @inline(__always)
    static func known(_ map: [Float], _ width: Int, _ u: Double, _ v: Double) -> Float? {
        let (a, b, c, d, fx, fy) = cells(width, u, v)
        let values = SIMD4<Float>(map[a], map[b], map[c], map[d])
        var weights = SIMD4<Float>((1 - fx) * (1 - fy), fx * (1 - fy), (1 - fx) * fy, fx * fy)
        weights.replace(with: 0, where: values .< 0)
        let total = weights.sum()
        guard total > 1e-4 else { return nil }
        // Au bord d'un objet, la valeur du voisin le plus proche : une moyenne ferait flotter des points entre l'objet et le
        // fond (traînées le long des chaises, des lits, des abat-jour).
        var high: Float = 0, low = Float.infinity, nearest = -1
        for k in 0..<4 where weights[k] > 0 {
            high = Swift.max(high, values[k])
            low = Swift.min(low, values[k])
            if nearest < 0 || weights[k] > weights[nearest] { nearest = k }
        }
        if high - low > edgeGap * high { return values[nearest] }
        return (values * weights).sum() / total
    }

    /// Au bord d'un objet (écart d'au moins `edgeGap` entre les voisins connus), l'inverse de distance du plus proche et du plus
    /// lointain ; nil ailleurs.
    @inline(__always)
    static func edge(_ map: [Float], _ width: Int, _ u: Double, _ v: Double) -> (near: Float, far: Float)? {
        let (a, b, c, d, _, _) = cells(width, u, v)
        let values = SIMD4<Float>(map[a], map[b], map[c], map[d])
        var high: Float = -1, low = Float.infinity
        for k in 0..<4 where values[k] >= 0 {
            high = Swift.max(high, values[k])
            low = Swift.min(low, values[k])
        }
        guard high >= 0, high - low > edgeGap * high else { return nil }
        return (high, low)
    }

    /// Écart d'inverse de distance qui sépare un objet de ce qui est derrière, en part du plus proche.
    static let edgeGap: Float = 0.06

    /// Deux moyennes glissantes carrées de rayon `radius`.
    static func blur(_ map: [SIMD4<Float>], _ width: Int, _ radius: Int) -> [SIMD4<Float>] {
        let height = map.count / width
        let scale = 1 / Float((2 * radius + 1) * (2 * radius + 1))
        var source = map
        var across = map
        for _ in 0..<2 {
            for y in 0..<height {
                let row = y * width
                var sum = SIMD4<Float>.zero
                for k in -radius...radius { sum += source[row + (k + width) % width] }
                for x in 0..<width {
                    across[row + x] = sum
                    sum += source[row + (x + radius + 1) % width] - source[row + (x - radius + width) % width]
                }
            }
            for x in 0..<width {
                var sum = SIMD4<Float>.zero
                for k in -radius...radius { sum += across[Swift.min(height - 1, Swift.max(0, k)) * width + x] }
                for y in 0..<height {
                    source[y * width + x] = sum * scale
                    let next = Swift.min(height - 1, y + radius + 1), old = Swift.max(0, y - radius)
                    sum += across[next * width + x] - across[old * width + x]
                }
            }
        }
        return source
    }

    static func blur(_ map: [Float], _ width: Int, _ radius: Int) -> [Float] {
        blur(map.map { SIMD4<Float>($0, 0, 0, 0) }, width, radius).map(\.x)
    }

    /// Système linéaire, pivot de Gauss ; `a` est rangée par lignes.
    static func solve(_ matrix: [Double], _ rhs: [Double]) -> [Double]? {
        let n = rhs.count
        var a = matrix, b = rhs
        for i in 0..<n {
            var pivot = i
            for r in (i + 1)..<Swift.max(i + 1, n) where abs(a[r * n + i]) > abs(a[pivot * n + i]) { pivot = r }
            guard abs(a[pivot * n + i]) > 1e-14 else { return nil }
            if pivot != i {
                for c in 0..<n { a.swapAt(i * n + c, pivot * n + c) }
                b.swapAt(i, pivot)
            }
            for r in (i + 1)..<Swift.max(i + 1, n) {
                let f = a[r * n + i] / a[i * n + i]
                if f == 0 { continue }
                for c in i..<n { a[r * n + c] -= f * a[i * n + c] }
                b[r] -= f * b[i]
            }
        }
        for i in stride(from: n - 1, through: 0, by: -1) {
            var value = b[i]
            for c in (i + 1)..<Swift.max(i + 1, n) { value -= a[i * n + c] * b[c] }
            b[i] = value / a[i * n + i]
        }
        return b.allSatisfy(\.isFinite) ? b : nil
    }
}
