import Foundation
import PRCore
import simd

/// Analyse du scan sur un petit panorama : relief de chaque photo vu du centre, lumière, recalage, coupes.
final class ScanAnalysis {
    /// Correction de lumière d'une photo, en EV par canal : exposition, teinte et assombrissement des bords de l'objectif.
    struct Light: Sendable {
        var gain = SIMD3<Float>.zero
        var edge2 = SIMD3<Float>.zero
        var edge4 = SIMD3<Float>.zero

        @inline(__always)
        func correction(_ r2: Float) -> SIMD3<Float> { gain - edge2 * r2 - edge4 * (r2 * r2) }
    }

    /// Photo dépliée sur le petit panorama (rectangle bouclé en largeur).
    struct Layer: Sendable {
        var x0 = 0, y0 = 0, width = 0, height = 0
        /// log2 des radiances ; w : 0 non vue, 0,5 brûlée, 1 fiable.
        var color: [SIMD4<Float>] = []
        var edge: [Float] = []
        /// Inverse de la distance au centre du panorama (1/m), négatif là où la photo n'apprend rien.
        var inverse: [Float] = []
        /// 0 : la photo voit vraiment ce point ; 255 : il lui est caché, l'image y est étirée.
        var doubt: [UInt8] = []
        var radius2: [Float] = []

        /// Case de la couche pour un point du panorama ; -1 en dehors.
        @inline(__always)
        func index(_ x: Int, _ y: Int, _ size: Int) -> Int {
            let row = y - y0
            guard row >= 0, row < height else { return -1 }
            var column = x - x0
            if column < 0 { column += size }
            return column < width ? row * width + column : -1
        }

        /// Sans les lignes et les colonnes vides du tour : un scan tient des centaines de couches en mémoire.
        func trimmed(_ size: Int) -> Layer {
            var top = height, bottom = -1, first = width, last = -1
            for row in 0..<height {
                for column in 0..<width where color[row * width + column].w > 0 {
                    top = Swift.min(top, row)
                    bottom = Swift.max(bottom, row)
                    first = Swift.min(first, column)
                    last = Swift.max(last, column)
                }
            }
            guard bottom >= top else { return Layer() }
            if top == 0, bottom == height - 1, first == 0, last == width - 1 { return self }
            // Une case de marge : le rendu interpole l'inverse de la distance.
            top = Swift.max(0, top - 1)
            bottom = Swift.min(height - 1, bottom + 1)
            if width < size {
                first = Swift.max(0, first - 1)
                last = Swift.min(width - 1, last + 1)
            } else {
                first = 0
                last = width - 1
            }
            func crop<T>(_ source: [T]) -> [T] {
                var result: [T] = []
                result.reserveCapacity((bottom - top + 1) * (last - first + 1))
                for row in top...bottom { result.append(contentsOf: source[(row * width + first)...(row * width + last)]) }
                return result
            }
            var layer = Layer()
            layer.x0 = (x0 + first) % size
            layer.y0 = y0 + top
            layer.width = last - first + 1
            layer.height = bottom - top + 1
            layer.color = crop(color)
            layer.edge = crop(edge)
            layer.radius2 = crop(radius2)
            layer.inverse = crop(inverse)
            layer.doubt = crop(doubt)
            return layer
        }
    }

    /// Ce qu'il faut pour déposer une photo en pleine taille.
    struct Part: Sendable {
        let light: Light
        /// Poids de la photo, 1 chez elle, en pente douce sur les coupes.
        let feather: [Float]
        /// Cases où `feather` peut ne pas être nul.
        let active: [Bool]
        /// Écart lent restant avec ses voisines, en EV.
        let correction: [SIMD4<Float>]
        /// Inverse de la distance au centre du panorama, négatif là où la photo n'apprend rien.
        let inverse: [Float]
    }

    let width: Int
    let height: Int
    private(set) var photos: [ScanPhoto]
    /// Centre du panorama : position médiane de l'iPad.
    let origin: Vec3
    /// Inverse de la distance de la scène (1/m), pour les photos dont on ne connaît pas la profondeur.
    private(set) var inverseDistance: Float
    private(set) var labels: [Int16]
    /// 1 là où deux photos voisines dans la coupe ne montrent pas la même chose : le passage de l'une à l'autre y est franc.
    private var hardness: [Float] = []
    private(set) var lights: [Light]
    private(set) var layers: [Layer] = []
    /// Éloignement de chaque photo au centre du panorama, en mètres.
    private let remoteness: [Double]
    /// Échelle d'exposition annoncée de chaque photo.
    private let nominal: [Float]
    private let hasParallax: Bool
    private let hasDepth: Bool
    private var turned: [Vec3]
    /// Teinte moyenne de toutes les photos (log2 × poids, poids).
    private var common: [SIMD4<Float>] = []

    static let floorValue: Float = 0.004
    private static let grayWeights = SIMD3<Float>(0.3, 0.5, 0.2)
    private static let maxTurn = 2.5 * Double.pi / 180

