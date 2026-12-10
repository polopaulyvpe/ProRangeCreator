import PRCore
import PRStorage
import simd
import XCTest

/// Outils d'éclairage pour la 3D : température de couleur, énergie des sources, ciel physique, harmoniques, mesures.
final class LightingTests: XCTestCase {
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

    func testColorTemperature() {
        let white = ColorTemperature.linearRGB(kelvin: 6500)
        XCTAssertEqual(Double(white.x), 1, accuracy: 0.02)
        XCTAssertEqual(Double(white.y), 1, accuracy: 0.02)
        XCTAssertEqual(Double(white.z), 1, accuracy: 0.02)
        let warm = ColorTemperature.linearRGB(kelvin: 2500), cold = ColorTemperature.linearRGB(kelvin: 12000)
        XCTAssertGreaterThan(warm.x, warm.z, "2 500 K : orangé")
        XCTAssertGreaterThan(cold.z, cold.x, "12 000 K : bleuté")
        for kelvin in [2500.0, 3200, 4500, 6500, 9000] {
            let c = ColorTemperature.linearRGB(kelvin: kelvin)
            XCTAssertEqual(Double(Photometry.luminance(c)), 1, accuracy: 1e-3, "luminance 1 à \(kelvin) K")
            let back = try? XCTUnwrap(ColorTemperature.kelvin(of: c))
            XCTAssertEqual(back ?? 0, kelvin, accuracy: kelvin * 0.06, "\(kelvin) K relu")
        }
    }

    /// Énergie constante : l'éclairement total vaut 2^EV quelle que soit la taille de la source.
    func testLightEnergyDoesNotDependOnSize() {
        for kind in [LightSource.Kind.sun, .disc, .rectangle] {
            for size in [2.0, 15.0, 40.0] {
                var light = LightSource(kind: kind, longitude: 0.7, latitude: 0.3)
                light.size = size * .pi / 180
                light.height = size * 0.6 * .pi / 180
                light.ev = 1
                light.constantEnergy = true
                let layer = TiledLayer(name: "Lumière", width: width, height: height)
                LightRasterizer.render(light, into: layer)
                XCTAssertEqual(energy(layer), 2, accuracy: 2 * 0.06, "\(kind) \(size)°")
            }
        }
    }

    /// Les tuiles visées couvrent tout ce que la lumière touche, y compris près d'un pôle et sur la couture.
    func testAffectedTilesCoverTheLight() {
        let cases: [(LightSource.Kind, Double, Double)] = [(.disc, .pi - 0.05, 0.2), (.disc, 0.3, 1.45), (.rectangle, -3.1, -0.4)]
        for (kind, longitude, latitude) in cases {
            var light = LightSource(kind: kind, longitude: longitude, latitude: latitude)
            light.size = 25 * .pi / 180
            let tiles = LightRasterizer.affectedTiles(light, width: width, height: height)
            let side = TileSize.side
            for py in stride(from: 0, to: height, by: 2) {
                for px in stride(from: 0, to: width, by: 2) where light.coverage(Equirect.direction(x: px, y: py, width: width, height: height)) > 0 {
                    XCTAssertTrue(tiles.contains(TileCoord(x: px / side, y: py / side)), "\(kind) (\(px), \(py)) hors des tuiles")
                }
            }
        }
    }

