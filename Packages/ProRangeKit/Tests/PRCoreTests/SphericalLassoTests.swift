import PRCore
import simd
import XCTest

/// Lasso rempli sur la sphère (retour de Paul du 2026-12-20 : un lasso qui fait le tour était coupé au milieu).
final class SphericalLassoTests: XCTestCase {
    private func ring(latitude: Double, from a: Double, to b: Double, steps: Int) -> [Vec3] {
        (0...steps).map { i in Equirect.direction(latitude: latitude, longitude: a + (b - a) * Double(i) / Double(steps)) }
    }

    private func at(_ latitude: Double, _ longitude: Double) -> Vec3 {
        Equirect.direction(latitude: latitude, longitude: longitude)
    }

    /// Bande tout autour : aller par le haut vers l'est, retour par le bas vers l'ouest.
    private func band(top: Double, bottom: Double) -> [Vec3] {
        ring(latitude: top, from: -.pi, to: .pi, steps: 360) + ring(latitude: bottom, from: .pi, to: -.pi, steps: 360)
    }

    func testBandAroundTheWholeHorizonIsSelectedAllTheWayRound() throws {
        let forward = band(top: 0.35, bottom: -0.45)
        for points in [forward, Array(forward.reversed())] {
            let lasso = try XCTUnwrap(SphericalLasso(points))
            XCTAssertEqual(lasso.winding, 0)
            for k in 0..<36 {
                let lon = -.pi + 0.05 + Double(k) * (2 * .pi - 0.1) / 35
                XCTAssertTrue(lasso.contains(at(0, lon)), "longitude \(lon)")
                XCTAssertFalse(lasso.contains(at(0.6, lon)))
                XCTAssertFalse(lasso.contains(at(-0.7, lon)))
            }
            XCTAssertFalse(lasso.contains([0, 1, 0]))
            XCTAssertFalse(lasso.contains([0, -1, 0]))
        }
        // Plus large que la moitié de la sphère : c'est toujours la bande, pas les deux calottes.
        let wide = try XCTUnwrap(SphericalLasso(band(top: 0.8, bottom: -0.8)))
        XCTAssertTrue(wide.contains(at(0, 2)))
        XCTAssertTrue(wide.contains(at(0.7, -2.5)))
        XCTAssertFalse(wide.contains([0, 1, 0]))
    }

    func testBandOverThePolesIsSelectedToo() throws {
        // La même bande, tournée : elle passe par le plafond et le sol (Y devient X).
        func turn(_ d: Vec3) -> Vec3 { [d.y, -d.x, d.z] }
        let lasso = try XCTUnwrap(SphericalLasso(band(top: 0.3, bottom: -0.3).map(turn)))
        for k in 0..<24 {
            let lon = -.pi + 0.05 + Double(k) * (2 * .pi - 0.1) / 23
            XCTAssertTrue(lasso.contains(turn(at(0, lon))), "longitude \(lon)")
            XCTAssertFalse(lasso.contains(turn(at(0.6, lon))))
        }
        XCTAssertTrue(lasso.contains([0, 1, 0]), "zénith")
        XCTAssertTrue(lasso.contains([0, -1, 0]), "nadir")
        XCTAssertFalse(lasso.contains([1, 0, 0]))
    }

    func testLineAroundTheHorizonSelectsTheSmallerCap() throws {
        let lasso = try XCTUnwrap(SphericalLasso(ring(latitude: 0.17, from: -.pi, to: .pi - 0.02, steps: 359)))
        XCTAssertNotEqual(lasso.winding, 0)
        XCTAssertTrue(lasso.contains([0, 1, 0]))
        XCTAssertTrue(lasso.contains(at(0.5, 1)))
        XCTAssertFalse(lasso.contains(at(0, 1)))
        XCTAssertFalse(lasso.contains([0, -1, 0]))
    }

    func testSmallLassosAcrossTheSeamAndAroundTheZenith() throws {
        // Autour de l'arrière (+Z, sur la couture de l'image) : 10° de rayon.
        let back = Vec3(0, 0, 1)
        let frame = TangentFrame(center: back)
        let seam = (0..<72).map { i -> Vec3 in
            let a = Double(i) / 72 * 2 * .pi
            return frame.unproject(SIMD2<Double>(0.17 * cos(a), 0.17 * sin(a)))
        }
        let around = try XCTUnwrap(SphericalLasso(seam))
        XCTAssertTrue(around.contains(back))
        XCTAssertTrue(around.contains(at(0.05, .pi - 0.05)))
        XCTAssertTrue(around.contains(at(-0.05, -.pi + 0.05)))
        XCTAssertFalse(around.contains(at(0, .pi - 0.3)))
        XCTAssertFalse(around.contains([0, 0, -1]))

        // Autour du plafond (la lampe) : 20° de rayon.
        let zenith = ring(latitude: .pi / 2 - 0.35, from: 0, to: 2 * .pi - 0.05, steps: 120)
        let lamp = try XCTUnwrap(SphericalLasso(zenith))
        XCTAssertTrue(lamp.contains([0, 1, 0]))
        XCTAssertTrue(lamp.contains(at(1.4, 2)))
        XCTAssertFalse(lamp.contains(at(1, 2)))
        XCTAssertFalse(lamp.contains(at(0, 0)))
    }

    func testTooFewPointsIsNoLasso() {
        XCTAssertNil(SphericalLasso([[0, 0, -1], [0.1, 0, -1]]))
    }
}
