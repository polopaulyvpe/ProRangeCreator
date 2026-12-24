import Foundation
import Metal
import PRCore
import PREngine
import PRStorage
import simd
import XCTest

/// 30 calques avec 30 effets (modes de fusion) sur une toile parsemée de détails : l'image GPU suit le compositeur CPU
/// à chaque étape (changement de calque, trait, annulation, sélection, calque caché, déplacé, ajouté, dernier calque
/// actif), et le temps des images est relevé (lignes « PERF » du journal de la CI).
final class ManyLayersTests: XCTestCase {
    private let width = 1024
    private let height = 512

    /// Générateur déterministe (congruence linéaire) pour placer les détails.
    private struct Seeded {
        var state: UInt64

        mutating func next() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 11) / Double(UInt64(1) << 53)
        }
    }

    /// Fond peint, puis `count - 1` calques, chacun dans un autre mode et une autre opacité, avec quelques détails épars.
    static func makeStack(width: Int, layers count: Int = 30) -> LayerStack {
        let stack = LayerStack(width: width, height: width / 2)
        var random = Seeded(state: 7)
        stack.items[0].layer!.fill([0.35, 0.42, 0.5, 1])
        let modes = BlendMode.allCases.filter { $0 != .normal }
        for l in 1..<count {
            guard let item = stack.addLayer(), let layer = item.layer else { break }
            for _ in 0..<5 {
                let latitude = (random.next() - 0.5) * 2.4
                let longitude = (random.next() - 0.5) * 2 * Double.pi
                let r = Float(random.next())
                let g = Float(random.next())
                let b = Float(random.next())
                let alpha = Float(0.6 + 0.4 * random.next())
                let radius = 0.08 + 0.2 * random.next()
                let hardness = 0.3 + 0.6 * random.next()
                layer.stamp(SphericalDab(center: Equirect.direction(latitude: latitude, longitude: longitude), radius: radius,
                                         hardness: hardness, color: SIMD4<Float>(r * alpha, g * alpha, b * alpha, alpha)))
            }
            let mode = modes[(l - 1) % modes.count]
            let opacity = 0.55 + 0.45 * Float(l % 5) / 4
            stack.update(item.id) { $0.blendMode = mode; $0.opacity = opacity }
        }
        return stack
    }

    @discardableResult
    private func frame(_ canvas: StackCanvas, _ queue: any MTLCommandQueue) throws -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        canvas.encodeFrame(into: commands)
        commands.commit()
        commands.waitUntilCompleted()
        return (CFAbsoluteTimeGetCurrent() - start) * 1000
    }

    /// Images jusqu'à ce que toute la composition en attente soit faite.
    private func settle(_ canvas: StackCanvas, _ queue: any MTLCommandQueue, _ label: String) throws {
        var frames = 0
        var worst = 0.0
        while canvas.hasPendingComposition, frames < 200 {
            let ms = try frame(canvas, queue)
            worst = max(worst, ms)
            frames += 1
        }
        XCTAssertFalse(canvas.hasPendingComposition, "\(label) : composition terminée")
        print(String(format: "PERF 30 calques 1K %@ : %d images pour finir, pire %.1f ms", label, frames, worst))
    }

    private func render(_ canvas: StackCanvas, _ renderer: PanoramaRenderer) throws -> [Float16] {
        var view = ViewState()
        view.mode = .unfolded
        view.morph = 1
        var uniforms = ViewUniforms(view.parameters(aspect: 2), viewportHeight: height, textureHeight: height)
        canvas.configure(&uniforms)
        let layers = try XCTUnwrap(canvas.panoramaLayers())
        return try renderer.renderOffscreen(layers: layers, width: width, height: height, uniforms: uniforms, filtering: .nearest)
    }

    /// Composite CPU attendu (tuiles en parallèle), écrêté à [0, 1] comme l'affichage par défaut.
    private func reference(_ stack: LayerStack) -> [SIMD4<Float>] {
        let side = TileSize.side
        let across = width / side
        let count = across * (height / side)
        var tiles = [[SIMD4<Float>]](repeating: [], count: count)
        tiles.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: count) { i in
                out[i] = LayerCompositor.compositeTile(TileCoord(x: i % across, y: i / across), stack: stack, paper: [1, 1, 1],
                                                       space: .perceptual)
            }
        }
        var image = [SIMD4<Float>](repeating: .zero, count: width * height)
        for (i, tile) in tiles.enumerated() {
            let ox = (i % across) * side
            let oy = (i / across) * side
            for y in 0..<side {
                for x in 0..<side { image[(oy + y) * width + ox + x] = simd_clamp(tile[y * side + x], .zero, .one) }
            }
        }
        return image
    }

    private func check(_ canvas: StackCanvas, _ renderer: PanoramaRenderer, _ stack: LayerStack, _ label: String) throws {
        let gpu = try render(canvas, renderer)
        let cpu = reference(stack)
        var count = 0
        var worst: Float = 0
        for i in cpu.indices {
            for k in 0..<3 {
                let diff = abs(Float(gpu[i * 4 + k]) - cpu[i][k])
                worst = max(worst, diff)
                if diff > 0.01 { count += 1 }
            }
        }
        // Seuils et discontinuités (Mélange maximal, Couleur plus foncée…) peuvent basculer sur quelques pixels.
        XCTAssertLessThan(count, width * height * 3 / 200, "\(label) : \(count) écarts > 0,01 (pire \(worst))")
    }

    /// La texture du calque actif tient exactement ses pixels (tuiles vides effacées sur le GPU, `clearTiles`, contre
    /// la référence CPU : des zéros).
    private func checkActiveTexture(_ canvas: StackCanvas, _ stack: LayerStack, _ label: String) throws {
        let texture = try XCTUnwrap(canvas.active)
        let layer = try XCTUnwrap(stack.item(canvas.activeID)?.layer)
        for ty in 0..<layer.tilesDown {
            for tx in 0..<layer.tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                XCTAssertEqual(texture.readTile(coord), layer.tileBytes(coord), "\(label) : tuile \(coord) de la texture active")
            }
        }
    }

    func testThirtyLayersWithThirtyEffectsMatchCPU() throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw XCTSkip("pas de GPU Metal sur cette machine")
        }
        let renderer = try PanoramaRenderer(device: device)
        let stack = Self.makeStack(width: width)
        XCTAssertEqual(stack.items.count, 30)
        let canvas = StackCanvas(stack: stack, device: device)
        canvas.activeID = stack.items[15].id
        let first = try frame(canvas, queue)
        print(String(format: "PERF 30 calques 1K premier affichage : %.1f ms", first))
        XCTAssertTrue(canvas.usesFastPath && canvas.composesAbove, "modes au-dessus : image finale composée sur le GPU")
        try check(canvas, renderer, stack, "premier affichage")

        // Changer de calque garde l'image, juste dès la première image ; le dessous se refait ensuite au fil des images.
        canvas.activeID = stack.items[3].id
        let switched = try frame(canvas, queue)
        print(String(format: "PERF 30 calques 1K changement de calque : %.1f ms", switched))
        try check(canvas, renderer, stack, "changement de calque")
        try checkActiveTexture(canvas, stack, "changement de calque")
        try settle(canvas, queue, "dessous refait")
        try check(canvas, renderer, stack, "dessous refait")

        // Trait sur le calque actif, 26 calques en modes au-dessus.
        canvas.beginStroke()
        var strokeWorst = 0.0
        for i in 0..<40 {
            let center = Equirect.direction(latitude: 0.2 * sin(Double(i) * 0.2), longitude: Double(i) * 0.05)
            canvas.add([SphericalDab(center: center, radius: 0.06, hardness: 0.7, color: [0.9, 0.3, 0.2, 1])])
            if i % 8 == 0 {
                let ms = try frame(canvas, queue)
                strokeWorst = max(strokeWorst, ms)
            }
        }
        try frame(canvas, queue)
        let stroke = try XCTUnwrap(canvas.endStroke())
        try frame(canvas, queue)
        print(String(format: "PERF 30 calques 1K pire image pendant un trait : %.1f ms", strokeWorst))
        try check(canvas, renderer, stack, "après un trait")

        // Annuler le trait.
        let history = UndoRedoManager()
        history.record(HistoryEntry(name: "Trait", layerID: stroke.layerID, deltas: stroke.deltas))
        if let entry = try history.undo(in: stack) { canvas.invalidate(entry.deltas.map(\.coord), layerID: entry.layerID) }
        try frame(canvas, queue)
        try settle(canvas, queue, "trait annulé")
        try check(canvas, renderer, stack, "trait annulé")

        // Un autre calque modifié hors pinceau (annuler sur un autre calque, filtre…).
        let other = stack.items[25]
        let otherLayer = try XCTUnwrap(other.layer)
        otherLayer.stamp(SphericalDab(center: [0, 0, -1], radius: 0.3, hardness: 0.5, color: [0.1, 0.9, 0.4, 1]))
        canvas.invalidate(otherLayer.storedTiles, layerID: otherLayer.id)
        try frame(canvas, queue)
        try settle(canvas, queue, "autre calque modifié")
        try check(canvas, renderer, stack, "autre calque modifié")

        // Sélection : le trait reste sur le chemin GPU (posé sur le calque CPU, limité à la sélection).
        let mask = SelectionMask(width: width, height: height)
        mask.apply(.rectangle([-0.5, -0.5], [0.5, 0.5]), in: ViewState().parameters(aspect: 1), mode: .replace)
        canvas.selection = mask
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath, "une sélection garde le chemin GPU")
        canvas.beginStroke()
        canvas.add((0..<10).map {
            SphericalDab(center: Equirect.direction(latitude: 0, longitude: Double($0) * 0.1), radius: 0.1, hardness: 0.6,
                         color: [0.2, 0.2, 0.9, 1])
        })
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath, "trait dans une sélection : chemin GPU gardé")
        XCTAssertNotNil(canvas.endStroke())
        canvas.selection = nil
        try frame(canvas, queue)
        try settle(canvas, queue, "trait dans une sélection")
        try check(canvas, renderer, stack, "trait dans une sélection")

        // Calque caché, calque déplacé : seules les tuiles où ils ont du contenu sont recomposées.
        stack.update(stack.items[20].id) { $0.isVisible = false }
        canvas.setNeedsRefresh()
        try frame(canvas, queue)
        try settle(canvas, queue, "calque caché")
        try check(canvas, renderer, stack, "calque caché")
        stack.move(stack.items[10].id, by: 5)
        canvas.setNeedsRefresh()
        try frame(canvas, queue)
        try settle(canvas, queue, "calque déplacé")
        try check(canvas, renderer, stack, "calque déplacé")

        // Calque vide ajouté et choisi : rien à recomposer.
        let added = try XCTUnwrap(stack.addLayer(above: canvas.activeID))
        canvas.activeID = added.id
        let addedMs = try frame(canvas, queue)
        print(String(format: "PERF 30 calques 1K calque vide ajouté : %.1f ms", addedMs))
        try check(canvas, renderer, stack, "calque vide ajouté")
        try checkActiveTexture(canvas, stack, "calque vide ajouté")

        // Dernier calque actif (rien au-dessus) : image gardée, puis calque montré à part une fois le dessous refait
        // (29 calques dessous : deux passes du noyau de composition).
        canvas.activeID = try XCTUnwrap(stack.items.last?.id)
        try frame(canvas, queue)
        try check(canvas, renderer, stack, "dernier calque actif, image gardée")
        try checkActiveTexture(canvas, stack, "dernier calque actif (tuiles vides effacées après un calque vide)")
        try settle(canvas, queue, "dernier calque actif")
        XCTAssertTrue(canvas.showsActiveSeparately, "rien au-dessus : calque actif montré à part une fois le dessous refait")
        try check(canvas, renderer, stack, "dernier calque actif, montré à part")

        // Base active (29 calques au-dessus : deux passes pour l'image finale).
        canvas.activeID = stack.items[0].id
        try frame(canvas, queue)
        try settle(canvas, queue, "base active")
        XCTAssertTrue(canvas.composesAbove)
        try check(canvas, renderer, stack, "base active")
        // Opacité de la base en aperçu : toute l'image finale recomposée sous 29 calques (deux passes par tuile).
        stack.update(stack.items[0].id) { $0.opacity = 0.8 }
        canvas.activePropertiesChanged()
        try settle(canvas, queue, "opacité de la base")
        try check(canvas, renderer, stack, "opacité de la base")
    }
}
