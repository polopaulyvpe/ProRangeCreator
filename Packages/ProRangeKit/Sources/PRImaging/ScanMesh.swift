import Foundation
import PRCore
import simd

/// Déformation douce d'une photo du scan : une grille de petits décalages, en part de la largeur de la photo. Un iPad tenu à
/// bout de bras se déplace en tournant, et ce qui est proche glisse devant ce qui est loin : aucune rotation ne peut remettre
/// deux photos exactement l'une sur l'autre. Chaque photo est donc légèrement étirée pour que ses lignes continuent celles
/// des photos voisines ; la grille est raide, les murs restent droits.
public struct ScanMesh: Sendable, Equatable {
    static let columns = 9
    static let rows = 7
    static let limit = 0.1

    var nodes = [SIMD2<Double>](repeating: .zero, count: ScanMesh.columns * ScanMesh.rows)

    /// Nœud en haut à gauche de la maille qui contient le point (part de la photo, 0…1), et poids des quatre nœuds.
    @inline(__always)
    static func cell(_ u: Double, _ v: Double) -> (Int, SIMD4<Double>) {
        let x = Swift.min(Double(columns) - 1.001, Swift.max(0, u * Double(columns - 1)))
        let y = Swift.min(Double(rows) - 1.001, Swift.max(0, v * Double(rows - 1)))
        let i = Int(x), j = Int(y)
        let fx = x - Double(i), fy = y - Double(j)
        return (j * columns + i, SIMD4((1 - fx) * (1 - fy), fx * (1 - fy), (1 - fx) * fy, fx * fy))
    }

    @inline(__always)
    func offset(_ u: Double, _ v: Double) -> SIMD2<Double> {
        let (n, w) = Self.cell(u, v)
        let top: SIMD2<Double> = nodes[n] * w.x + nodes[n + 1] * w.y
        let bottom: SIMD2<Double> = nodes[n + Self.columns] * w.z + nodes[n + Self.columns + 1] * w.w
        return top + bottom
    }
}

extension ScanAnalysis {
    /// Étire chaque photo pour la poser sur la moyenne des autres (Lucas-Kanade sur la grille, moindres carrés robustes).
    /// - Parameters:
    ///   - radius: flou des deux images, en cases ; large d'abord, pour rattraper les grands écarts.
    ///   - stiffness: résistance de la grille.
    func bendAll(radius: Int, stiffness: Double) {
        // x : gris × poids, y : poids. Le centre des photos domine.
        var sums = [SIMD4<Float>](repeating: .zero, count: width * height)
        func put(_ i: Int, _ sign: Float) {
            let layer = layers[i]
            for row in 0..<layer.height {
                for column in 0..<layer.width {
                    let cell = row * layer.width + column
                    guard layer.color[cell].w > 0 else { continue }
                    let w = (layer.edge[cell] * layer.edge[cell] + 1e-4) * sign
                    sums[(row + layer.y0) * width + (column + layer.x0) % width] += SIMD4<Float>(gray(i, cell) * w, w, 0, 0)
                }
            }
        }
        for i in photos.indices { put(i, 1) }
        for i in photos.indices {
            put(i, -1)
            // Seulement autour de la photo, avec la marge du flou.
            let layer = layers[i], margin = 2 * radius + 1
            let top = Swift.max(0, layer.y0 - margin), bottom = Swift.min(height, layer.y0 + layer.height + margin)
            let across = Swift.min(width, layer.width + 2 * margin)
            var map = [SIMD4<Float>](repeating: .zero, count: across * Swift.max(0, bottom - top))
            for y in top..<Swift.max(top, bottom) {
                for x in 0..<across {
                    let s = sums[y * width + (x + layer.x0 - margin + width) % width]
                    if s.y > 1e-5 { map[(y - top) * across + x] = SIMD4<Float>(s.x / s.y, 1, 0, 0) }
                }
            }
            map = ScanGrid.blur(map, across, radius)
            let window = Window(map: map, width: across, top: top, margin: margin)
            if let mesh = bend(i, onto: window, radius: radius, stiffness: stiffness) { setMesh(mesh, of: i) }
            put(i, 1)
        }
    }