    /// - Parameter inverseDistance: inverse de la distance de la pièce, si une autre analyse l'a déjà trouvée.
    init(photos: [ScanPhoto], width: Int, referenceExposure: Double, inverseDistance: Float? = nil) {
        self.width = width
        height = width / 2
        func median(_ axis: Int) -> Double { photos.map { $0.position[axis] }.sorted()[photos.count / 2] }
        let middle = Vec3(median(0), median(1), median(2))
        origin = middle
        hasParallax = photos.contains { simd_distance($0.position, middle) > 0.01 }
        // 2,5 m tant que la distance de la pièce n'est pas choisie.
        remoteness = photos.map { simd_distance($0.position, middle) }
        // Les photos sans mesure prennent la profondeur courante des autres.
        let measured = photos.compactMap { $0.depth }.filter(\.isMeasured).map(\.median).sorted()
        let usual = measured.isEmpty ? ScanDepth.usual : measured[measured.count / 2]
        self.photos = photos.map { photo in
            guard let depth = photo.depth, !depth.isMeasured else { return photo }
            var copy = photo
            copy.depth = depth.scaled(toMedian: usual)
            return copy
        }
        hasDepth = photos.contains { $0.depth != nil }
        self.inverseDistance = inverseDistance ?? (hasParallax ? (hasDepth ? usual : 0.4) : 0)
        labels = [Int16](repeating: -1, count: width * (width / 2))
        lights = [Light](repeating: Light(), count: photos.count)
        nominal = photos.map { Float(referenceExposure / $0.exposure) }
        turned = [Vec3](repeating: .zero, count: photos.count)
    }

    /// Distance de la pièce et orientation de chaque photo. Faux si `progress` a demandé l'arrêt.
    func solveGeometry(progress: (Double) -> Bool) -> Bool {
        unfold()
        solveLights()
        guard progress(0.2) else { return false }
        chooseDistance()
        unfold()
        solveLights()
        guard progress(0.4) else { return false }
        for round in 1...2 {
            alignAll()
            unfold()
            solveLights()
            guard progress(0.4 + 0.3 * Double(round)) else { return false }
        }
        return true
    }

    /// Lumière définitive, coupes et teinte commune, une fois les photos placées. `refine` : elles viennent d'être placées par une autre analyse.
    func finish(refine: Bool, progress: (Double) -> Bool) -> Bool {
        if refine {
            unfold()
            solveLights()
            guard progress(0.5) else { return false }
        }
        applyLights()
        findSeams()
        findHardness()
        blendTints()
        return progress(1)
    }

    // MARK: Photos dépliées

    private func unfold() {
        let photos = self.photos, origin = self.origin, scene = inverseDistance, size = width, nominal = self.nominal
        layers = parallelMap(photos.count) { i in
            Self.unfold(photos[i], origin: origin, scene: scene, size: size, scale: nominal[i])
        }
    }

    private static func unfold(_ photo: ScanPhoto, origin: Vec3, scene: Float, size: Int, scale: Float) -> Layer {
        let camera = ScanCamera(photo, origin: origin)
        let rows = size / 2
        let w = camera.width, h = camera.height
        let corners = [photo.direction(0, 0), photo.direction(w, 0), photo.direction(0, h), photo.direction(w, h)]
        let forward = photo.pose.forward
        let cosCorner = corners.map { simd_dot($0, forward) }.min() ?? 0
        // Marge pour le décalage des objets proches. À moins d'un centimètre du centre, rien ne se décale.
        let distance = simd_length(camera.offset)
        let depth = distance > 0.01 ? photo.depth : nil
        let shift = depth.map { 0.05 + atan(distance * Double($0.near)) } ?? 0
        let reach = Swift.min(1.4, acos(Swift.min(1, Swift.max(-1, cosCorner))) + Swift.max(0.2, shift))
        let latitude = Equirect.latitude(of: forward), longitude = Equirect.longitude(of: forward)
        var layer = Layer()
        layer.y0 = Swift.max(0, Int((0.5 - (latitude + reach) / .pi) * Double(rows)))
        let last = Swift.min(rows - 1, Int((0.5 - (latitude - reach) / .pi) * Double(rows)) + 1)
        layer.height = Swift.max(0, last - layer.y0 + 1)
        var half = Double.pi
        if abs(latitude) + reach < .pi / 2 { half = asin(Swift.min(1, sin(reach) / cos(latitude))) }
        layer.width = Swift.min(size, Int(ceil(half / .pi * Double(size))) + 3)
        let middle = (longitude / (2 * .pi) + 0.5) * Double(size)
        let start = Int(floor(middle)) - layer.width / 2
        layer.x0 = ((start % size) + size) % size
        let count = layer.width * layer.height
        layer.color = [SIMD4<Float>](repeating: .zero, count: count)
        layer.edge = [Float](repeating: 0, count: count)
        layer.radius2 = [Float](repeating: 0, count: count)
        layer.doubt = [UInt8](repeating: 0, count: count)
        layer.inverse = [Float](repeating: depth == nil ? scene : -1, count: count)
        if let depth { project(photo, depth, offset: camera.offset, size: size, into: &layer) }
        // Cases que les points de la photo n'ont pas atteintes (relief mal estimé, objet très proche) : la photo les voit
        // peut-être quand même. Elles prennent la distance de la pièce, avec un doute maximal : elles ne servent que là où
        // aucune autre photo ne voit (sinon, trou blanc alors que la caméra y était).
        var guessed: [Bool] = []
        if depth != nil {
            guessed = layer.inverse.map { $0 < 0 }
            for i in layer.inverse.indices where guessed[i] { layer.inverse[i] = scene }
        }
        let perRadian = Double(size) / (2 * .pi)
        for row in 0..<layer.height {
            let y = row + layer.y0
            for column in 0..<layer.width {
                let x = (column + layer.x0) % size
                let i = row * layer.width + column
                guard layer.inverse[i] >= 0 else { continue }
                let d = Equirect.direction(x: x, y: y, width: size, height: rows)
                let q = Double(layer.inverse[i])
                guard let p = camera.project(d, q) else { continue }
                if let depth {
                    // La photo voit-elle vraiment ce point ? Sa profondeur, là où il tombe, doit dire la même chose.
                    let along: Vec3 = d - camera.offset * q
                    let expected = q / Swift.max(0.05, -simd_dot(along, camera.back))
                    let gap = abs(Double(depth.sample(p.x / w, p.y / h)) - expected) * distance * perRadian
                    layer.doubt[i] = guessed[i] ? 255 : UInt8(Swift.min(255, gap / 2 * 255))
                }
                let c = photo.image.sample(p.x, p.y, wrap: false)
                layer.color[i] = SIMD4<Float>(log2(Swift.max(0, c.x) * scale + floorValue), log2(Swift.max(0, c.y) * scale + floorValue),
                                              log2(Swift.max(0, c.z) * scale + floorValue), c.w > 0.9 ? 1 : 0.5)
                layer.edge[i] = camera.edge(p)
                layer.radius2[i] = camera.radiusSquared(p)
            }
        }
        return depth == nil ? layer : layer.trimmed(size)
    }