    func testPhysicalSky() {
        var light = LightSource(kind: .sky, longitude: 0.4, latitude: 0.35)
        light.ev = 0
        light.sunEV = nil
        let sky = PhysicalSky(light)
        let zenith = Photometry.luminance(sky.radiance([0, 1, 0]))
        XCTAssertEqual(Double(zenith), 1, accuracy: 0.02, "zénith à 2^EV")
        let towardSun = sky.radiance(Equirect.direction(latitude: 0.2, longitude: 0.4))
        let away = sky.radiance(Equirect.direction(latitude: 0.2, longitude: 0.4 + .pi))
        XCTAssertGreaterThan(Photometry.luminance(towardSun), Photometry.luminance(away), "plus clair côté soleil")
        XCTAssertGreaterThan(away.z, away.x, "ciel bleu à l'opposé du soleil")
        let ground1 = sky.radiance(Equirect.direction(latitude: -0.5, longitude: 1)), ground2 = sky.radiance([0, -1, 0])
        XCTAssertEqual(ground1, ground2, "sol uniforme")
        XCTAssertGreaterThan(Photometry.luminance(ground1), 0)
        XCTAssertTrue(sky.radiance([0, 1, 0]).x.isFinite)

        // Soleil intégré : énergie 2^sunEV en plus du ciel.
        light.sunEV = 1
        let layer = TiledLayer(name: "Ciel", width: width, height: height)
        LightRasterizer.render(light, into: layer)
        let withSun = energy(layer)
        light.sunEV = nil
        LightRasterizer.render(light, into: layer)
        XCTAssertEqual(withSun - energy(layer), 2, accuracy: 0.25, "soleil du ciel")
        XCTAssertFalse(LightSource(kind: .sky).exceedsHalfFloat, "réglages par défaut dans le 16 bits")
        XCTAssertFalse(LightSource(kind: .sun).exceedsHalfFloat)
    }

    func testIrradianceFromHarmonics() {
        let w = 64, h = 32
        let uniform = [SIMD3<Float>](repeating: [1, 1, 1], count: w * h)
        let preview = LightingPreview(environment: uniform, width: w, height: h)
        for n in [Vec3(0, 1, 0), Vec3(1, 0, 0), Vec3(0, -1, 0), simd_normalize(Vec3(1, 1, -1))] {
            XCTAssertEqual(Double(preview.harmonics.irradiance(n).x), .pi, accuracy: 0.03, "ciel uniforme : E = π")
            XCTAssertEqual(Double(preview.shade(.gray, normal: n, view: [0, 0, -1]).y), 0.18, accuracy: 0.003)
        }
        // Lumière venue du haut : le dessus de la sphère est plus éclairé que le dessous.
        var top = [SIMD3<Float>](repeating: .zero, count: w * h)
        for y in 0..<(h / 4) { for x in 0..<w { top[y * w + x] = [4, 4, 4] } }
        let lit = LightingPreview(environment: top, width: w, height: h)
        XCTAssertGreaterThan(lit.harmonics.irradiance([0, 1, 0]).x, lit.harmonics.irradiance([0, -1, 0]).x * 5)
        let image = lit.renderSphere(.chrome, side: 32, rotation: matrix_identity_double3x3, display: DisplayTransform())
        XCTAssertEqual(image.count, 32 * 32 * 4)
        XCTAssertEqual(image[(16 * 32 + 16) * 4 + 3], 255, "centre opaque")
        XCTAssertEqual(image[3], 0, "coin transparent")
    }

    func testLuminanceStats() {
        let w = 64, h = 32
        var env = [SIMD3<Float>](repeating: [0.5, 0.5, 0.5], count: w * h)
        for y in 0..<(h / 2) { for x in 0..<w { env[y * w + x] = [2, 2, 2] } }
        let stats = LuminanceStats(environment: env, width: w, height: h, exposure: 0)
        XCTAssertEqual(stats.clippedFraction, 0.5, accuracy: 0.01)
        XCTAssertEqual(stats.maxEV ?? 0, 1, accuracy: 1e-3)
        XCTAssertEqual(stats.minEV ?? 0, -1, accuracy: 1e-3)
        XCTAssertEqual(stats.bins.reduce(0, +), 1, accuracy: 1e-6)
        XCTAssertEqual(stats.groundIrradiance, 2 * .pi, accuracy: 0.05, "sol : 2 × π")
        XCTAssertEqual(LuminanceStats(environment: env, width: w, height: h, exposure: -2).clippedFraction, 0, accuracy: 1e-9)
    }
}