    /// Morceau du panorama autour d'une photo.
    private struct Window {
        let map: [SIMD4<Float>]
        let width: Int
        let top: Int
        let margin: Int
    }

    /// Nouvelle grille de la photo `i` ; nil si elle ne colle pas mieux qu'avant.
    private func bend(_ i: Int, onto window: Window, radius: Int, stiffness: Double) -> ScanMesh? {
        struct Sample {
            let direction: Vec3
            let inverse: Double
            let value: Double
        }
        let layer = layers[i], size = width
        var samples: [Sample] = []
        for y in stride(from: Swift.max(1, layer.y0), to: Swift.min(height - 1, layer.y0 + layer.height), by: 2) {
            let narrow = Swift.max(0.05, cos((0.5 - (Double(y) + 0.5) / Double(height)) * .pi))
            for column in stride(from: 1, to: layer.width, by: Swift.max(2, Int((2 / narrow).rounded()))) {
                guard layer.color[(y - layer.y0) * layer.width + column].w == 1 else { continue }
                let x = (column + layer.x0) % size
                let m = window.map[(y - window.top) * window.width + (column + window.margin) % window.width]
                guard m.y > 0.6 else { continue }
                samples.append(Sample(direction: Equirect.direction(x: x, y: y, width: size, height: height),
                                      inverse: Double(inverseDepth[y * size + x]), value: Double(m.x / m.y)))
            }
        }
        guard samples.count >= 60 else { return nil }

        var photo = photos[i]
        let w = photo.image.width, h = photo.image.height
        let image = softGray(of: i, radius: radius)
        func value(_ x: Double, _ y: Double) -> Double {
            let px = Swift.min(Double(w - 1), Swift.max(0, x - 0.5)), py = Swift.min(Double(h - 1), Swift.max(0, y - 0.5))
            let x0 = Int(px), y0 = Int(py)
            let x1 = Swift.min(w - 1, x0 + 1), y1 = Swift.min(h - 1, y0 + 1)
            let fx = px - Double(x0), fy = py - Double(y0)
            let top = Double(image[y0 * w + x0]) * (1 - fx) + Double(image[y0 * w + x1]) * fx
            let bottom = Double(image[y1 * w + x0]) * (1 - fx) + Double(image[y1 * w + x1]) * fx
            return top * (1 - fy) + bottom * fy
        }
        /// Écarts (panorama moins photo) aux points de la photo où tombent les échantillons.
        func residuals() -> [(point: SIMD2<Double>, value: Double)] {
            let camera = ScanCamera(photo, origin: origin)
            return samples.compactMap { s -> (point: SIMD2<Double>, value: Double)? in
                guard let p = camera.project(s.direction, s.inverse) else { return nil }
                return (p, s.value - value(p.x, p.y))
            }
        }
        func middle(_ list: [(point: SIMD2<Double>, value: Double)]) -> Double {
            list.map { $0.value }.sorted()[list.count / 2]
        }
        func error(_ list: [(point: SIMD2<Double>, value: Double)], _ offset: Double) -> Double {
            list.reduce(0.0) { $0 + Swift.min(0.5, abs($1.value - offset)) } / Double(list.count)
        }

        var mesh = photo.mesh ?? ScanMesh()
        photo.mesh = mesh
        var list = residuals()
        guard list.count >= 60 else { return nil }
        let before = error(list, middle(list))
        let columns = ScanMesh.columns, rows = ScanMesh.rows
        let n = columns * rows * 2
        let across = Double(w), down = Double(h)
        for _ in 0..<4 {
            let offset = middle(list)
            var matrix = [Double](repeating: 0, count: n * n)
            var rhs = [Double](repeating: 0, count: n)
            for (p, raw) in list {
                let r = raw - offset
                let weight = Swift.min(1, 0.1 / Swift.max(1e-6, abs(r)))
                let dx: Double = value(p.x + 1, p.y) - value(p.x - 1, p.y)
                let dy: Double = value(p.x, p.y + 1) - value(p.x, p.y - 1)
                let slope = SIMD2<Double>(dx, dy) * (across / 2)
                let (node, factors) = ScanMesh.cell(p.x / across, p.y / down)
                let ids = SIMD4<Int>(node, node + 1, node + columns, node + columns + 1)
                for a in 0..<4 {
                    for c in 0..<2 {
                        let row = ids[a] * 2 + c
                        let g = weight * slope[c] * factors[a]
                        rhs[row] += g * r
                        for b in 0..<4 {
                            let column = ids[b] * 2
                            matrix[row * n + column] += g * slope.x * factors[b]
                            matrix[row * n + column + 1] += g * slope.y * factors[b]
                        }
                    }
                }
            }
            // Raideur entre nœuds voisins, et légère retenue vers la photo d'origine.
            let link = stiffness * Double(list.count) / Double(columns * rows)
            func tie(_ a: Int, _ b: Int) {
                let gap = mesh.nodes[a] - mesh.nodes[b]
                for c in 0..<2 {
                    let i = a * 2 + c, j = b * 2 + c
                    matrix[i * n + i] += link
                    matrix[j * n + j] += link
                    matrix[i * n + j] -= link
                    matrix[j * n + i] -= link
                    rhs[i] -= link * gap[c]
                    rhs[j] += link * gap[c]
                }
            }
            for y in 0..<rows {
                for x in 0..<columns {
                    let k = y * columns + x
                    if x + 1 < columns { tie(k, k + 1) }
                    if y + 1 < rows { tie(k, k + columns) }
                    for c in 0..<2 {
                        let i = k * 2 + c
                        matrix[i * n + i] += link * 0.1
                        rhs[i] -= link * 0.1 * mesh.nodes[k][c]
                    }
                }
            }
            guard let step = ScanGrid.solve(matrix, rhs) else { return nil }
            for k in mesh.nodes.indices {
                let next = mesh.nodes[k] + SIMD2<Double>(step[k * 2], step[k * 2 + 1])
                mesh.nodes[k] = simd_clamp(next, SIMD2(repeating: -ScanMesh.limit), SIMD2(repeating: ScanMesh.limit))
            }
            photo.mesh = mesh
            list = residuals()
            guard list.count >= 60 else { return nil }
        }
        return error(list, middle(list)) < before ? mesh : nil
    }