    /// Relief de la photo vu du centre du panorama : chacun de ses points est porté à sa place dans la pièce ; quand deux points
    /// tombent dans la même case, le plus proche cache l'autre.
    private static func project(_ photo: ScanPhoto, _ depth: ScanDepth, offset: Vec3, size: Int, into layer: inout Layer) {
        let rows = size / 2
        let w = Double(photo.image.width), h = Double(photo.image.height)
        // Points assez serrés pour ne pas laisser de cases vides.
        let density = Swift.max(1, 1.8 * Double(size) / (2 * .pi) / photo.focal.x)
        let across = Int(ceil(w * density)), down = Int(ceil(h * density))
        for j in 0..<down {
            let v = (Double(j) + 0.5) / Double(down)
            let rise: Vec3 = photo.pose.up * ((photo.center.y - v * h) / photo.focal.y) - photo.pose.back
            for i in 0..<across {
                let u = (Double(i) + 0.5) / Double(across)
                let q = Double(depth.sample(u, v))
                let ray: Vec3 = photo.pose.right * ((u * w - photo.center.x) / photo.focal.x) + rise
                let seen: Vec3 = ray + offset * q
                let length = simd_length(seen)
                guard length > 0.05 else { continue }
                let uv = Equirect.uv(from: seen / length)
                let cell = layer.index(Swift.min(size - 1, Swift.max(0, Int(uv.x * Double(size)))),
                                       Swift.min(rows - 1, Swift.max(0, Int(uv.y * Double(rows)))), size)
                guard cell >= 0 else { continue }
                layer.inverse[cell] = Swift.max(layer.inverse[cell], Float(q / length))
            }
        }
        // Ce qu'un objet cachait depuis l'iPad, et les cases manquées : le voisin le plus lointain est prolongé.
        let width = layer.width, height = layer.height
        var empty = layer.inverse.indices.filter { layer.inverse[$0] < 0 }
        for _ in 0..<Swift.max(4, size / 64) where !empty.isEmpty {
            var filled: [(Int, Float)] = []
            var left: [Int] = []
            for cell in empty {
                let row = cell / width, column = cell % width
                // Près des pôles les cases sont très étroites : le voisin est pris à la même distance réelle.
                let stride = Swift.min(size / 8, Swift.max(1, Int((1 / Swift.max(1e-3, narrowing(row + layer.y0, rows))).rounded())))
                var farthest = Float.infinity
                func look(_ r: Int, _ c: Int) {
                    guard r >= 0, r < height else { return }
                    let wrapped = width == size ? (c + size) % size : c
                    guard wrapped >= 0, wrapped < width else { return }
                    let value = layer.inverse[r * width + wrapped]
                    if value >= 0 { farthest = Swift.min(farthest, value) }
                }
                look(row, column - stride)
                look(row, column + stride)
                look(row - 1, column)
                look(row + 1, column)
                if farthest.isFinite { filled.append((cell, farthest)) } else { left.append(cell) }
            }
            if filled.isEmpty { break }
            for (cell, value) in filled { layer.inverse[cell] = value }
            empty = left
        }
    }

