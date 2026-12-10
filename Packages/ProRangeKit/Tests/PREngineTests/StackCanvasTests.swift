import Metal
import PRCore
import PREngine
import PRStorage
import simd
import XCTest

/// La pile côté GPU : composition du shader contre le compositeur CPU (tous les modes), cycle d'un trait, chemin CPU.
final class StackCanvasTests: XCTestCase {
    private let width = 512
    private let height = 256

    private func device() throws -> any MTLDevice {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("pas de GPU Metal sur cette machine") }
        return device
    }

    private func frame(_ canvas: StackCanvas, _ queue: any MTLCommandQueue) throws {
        let commands = try XCTUnwrap(queue.makeCommandBuffer())
        canvas.encodeFrame(into: commands)
        commands.commit()
        commands.waitUntilCompleted()
    }

    /// Dessous peint, calque actif avec le mode testé, dessus en Normal à demi opaque.
    private func makeStack() -> (LayerStack, active: UUID) {
        let stack = LayerStack(width: width, height: height)
        let base = stack.items[0].layer!
        base.stamp(SphericalDab(center: [0, 0, -1], radius: 0.9, hardness: 0.3, color: [0.2, 0.5, 0.8, 1]))
        base.stamp(SphericalDab(center: Equirect.direction(latitude: 0.3, longitude: 2), radius: 0.6, hardness: 0.6, color: [0.9, 0.7, 0.1, 0.9]))
        let active = stack.addLayer()!
        active.layer!.stamp(SphericalDab(center: Equirect.direction(latitude: -0.1, longitude: 0.4), radius: 0.8, hardness: 0.4, color: [0.8, 0.2, 0.4, 0.85]))
        active.layer!.stamp(SphericalDab(center: [0, 1, 0], radius: 0.5, hardness: 0.8, color: [0.3, 0.9, 0.6, 1]))
        let top = stack.addLayer()!
        top.layer!.stamp(SphericalDab(center: Equirect.direction(latitude: 0.2, longitude: -0.5), radius: 0.4, hardness: 0.9, color: [0.1, 0.1, 0.1, 0.5]))
        return (stack, active.id)
    }

    private func render(_ canvas: StackCanvas, renderer: PanoramaRenderer) throws -> [Float16] {
        var view = ViewState()
        view.mode = .unfolded
        view.morph = 1
        var uniforms = ViewUniforms(view.parameters(aspect: 2), viewportHeight: height, textureHeight: height)
        canvas.configure(&uniforms)
        let layers = try XCTUnwrap(canvas.panoramaLayers())
        return try renderer.renderOffscreen(layers: layers, width: width, height: height, uniforms: uniforms, filtering: .nearest)
    }

    /// Composite CPU attendu, écrêté à [0, 1] comme l'affichage par défaut.
    private func reference(_ stack: LayerStack, space: BlendSpace) -> [SIMD4<Float>] {
        var out = [SIMD4<Float>](repeating: .zero, count: width * height)
        let side = TileSize.side
        for ty in 0..<(height / side) {
            for tx in 0..<(width / side) {
                let tile = LayerCompositor.compositeTile(TileCoord(x: tx, y: ty), stack: stack, paper: [1, 1, 1], space: space)
                for y in 0..<side {
                    for x in 0..<side { out[(ty * side + y) * width + tx * side + x] = simd_clamp(tile[y * side + x], .zero, .one) }
                }
            }
        }
        return out
    }

    private func mismatches(_ gpu: [Float16], _ cpu: [SIMD4<Float>]) -> (count: Int, worst: Float) {
        var count = 0
        var worst: Float = 0
        for i in cpu.indices {
            for k in 0..<3 {
                let diff = abs(Float(gpu[i * 4 + k]) - cpu[i][k])
                worst = max(worst, diff)
                if diff > 0.01 { count += 1 }
            }
        }
        return (count, worst)
    }

    func testShaderCompositeMatchesCPUForEveryMode() throws {
        let device = try device()
        let renderer = try PanoramaRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let (stack, activeID) = makeStack()
        let canvas = StackCanvas(stack: stack, device: device)
        canvas.activeID = activeID
        for space in BlendSpace.allCases {
            canvas.blendSpace = space
            for mode in BlendMode.allCases {
                stack.update(activeID) { $0.blendMode = mode; $0.opacity = 0.9 }
                canvas.setNeedsRefresh()
                try frame(canvas, queue)
                XCTAssertTrue(canvas.usesFastPath, "chemin GPU attendu")
                let (count, worst) = mismatches(try render(canvas, renderer: renderer), reference(stack, space: space))
                // Seuils et discontinuités (Mélange maximal, Couleur plus foncée…) peuvent basculer sur quelques pixels.
                XCTAssertLessThan(count, width * height * 3 / 200, "\(space) \(mode) : \(count) écarts > 0,01 (pire \(worst))")
            }
        }
    }

    func testCPUPathWhenActiveHasMaskOrModeAbove() throws {
        let device = try device()
        let renderer = try PanoramaRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let (stack, activeID) = makeStack()
        let canvas = StackCanvas(stack: stack, device: device)
        canvas.activeID = activeID

        stack.items.last.map { top in stack.update(top.id) { $0.blendMode = .multiply } }
        canvas.setNeedsRefresh()
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath && canvas.composesAbove, "un Produit au-dessus : image finale composée sur le GPU")
        XCTAssertLessThan(mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual)).count, width * height * 3 / 200)

        stack.items.last.map { top in stack.update(top.id) { $0.blendMode = .normal } }
        stack.addMask(activeID)
        stack.item(activeID)!.mask!.stamp(SphericalDab(center: [0, 0, -1], radius: 0.5, hardness: 1, color: [0, 0, 0, 1]))
        canvas.setNeedsRefresh()
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath && canvas.composesAbove, "un masque : programme de composition sur le GPU")
        XCTAssertLessThan(mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual)).count, width * height * 3 / 200)

        // Peinture du masque (chemin CPU) : le trait modifie le masque et s'annule proprement.
        canvas.paintingMask = true
        canvas.beginStroke()
        canvas.add([SphericalDab(center: [0, 0, -1], radius: 0.2, hardness: 1, color: [1, 1, 1, 1])])
        let result = try XCTUnwrap(canvas.endStroke())
        XCTAssertEqual(result.layerID, stack.item(activeID)!.mask!.id)
        XCTAssertFalse(result.deltas.isEmpty)
    }

    func testGPUStrokeCommitCancelAndUndo() throws {
        let device = try device()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let stack = LayerStack(width: 2048, height: 1024)
        let canvas = StackCanvas(stack: stack, device: device)
        let layer = stack.items[0].layer!
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath)
        let dabs = [
            SphericalDab(center: Equirect.direction(latitude: 0.1, longitude: 0.3), radius: 0.25, hardness: 0.5, color: [0.9, 0.2, 0.1, 1]),
            SphericalDab(center: [0, 1, 0], radius: 0.3, hardness: 0.7, color: [0.2, 0.8, 0.2, 0.8]),
            SphericalDab(center: Equirect.direction(latitude: -0.3, longitude: .pi), radius: 0.2, hardness: 0.9, color: [2.5, 1.8, 0.4, 1]),
        ]
        let zeros = [UInt8](repeating: 0, count: TileSize.pixelCount * 8)

        canvas.beginStroke()
        canvas.add(dabs)
        try frame(canvas, queue)
        canvas.cancelStroke()
        try frame(canvas, queue)
        XCTAssertTrue(layer.storedTiles.isEmpty)
        XCTAssertEqual(canvas.active?.readTile(TileCoord(x: 4, y: 1)), zeros)

        let history = UndoRedoManager()
        canvas.beginStroke()
        canvas.add(Array(dabs.prefix(2)))
        try frame(canvas, queue)
        canvas.add(Array(dabs.suffix(1)))
        let result = try XCTUnwrap(canvas.endStroke())
        XCTAssertEqual(result.layerID, layer.id)
        history.record(HistoryEntry(name: "trait", layerID: result.layerID, deltas: result.deltas))
        for coord in layer.storedTiles {
            XCTAssertEqual(layer.tileBytes(coord), canvas.active?.readTile(coord), "\(coord)")
        }

        let undone = try XCTUnwrap(try history.undo(in: stack))
        canvas.invalidate(undone.deltas.map(\.coord), layerID: undone.layerID)
        try frame(canvas, queue)
        XCTAssertTrue(layer.storedTiles.isEmpty)
        for delta in undone.deltas { XCTAssertEqual(canvas.active?.readTile(delta.coord), zeros) }
    }

    func testAlphaLockOnGPUMatchesCPU() throws {
        let device = try device()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let stack = LayerStack(width: 1024, height: 512)
        let layer = stack.items[0].layer!
        layer.stamp(SphericalDab(center: [0, 0, -1], radius: 0.3, hardness: 0.5, color: [0.2, 0.3, 0.9, 0.7]))
        stack.update(stack.items[0].id) { $0.alphaLock = true }
        let cpu = layer.duplicate()
        let dab = SphericalDab(center: Equirect.direction(latitude: 0, longitude: 0.2), radius: 0.4, hardness: 1, color: [1, 0.5, 0, 1])
        cpu.stamp(dab, alphaLock: true)

        let canvas = StackCanvas(stack: stack, device: device)
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath)
        canvas.beginStroke()
        canvas.add([dab])
        XCTAssertNotNil(canvas.endStroke())
        XCTAssertEqual(Set(layer.storedTiles), Set(cpu.storedTiles), "le verrou alpha ne crée aucune tuile")
        for coord in cpu.storedTiles {
            let gpuPixels = layer.tileFloatPixels(coord)
            let cpuPixels = cpu.tileFloatPixels(coord)
            for i in stride(from: 0, to: gpuPixels.count, by: 97) {
                XCTAssertEqual(gpuPixels[i].w, cpuPixels[i].w, accuracy: 1e-3, "alpha conservé")
                XCTAssertEqual(gpuPixels[i].x, cpuPixels[i].x, accuracy: 1e-2)
            }
        }
    }

    /// Mode non Normal au-dessus du calque actif : image finale composée sur le GPU (GPU contre compositeur CPU),
    /// avant et après un trait du pinceau GPU, pour chaque mode.
    func testComposedFinalMatchesCPUForEveryModeAbove() throws {
        let device = try device()
        let renderer = try PanoramaRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let (stack, activeID) = makeStack()
        let canvas = StackCanvas(stack: stack, device: device)
        canvas.activeID = activeID
        let topID = try XCTUnwrap(stack.items.last?.id)
        stack.update(activeID) { $0.blendMode = .screen; $0.opacity = 0.8 }
        for mode in BlendMode.allCases where mode != .normal {
            stack.update(topID) { $0.blendMode = mode; $0.opacity = 0.9 }
            canvas.setNeedsRefresh()
            try frame(canvas, queue)
            XCTAssertTrue(canvas.usesFastPath && canvas.composesAbove, "\(mode) au-dessus : chemin GPU composé attendu")
            var (count, worst) = mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual))
            XCTAssertLessThan(count, width * height * 3 / 200, "\(mode) : \(count) écarts > 0,01 (pire \(worst))")

            canvas.beginStroke()
            canvas.add([SphericalDab(center: Equirect.direction(latitude: 0.1, longitude: -0.4), radius: 0.3, hardness: 0.6,
                                     color: [0.9, 0.6, 0.2, 1])])
            try frame(canvas, queue)
            XCTAssertNotNil(canvas.endStroke())
            try frame(canvas, queue)
            (count, worst) = mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual))
            XCTAssertLessThan(count, width * height * 3 / 200, "\(mode) après un trait : \(count) écarts > 0,01 (pire \(worst))")
        }
        // Aperçu de l'opacité du calque actif sans rafraîchir les caches.
        stack.update(activeID) { $0.opacity = 0.3 }
        canvas.activePropertiesChanged()
        try frame(canvas, queue)
        XCTAssertLessThan(mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual)).count,
                          width * height * 3 / 200, "opacité changée")
    }

    /// Panorama en radiances pour l'aperçu d'éclairage et les mesures : valeurs > 1 gardées (pas d'écrêtage ni d'exposition).
    func testEnvironmentKeepsHDRValues() throws {
        let device = try device()
        let renderer = try PanoramaRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let stack = LayerStack(width: width, height: height)
        stack.items[0].layer!.fill([3, 1.5, 0.25, 1])
        let canvas = StackCanvas(stack: stack, device: device)
        try frame(canvas, queue)
        let environment = try XCTUnwrap(canvas.environment(renderer: renderer, width: 64))
        XCTAssertEqual(environment.count, 64 * 32)
        for c in environment {
            XCTAssertEqual(c.x, 3, accuracy: 0.01)
            XCTAssertEqual(c.y, 1.5, accuracy: 0.01)
            XCTAssertEqual(c.z, 0.25, accuracy: 0.01)
        }
    }

    /// Chemin GPU général (programme de composition) : calque actif masqué, écrêté, dans des groupes imbriqués ; groupes,
    /// masques et écrêtage au-dessus. L'image finale suit le compositeur CPU, avant et après un trait.
    func testProgramMatchesCPUForGroupsMasksAndClipping() throws {
        let device = try device()
        let renderer = try PanoramaRenderer(device: device)
        let queue = try XCTUnwrap(device.makeCommandQueue())

        func paint(_ item: StackItem?, _ latitude: Double, _ longitude: Double, _ color: SIMD4<Float>) {
            item?.layer?.stamp(SphericalDab(center: Equirect.direction(latitude: latitude, longitude: longitude), radius: 0.7,
                                            hardness: 0.5, color: color))
        }
        func hide(_ stack: LayerStack, _ id: UUID, _ latitude: Double, _ longitude: Double) {
            stack.addMask(id)
            stack.item(id)?.mask?.stamp(SphericalDab(center: Equirect.direction(latitude: latitude, longitude: longitude),
                                                     radius: 0.5, hardness: 0.7, color: [0, 0, 0, 1]))
        }

        // Calque actif masqué, un calque écrêté sur lui ; au-dessus, un groupe en Différence et un calque masqué en Ajout.
        func maskedActive() -> (String, LayerStack, UUID) {
            let (stack, activeID) = makeStack()
            hide(stack, activeID, 0.1, 0.5)
            let clipped = stack.addLayer(above: activeID)
            paint(clipped, 0, 0.3, [0.2, 0.8, 0.9, 1])
            stack.update(clipped!.id) { $0.isClipped = true; $0.blendMode = .multiply }
            let first = stack.addLayer()
            paint(first, 0.2, -0.4, [0.9, 0.3, 0.1, 0.8])
            let second = stack.addLayer()
            paint(second, -0.2, -0.2, [0.1, 0.4, 0.9, 1])
            stack.update(second!.id) { $0.blendMode = .screen }
            let group = stack.group([first!.id, second!.id])!
            stack.update(group.id) { $0.blendMode = .difference; $0.opacity = 0.8 }
            let masked = stack.addLayer()
            paint(masked, 0, 1, [0.5, 0.5, 0.2, 1])
            hide(stack, masked!.id, 0, 1.2)
            stack.update(masked!.id) { $0.blendMode = .add }
            return ("actif masqué", stack, activeID)
        }

        // Calque actif dans un groupe masqué en Incrustation : un frère dessous, un frère écrêté sur lui en Différence,
        // et à la racine un calque écrêté sur le groupe.
        func activeInGroup() -> (String, LayerStack, UUID) {
            let (stack, activeID) = makeStack()
            let lower = stack.addLayer(above: stack.items[0].id)
            paint(lower, 0.1, 0.1, [0.7, 0.2, 0.9, 0.9])
            stack.update(lower!.id) { $0.blendMode = .overlay }
            let clipped = stack.addLayer(above: activeID)
            paint(clipped, -0.1, 0.5, [0.9, 0.9, 0.2, 1])
            stack.update(clipped!.id) { $0.isClipped = true; $0.blendMode = .difference }
            let group = stack.group([lower!.id, activeID, clipped!.id])!
            stack.update(group.id) { $0.blendMode = .overlay; $0.opacity = 0.85 }
            hide(stack, group.id, 0.2, 0.2)
            let onGroup = stack.addLayer(above: group.id)
            paint(onGroup, 0, 0.4, [0.3, 0.6, 0.3, 1])
            stack.update(onGroup!.id) { $0.isClipped = true; $0.blendMode = .multiply }
            return ("actif dans un groupe", stack, activeID)
        }

        // Calque actif écrêté sur le calque du dessous, suivi d'un autre calque écrêté sur la même base.
        func clippedActive() -> (String, LayerStack, UUID) {
            let (stack, activeID) = makeStack()
            stack.update(activeID) { $0.isClipped = true; $0.blendMode = .hardLight }
            let next = stack.addLayer(above: activeID)
            paint(next, 0.1, -0.2, [0.2, 0.3, 0.9, 1])
            stack.update(next!.id) { $0.isClipped = true; $0.blendMode = .subtract }
            return ("actif écrêté", stack, activeID)
        }

        // Groupes imbriqués : actif en Densité couleur + dans un groupe en Produit, lui-même dans un groupe en Écran avec un frère.
        func nestedGroups() -> (String, LayerStack, UUID) {
            let (stack, activeID) = makeStack()
            stack.update(activeID) { $0.blendMode = .colorBurn }
            let inner = stack.group([activeID])!
            stack.update(inner.id) { $0.blendMode = .multiply }
            let sibling = stack.addLayer(above: inner.id)
            paint(sibling, -0.2, 0.6, [0.8, 0.4, 0.1, 0.7])
            let outer = stack.group([inner.id, sibling!.id])!
            stack.update(outer.id) { $0.blendMode = .screen; $0.opacity = 0.9 }
            return ("groupes imbriqués", stack, activeID)
        }

        for (name, stack, activeID) in [maskedActive(), activeInGroup(), clippedActive(), nestedGroups()] {
            let canvas = StackCanvas(stack: stack, device: device)
            canvas.activeID = activeID
            try frame(canvas, queue)
            XCTAssertTrue(canvas.usesFastPath && canvas.composesAbove, "\(name) : programme GPU attendu")
            var (count, worst) = mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual))
            XCTAssertLessThan(count, width * height * 3 / 200, "\(name) : \(count) écarts > 0,01 (pire \(worst))")

            canvas.beginStroke()
            canvas.add([SphericalDab(center: Equirect.direction(latitude: 0.1, longitude: 0.3), radius: 0.4, hardness: 0.6,
                                     color: [0.9, 0.6, 0.2, 1])])
            try frame(canvas, queue)
            XCTAssertTrue(canvas.usesFastPath, "\(name) : le trait reste sur le GPU")
            XCTAssertNotNil(canvas.endStroke())
            try frame(canvas, queue)
            (count, worst) = mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual))
            XCTAssertLessThan(count, width * height * 3 / 200, "\(name) après un trait : \(count) écarts > 0,01 (pire \(worst))")

            // Opacité du calque actif changée en aperçu, sans rafraîchir les caches.
            stack.update(activeID) { $0.opacity = 0.5 }
            canvas.activePropertiesChanged()
            try frame(canvas, queue)
            (count, worst) = mismatches(try render(canvas, renderer: renderer), reference(stack, space: .perceptual))
            XCTAssertLessThan(count, width * height * 3 / 200, "\(name) opacité : \(count) écarts > 0,01 (pire \(worst))")
        }
    }

    /// Doigt (outil qui lit les pixels) : il modifie le calque CPU sans quitter le chemin GPU, et la texture du calque
    /// actif suit ; annuler rend exactement l'état d'avant.
    func testSmudgeStaysOnFastPath() throws {
        let device = try device()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let (stack, activeID) = makeStack()
        let canvas = StackCanvas(stack: stack, device: device)
        canvas.activeID = activeID
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath)
        let layer = try XCTUnwrap(stack.item(activeID)?.layer)
        let before = Dictionary(uniqueKeysWithValues: layer.storedTiles.map { ($0, layer.tileBytes($0)) })
        let from = Equirect.direction(latitude: -0.1, longitude: 0.2)
        let to = Equirect.direction(latitude: -0.1, longitude: 0.6)
        let dab = SphericalDab(center: to, radius: 0.3, hardness: 0.5, color: [0, 0, 0, 1])

        canvas.forceCPU = true
        canvas.beginStroke()
        canvas.edit { $0.smudge(dab, from: from, strength: 0.9, blur: 0.3) }
        try frame(canvas, queue)
        XCTAssertTrue(canvas.usesFastPath, "le doigt ne fait plus passer la toile sur le chemin CPU")
        for coord in layer.storedTiles { XCTAssertEqual(canvas.active?.readTile(coord), layer.tileBytes(coord), "\(coord)") }
        canvas.cancelStroke()
        try frame(canvas, queue)
        for (coord, bytes) in before {
            XCTAssertEqual(layer.tileBytes(coord), bytes, "\(coord) restaurée")
            XCTAssertEqual(canvas.active?.readTile(coord), bytes, "\(coord) affichée")
        }

        canvas.beginStroke()
        canvas.edit { $0.smudge(dab, from: from, strength: 0.9) }
        let result = try XCTUnwrap(canvas.endStroke())
        XCTAssertEqual(result.layerID, layer.id)
        XCTAssertFalse(result.deltas.isEmpty)
        try frame(canvas, queue)
        for coord in layer.storedTiles { XCTAssertEqual(canvas.active?.readTile(coord), layer.tileBytes(coord), "\(coord)") }
        canvas.forceCPU = false
    }

    /// Doigt sur le GPU (`smudgeDab`) contre la référence CPU (`TiledLayer.smudge`), avec et sans flou.
    func testGPUSmudgeMatchesCPU() throws {
        let device = try device()
        let queue = try XCTUnwrap(device.makeCommandQueue())
        for (blur, keep) in [(Float(0), false), (Float(0.5), true)] {
            let (stack, activeID) = makeStack()
            let canvas = StackCanvas(stack: stack, device: device)
            canvas.activeID = activeID
            try frame(canvas, queue)
            XCTAssertTrue(canvas.usesFastPath)
            let layer = try XCTUnwrap(stack.item(activeID)?.layer)
            let cpu = layer.duplicate()
            let centers = (0..<6).map { Equirect.direction(latitude: -0.15 + 0.03 * Double($0), longitude: 0.1 + 0.08 * Double($0)) }
            var dabs: [BrushEngine.SmudgeDab] = []
            for i in 1..<centers.count {
                let dab = SphericalDab(center: centers[i], radius: 0.25, hardness: 0.4, color: [0, 0, 0, 1])
                cpu.smudge(dab, from: centers[i - 1], strength: 0.8, blur: blur, keepCoverage: keep)
                dabs.append(BrushEngine.SmudgeDab(dab: dab, previous: centers[i - 1], strength: 0.8))
            }
            canvas.beginStroke()
            canvas.smudge(dabs, blur: blur, keepCoverage: keep)
            try frame(canvas, queue)
            let result = try XCTUnwrap(canvas.endStroke())
            XCTAssertFalse(result.deltas.isEmpty)
            var count = 0
            var total = 0
            var worst: Float = 0
            for coord in Set(cpu.storedTiles).union(layer.storedTiles) {
                let gpu = layer.tileFloatPixels(coord)
                let reference = cpu.tileFloatPixels(coord)
                for i in gpu.indices {
                    let diff = simd_abs(gpu[i] - reference[i]).max()
                    worst = max(worst, diff)
                    if diff > 0.01 { count += 1 }
                    total += 1
                }
            }
            XCTAssertLessThan(count, total / 200, "flou \(blur) : \(count) écarts > 0,01 sur \(total) (pire \(worst))")
            XCTAssertLessThan(worst, 0.15, "flou \(blur)")
        }
    }
}
