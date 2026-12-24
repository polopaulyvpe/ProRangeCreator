import Foundation
import Metal
import PRCore
import PREngine
import PRStorage
import XCTest

/// Banc d'essai : chronomètre les opérations qui font la latence ressentie (lignes « PERF » dans le journal de la CI).
/// Ne vérifie rien d'autre que le bon déroulement : les chiffres servent à choisir quoi optimiser.
final class PerformanceBenchmarks: XCTestCase {
    private func time(_ label: String, _ body: () throws -> Void) rethrows -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        try body()
        let ms = (CFAbsoluteTimeGetCurrent() - start) * 1000
        print(String(format: "PERF %@ : %.1f ms", label, ms))
        return ms
    }

    /// Pile de `count` calques, chacun couvert de traits sur environ un tiers de la sphère.
    private func paintedStack(width: Int, layers count: Int) -> LayerStack {
        let stack = LayerStack(width: width, height: width / 2)
        for l in 0..<count {
            if l > 0 { _ = stack.addLayer(above: stack.items.last!.id) }
            let layer = stack.items.last!.layer!
            for i in 0..<60 {
                let center = Equirect.direction(latitude: Double(i % 7) * 0.2 - 0.6, longitude: Double(i) * 0.4 + Double(l))
                layer.stamp(SphericalDab(center: center, radius: 0.25, hardness: 0.6, color: [0.2 + 0.1 * Float(l), 0.5, 0.8, 0.9]))
            }
        }
        return stack
    }

    func testOperationTimings() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("pas de GPU Metal sur cette machine")
        }
        for width in [2048, 4096, 8192] {
            let tag = "\(width / 1024)K"
            let stack = paintedStack(width: width, layers: 5)
            var canvas: StackCanvas!
            func frame() {
                let commands = queue.makeCommandBuffer()!
                canvas.encodeFrame(into: commands)
                commands.commit()
                commands.waitUntilCompleted()
            }
            _ = time("\(tag) ouverture de la toile (premier affichage)") {
                canvas = StackCanvas(stack: stack, device: device)
                frame()
            }
            _ = time("\(tag) image sans changement") { frame() }
            _ = time("\(tag) changement de calque actif") {
                canvas.activeID = stack.items[1].id
                canvas.setNeedsRefresh()
                frame()
            }
            var deltas: [TileDelta] = []
            _ = time("\(tag) trait de 300 dabs (peinture + fin du trait)") {
                canvas.beginStroke()
                for i in 0..<300 {
                    let center = Equirect.direction(latitude: 0.3 * sin(Double(i) * 0.05), longitude: Double(i) * 0.01)
                    canvas.add([SphericalDab(center: center, radius: 0.04, hardness: 0.8, color: [1, 0.3, 0.2, 1])])
                    if i % 20 == 0 { frame() }
                }
                frame()
                deltas = canvas.endStroke()?.deltas ?? []
            }
            print("PERF \(tag) tuiles du trait : \(deltas.count)")
            let history = UndoRedoManager()
            if let layer = stack.item(canvas.activeID)?.layer {
                history.record(HistoryEntry(name: "Trait", layerID: layer.id, deltas: deltas))
                _ = try time("\(tag) annuler le trait") {
                    if let entry = try history.undo(in: stack) {
                        canvas.invalidate(entry.deltas.map(\.coord), layerID: entry.layerID)
                    }
                    frame()
                }
            }
            _ = time("\(tag) ajout d'un calque") {
                _ = stack.addLayer(above: canvas.activeID)
                canvas.activeID = stack.items.last!.id
                canvas.setNeedsRefresh()
                frame()
            }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("perf-\(UUID().uuidString).prrange")
            defer { try? FileManager.default.removeItem(at: url) }
            try time("\(tag) enregistrement du projet") { try ProjectPackage.save(stack: stack, to: url) }
            try time("\(tag) deuxième enregistrement") { try ProjectPackage.save(stack: stack, to: url) }
            var loaded: LayerStack!
            try time("\(tag) lecture du projet") { loaded = try ProjectPackage.loadStack(from: url).stack }
            _ = time("\(tag) ouverture : toile du projet relu") {
                canvas = StackCanvas(stack: loaded, device: device)
                frame()
            }
        }
    }

    /// 30 calques, chacun dans un autre mode, parsemés de détails, sur une toile 8K : temps des images (premier affichage,
    /// changements de calque, trait, calque caché, calque ajouté), images avant que tout soit recomposé, enregistrement
    /// après un trait. Quelques tuiles de l'image finale sont comparées au compositeur CPU.
    func testThirtyLayersWithModesAt8K() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("pas de GPU Metal sur cette machine")
        }
        let stack = ManyLayersTests.makeStack(width: 8192)
        let canvas = StackCanvas(stack: stack, device: device)
        func frame() -> Double {
            let start = CFAbsoluteTimeGetCurrent()
            let commands = queue.makeCommandBuffer()!
            canvas.encodeFrame(into: commands)
            commands.commit()
            commands.waitUntilCompleted()
            return (CFAbsoluteTimeGetCurrent() - start) * 1000
        }
        func report(_ label: String, _ ms: Double) { print(String(format: "PERF 8K 30 calques %@ : %.1f ms", label, ms)) }
        func settle(_ label: String) {
            let start = CFAbsoluteTimeGetCurrent()
            var frames = 0
            var worst = 0.0
            while canvas.hasPendingComposition, frames < 1000 {
                worst = max(worst, frame())
                frames += 1
            }
            XCTAssertFalse(canvas.hasPendingComposition, label)
            print(String(format: "PERF 8K 30 calques %@ : %d images pour finir, pire %.1f ms, en tout %.0f ms", label, frames, worst,
                         (CFAbsoluteTimeGetCurrent() - start) * 1000))
        }

        canvas.activeID = stack.items[15].id
        report("premier affichage", frame())
        settle("premier affichage")
        report("image sans changement", frame())
        for (n, index) in [3, 22, 9, 28].enumerated() {
            canvas.activeID = stack.items[index].id
            report("changement de calque \(n + 1)", frame())
            report("image suivante", frame())
            settle("dessous du calque \(n + 1)")
        }

        // Trait de 300 dabs, une image tous les 5 dabs (cadence du Pencil). La première image crée les textures du trait.
        canvas.beginStroke()
        var worst = 0.0
        var firstFrame = 0.0
        for i in 0..<300 {
            let center = Equirect.direction(latitude: 0.3 * sin(Double(i) * 0.05), longitude: Double(i) * 0.01)
            canvas.add([SphericalDab(center: center, radius: 0.04, hardness: 0.8, color: [1, 0.3, 0.2, 1])])
            if i % 5 == 0 {
                let ms = frame()
                if i == 0 { firstFrame = ms } else { worst = max(worst, ms) }
            }
        }
        report("première image d'un trait", firstFrame)
        report("pire image pendant un trait (après la première)", worst)
        // Lever le Pencil : relecture des tuiles sur le fil principal, compression en arrière-plan.
        var pending: DeferredDeltas?
        _ = time("8K 30 calques fin du trait (fil principal)") {
            pending = canvas.endStrokeDeferred()?.deltas
            _ = frame()
        }
        var deltas: [TileDelta] = []
        _ = time("8K 30 calques compression du trait (arrière-plan, reste à attendre)") { deltas = pending?.wait() ?? [] }
        print("PERF 8K 30 calques tuiles du trait : \(deltas.count)")

        // Enregistrement complet, puis après un trait : seules les tuiles touchées sont réécrites.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("perf30-\(UUID().uuidString).prrange")
        defer { try? FileManager.default.removeItem(at: url) }
        try time("8K 30 calques enregistrement") { try ProjectPackage.save(stack: stack, to: url) }
        canvas.beginStroke()
        for i in 0..<60 {
            canvas.add([SphericalDab(center: Equirect.direction(latitude: -0.2, longitude: Double(i) * 0.01), radius: 0.04,
                                     hardness: 0.8, color: [0.2, 0.8, 0.3, 1])])
        }
        _ = frame()
        _ = canvas.endStroke()
        // Sauvegarde automatique : relevé sur le fil principal, écriture en arrière-plan.
        var content: ProjectPackage.Snapshot?
        try time("8K 30 calques relevé d'enregistrement (fil principal)") { content = try ProjectPackage.snapshot(stack: stack, to: url) }
        let snapshot = try XCTUnwrap(content)
        try time("8K 30 calques écriture après un trait (arrière-plan)") {
            try ProjectPackage.write(snapshot).adopt(into: stack.allTiledLayers)
        }
        let layer = try XCTUnwrap(stack.item(canvas.activeID)?.layer)
        _ = time("8K 30 calques vignette d'un calque") { _ = layer.thumbnail(width: 192, height: 96) }

        // Autre trait : textures du trait déjà créées.
        canvas.beginStroke()
        worst = 0
        for i in 0..<100 {
            canvas.add([SphericalDab(center: Equirect.direction(latitude: 0.4, longitude: Double(i) * 0.01), radius: 0.04,
                                     hardness: 0.8, color: [0.3, 0.3, 1, 1])])
            if i % 5 == 0 { worst = max(worst, frame()) }
        }
        report("pire image d'un autre trait", worst)
        var other: DeferredDeltas?
        _ = time("8K 30 calques fin d'un autre trait (fil principal)") { other = canvas.endStrokeDeferred()?.deltas }
        _ = other?.wait()

        stack.update(stack.items[12].id) { $0.isVisible = false }
        canvas.setNeedsRefresh()
        report("calque caché", frame())
        settle("calque caché")
        let added = try XCTUnwrap(stack.addLayer(above: canvas.activeID))
        canvas.activeID = added.id
        report("calque vide ajouté", frame())
        settle("calque vide ajouté")

        // Quelques tuiles de l'image finale contre le compositeur CPU.
        XCTAssertTrue(canvas.composesAbove)
        let above = try XCTUnwrap(canvas.above)
        for coord in [TileCoord(x: 3, y: 4), TileCoord(x: 17, y: 8), TileCoord(x: 30, y: 12)] {
            let gpu = above.readTile(coord).withUnsafeBytes { raw in raw.bindMemory(to: Float16.self).map { Float($0) } }
            let cpu = LayerCompositor.compositeTile(coord, stack: stack, paper: [1, 1, 1], space: .perceptual)
            var count = 0
            for i in cpu.indices {
                for k in 0..<3 where abs(gpu[i * 4 + k] - cpu[i][k]) / max(1, abs(cpu[i][k])) > 0.01 { count += 1 }
            }
            XCTAssertLessThan(count, cpu.count * 3 / 200, "tuile \(coord) : \(count) écarts > 1 %")
        }
    }
}
