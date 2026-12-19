import PRCore
import simd
import XCTest

final class WatercolorTests: XCTestCase {
    private let front = SIMD3<Float>(0, 0, -1)

    func testNoWaterNoPaint() {
        XCTAssertEqual(WatercolorStyle(radius: 0.1).deposit(water: 0, load: 0, at: front, pixel: 0.001).alpha, 0)
    }

    func testEdgeIsDarkerThanTheMiddle() {
        // Moyenne sur beaucoup de directions : le liseré est inégal, mais plus chargé que l'intérieur.
        var style = WatercolorStyle(radius: 0.1, granulation: 0, blooms: 0)
        style.edge = 1
        style.wobble = 0
        func mean(_ water: Float) -> Float {
            var sum: Float = 0
            for i in 0..<400 {
                let a = Float(i) * 0.0157
                sum += style.deposit(water: water, load: water * 0.6, at: SIMD3<Float>(sin(a), 0, -cos(a)), pixel: 0.001).alpha
            }
            return sum / 400
        }
        XCTAssertGreaterThan(mean(0.26), mean(0.8) * 1.15)
    }

    /// Bord franc : un voile pâle et effiloché déborde un peu au-delà (l'eau gagne les fibres du papier).
    func testCrispEdgeHasAPaleFibrousHalo() {
        var style = WatercolorStyle(radius: 0.1, granulation: 0, blooms: 0)
        style.wobble = 0
        style.softness = 0
        func alphas(_ water: Float) -> [Float] {
            (0..<400).map { i in
                let a = Float(i) * 0.0157
                return style.deposit(water: water, load: water * 0.6, at: SIMD3<Float>(sin(a), 0, -cos(a)), pixel: 0.001).alpha
            }
        }
        let halo = alphas(0.14), inside = alphas(0.8)
        let mean = halo.reduce(0, +) / 400, insideMean = inside.reduce(0, +) / 400
        XCTAssertGreaterThan(mean, 0.005, "voile au-delà du bord")
        XCTAssertLessThan(mean, insideMean * 0.3, "voile pâle")
        XCTAssertGreaterThan(halo.max()! - halo.min()!, mean * 0.5, "voile effiloché, pas uniforme")
    }

    func testPatternNeverRepeats() {
        // Le même décalage partout ne redonne jamais la même suite de valeurs.
        let style = WatercolorStyle(radius: 0.05)
        func line(_ start: Float) -> [Float] {
            (0..<200).map { i in
                let a = start + Float(i) * 0.002
                return style.deposit(water: 0.7, load: 0.4, at: SIMD3<Float>(sin(a), 0, -cos(a)), pixel: 0.001).alpha
            }
        }
        let first = line(0)
        for k in 1...12 {
            let other = line(Float(k) * 0.45)
            let gap = zip(first, other).reduce(Float(0)) { $0 + abs($1.0 - $1.1) } / 200
            XCTAssertGreaterThan(gap, 0.01, "décalage \(k)")
        }
    }

    func testEachStrokeHasItsOwnPattern() throws {
        let brush = try XCTUnwrap(BuiltInBrushes.all.first { $0.name == "Lavis" }).settings
        let a = brush.strokeStyle(color: .one, mode: .paint, seed: 1).watercolor
        let b = brush.strokeStyle(color: .one, mode: .paint, seed: 2).watercolor
        XCTAssertNotNil(a)
        XCTAssertNotEqual(a?.seed, b?.seed)
        XCTAssertEqual(a?.paper, b?.paper, "le papier ne change pas")
        let pencil = try XCTUnwrap(BuiltInBrushes.all.first { $0.name == "Crayon HB" }).settings
        XCTAssertNil(pencil.strokeStyle(color: .one, mode: .paint, seed: 1).watercolor)
    }

    func testExampleScenesAreCompleteAndFinite() {
        for scene in ExampleScene.allCases {
            let layers = scene.layers
            var bright: Float = 0
            for y in 0..<48 {
                for x in 0..<96 {
                    let d = Equirect.direction(x: x, y: y, width: 96, height: 48)
                    let direction = SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z))
                    var alpha: Float = 0
                    for layer in layers {
                        let c = layer.color(direction, 0.065)
                        XCTAssertTrue(c.x.isFinite && c.y.isFinite && c.z.isFinite, "\(scene) / \(layer.name)")
                        XCTAssertTrue(c.w >= 0 && c.w <= 1.0001 && c.min() >= 0, "\(scene) / \(layer.name) : \(c)")
                        alpha = c.w + alpha * (1 - c.w)
                        bright = max(bright, c.max())
                    }
                    XCTAssertGreaterThan(alpha, 0.99, "\(scene) : trou en \(x), \(y)")
                }
            }
            XCTAssertGreaterThan(bright, 0.5, "\(scene)")
        }
    }
}