    // MARK: Lumière

    private struct Pair {
        let a: Int, b: Int
        let ra: Float, rb: Float
        /// Valeur de `b` moins celle de `a` (EV).
        let difference: SIMD3<Float>
        let weight: Float
    }

    /// Réglage commun à toutes les photos : exposition et teinte de chacune, assombrissement des bords de l'objectif, pour
    /// que les recouvrements disent la même chose (moindres carrés robustes).
    private func solveLights() {
        let count = photos.count
        let step = Swift.max(3, width / 200)
        var pairs: [Pair] = []
        var seen: [(layer: Int, cell: Int)] = []
        for y in stride(from: step / 2, to: height, by: step) {
            let weight = Float(Self.narrowing(y, height))
            for x in stride(from: step / 2, to: width, by: step) {
                seen.removeAll(keepingCapacity: true)
                for i in 0..<count {
                    let cell = layers[i].index(x, y, width)
                    // Ni brûlé ni presque noir.
                    if cell >= 0, layers[i].color[cell].w == 1, layers[i].color[cell].y > -5, layers[i].doubt[cell] < 128 { seen.append((i, cell)) }
                }
                for m in seen.indices {
                    // Quelques voisines suffisent à tout relier : un balayage superpose jusqu'à vingt photos.
                    for n in (m + 1)..<Swift.max(m + 1, Swift.min(seen.count, m + 5)) {
                        let a = seen[m], b = seen[n]
                        let d = layers[b.layer].color[b.cell] - layers[a.layer].color[a.cell]
                        pairs.append(Pair(a: a.layer, b: b.layer, ra: layers[a.layer].radius2[a.cell],
                                          rb: layers[b.layer].radius2[b.cell], difference: [d.x, d.y, d.z], weight: weight))
                    }
                }
            }
        }
        guard pairs.count >= 30 else { return }
        let n = count + 2
        for channel in 0..<3 {
            var solution = [Double](repeating: 0, count: n)
            for pass in 0..<4 {
                var matrix = [Double](repeating: 0, count: n * n)
                var rhs = [Double](repeating: 0, count: n)
                var total = 0.0
                for p in pairs {
                    let d = Double(p.difference[channel])
                    let u = Double(p.rb - p.ra), v = Double(p.rb * p.rb - p.ra * p.ra)
                    let predicted = solution[p.a] - solution[p.b] + solution[count] * u + solution[count + 1] * v
                    var w = Double(p.weight)
                    if pass > 0 { w *= Swift.min(1, 0.1 / Swift.max(1e-6, abs(predicted - d))) }
                    total += w
                    // Lignes a, b, bord², bord⁴.
                    let ids = (p.a, p.b, count, count + 1)
                    let factors = SIMD4<Double>(1, -1, u, v)
                    let weighted = factors * w
                    rhs[ids.0] += weighted.x * d
                    rhs[ids.1] += weighted.y * d
                    rhs[ids.2] += weighted.z * d
                    rhs[ids.3] += weighted.w * d
                    Self.addRow(&matrix, n, ids.0, ids, factors * weighted.x)
                    Self.addRow(&matrix, n, ids.1, ids, factors * weighted.y)
                    Self.addRow(&matrix, n, ids.2, ids, factors * weighted.z)
                    Self.addRow(&matrix, n, ids.3, ids, factors * weighted.w)
                }
                let prior = 1e-3 * total / Double(count) + 1e-6
                for i in 0..<n { matrix[i * n + i] += prior }
                guard let next = ScanGrid.solve(matrix, rhs) else { break }
                solution = next
            }
            for i in 0..<count {
                lights[i].gain[channel] = Float(Swift.min(2, Swift.max(-2, solution[i])))
                lights[i].edge2[channel] = Float(solution[count])
                lights[i].edge4[channel] = Float(solution[count + 1])
            }
        }
    }

    @inline(__always)
    private static func addRow(_ matrix: inout [Double], _ n: Int, _ row: Int, _ ids: (Int, Int, Int, Int), _ values: SIMD4<Double>) {
        let start = row * n
        matrix[start + ids.0] += values.x
        matrix[start + ids.1] += values.y
        matrix[start + ids.2] += values.z
        matrix[start + ids.3] += values.w
    }

    private func applyLights() {
        for i in layers.indices {
            let light = lights[i]
            for k in layers[i].color.indices where layers[i].color[k].w > 0 {
                let c = light.correction(layers[i].radius2[k])
                layers[i].color[k] += SIMD4<Float>(c.x, c.y, c.z, 0)
            }
        }
    }

    // MARK: Distance de la scène

