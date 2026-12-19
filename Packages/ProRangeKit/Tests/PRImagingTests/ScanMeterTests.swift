import Foundation
import PRImaging
import XCTest

/// Exposition automatique du scan.
final class ScanMeterTests: XCTestCase {
    /// Valeur encodée (courbe sRGB) d'une luminance linéaire.
    private func encoded(_ linear: Double) -> UInt8 {
        let v = linear <= 0.0031308 ? linear * 12.92 : 1.055 * pow(linear, 1 / 2.4) - 0.055
        return UInt8((Swift.min(1, Swift.max(0, v)) * 255).rounded())
    }

    func testReadingFindsMiddleGray() {
        let reading = ScanMeter.read([UInt8](repeating: encoded(0.18), count: 100))
        XCTAssertEqual(reading.mean, 0.18, accuracy: 0.01)
        XCTAssertEqual(reading.burnt, 0)
        XCTAssertEqual(reading.blocked, 0)
    }

    /// Coin sombre (3 EV sous le gris moyen) : l'exposition monte par pas d'au plus 0,5 EV jusqu'au gris moyen, puis s'arrête.
    func testDarkCornerIsBrightenedInSmallSteps() {
        var meter = ScanMeter()
        let start = 0.01
        func seen(_ exposure: Double) -> Double { 0.18 / 8 * exposure / start }
        var exposure = start, steps = 0
        while let next = meter.next(exposure: exposure, reading: ScanMeter.read([UInt8](repeating: encoded(seen(exposure)), count: 64))) {
            XCTAssertLessThanOrEqual(abs(log2(next / exposure)), 0.5 + 1e-9, "pas trop grand")
            exposure = next
            steps += 1
            if steps > 20 { break }
        }
        XCTAssertGreaterThanOrEqual(steps, 5)
        XCTAssertLessThanOrEqual(steps, 10)
        XCTAssertEqual(log2(exposure / (8 * start)), 0, accuracy: 0.2, "gris moyen atteint")
    }

    /// Un petit écart de lumière ne change rien : deux photos voisines gardent la même exposition.
    func testSmallChangesAreIgnored() {
        var meter = ScanMeter()
        let reading = ScanMeter.read([UInt8](repeating: encoded(0.18 * exp2(0.3)), count: 64))
        XCTAssertNil(meter.next(exposure: 1, reading: reading))
    }

    /// Une grande fenêtre brûlée dans une pièce sombre : on n'éclaircit pas, on assombrit.
    func testBurntWindowIsNotBrightened() throws {
        var meter = ScanMeter()
        let values = [UInt8](repeating: encoded(0.02), count: 70) + [UInt8](repeating: 255, count: 30)
        let reading = ScanMeter.read(values)
        XCTAssertEqual(reading.burnt, 0.3, accuracy: 1e-9)
        let next = try XCTUnwrap(meter.next(exposure: 1, reading: reading))
        XCTAssertLessThan(next, 1)
    }
}
