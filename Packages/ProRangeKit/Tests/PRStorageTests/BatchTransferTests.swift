import PRCore
import PRStorage
import simd
import XCTest

/// Clonage et déformation par événement (tous les dabs d'un coup, sur une copie décodée des tuiles) contre les mêmes dabs
/// posés un à un : même résultat, à l'arrondi des demi-flottants près (un à un, chaque dab relit des pixels arrondis).
final class BatchTransferTests: XCTestCase {
    private func painted() -> TiledLayer {
        let layer = TiledLayer(name: "t", width: 1024, height: 512)
        let colors: [SIMD4<Float>] = [[0.8, 0.2, 0.1, 1], [0.1, 0.6, 0.2, 0.9], [0.1, 0.2, 0.8, 1]]
        for k in 0..<18 {
            let center = Equirect.direction(latitude: 0.25 * sin(Double(k)), longitude: -1 + Double(k) * 0.12)
            layer.stamp(SphericalDab(center: center, radius: 0.09, hardness: 0.6, color: colors[k % 3]))
        }
        return layer
    }

    private func largestDifference(_ a: TiledLayer, _ b: TiledLayer) -> Float {
        var worst: Float = 0
        for ty in 0..<a.tilesDown {
            for tx in 0..<a.tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                let pa = a.tileFloatPixels(coord), pb = b.tileFloatPixels(coord)
                for i in pa.indices {
                    let d = pa[i] - pb[i]
                    worst = max(worst, max(max(abs(d.x), abs(d.y)), max(abs(d.z), abs(d.w))))
                }
            }
        }
        return worst
    }

    /// Dabs d'un geste le long de l'équateur, qui se chevauchent.
    private func dabs(count: Int) -> [SphericalDab] {
        (0..<count).map { k in
            SphericalDab(center: Equirect.direction(latitude: 0.05, longitude: -0.6 + Double(k) * 0.04), radius: 0.08,
                         hardness: 0.7, color: [0, 0, 0, 0.9])
        }
    }

    func testCloneBatchMatchesOneByOne() {
        let one = painted()
        let batch = painted()
        let rotation = Sphere.rotation(from: Equirect.direction(latitude: 0.05, longitude: -0.6),
                                       to: Equirect.direction(latitude: 0.2, longitude: 0.4))
        let oneSource = LayerSampler(one.duplicate())
        var expected = Set<TileCoord>()
        for dab in dabs(count: 8) { expected.formUnion(one.clone(dab, from: oneSource, rotation: rotation)) }
        let touched = batch.clone(dabs(count: 8), from: LayerSampler(batch.duplicate()), rotation: rotation)
        XCTAssertEqual(touched, expected)
        XCTAssertLessThan(largestDifference(one, batch), 2e-3)
    }

    func testLiquifyBatchMatchesOneByOne() {
        for mode in [LiquifyMode.push, .twirl, .pinch] {
            let one = painted()
            let batch = painted()
            let gesture = dabs(count: 8)
            var steps: [(dab: SphericalDab, previous: Vec3)] = []
            var previous = Equirect.direction(latitude: 0.05, longitude: -0.64)
            for dab in gesture {
                steps.append((dab, previous))
                previous = dab.center
            }
            var expected = Set<TileCoord>()
            for step in steps {
                expected.formUnion(one.liquify(step.dab, mode: mode, from: step.previous, strength: 0.7))
            }
            let touched = batch.liquify(steps, mode: mode, strength: 0.7)
            XCTAssertEqual(touched, expected, "\(mode)")
            XCTAssertLessThan(largestDifference(one, batch), 4e-3, "\(mode)")
        }
    }

    /// Le lot s'enregistre comme les dabs un à un : annuler rend le calque d'avant.
    func testBatchIsRecordedAndUndoable() {
        let layer = painted()
        let before = layer.duplicate()
        layer.beginOperation()
        _ = layer.liquify(dabs(count: 5).map { (dab: $0, previous: Equirect.direction(latitude: 0.05, longitude: -0.7)) },
                          mode: .push, strength: 0.8)
        let deltas = layer.endOperation()
        XCTAssertFalse(deltas.isEmpty)
        for delta in deltas { layer.restore(delta.before, at: delta.coord) }
        XCTAssertEqual(largestDifference(before, layer), 0)
    }
}