    /// Sans profondeur par photo (modèle absent) : une seule distance pour toute la pièce, celle où les photos qui se recouvrent
    /// se ressemblent le plus. Les murs restent droits, mais ce qui est proche peut être coupé.
    private func chooseDistance() {
        guard hasParallax, !hasDepth else { return }
        var best = (inverse: Float(0.4), spread: Double.infinity)
        for inverse in Self.inverseDistances {
            inverseDistance = inverse
            unfold()
            solveLights()
            let spread = disagreement()
            if spread < best.spread { best = (inverse, spread) }
        }
        inverseDistance = best.inverse
    }

    /// Inverses des distances essayées (1/m) : l'infini, 5 m, 2,9 m, 2 m, 1,4 m, 1,1 m.
    private static let inverseDistances: [Float] = [0, 0.2, 0.35, 0.5, 0.7, 0.9]

    /// Écart moyen entre les photos qui voient le même point (luminance, EV).
    private func disagreement() -> Double {
        var total = 0.0
        var count = 0
        for y in stride(from: 1, to: height, by: 3) {
            for x in stride(from: 1, to: width, by: 3) {
                var sum: Float = 0, squares: Float = 0, seen: Float = 0
                for i in layers.indices {
                    let cell = layers[i].index(x, y, width)
                    guard cell >= 0, layers[i].color[cell].w == 1 else { continue }
                    let value = gray(i, cell)
                    sum += value
                    squares += value * value
                    seen += 1
                }
                guard seen > 1 else { continue }
                let mean = sum / seen
                total += Double(Swift.max(0, squares / seen - mean * mean).squareRoot())
                count += 1
            }
        }
        return count > 0 ? total / Double(count) : .infinity
    }

    /// Largeur réelle d'une case de la ligne `y`, par rapport à l'équateur.
    private static func narrowing(_ y: Int, _ height: Int) -> Double {
        let latitude = (0.5 - (Double(y) + 0.5) / Double(height)) * Double.pi
        return cos(latitude)
    }

    // MARK: Recalage

    /// Luminance (log2) d'un point d'une photo, lumière corrigée.
    func gray(_ c: SIMD4<Float>, of i: Int, radiusSquared: Float) -> Float {
        let scale = nominal[i]
        let v = SIMD3<Float>(log2(Swift.max(0, c.x) * scale + Self.floorValue), log2(Swift.max(0, c.y) * scale + Self.floorValue),
                             log2(Swift.max(0, c.z) * scale + Self.floorValue))
        return simd_dot(v + lights[i].correction(radiusSquared), Self.grayWeights)
    }

    func gray(_ layer: Int, _ cell: Int) -> Float {
        let c = layers[layer].color[cell]
        let light = lights[layer].correction(layers[layer].radius2[cell])
        return simd_dot(SIMD3<Float>(c.x, c.y, c.z) + light, Self.grayWeights)
    }

    /// Chaque photo est tournée pour coller à la moyenne de toutes les autres : l'erreur ne s'accumule pas sur le tour.
    private func alignAll() {
        var sums = [Float](repeating: 0, count: width * height)
        var weights = sums
        func put(_ i: Int, _ sign: Float) {
            let layer = layers[i]
            for row in 0..<layer.height {
                for column in 0..<layer.width {
                    let cell = row * layer.width + column
                    guard layer.color[cell].w > 0, layer.doubt[cell] < 128 else { continue }
                    let target = (row + layer.y0) * width + (column + layer.x0) % width
                    let w = Swift.min(0.25, layer.edge[cell]) * sign
                    sums[target] += gray(i, cell) * w
                    weights[target] += w
                }
            }
        }
        for i in photos.indices { put(i, 1) }
        for i in photos.indices {
            put(i, -1)
            var map = [Float](repeating: .nan, count: sums.count)
            for k in map.indices where weights[k] > 1e-4 { map[k] = sums[k] / weights[k] }
            if let turn = alignment(of: i, to: map), simd_length(turned[i] + turn) < Self.maxTurn {
                turned[i] += turn
                photos[i].pose = photos[i].pose.rotated(by: turn)
                layers[i] = Self.unfold(photos[i], origin: origin, scene: inverseDistance, size: width, scale: nominal[i])
            }
            put(i, 1)
        }
    }

