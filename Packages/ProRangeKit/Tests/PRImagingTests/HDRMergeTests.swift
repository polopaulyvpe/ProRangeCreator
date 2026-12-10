import PRCore
import PRImaging
import simd
import XCTest

/// Fusion HDR de photos à plusieurs expositions : la radiance de la scène est retrouvée, au-delà de 1 compris.
final class HDRMergeTests: XCTestCase {
    /// Scène de radiances (dégradé de 0,002 à 60, sur 15 EV) photographiée à l'exposition `exposure`, écrêtée à 1.
    private func scene(width: Int, height: Int) -> [SIMD3<Float>] {
        (0..<(width * height)).map { i in
            let t = Float(i % width) / Float(width - 1)
            let v = 0.002 * pow(Float(30_000), t)
            return SIMD3<Float>(v, v * 0.8, v * 0.6)
        }
    }

    private func photo(_ radiance: [SIMD3<Float>], width: Int, height: Int, exposure: Float) -> ImportedImage {
        ImportedImage(width: width, height: height, pixels: radiance.map { r in
            let c = simd_min(r * exposure, SIMD3<Float>(repeating: 1))
            return SIMD4<Float>(c.x, c.y, c.z, 1)
        })
    }

    func testMergeRecoversRadiance() throws {
        let width = 512, height = 8
        let radiance = scene(width: width, height: height)
        // Ordre mélangé, 3 EV d'écart : 1/8, 1, 8.
        let photos = [photo(radiance, width: width, height: height, exposure: 1),
                      photo(radiance, width: width, height: height, exposure: 8),
                      photo(radiance, width: width, height: height, exposure: 0.125)]
        let result = try HDRMerge.merge(photos)
        XCTAssertEqual(result.spanEV, 6, accuracy: 0.05)
        XCTAssertEqual(result.exposures[0], 1, accuracy: 0.01, "photo du milieu")
        XCTAssertEqual(result.exposures[1], 8, accuracy: 0.1)
        XCTAssertEqual(result.exposures[2], 0.125, accuracy: 0.002)
        // Radiance retrouvée partout où une photo au moins est bien exposée (de ~0,0005 à ~7,4).
        var checked = 0
        for x in stride(from: 0, to: width, by: 7) {
            let truth = radiance[x]
            guard truth.x > 0.001, truth.x < 7 else { continue }
            let merged = result.image.pixels[x]
            XCTAssertEqual(merged.x, truth.x, accuracy: truth.x * 0.03, "x = \(x)")
            XCTAssertEqual(merged.z, truth.z, accuracy: truth.z * 0.03)
            checked += 1
        }
        XCTAssertGreaterThan(checked, 40)
        // Au-delà de ce que voit la photo la plus sombre : valeur écrêtée de celle-ci, pas de trou.
        XCTAssertEqual(result.image.pixels[width - 1].x, 8, accuracy: 0.1)
    }

    func testMergeRejectsMismatchedSizes() {
        let a = ImportedImage(width: 4, height: 2, pixels: .init(repeating: [0.5, 0.5, 0.5, 1], count: 8))
        let b = ImportedImage(width: 2, height: 2, pixels: .init(repeating: [0.5, 0.5, 0.5, 1], count: 4))
        XCTAssertThrowsError(try HDRMerge.merge([a, b])) { XCTAssertEqual($0 as? HDRMerge.Failure, .sizeMismatch) }
        XCTAssertThrowsError(try HDRMerge.merge([a])) { XCTAssertEqual($0 as? HDRMerge.Failure, .notEnoughImages) }
    }
}
