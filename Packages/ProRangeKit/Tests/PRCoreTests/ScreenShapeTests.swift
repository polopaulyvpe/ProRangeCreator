import PRCore
import simd
import XCTest

/// Formes parfaites : un trait à main levée (bruité comme une main) reconnu comme la bonne forme.
final class ScreenShapeTests: XCTestCase {
    /// Bruit déterministe de ± `amount` points.
    private func wobble(_ i: Int, _ amount: Double) -> SIMD2<Double> {
        SIMD2(sin(Double(i) * 12.9898) * amount, cos(Double(i) * 78.233) * amount)
    }

    private func circle(center: SIMD2<Double>, radii: SIMD2<Double>, angle: Double = 0, noise: Double = 2) -> [SIMD2<Double>] {
        (0...80).map { k in
            let t = 2 * Double.pi * Double(k) / 80
            let x = radii.x * cos(t), y = radii.y * sin(t)
            return center + SIMD2(x * cos(angle) - y * sin(angle), x * sin(angle) + y * cos(angle)) + wobble(k, noise)
        }
    }

    private func path(_ corners: [SIMD2<Double>], closed: Bool, noise: Double = 1.5) -> [SIMD2<Double>] {
        var out: [SIMD2<Double>] = []
        let edges = closed ? corners.count : corners.count - 1
        var i = 0
        for e in 0..<edges {
            let a = corners[e], b = corners[(e + 1) % corners.count]
            for k in 0..<20 {
                out.append(a + (b - a) * (Double(k) / 20) + wobble(i, noise))
                i += 1
            }
        }
        out.append(closed ? corners[0] : corners.last!)
        return out
    }

    func testWobblyLineBecomesStraight() throws {
        let points = (0...60).map { k in SIMD2(100 + Double(k) * 8, 200 + Double(k) * 3) + wobble(k, 3) }
        guard case .line(let a, let b) = try XCTUnwrap(ScreenShape.fit(points)) else { return XCTFail("ligne attendue") }
        XCTAssertEqual(a, points.first!)
        XCTAssertEqual(b, points.last!)
    }

    func testRoundStrokeBecomesCircleAndOvalBecomesEllipse() throws {
        let round = try XCTUnwrap(ScreenShape.fit(circle(center: [400, 300], radii: [120, 115])))
        guard case .ellipse(let c, let r, _) = round else { return XCTFail("cercle attendu") }
        XCTAssertEqual(r.x, r.y, "presque rond : cercle")
        XCTAssertEqual(simd_distance(c, [400, 300]), 0, accuracy: 3)
        XCTAssertEqual(r.x, 117.5, accuracy: 4)
        XCTAssertEqual(round.label, "cercle")

        let oval = try XCTUnwrap(ScreenShape.fit(circle(center: [300, 300], radii: [200, 90], angle: 0.4)))
        guard case .ellipse(_, let radii, let angle) = oval else { return XCTFail("ellipse attendue") }
        XCTAssertEqual(radii.x, 200, accuracy: 8)
        XCTAssertEqual(radii.y, 90, accuracy: 8)
        XCTAssertEqual(cos(2 * (angle - 0.4)), 1, accuracy: 0.02, "axe à 0,4 rad (au demi-tour près)")
    }

    func testSquareTriangleAndZigzag() throws {
        let square = try XCTUnwrap(ScreenShape.fit(path([[100, 100], [300, 100], [300, 300], [100, 300]], closed: true)))
        guard case .polygon(let corners, let closed) = square else { return XCTFail("carré attendu") }
        XCTAssertTrue(closed)
        XCTAssertEqual(corners.count, 4)
        let triangle = try XCTUnwrap(ScreenShape.fit(path([[200, 100], [320, 300], [80, 300]], closed: true)))
        XCTAssertEqual(triangle.label, "triangle")
        let zigzag = try XCTUnwrap(ScreenShape.fit(path([[100, 300], [200, 100], [300, 300], [400, 100]], closed: false)))
        guard case .polygon(let points, false) = zigzag else { return XCTFail("ligne brisée attendue") }
        XCTAssertEqual(points.count, 4)
    }

    func testScribbleAndCurveStayFreehand() {
        let scribble: [SIMD2<Double>] = (0...60).map { k -> SIMD2<Double> in
            let t = Double(k)
            let x: Double = 300 + 100 * sin(t * 0.9)
            let y: Double = 300 + 80 * cos(t * 1.7)
            return SIMD2(x, y)
        }
        XCTAssertNil(ScreenShape.fit(scribble))
        let arc: [SIMD2<Double>] = (0...60).map { k -> SIMD2<Double> in
            let angle: Double = Double(k) / 60 * Double.pi
            let x: Double = 300 + 150 * cos(angle)
            let y: Double = 300 - 150 * sin(angle)
            return SIMD2(x, y)
        }
        XCTAssertNil(ScreenShape.fit(arc), "une courbe ouverte n'est pas une ligne brisée")
    }

    func testAdjustingWhileHolding() {
        // La ligne suit le stylet ; avec un doigt posé, son angle est calé sur 15°.
        let line = ScreenShape.line([0, 0], [100, 0])
        XCTAssertEqual(line.adjusted(from: [100, 0], to: [100, 40], constrained: false), .line([0, 0], [100, 40]))
        guard case .line(_, let b) = line.adjusted(from: [100, 0], to: [100, 29], constrained: true) else { return XCTFail() }
        XCTAssertEqual(atan2(b.y, b.x), .pi / 12, accuracy: 1e-9)
        // L'ellipse grandit et tourne autour de son centre ; avec un doigt, elle devient un cercle parfait.
        let ellipse = ScreenShape.ellipse(center: [0, 0], radii: [100, 50], angle: 0)
        guard case .ellipse(_, let r, let angle) = ellipse.adjusted(from: [100, 0], to: [0, 200], constrained: false) else { return XCTFail() }
        XCTAssertEqual(r.x, 200, accuracy: 1e-9)
        XCTAssertEqual(angle, .pi / 2, accuracy: 1e-9)
        guard case .ellipse(_, let round, _) = ellipse.adjusted(from: [100, 0], to: [100, 0], constrained: true) else { return XCTFail() }
        XCTAssertEqual(round.x, round.y)
    }

    func testOutlineIsClosedAndEvenlySpaced() {
        let square = ScreenShape.polygon([[0, 0], [100, 0], [100, 100], [0, 100]], closed: true)
        let points = square.outline(step: 5)
        XCTAssertEqual(points.first, points.last, "contour fermé")
        for (a, b) in zip(points, points.dropFirst()) { XCTAssertLessThanOrEqual(simd_distance(a, b), 5 + 1e-9) }
        let circle = ScreenShape.ellipse(center: [50, 50], radii: [40, 40], angle: 0).outline(step: 3)
        for p in circle { XCTAssertEqual(simd_distance(p, [50, 50]), 40, accuracy: 1e-9) }
    }
}