    /// Petite rotation qui réduit l'écart entre la photo et `map` ; nil si rien ne l'améliore.
    private func alignment(of i: Int, to map: [Float]) -> Vec3? {
        struct Sample {
            let direction: Vec3
            let value: Float
        }
        let layer = layers[i], size = width
        var samples: [Sample] = []
        for y in stride(from: Swift.max(2, layer.y0), to: Swift.min(height - 2, layer.y0 + layer.height), by: 3) {
            let narrow = Swift.max(0.05, Self.narrowing(y, height))
            for column in stride(from: 1, to: layer.width, by: Swift.max(3, Int((3 / narrow).rounded()))) {
                let cell = (y - layer.y0) * layer.width + column
                guard layer.color[cell].w == 1, layer.doubt[cell] < 128 else { continue }
                let x = (column + layer.x0) % size
                samples.append(Sample(direction: Equirect.direction(x: x, y: y, width: size, height: height), value: gray(i, cell)))
            }
        }
        func value(_ d: Vec3) -> Float {
            let uv = Equirect.uv(from: d)
            return ScanGrid.sample(map, size, uv.x, uv.y)
        }
        func error(_ turn: Vec3, _ offset: Double) -> Double {
            var sum = 0.0
            var count = 0
            for s in samples {
                let m = value(ScanPose.rotate(s.direction, turn))
                if m.isNaN { continue }
                sum += Swift.min(0.5, abs(Double(m - s.value) - offset))
                count += 1
            }
            return count > 60 ? sum / Double(count) : .infinity
        }
        var turn = Vec3.zero
        var offset = 0.0
        let before = error(turn, offset)
        guard before.isFinite else { return nil }
        let step = 2 * Double.pi / Double(size)
        for _ in 0..<6 {
            var normal = simd_double4x4(diagonal: .zero)
            var rhs = SIMD4<Double>.zero
            var used = 0.0
            for s in samples {
                let d = ScanPose.rotate(s.direction, turn)
                let m = value(d)
                if m.isNaN { continue }
                var row = SIMD4<Double>(0, 0, 0, -1)
                for axis in 0..<3 {
                    var w = Vec3.zero
                    w[axis] = step
                    let plus = value(ScanPose.rotate(d, w)), minus = value(ScanPose.rotate(d, -w))
                    row[axis] = Double(plus - minus) / (2 * step)
                }
                guard row.x.isFinite, row.y.isFinite, row.z.isFinite else { continue }
                let residual = Double(m - s.value) - offset
                let weighted = row * Swift.min(1, 0.15 / Swift.max(1e-6, abs(residual)))
                normal += simd_double4x4(columns: (weighted * row.x, weighted * row.y, weighted * row.z, weighted * row.w))
                rhs -= weighted * residual
                used += 1
            }
            guard used >= 60 else { return nil }
            // Retenue : sans détail à suivre, on garde l'orientation d'ARKit.
            for axis in 0..<3 { normal[axis][axis] += used * 0.02 }
            normal[3][3] += used * 0.01
            let delta = normal.inverse * rhs
            guard delta.x.isFinite, delta.y.isFinite, delta.z.isFinite, delta.w.isFinite else { return nil }
            turn += Vec3(delta.x, delta.y, delta.z)
            offset += delta.w
            guard simd_length(turn) < Self.maxTurn else { return nil }
        }
        return error(turn, offset) < before ? turn : nil
    }

    // MARK: Coupes

    /// Coût de prendre le point dans cette photo : on préfère le centre et les photos prises près du centre du panorama, on
    /// évite le bord, les zones brûlées et ce que la photo ne voyait pas vraiment.
    private func ownCost(_ i: Int, _ cell: Int) -> Double {
        let edge = Double(layers[i].edge[cell])
        var cost = layers[i].color[cell].w == 1 ? 0.0 : 0.5
        cost += 0.06 * (1 - 2 * edge) + 0.6 * Swift.min(1, remoteness[i]) + 3 * Double(layers[i].doubt[cell]) / 255
        if edge < 0.03 { cost += 0.6 * (1 - edge / 0.03) }
        return cost * 0.25
    }

    /// Écart visible entre deux photos en un point.
    @inline(__always)
    private func mismatch(_ a: Int, _ b: Int, _ x: Int, _ y: Int) -> Double {
        let ca = layers[a].index(x, y, width), cb = layers[b].index(x, y, width)
        guard ca >= 0, cb >= 0 else { return 1.5 }
        let pa = layers[a].color[ca], pb = layers[b].color[cb]
        guard pa.w > 0, pb.w > 0 else { return 1.5 }
        let d = simd_abs(pa - pb)
        return Swift.min(1.5, Double(d.x + d.y + d.z) / 3)
    }

    /// Coût de passer de la photo `a` à la photo `b` entre deux cases voisines.
    @inline(__always)
    private func seamCost(_ a: Int, _ b: Int, _ x: Int, _ y: Int, _ x2: Int, _ y2: Int) -> Double {
        a == b ? 0 : 0.004 + mismatch(a, b, x, y) + mismatch(a, b, x2, y2)
    }

    /// Chaque case choisit une photo ; les frontières passent là où les deux photos se ressemblent (coupe minimale, photo
    /// après photo).
    private func findSeams() {
        var lowest = [Double](repeating: .infinity, count: labels.count)
        for i in photos.indices {
            let layer = layers[i]
            for row in 0..<layer.height {
                for column in 0..<layer.width {
                    let cell = row * layer.width + column
                    guard layer.color[cell].w > 0 else { continue }
                    let target = (row + layer.y0) * width + (column + layer.x0) % width
                    let cost = ownCost(i, cell)
                    if cost < lowest[target] {
                        lowest[target] = cost
                        labels[target] = Int16(i)
                    }
                }
            }
        }
        // Un balayage donne des photos très serrées : chacune ne dispute que les points où elle est presque la meilleure.
        let reach = photos.count > 80 ? 0.015 : Double.infinity
        for _ in 0..<2 {
            for i in photos.indices { expand(i, lowest: lowest, reach: reach) }
        }
    }

