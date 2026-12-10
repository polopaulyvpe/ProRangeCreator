import PRCore
import PRStorage
import simd
import XCTest

/// Outils de lumière de studio : anneau, caches, softbox en dégradé, extraction du soleil, placement par le reflet.
final class LightToolsTests: XCTestCase {
    private let width = 2048
    private var height: Int { width / 2 }

    /// Énergie (luminance × angle solide) d'un calque, intégrée sur la sphère.
    private func energy(_ layer: TiledLayer) -> Double {
        var total = 0.0
        let side = TileSize.side
        for coord in layer.storedTiles {
            let pixels = layer.tileFloatPixels(coord)
            for y in 0..<side {
                let py = coord.y * side + y
                guard py < layer.height else { continue }
                let theta = (Double(py) + 0.5) / Double(layer.height) * .pi
                let solidAngle = sin(theta) * (2 * .pi / Double(layer.width)) * (.pi / Double(layer.height))
                for x in 0..<side {
                    let p = pixels[y * side + x]
                    total += Double(Photometry.luminance(SIMD3<Float>(p.x, p.y, p.z))) * solidAngle
                }
            }
        }
        return total
    }

    func testRingHasAHole() {
        var ring = LightSource(kind: .ring, longitude: 0.4, latitude: 0.2)
        ring.size = 40 * .pi / 180
        ring.innerRatio = 0.6
        ring.softness = 0.1
        XCTAssertEqual(ring.coverage(ring.center), 0, accuracy: 1e-9, "trou au centre")
        // À 16° du centre (entre 12° et 20°) : pleine lumière.
        let east = simd_normalize(simd_cross(ring.center, [0, 1, 0]))
        let inBand = simd_normalize(ring.center * cos(16 * .pi / 180) + east * sin(16 * .pi / 180))
        XCTAssertEqual(ring.coverage(inBand), 1, accuracy: 1e-6)
        let outside = simd_normalize(ring.center * cos(25 * .pi / 180) + east * sin(25 * .pi / 180))
        XCTAssertEqual(ring.coverage(outside), 0, accuracy: 1e-9)
    }

    /// Énergie constante : l'anneau et la softbox en dégradé éclairent de 2^EV quelle que soit leur forme.
    func testRingAndGradientKeepEnergy() {
        var ring = LightSource(kind: .ring, longitude: -1, latitude: 0.1)
        ring.size = 30 * .pi / 180
        ring.ev = 1
        var graded = LightPreset.gradientBox.light
        graded.longitude = 1.2
        graded.latitude = -0.2
        graded.ev = 1
        for light in [ring, graded] {
            let layer = TiledLayer(name: "Lumière", width: width, height: height)
            LightRasterizer.render(light, into: layer)
            XCTAssertEqual(energy(layer), 2, accuracy: 2 * 0.06, "\(light.kind)")
        }
    }

    func testGradientIsBrighterAtTheTop() {
        var light = LightPreset.gradientBox.light
        light.longitude = 0
        light.latitude = 0
        let north = Vec3(0, 1, 0)
        let top = simd_normalize(light.center + north * tan(15 * .pi / 180))
        let bottom = simd_normalize(light.center - north * tan(15 * .pi / 180))
        XCTAssertGreaterThan(light.intensity(top), light.intensity(bottom) + 0.4)
        XCTAssertEqual(light.intensity(light.center), 1 - 0.85 / 2, accuracy: 0.01)
    }

    /// Un cache est noir et opaque : posé au-dessus d'un fond, il masque la lumière qu'il couvre.
    func testBlockerIsOpaqueBlack() {
        var flag = LightPreset.flag.light
        flag.longitude = 0.3
        flag.latitude = 0.1
        XCTAssertEqual(flag.radiance, .zero)
        let layer = TiledLayer(name: "Cache", width: width, height: height)
        LightRasterizer.render(flag, into: layer)
        let p = Equirect.pixel(from: flag.center, width: width, height: height)
        let c = layer.pixel(x: Int(p.x), y: Int(p.y))
        XCTAssertEqual(c.w, 1, accuracy: 1e-4, "opaque")
        XCTAssertEqual(Double(c.x + c.y + c.z), 0, accuracy: 1e-6, "noir")
        XCTAssertFalse(flag.exceedsHalfFloat)
    }