    /// Luminance de la photo (log2, lumière corrigée), floutée : deux moyennes glissantes.
    private func softGray(of i: Int, radius: Int) -> [Float] {
        let photo = photos[i]
        let w = photo.image.width, h = photo.image.height
        let camera = ScanCamera(photo, origin: origin)
        var values = [Float](repeating: 0, count: w * h)
        for y in 0..<h {
            for x in 0..<w {
                let r2 = camera.radiusSquared([Double(x) + 0.5, Double(y) + 0.5])
                values[y * w + x] = gray(photo.image.pixels[y * w + x], of: i, radiusSquared: r2)
            }
        }
        guard radius > 0 else { return values }
        let scale = 1 / Float(2 * radius + 1)
        var other = values
        for _ in 0..<2 {
            for y in 0..<h {
                for x in 0..<w {
                    var sum: Float = 0
                    for k in -radius...radius { sum += values[y * w + Swift.min(w - 1, Swift.max(0, x + k))] }
                    other[y * w + x] = sum * scale
                }
            }
            for y in 0..<h {
                for x in 0..<w {
                    var sum: Float = 0
                    for k in -radius...radius { sum += other[Swift.min(h - 1, Swift.max(0, y + k)) * w + x] }
                    values[y * w + x] = sum * scale
                }
            }
        }
        return values
    }
}