    /// Là où la coupe passe d'une photo à une autre qui ne montre pas la même chose (objet proche mal placé par l'une des deux),
    /// un fondu superposerait les deux images : contours doublés, pieds de lampe en deux morceaux. Le passage y devient franc ;
    /// ailleurs, le fondu doux cache les petites différences de lumière.
    private func findHardness() {
        let rows = width / 2
        var result = [Float](repeating: 0, count: labels.count)
        for y in 0..<rows {
            for x in 0..<width {
                let a = Int(labels[y * width + x])
                guard a >= 0 else { continue }
                var worst = 0.0
                for dy in -2...2 {
                    let yy = y + dy
                    guard yy >= 0, yy < rows else { continue }
                    for dx in -2...2 {
                        let b = Int(labels[yy * width + (x + dx + width) % width])
                        guard b >= 0, b != a else { continue }
                        worst = Swift.max(worst, mismatch(a, b, x, y))
                    }
                }
                result[y * width + x] = Float(Swift.min(1, Swift.max(0, (worst - 0.25) / 0.25)))
            }
        }
        hardness = ScanGrid.blur(result, width, 1)
    }

    /// Agrandit au mieux la part de la photo `a`.
    private func expand(_ a: Int, lowest: [Double], reach: Double) {
        let layer = layers[a]
        var ids = [Int32](repeating: -1, count: labels.count)
        var nodes: [Int] = []
        for row in 0..<layer.height {
            for column in 0..<layer.width where layer.color[row * layer.width + column].w > 0 {
                let target = (row + layer.y0) * width + (column + layer.x0) % width
                if labels[target] >= 0, labels[target] != Int16(a), ownCost(a, row * layer.width + column) < lowest[target] + reach {
                    ids[target] = Int32(nodes.count)
                    nodes.append(target)
                }
            }
        }
        guard !nodes.isEmpty else { return }
        var graph = MinCut(nodes: nodes.count)
        var keep = [Double](repeating: 0, count: nodes.count)
        var take = keep
        for (z, target) in nodes.enumerated() {
            let x = target % width, y = target / width
            let mine = Int(labels[target])
            keep[z] += ownCost(mine, layers[mine].index(x, y, width))
            take[z] += ownCost(a, layer.index(x, y, width))
            for (dx, dy) in [(1, 0), (0, 1), (-1, 0), (0, -1)] {
                let y2 = y + dy
                guard y2 >= 0, y2 < height else { continue }
                let x2 = (x + dx + width) % width
                let other = y2 * width + x2
                guard labels[other] >= 0 else { continue }
                let theirs = Int(labels[other])
                let toMine = seamCost(a, theirs, x, y, x2, y2)
                if ids[other] < 0 {
                    keep[z] += seamCost(mine, theirs, x, y, x2, y2)
                    take[z] += toMine
                } else if dx + dy > 0 {
                    // Deux cases libres : garder/garder, garder/prendre, prendre/garder ; prendre/prendre ne coûte rien.
                    let both = seamCost(mine, theirs, x, y, x2, y2)
                    let first = seamCost(mine, a, x, y, x2, y2)
                    let next = Int(ids[other])
                    keep[z] += both
                    take[z] += toMine
                    keep[next] += toMine
                    graph.connect(z, next, Swift.max(0, first + toMine - both))
                }
            }
        }
        for z in nodes.indices {
            let common = Swift.min(keep[z], take[z])
            graph.connectSource(z, take[z] - common)
            graph.connectSink(z, keep[z] - common)
        }
        let kept = graph.sourceSide()
        for (z, target) in nodes.enumerated() where !kept[z] { labels[target] = Int16(a) }
    }

    // MARK: Teinte commune

    /// Moyenne large de toutes les photos : chacune s'en approchera lentement, il ne reste pas de marche aux coupes.
    private func blendTints() {
        common = [SIMD4<Float>](repeating: .zero, count: width * height)
        for layer in layers {
            for row in 0..<layer.height {
                for column in 0..<layer.width {
                    let cell = row * layer.width + column
                    let c = layer.color[cell]
                    guard c.w == 1, layer.doubt[cell] < 128 else { continue }
                    let w = layer.edge[cell] * layer.edge[cell] + 1e-6
                    common[(row + layer.y0) * width + (column + layer.x0) % width] += SIMD4<Float>(c.x * w, c.y * w, c.z * w, w)
                }
            }
        }
    }