    /// Un soleil peint dans un ciel est retrouvé (position, taille, énergie), puis retiré du calque.
    func testSunExtractionFindsAndRemovesTheSun() throws {
        let sky: SIMD4<Float> = [0.4, 0.6, 1.0, 1]
        let layer = TiledLayer(name: "HDRI", width: width, height: height)
        layer.fill(sky)
        var sun = LightSource(kind: .sun, longitude: -0.8, latitude: 0.6)
        sun.size = 2 * .pi / 180
        sun.softness = 0
        sun.ev = 3
        sun.usesKelvin = false
        sun.color = [1, 0.9, 0.8]
        let sunLayer = TiledLayer(name: "Soleil", width: width, height: height)
        LightRasterizer.render(sun, into: sunLayer)
        // Composition « soleil par-dessus le ciel » (pixels prémultipliés).
        for coord in sunLayer.storedTiles {
            let top = sunLayer.tileFloatPixels(coord)
            var base = layer.tileFloatPixels(coord)
            for i in 0..<base.count { base[i] = top[i] + base[i] * (1 - top[i].w) }
            layer.replaceTile(coord, withPixels: base)
        }
        let found = try XCTUnwrap(SunExtractor.find(in: layer))
        XCTAssertLessThan(Sphere.angle(found.light.center, sun.center), 0.3 * .pi / 180, "position")
        XCTAssertEqual(found.light.size, sun.size, accuracy: 0.4 * .pi / 180, "taille")
        XCTAssertEqual(found.light.ev, 3, accuracy: 0.2, "énergie")
        XCTAssertGreaterThan(found.light.color.x, found.light.color.z, "couleur chaude")

        layer.beginOperation()
        SunExtractor.remove(found, from: layer)
        _ = layer.endOperation()
        let p = Equirect.pixel(from: sun.center, width: width, height: height)
        let c = layer.pixel(x: Int(p.x), y: Int(p.y))
        XCTAssertEqual(c.x, sky.x, accuracy: 0.05, "le ciel remplace le soleil")
        XCTAssertEqual(c.z, sky.z, accuracy: 0.05)
    }

    func testNoSunInADimLayer() {
        let layer = TiledLayer(name: "Gris", width: 512, height: 256)
        layer.fill([0.5, 0.5, 0.5, 1])
        XCTAssertNil(SunExtractor.find(in: layer))
    }

    /// Le centre de la sphère chrome reflète ce qui est derrière la caméra ; son bord droit, ce qui est à droite.
    func testReflectionPlacement() throws {
        let rotation = matrix_identity_double3x3
        let center = try XCTUnwrap(LightingPreview.reflectedDirection(sx: 0, sy: 0, rotation: rotation))
        XCTAssertEqual(simd_distance(center, [0, 0, 1]), 0, accuracy: 1e-9)
        let edge = try XCTUnwrap(LightingPreview.reflectedDirection(sx: 0.7071, sy: 0, rotation: rotation))
        XCTAssertGreaterThan(edge.x, 0.99)
        XCTAssertNil(LightingPreview.reflectedDirection(sx: 0.9, sy: 0.9, rotation: rotation))
    }

    /// Anciens projets : les nouveaux champs sont optionnels, une lumière d'avant se relit.
    func testOldLightDecodes() throws {
        let old = LightSource(kind: .disc)
        var data = try JSONEncoder().encode(old)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object.removeValue(forKey: "innerRatio")
        object.removeValue(forKey: "isBlocker")
        object.removeValue(forKey: "gradient")
        data = try JSONSerialization.data(withJSONObject: object)
        let back = try JSONDecoder().decode(LightSource.self, from: data)
        XCTAssertFalse(back.blocks)
        XCTAssertEqual(back.radiance, old.radiance)
    }
}
