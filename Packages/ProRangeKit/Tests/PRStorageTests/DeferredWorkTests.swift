import Foundation
import PRCore
import PRStorage
import XCTest

/// Travail fait hors du fil principal : compression de fin de trait (`DeferredDeltas`), historique qui l'attend,
/// enregistrement relevé puis écrit plus tard (`ProjectPackage.snapshot` / `write`).
final class DeferredWorkTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("deferred-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func pattern(_ seed: Int, count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: ($0 / 8) &* 31 &+ seed) }
    }

    /// Fin d'un trait GPU : mêmes deltas que l'ancienne fin d'opération (tuile changée, inchangée, nouvelle, vidée,
    /// devenue d'une couleur), mêmes pixels, et les tuiles compressées sont gardées compressées.
    func testDeferredTileReplacementMatchesOperation() throws {
        var rng = SplitMix64(state: 21)
        let a = TiledLayer(name: "a", width: 2048, height: 1024)
        for _ in 0..<10 { a.stamp(randomDab(&rng)) }
        let b = a.duplicate()
        let bytes = a.format.bytesPerTile
        let stored = a.storedTiles.sorted { ($0.y, $0.x) < ($1.y, $1.x) }
        XCTAssertGreaterThanOrEqual(stored.count, 4)
        var empty: TileCoord?
        for ty in 0..<a.tilesDown {
            for tx in 0..<a.tilesAcross where empty == nil && !a.isStored(TileCoord(x: tx, y: ty)) { empty = TileCoord(x: tx, y: ty) }
        }
        let fresh = try XCTUnwrap(empty)
        var uniform: [UInt8] = []
        for _ in 0..<(bytes / 8) { uniform.append(contentsOf: [0, 56, 0, 52, 0, 48, 0, 60]) }
        let updates: [(coord: TileCoord, bytes: [UInt8])] = [
            (stored[0], pattern(3, count: bytes)),
            (stored[1], a.tileBytes(stored[1])),
            (fresh, pattern(9, count: bytes)),
            (stored[2], [UInt8](repeating: 0, count: bytes)),
            (stored[3], uniform),
        ]
        a.beginOperation()
        a.replaceTiles(updates)
        let expected = a.endOperation()

        let pending = b.replaceTilesDeferred(updates)
        let residentBefore = b.residentBytes
        let deltas = pending.wait()
        XCTAssertEqual(deltas, expected)
        XCTAssertEqual(deltas.count, 4, "la tuile inchangée ne donne pas de delta")
        XCTAssertEqual(dump(b), dump(a))
        XCTAssertLessThan(b.residentBytes, residentBefore, "tuiles du trait gardées compressées")
        XCTAssertTrue(pending.isReady)
        XCTAssertEqual(pending.wait(), expected, "deuxième attente : mêmes deltas")
    }

    /// Fin d'un trait CPU : états d'après compressés en arrière-plan, mêmes deltas qu'avant.
    func testDeferredEndOperationMatchesEndOperation() {
        var rng = SplitMix64(state: 4)
        let base = TiledLayer(name: "base", width: 2048, height: 1024)
        for _ in 0..<6 { base.stamp(randomDab(&rng)) }
        let x = base.duplicate()
        let y = base.duplicate()
        let dabs = (0..<5).map { _ in randomDab(&rng) }
        x.beginOperation()
        for dab in dabs { x.stamp(dab) }
        let expected = x.endOperation()
        y.beginOperation()
        for dab in dabs { y.stamp(dab) }
        XCTAssertEqual(y.endOperationDeferred().wait(), expected)
        XCTAssertEqual(dump(y), dump(x))
    }

    /// L'historique range un trait différé à sa place : une opération ordinaire enregistrée ensuite passe après,
    /// annuler l'attend, et un trait différé efface ce qui pouvait être rétabli.
    func testHistoryKeepsDeferredStrokesInOrder() throws {
        var rng = SplitMix64(state: 5)
        let layer = TiledLayer(name: "t", width: 2048, height: 1024)
        let history = UndoRedoManager()
        let start = dump(layer)

        layer.beginOperation()
        for _ in 0..<4 { layer.stamp(randomDab(&rng)) }
        history.record("Trait 1", layerID: layer.id, deferred: layer.endOperationDeferred())
        let afterFirst = dump(layer)
        XCTAssertTrue(history.canUndo)
        XCTAssertFalse(history.canRedo)

        history.perform("Trait 2", on: layer) { for _ in 0..<4 { layer.stamp(randomDab(&rng)) } }
        XCTAssertEqual(history.entries.map(\.name), ["Trait 1", "Trait 2"])
        try history.undo(in: [layer])
        XCTAssertEqual(dump(layer), afterFirst)
        try history.undo(in: [layer])
        XCTAssertEqual(dump(layer), start)
        XCTAssertTrue(history.canRedo)

        layer.beginOperation()
        layer.stamp(randomDab(&rng))
        history.record("Trait 3", layerID: layer.id, deferred: layer.endOperationDeferred())
        let afterThird = dump(layer)
        XCTAssertFalse(history.canRedo, "un nouveau trait efface ce qui pouvait être rétabli")
        try history.undo(in: [layer])
        XCTAssertEqual(dump(layer), start)
        XCTAssertEqual(history.entries.map(\.name), ["Trait 3"])
        try history.redo(in: [layer])
        XCTAssertEqual(dump(layer), afterThird)

        // Rangé sans attendre dès qu'il est prêt.
        layer.beginOperation()
        layer.stamp(randomDab(&rng))
        let pending = layer.endOperationDeferred()
        history.record("Trait 4", layerID: layer.id, deferred: pending)
        _ = pending.wait()
        history.settleDeferred(waiting: false)
        XCTAssertEqual(history.entries.map(\.name), ["Trait 3", "Trait 4"])
    }

    /// Sauvegarde automatique : relevé tout de suite, écrit plus tard pendant que le calque change encore. Le paquet
    /// tient l'état du relevé ; l'enregistrement suivant (incrémental) l'état le plus récent.
    func testSnapshotWrittenLaterKeepsItsContent() throws {
        let url = directory.appendingPathComponent("projet.prrange")
        var rng = SplitMix64(state: 9)
        let stack = LayerStack(width: 2048, height: 1024)
        let layer = try XCTUnwrap(stack.items[0].layer)
        for _ in 0..<6 { layer.stamp(randomDab(&rng)) }
        try ProjectPackage.save(stack: stack, to: url)

        for _ in 0..<3 { layer.stamp(randomDab(&rng)) }
        let atSnapshot = dump(layer)
        let content = try ProjectPackage.snapshot(stack: stack, to: url)
        for _ in 0..<3 { layer.stamp(randomDab(&rng)) }
        let latest = dump(layer)
        let written = try ProjectPackage.write(content)
        written.adopt(into: stack.allTiledLayers)
        XCTAssertEqual(dump(layer), latest, "garder les tuiles compressées ne change aucun pixel")

        let (_, loaded) = try ProjectPackage.loadStack(from: url)
        XCTAssertEqual(dump(try XCTUnwrap(loaded.items[0].layer)), atSnapshot)

        try ProjectPackage.save(stack: stack, to: url)
        let (_, again) = try ProjectPackage.loadStack(from: url)
        XCTAssertEqual(dump(try XCTUnwrap(again.items[0].layer)), latest)
    }
}