    /// Part de la photo `i` ; nil si elle n'apparaît nulle part.
    func part(_ i: Int) -> Part? {
        var mask = [Float](repeating: 0, count: labels.count)
        var isUsed = false
        for k in labels.indices where labels[k] == Int16(i) {
            mask[k] = 1
            isUsed = true
        }
        guard isUsed else { return nil }
        var feather = ScanGrid.blur(mask, width, 1)
        if hardness.count == feather.count {
            for k in feather.indices where hardness[k] > 0 { feather[k] += (mask[k] - feather[k]) * hardness[k] }
        }
        // Cases non nulles, élargies d'une case pour l'interpolation.
        var active = [Bool](repeating: false, count: labels.count)
        for y in 0..<height {
            for x in 0..<width where feather[y * width + x] > 1e-5 {
                for j in Swift.max(0, y - 1)...Swift.min(height - 1, y + 1) {
                    active[j * width + x] = true
                    active[j * width + (x + 1) % width] = true
                    active[j * width + (x + width - 1) % width] = true
                }
            }
        }
        let layer = layers[i]
        var drift = [SIMD4<Float>](repeating: .zero, count: labels.count)
        var inverse = [Float](repeating: -1, count: labels.count)
        for row in 0..<layer.height {
            for column in 0..<layer.width {
                let c = layer.color[row * layer.width + column]
                let target = (row + layer.y0) * width + (column + layer.x0) % width
                inverse[target] = layer.inverse[row * layer.width + column]
                let m = common[target]
                guard c.w == 1, m.w > 0 else { continue }
                let d = m / m.w - c
                // Un objet décalé n'est pas une différence de lumière : il compte peu.
                let largest = Swift.max(abs(d.x), Swift.max(abs(d.y), abs(d.z))) / 0.3
                let w = 1 / (1 + largest * largest)
                drift[target] = SIMD4<Float>(d.x * w, d.y * w, d.z * w, w)
            }
        }
        drift = ScanGrid.blur(drift, width, Swift.max(2, width / 100))
        for k in drift.indices {
            let d = drift[k]
            drift[k] = d.w > 1e-4 ? SIMD4<Float>(d.x / d.w, d.y / d.w, d.z / d.w, 0) : .zero
        }
        var light = lights[i]
        light.gain += SIMD3<Float>(repeating: log2(nominal[i]))
        return Part(light: light, feather: feather, active: active, correction: drift, inverse: inverse)
    }
}

// MARK: - Coupe minimale

/// Flot maximal par niveaux (Dinic).
struct MinCut {
    private let source: Int
    private let sink: Int
    private var head: [Int32]
    private var to: [Int32] = []
    private var next: [Int32] = []
    private var capacity: [Double] = []
    private let count: Int
    private static let tiny = 1e-7

    init(nodes: Int) {
        count = nodes
        source = nodes
        sink = nodes + 1
        head = [Int32](repeating: -1, count: nodes + 2)
        to.reserveCapacity(nodes * 8)
        next.reserveCapacity(nodes * 8)
        capacity.reserveCapacity(nodes * 8)
    }

    /// Payé si `a` finit du côté de la source et `b` du côté du puits.
    mutating func connect(_ a: Int, _ b: Int, _ value: Double) {
        add(a, b, value)
        add(b, a, 0)
    }

    mutating func connectSource(_ a: Int, _ value: Double) { if value > 0 { connect(source, a, value) } }
    mutating func connectSink(_ a: Int, _ value: Double) { if value > 0 { connect(a, sink, value) } }

    private mutating func add(_ a: Int, _ b: Int, _ value: Double) {
        to.append(Int32(b))
        capacity.append(value)
        next.append(head[a])
        head[a] = Int32(to.count - 1)
    }

    /// Nœuds restés du côté de la source une fois le flot maximal atteint.
    mutating func sourceSide() -> [Bool] {
        var level = [Int32](repeating: -1, count: count + 2)
        var queue = [Int32](repeating: 0, count: count + 2)
        var path: [Int] = []
        while true {
            for i in level.indices { level[i] = -1 }
            level[source] = 0
            queue[0] = Int32(source)
            var first = 0, last = 1
            while first < last {
                let u = Int(queue[first])
                first += 1
                var e = Int(head[u])
                while e >= 0 {
                    let v = Int(to[e])
                    if capacity[e] > Self.tiny, level[v] < 0 {
                        level[v] = level[u] + 1
                        queue[last] = Int32(v)
                        last += 1
                    }
                    e = Int(next[e])
                }
            }
            if level[sink] < 0 { break }
            var current = head
            path.removeAll(keepingCapacity: true)
            var u = source
            while true {
                if u == sink {
                    var flow = Double.infinity
                    for e in path { flow = Swift.min(flow, capacity[e]) }
                    var cut = 0
                    for k in path.indices.reversed() {
                        let e = path[k]
                        capacity[e] -= flow
                        capacity[e ^ 1] += flow
                        if capacity[e] <= Self.tiny { cut = k }
                    }
                    u = Int(to[path[cut] ^ 1])
                    path.removeSubrange(cut...)
                    continue
                }
                var e = Int(current[u])
                while e >= 0, !(capacity[e] > Self.tiny && level[Int(to[e])] == level[u] + 1) { e = Int(next[e]) }
                current[u] = Int32(e)
                if e >= 0 {
                    path.append(e)
                    u = Int(to[e])
                } else {
                    guard let back = path.popLast() else { break }
                    level[u] = -1
                    u = Int(to[back ^ 1])
                }
            }
        }
        return (0..<count).map { level[$0] >= 0 }
    }
}
