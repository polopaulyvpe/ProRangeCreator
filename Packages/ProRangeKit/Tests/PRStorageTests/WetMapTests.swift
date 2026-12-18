import PRCore
import PRStorage
import simd
import XCTest

/// Carte d'humidité (`WetMap`) et peinture à médium sur le CPU (`TiledLayer.stamp(_:into:style:)`).
final class WetMapTests: XCTestCase {
    private func dab(latitude: Double = 0, longitude: Double, radius: Double = 0.05) -> SphericalDab {
        SphericalDab(center: Equirect.direction(latitude: latitude, longitude: longitude), radius: radius, hardness: 0.5,
                     color: [0.2, 0.3, 0.6, 1])
    }

    func testStrokeWetsThePaperUntilItDries() {
        let map = WetMap(canvasWidth: 1024, canvasHeight: 512)
        let touched = map.commit((0..<10).map { dab(longitude: -0.2 + Double($0) * 0.04) }, now: 10, dryTime: 20)
        XCTAssertFalse(touched.isEmpty)
        XCTAssertEqual(map.wetTiles, touched)
        let under = Equirect.direction(latitude: 0, longitude: 0)
        let far = Equirect.direction(latitude: 0.8, longitude: 2)
        XCTAssertEqual(map.wetness(at: under, now: 12), 1)
        XCTAssertEqual(map.wetness(at: far, now: 12), 0)
        XCTAssertGreaterThan(map.wetness(at: under, now: 25), 0, "encore humide")
        XCTAssertEqual(map.wetness(at: under, now: 31), 0, "sec après le temps de séchage")
        // Un trait plus récent prolonge l'humidité ; un plus ancien ne la raccourcit pas.
        map.commit([dab(longitude: 0)], now: 30, dryTime: 20)
        XCTAssertEqual(map.wetness(at: under, now: 35), 1)
        map.commit([dab(longitude: 0)], now: 0, dryTime: 5)
        XCTAssertEqual(map.wetness(at: under, now: 35), 1)
        // Annuler sèche les tuiles touchées.
        let dried = map.dry(touched)
        XCTAssertEqual(dried, touched)
        XCTAssertEqual(map.wetness(at: under, now: 35), 0)
        XCTAssertTrue(map.dryAll().isEmpty)
        // La gomme ne mouille pas.
        var eraser = dab(longitude: 1)
        eraser.mode = .erase
        XCTAssertTrue(map.commit([eraser], now: 40, dryTime: 20).isEmpty)
    }

    func testOilPaintMixesIntoWetPaintOnly() {
        let width = 512, height = 256
        let style = MediumStyle(kind: .paint, body: 1.2, pickup: 1, relief: 0, canvas: 0.02, canvasDepth: 0.5)
        var stroke = StrokeStyle(color: [0.1, 0.2, 0.7], varyingColor: true)
        stroke.medium = style
        stroke.clock = 20
        stroke.dryTime = 600
        func paint(wet: Bool) -> SIMD4<Float> {
            let layer = TiledLayer(name: "huile", width: width, height: height, format: .rgba16Float)
            layer.fill([0.8, 0.1, 0.05, 1])
            let map = WetMap(canvasWidth: width, canvasHeight: height)
            if wet { map.commit((0..<20).map { dab(longitude: -0.4 + Double($0) * 0.04, radius: 0.1) }, now: 10, dryTime: 600) }
            let buffer = StrokeBuffer(wet: map)
            for i in 0..<12 {
                var d = dab(longitude: -0.2 + Double(i) * 0.03, radius: 0.08)
                d.color = [0.1, 0.2, 0.7, 1]
                d.flow = 0.8
                d.medium = DabMedium(kind: .paint)
                layer.stamp(d, into: buffer, style: stroke)
            }
            let p = Equirect.pixel(from: Equirect.direction(latitude: 0, longitude: 0), width: width, height: height)
            return layer.pixel(x: Int(p.x), y: Int(p.y))
        }
        let dry = paint(wet: false), wet = paint(wet: true)
        XCTAssertLessThan(dry.x, 0.2, "sur du sec, le bleu couvre le rouge : \(dry)")
        XCTAssertGreaterThan(wet.x, dry.x + 0.05, "dans le frais, le rouge remonte dans le bleu : \(wet)")
    }
}
