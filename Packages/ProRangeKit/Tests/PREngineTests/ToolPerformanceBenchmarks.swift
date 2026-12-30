import Foundation
import Metal
import PRCore
import PREngine
import PRStorage
import simd
import XCTest

/// Banc d'essai outil par outil, sur une toile 8K de 30 calques en modes parsemés de détails (`ManyLayersTests.makeStack`).
/// Chaque outil de la barre est employé comme dans l'app (mêmes appels à la toile), avec une image après chaque événement
/// du Pencil : le coût de l'événement compte dans l'image. Lignes « PERF outil … » dans le journal de la CI (étape « Banc
/// d'essai de performance », en Release), reprises dans la fiche de chaque outil (docs/OUTILS.md).
/// Méthode : mesurer chaque outil, améliorer le plus lent, remesurer. Vérifie aussi que chaque outil a bien modifié le
/// calque et que son annulation passe.
final class ToolPerformanceBenchmarks: XCTestCase {
    func testEachToolAt8KWithThirtyLayers() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("pas de GPU Metal sur cette machine")
        }
        let stack = ManyLayersTests.makeStack(width: 8192)
        let target = try XCTUnwrap(stack.items[15].layer)
        // Bandes de couleurs variées sous les gestes : le doigt, le clonage, l'effet et la déformation ont de quoi bouger.
        let palette: [SIMD4<Float>] = [[0.8, 0.2, 0.1, 1], [0.1, 0.6, 0.2, 1], [0.1, 0.2, 0.8, 1]]
        for (row, latitude) in [-0.45, -0.2, 0.3].enumerated() {
            for k in 0..<34 {
                let center = Equirect.direction(latitude: latitude, longitude: -1.3 + Double(k) * 0.05)
                _ = target.stamp(SphericalDab(center: center, radius: 0.07, hardness: 0.5, color: palette[(k + row) % 3]))
            }
        }
        let canvas = StackCanvas(stack: stack, device: device)
        let history = UndoRedoManager()

        /// Temps GPU de la dernière image (ms).
        var lastGPU = 0.0
        func frame() -> Double {
            let start = CFAbsoluteTimeGetCurrent()
            let commands = queue.makeCommandBuffer()!
            canvas.encodeFrame(into: commands)
            commands.commit()
            commands.waitUntilCompleted()
            lastGPU = (commands.gpuEndTime - commands.gpuStartTime) * 1000
            return (CFAbsoluteTimeGetCurrent() - start) * 1000
        }
        func milliseconds(_ body: () throws -> Void) rethrows -> Double {
            let start = CFAbsoluteTimeGetCurrent()
            try body()
            return (CFAbsoluteTimeGetCurrent() - start) * 1000
        }
        func report(_ tool: String, _ label: String, _ ms: Double) {
            print(String(format: "PERF outil %@ %@ : %.1f ms", tool, label, ms))
        }
        /// Images jusqu'à ce que tout soit recomposé (dessous et image finale).
        func settle(_ tool: String) {
            var frames = 0
            var worst = 0.0
            while canvas.hasPendingComposition, frames < 1000 {
                worst = max(worst, frame())
                frames += 1
            }
            XCTAssertFalse(canvas.hasPendingComposition, tool)
            print(String(format: "PERF outil %@ recomposition : %d images, pire %.1f ms", tool, frames, worst))
        }
        /// Tampons de l'événement `i` d'un geste : 3 par événement, 0,006 rad l'un de l'autre, le long d'une latitude.
        func centers(_ i: Int, latitude: Double) -> [Vec3] {
            (0..<3).map { k in
                Equirect.direction(latitude: latitude + 0.05 * sin(Double(i) * 0.08), longitude: -1.2 + Double(i * 3 + k) * 0.006)
            }
        }
        func dab(_ center: Vec3) -> SphericalDab {
            SphericalDab(center: center, radius: 0.04, hardness: 0.8, color: [0.8, 0.3, 0.2, 1])
        }
        /// Geste de 80 événements (environ 0,7 s de Pencil) : première image, pire et moyenne des suivantes.
        func gesture(_ tool: String, _ event: (Int) -> Void) {
            let events = 80
            var first = 0.0
            var firstEvent = 0.0
            var firstGPU = 0.0
            var worst = 0.0
            var total = 0.0
            var totalEvent = 0.0
            var totalGPU = 0.0
            for i in 0..<events {
                var eventMs = 0.0
                let ms = milliseconds {
                    eventMs = milliseconds { event(i) }
                    _ = frame()
                }
                if i == 0 {
                    first = ms
                    firstEvent = eventMs
                    firstGPU = lastGPU
                } else {
                    worst = max(worst, ms)
                    total += ms
                    totalEvent += eventMs
                    totalGPU += lastGPU
                }
            }
            report(tool, "première image", first)
            report(tool, "première image : événement (processeur)", firstEvent)
            report(tool, "première image : GPU", firstGPU)
            report(tool, "pire image (après la première)", worst)
            report(tool, "image moyenne", total / Double(events - 1))
            report(tool, "image moyenne : événement (processeur)", totalEvent / Double(events - 1))
            report(tool, "image moyenne : GPU", totalGPU / Double(events - 1))
        }
        /// Annuler : l'opération est rangée dans l'historique, puis défaite (image comprise), puis tout est recomposé.
        func undo(_ tool: String, _ entry: HistoryEntry) throws {
            history.record(entry)
            var undone: HistoryEntry?
            let ms = try milliseconds {
                undone = try history.undo(in: stack)
                if let undone { canvas.invalidate(undone.deltas.map(\.coord), layerID: undone.layerID) }
                _ = frame()
            }
            report(tool, "annuler (image comprise)", ms)
            XCTAssertNotNil(undone, tool)
            settle(tool + " annulé")
        }
        /// Lever le Pencil : relecture sur le fil principal (image comprise), compression qui reste en arrière-plan, annuler.
        func finishStroke(_ tool: String) throws {
            var pending: (layerID: UUID, deltas: DeferredDeltas)?
            var nextFrame = 0.0
            let main = milliseconds {
                pending = canvas.endStrokeDeferred()
                nextFrame = frame()
            }
            report(tool, "fin du trait (fil principal)", main)
            if !canvas.forceCPU {
                let end = canvas.lastStrokeEndTimings
                report(tool, "fin du trait : derniers dabs et attente du GPU", end.gpu)
                report(tool, "fin du trait : relecture", end.read)
                report(tool, "fin du trait : rangement dans le calque", end.store)
            }
            report(tool, "fin du trait : image suivante", nextFrame)
            report(tool, "fin du trait : image suivante : GPU", lastGPU)
            let result = try XCTUnwrap(pending, "\(tool) : pas de trait")
            var deltas: [TileDelta] = []
            let rest = milliseconds { deltas = result.deltas.wait() }
            report(tool, "compression (arrière-plan, reste à attendre)", rest)
            XCTAssertFalse(deltas.isEmpty, "\(tool) : rien n'a changé")
            print("PERF outil \(tool) tuiles touchées : \(deltas.count)")
            try undo(tool, HistoryEntry(name: tool, layerID: result.layerID, deltas: deltas))
        }
        /// Opération d'un coup sur tout le calque (remplissage, dégradé) : calcul, image suivante, recomposition, annuler.
        func wholeLayer(_ tool: String, _ body: (TiledLayer) -> Set<TileCoord>) throws {
            var deltas: [TileDelta] = []
            let ms = milliseconds {
                target.beginOperation()
                let tiles = body(target)
                deltas = target.endOperation()
                canvas.invalidate(tiles, layerID: target.id)
            }
            report(tool, "calcul (fil principal)", ms)
            report(tool, "image suivante", frame())
            settle(tool)
            XCTAssertFalse(deltas.isEmpty, "\(tool) : rien n'a changé")
            print("PERF outil \(tool) tuiles touchées : \(deltas.count)")
            try undo(tool, HistoryEntry(name: tool, layerID: target.id, deltas: deltas))
        }

        canvas.activeID = stack.items[15].id
        report("toile", "premier affichage", frame())
        settle("toile")
        // Toile au repos : textures du trait préparées quelques tuiles par image (comme dans l'app, avant le premier trait).
        var warmFrames = 0
        var warmWorst = 0.0
        var warmWorstGPU = 0.0
        while canvas.isPreparingStrokeTextures, warmFrames < 1000 {
            warmWorst = max(warmWorst, frame())
            warmWorstGPU = max(warmWorstGPU, lastGPU)
            warmFrames += 1
        }
        XCTAssertFalse(canvas.isPreparingStrokeTextures)
        print(String(format: "PERF outil toile préparation des textures du trait : %d images, pire %.1f ms (GPU %.1f ms)",
                     warmFrames, warmWorst, warmWorstGPU))

        // Pinceau : trois pinceaux qui prennent trois chemins du GPU (masque du trait, aquarelle, peinture épaisse).
        let brushes = BuiltInBrushes.all
        var picks: [(name: String, settings: BrushSettings)] = []
        if let brush = brushes.first(where: { $0.name == "Rond dur" }) { picks.append(("rond dur", brush.settings)) }
        if let brush = brushes.first(where: { $0.settings.medium == .watercolor }) { picks.append(("aquarelle", brush.settings)) }
        if let brush = brushes.first(where: { $0.settings.medium == .oil }) { picks.append(("huile", brush.settings)) }
        XCTAssertEqual(picks.count, 3)
        for pick in picks {
            let tool = "pinceau \(pick.name)"
            canvas.forceCPU = false
            let style = pick.settings.strokeStyle(color: [0.8, 0.3, 0.2], mode: .paint, seed: 7, clock: 0)
            report(tool, "début du trait", milliseconds { canvas.beginStroke(style: style) })
            gesture(tool) { i in canvas.add(centers(i, latitude: 0.1).map { dab($0) }) }
            try finishStroke(tool)
        }
        let hard = try XCTUnwrap(picks.first?.settings)

        // Gomme : même pinceau, en effaçant les bandes de couleur.
        canvas.forceCPU = false
        canvas.beginStroke(style: hard.strokeStyle(color: [0, 0, 0], mode: .erase, seed: 7, clock: 0))
        gesture("gomme") { i in canvas.add(centers(i, latitude: -0.2).map { dab($0) }) }
        try finishStroke("gomme")

        // Doigt : kernel du GPU, chaque tampon reprend la couleur du précédent.
        canvas.forceCPU = false
        canvas.beginStroke()
        var previous = centers(0, latitude: 0.3)[0]
        gesture("doigt") { i in
            var dabs: [BrushEngine.SmudgeDab] = []
            for center in centers(i, latitude: 0.3) {
                dabs.append(BrushEngine.SmudgeDab(dab: dab(center), previous: previous, strength: 0.7))
                previous = center
            }
            canvas.smudge(dabs, blur: 0.3, keepCoverage: true)
        }
        try finishStroke("doigt")

        // Clonage : instantané du calque au début du trait, puis recopie depuis une autre bande (chemin CPU).
        canvas.forceCPU = true
        let rotation = Sphere.rotation(from: centers(0, latitude: -0.45)[0], to: Equirect.direction(latitude: 0.3, longitude: -0.7))
        var cloneSource: LayerSampler?
        let cloneBegin = milliseconds {
            canvas.beginStroke()
            cloneSource = LayerSampler(target.duplicate())
        }
        report("clonage", "début du trait (instantané du calque)", cloneBegin)
        let sampler = try XCTUnwrap(cloneSource)
        gesture("clonage") { i in
            let dabs = centers(i, latitude: -0.45).map { dab($0) }
            canvas.edit { $0.clone(dabs, from: sampler, rotation: rotation) }
        }
        try finishStroke("clonage")

        // Pinceau d'effet : flou de tout le calque calculé sur le GPU et relu, puis révélé au pinceau (chemin CPU).
        canvas.forceCPU = false
        var effect: TiledLayer?
        // Étape par étape : copie du calque vers le GPU, flou, relecture, fin de l'aperçu et image suivante.
        let copyMs = milliseconds { canvas.beginFilter() }
        let blurMs = milliseconds { canvas.previewFilter(.filter(.gaussianBlur(radius: 0.01))) }
        let readMs = milliseconds { effect = canvas.filterResultLayer() }
        let closeMs = milliseconds {
            _ = canvas.endFilter(apply: false)
            _ = frame()
        }
        report("pinceau d'effet", "copie du calque vers le GPU", copyMs)
        report("pinceau d'effet", "flou de tout le calque", blurMs)
        report("pinceau d'effet", "relecture de l'effet", readMs)
        report("pinceau d'effet", "fin de l'aperçu et image suivante", closeMs)
        report("pinceau d'effet", "préparation (flou de tout le calque, relu)", copyMs + blurMs + readMs + closeMs)
        settle("pinceau d'effet préparé")
        let effectLayer = try XCTUnwrap(effect)
        let effectSampler = LayerSampler(effectLayer)
        canvas.forceCPU = true
        canvas.beginStroke()
        gesture("pinceau d'effet") { i in
            let dabs = centers(i, latitude: -0.2).map { dab($0) }
            canvas.edit { $0.clone(dabs, from: effectSampler, rotation: matrix_identity_double3x3) }
        }
        try finishStroke("pinceau d'effet")

        // Déformer (pousser) : lit l'état courant du calque à chaque tampon (chemin CPU).
        canvas.forceCPU = true
        canvas.beginStroke()
        var last = centers(0, latitude: 0.3)[0]
        gesture("déformer") { i in
            var steps: [(dab: SphericalDab, previous: Vec3)] = []
            for center in centers(i, latitude: 0.3) {
                steps.append((dab(center), last))
                last = center
            }
            canvas.edit { $0.liquify(steps, mode: .push, strength: 0.6) }
        }
        try finishStroke("déformer")
        canvas.forceCPU = false

        // Remplissage d'une zone transparente (presque tout le calque) et dégradé sur tout le calque. La zone seule d'abord
        // (part du calcul de la zone dans le remplissage).
        let fillSeed = Equirect.direction(latitude: -1.1, longitude: 2.6)
        report("remplissage", "zone seule", milliseconds { _ = target.floodMask(from: fillSeed, threshold: 0.1) })
        try wholeLayer("remplissage") {
            $0.floodFill(from: Equirect.direction(latitude: -1.1, longitude: 2.6), color: [0.2, 0.5, 0.9, 1], threshold: 0.1,
                         space: .perceptual)
        }
        let gradient = SphericalGradient(shape: .linear, start: Equirect.direction(latitude: 0.5, longitude: 0),
                                         end: Equirect.direction(latitude: -0.5, longitude: 0.4))
        // Dégradé comme dans l'app : calculé par le GPU, relu dans le calque.
        var gradientResult: (layerID: UUID, deltas: [TileDelta])?
        let gradientMs = milliseconds {
            gradientResult = canvas.applyGradient(gradient, from: [0.9, 0.6, 0.2, 0.8], to: [0.9, 0.6, 0.2, 0], space: .perceptual)
        }
        report("dégradé", "calcul (fil principal)", gradientMs)
        report("dégradé", "image suivante", frame())
        settle("dégradé")
        let gradientDeltas = try XCTUnwrap(gradientResult, "dégradé : pas de GPU").deltas
        XCTAssertFalse(gradientDeltas.isEmpty, "dégradé : rien n'a changé")
        print("PERF outil dégradé tuiles touchées : \(gradientDeltas.count)")
        try undo("dégradé", HistoryEntry(name: "dégradé", layerID: target.id, deltas: gradientDeltas))

        // Sélection automatique (même zone que le remplissage), puis lasso de 120 points, un trait limité à la sélection,
        // puis désélectionner.
        let automatic = SelectionMask(width: stack.width, height: stack.height)
        var zone: [Bool] = []
        let zoneMs = milliseconds { zone = target.floodMask(from: fillSeed, threshold: 0.1) }
        let maskMs = milliseconds { automatic.apply(zone, mode: .replace) }
        let showMs = milliseconds { canvas.selection = automatic }
        let autoFrame = frame()
        report("sélection", "sélection automatique : zone", zoneMs)
        report("sélection", "sélection automatique : masque", maskMs)
        report("sélection", "sélection automatique : envoi à l'affichage", showMs)
        report("sélection", "sélection automatique : image suivante", autoFrame)
        report("sélection", "sélection automatique (zone, masque et image)", zoneMs + maskMs + showMs + autoFrame)
        let outline = (0..<120).map { k -> Vec3 in
            let angle = Double(k) / 120 * 2 * .pi
            return Equirect.direction(latitude: 0.1 + 0.25 * sin(angle), longitude: -0.6 + 0.5 * cos(angle))
        }
        let lasso = try XCTUnwrap(SphericalLasso(outline))
        let mask = SelectionMask(width: stack.width, height: stack.height)
        let select = milliseconds {
            mask.apply(lasso, mode: .replace)
            canvas.selection = mask
            _ = frame()
        }
        report("sélection", "lasso fermé (masque et image)", select)
        canvas.beginStroke(style: hard.strokeStyle(color: [0.1, 0.7, 0.3], mode: .paint, seed: 9, clock: 0))
        gesture("pinceau dans la sélection") { i in canvas.add(centers(i, latitude: 0.1).map { dab($0) }) }
        try finishStroke("pinceau dans la sélection")
        let deselect = milliseconds {
            canvas.selection = nil
            _ = frame()
        }
        report("sélection", "désélectionner (image comprise)", deselect)
    }
}
