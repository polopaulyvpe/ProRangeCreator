import Foundation
import PRCore
import PRStorage
import simd
import XCTest

/// Remplissage et sélection automatique accélérés (décision par tuile, travées, tuiles d'une couleur) : même zone et mêmes
/// pixels que l'algorithme d'origine, pixel par pixel, gardé ici comme référence.
final class FloodFillReferenceTests: XCTestCase {
    /// Algorithme d'origine : chaque pixel testé (clé encodée), un voisin empilé par pixel rempli.
    private func referenceMask(_ layer: TiledLayer, from seed: Vec3, threshold: Float) -> [Bool] {
        let w = layer.width, h = layer.height
        let sampler = LayerSampler(layer)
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
                        let opposite = (cx + w / 2) % w
                        if !filled[y * w + opposite] { stack.append((opposite, y)) }
                    }
                }
                cx = (cx + 1) % w
            }
        }
        return filled
    }

    /// Remplissage d'origine : chaque pixel du masque recomposé, tuile par tuile.
    private func referenceFill(_ layer: TiledLayer, mask: [Bool], color: SIMD4<Float>, space: BlendSpace) {
        let side = TileSize.side
        let dab = SphericalDab(center: [0, 0, -1], radius: 1, hardness: 1, color: color)
        for ty in 0..<layer.tilesDown {
            for tx in 0..<layer.tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                var pixels = layer.tileFloatPixels(coord)
                var any = false
                for y in 0..<side {
                    for x in 0..<side {
                        let gx = tx * side + x, gy = ty * side + y
                        guard gx < layer.width, gy < layer.height, mask[gy * layer.width + gx] else { continue }
                        SphericalRasterizer.apply(dab, coverage: 1, to: &pixels[y * side + x], space: space)
                        any = true
                    }
                }
                if any { layer.replaceTile(coord, withPixels: pixels) }
            }
        }
    }

    /// Calque varié : fond d'une couleur sur une moitié des tuiles, taches dures et douces, trous gommés, bande à
    /// l'équateur (le nord séparé du sud), couleurs proches pour les seuils.
    private func makeLayer(width: Int, height: Int, seed: UInt64) -> TiledLayer {
        let layer = TiledLayer(name: "t", width: width, height: height)
        var random = seed
        func next() -> Double {
            random = random &* 6364136223846793005 &+ 1442695040888963407
            return Double(random >> 11) / Double(1 << 53)
        }
        for ty in 0..<layer.tilesDown {
            for tx in 0..<layer.tilesAcross where (tx + ty) % 2 == 0 {
                layer.replaceTile(TileCoord(x: tx, y: ty), withUniform: [0.3, 0.3, 0.32, 1])
            }
        }
        for _ in 0..<40 {
            let center = Equirect.direction(latitude: (next() - 0.5) * 3, longitude: (next() - 0.5) * 2 * .pi)
            let grey = Float(0.25 + 0.1 * next())
            let alpha = Float(next() < 0.5 ? 1 : 0.5 + 0.5 * next())
            layer.stamp(SphericalDab(center: center, radius: 0.05 + 0.3 * next(), hardness: next() < 0.5 ? 1 : 0.4,
                                     color: SIMD4<Float>(grey * alpha, 0.3 * alpha, 0.35 * alpha, alpha)))
        }
        for _ in 0..<8 {
            let center = Equirect.direction(latitude: (next() - 0.5) * 3, longitude: (next() - 0.5) * 2 * .pi)
            layer.stamp(SphericalDab(center: center, radius: 0.1 + 0.2 * next(), hardness: 1, color: [0, 0, 0, 1], mode: .erase))
        }
        for i in 0..<48 {
            let longitude = -Double.pi + Double(i) * 2 * .pi / 48
            layer.stamp(SphericalDab(center: Equirect.direction(latitude: 0.2, longitude: longitude), radius: 0.12, hardness: 1,
                                     color: [0.05, 0.05, 0.05, 1]))
        }
        return layer
    }

    private func assertSamePixels(_ a: TiledLayer, _ b: TiledLayer, _ label: String) {
        for ty in 0..<a.tilesDown {
            for tx in 0..<a.tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                XCTAssertEqual(a.isStored(coord), b.isStored(coord), "\(label) : tuile \(coord) présente d'un côté seulement")
                if a.tileFloatPixels(coord) != b.tileFloatPixels(coord) {
                    XCTFail("\(label) : pixels différents dans la tuile \(coord)")
                    return
                }
            }
        }
    }

    func testMaskMatchesPixelByPixelFill() {
        // Tuiles entières et partielles (700 × 350), plusieurs graines (couture, pôles, fond, tache, trou), plusieurs seuils.
        for (width, height) in [(1024, 512), (700, 350)] {
            let layer = makeLayer(width: width, height: height, seed: UInt64(width))
            let seeds = [
                Equirect.direction(latitude: 0.8, longitude: -3.13), Equirect.direction(latitude: 1.55, longitude: 0.3),
                Equirect.direction(latitude: -1.55, longitude: 2), Equirect.direction(latitude: -0.6, longitude: 0.9),
                Equirect.direction(latitude: 0.2, longitude: 0), Equirect.direction(latitude: 0.5, longitude: -1.7),
            ]
            for seed in seeds {
                for threshold: Float in [0, 0.03, 0.25] {
                    let fast = layer.floodMask(from: seed, threshold: threshold)
                    let reference = referenceMask(layer, from: seed, threshold: threshold)
                    XCTAssertEqual(fast.count, reference.count)
                    let differences = zip(fast, reference).filter { $0 != $1 }.count
                    XCTAssertEqual(differences, 0, "\(width) × \(height), graine \(seed), seuil \(threshold)")
                }
            }
        }
    }

    func testFillMatchesPixelByPixelFill() {
        for (width, height) in [(1024, 512), (700, 350)] {
            let original = makeLayer(width: width, height: height, seed: UInt64(height))
            for (index, seed) in [Equirect.direction(latitude: 0.9, longitude: 1), Equirect.direction(latitude: -1.2, longitude: -2.5)]
                .enumerated() {
                for space in [BlendSpace.perceptual, .linear] {
                    let fast = original.duplicate()
                    let reference = original.duplicate()
                    let color = SIMD4<Float>(0.9, 0.2, 0.1, index == 0 ? 1 : 0.6)
                    fast.beginOperation()
                    let tiles = fast.floodFill(from: seed, color: color, threshold: 0.05, space: space)
                    let deltas = fast.endOperation()
                    XCTAssertFalse(tiles.isEmpty)
                    XCTAssertEqual(Set(deltas.map(\.coord)).isSubset(of: tiles), true)
                    referenceFill(reference, mask: referenceMask(original, from: seed, threshold: 0.05), color: color, space: space)
                    assertSamePixels(fast, reference, "\(width) × \(height), graine \(index), \(space)")
                }
            }
        }
    }

    func testFilledEmptyAndUniformTilesStayUniform() {
        let layer = TiledLayer(name: "t", width: 1024, height: 512)
        layer.replaceTile(TileCoord(x: 1, y: 0), withUniform: [0, 0, 0, 0])
        XCTAssertFalse(layer.isStored(TileCoord(x: 1, y: 0)), "une couleur transparente supprime la tuile")
        layer.replaceTile(TileCoord(x: 2, y: 1), withUniform: [0.2, 0.2, 0.2, 1])
        // Graine dans la tuile (0, 0), vide ([0, 0, -1] tomberait dans la tuile grise).
        layer.floodFill(from: Equirect.direction(latitude: 0.9, longitude: -2.5), color: [0.1, 0.4, 0.8, 1], threshold: 0.01,
                        space: .perceptual)
        // Le calque vide est rempli partout, sauf la tuile grise (autre couleur), qui reste d'une couleur elle aussi.
        for ty in 0..<layer.tilesDown {
            for tx in 0..<layer.tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                XCTAssertNotNil(layer.uniformPixel(at: coord), "tuile \(coord) d'une couleur")
            }
        }
        XCTAssertEqual(layer.uniformPixel(at: TileCoord(x: 2, y: 1))?.x ?? 0, 0.2, accuracy: 1e-3)
        XCTAssertEqual(layer.uniformPixel(at: TileCoord(x: 0, y: 0))?.z ?? 0, 0.8, accuracy: 1e-3)
    }
}
