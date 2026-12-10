import Foundation
import PRCore
import PRStorage
import XCTest

final class FrameAnimationTests: XCTestCase {
    private func painted(_ name: String, value: SIMD4<Float>, width: Int = 1024, height: Int = 512) -> TiledLayer {
        let layer = TiledLayer(name: name, width: width, height: height)
        layer.fill(value)
        return layer
    }

    /// Calque où chaque colonne a une valeur différente (rouge = x / largeur), pour suivre les décalages.
    private func ramp(width: Int = 1024, height: Int = 512) -> TiledLayer {
        let layer = TiledLayer(name: "rampe", width: width, height: height)
        let side = TileSize.side
        for coord in layer.allTileCoords {
            var pixels = [SIMD4<Float>](repeating: .zero, count: side * side)
            for y in 0..<side {
                for x in 0..<side {
                    let gx = coord.x * side + x
                    let gy = coord.y * side + y
                    pixels[y * side + x] = SIMD4<Float>(Float(gx) / 1024, Float(gy) / 1024, 0.25, 1)
                }
            }
            layer.replaceTile(coord, withPixels: pixels)
        }
        return layer
    }

    // MARK: - Rotation autour de la verticale

    func testShiftMovesEveryColumnAcrossTheSeam() {
        let source = ramp()
        for pixels in [300, 256, 1000, -77] {
            let shifted = FrameEvaluator.shift(source, by: pixels)
            let s = ((pixels % 1024) + 1024) % 1024
            for x in [0, 1, 255, 256, 511, 723, 1022, 1023] {
                for y in [0, 100, 300, 511] {
                    XCTAssertEqual(shifted.pixel(x: (x + s) % 1024, y: y), source.pixel(x: x, y: y),
                                   "décalage \(pixels), pixel (\(x), \(y))")
                }
            }
        }
    }

    func testShiftPixelsWrapsDegrees() {
        XCTAssertEqual(FrameEvaluator.shiftPixels(degrees: 90, width: 1024), 256)
        XCTAssertEqual(FrameEvaluator.shiftPixels(degrees: -90, width: 1024), 768)
        XCTAssertEqual(FrameEvaluator.shiftPixels(degrees: 360, width: 1024), 0)
    }

    // MARK: - Évaluation d'une image

    func testCelsAreShownAtTheirFrames() {
        let a = painted("a", value: [1, 0, 0, 1])
        let b = painted("b", value: [0, 1, 0, 1])
        var item = StackItem(kind: .layer(a), name: "anim")
        var animation = ItemAnimation(base: nil)
        animation.cels = [Cel(start: 0, duration: 2, layer: a), Cel(start: 2, duration: 3, layer: b)]
        item.animation = animation
        let stack = LayerStack(width: 1024, height: 512, items: [item])
        let evaluator = FrameEvaluator()

        evaluator.apply(frame: 3, fps: 24, to: stack)
        XCTAssertTrue(stack.item(item.id)?.layer === b)
        evaluator.apply(frame: 1, fps: 24, to: stack)
        XCTAssertTrue(stack.item(item.id)?.layer === a)
        // Après la dernière cellule : image vide (un calque transparent, ni a ni b).
        evaluator.apply(frame: 6, fps: 24, to: stack)
        let blank = stack.item(item.id)?.layer
        XCTAssertNotNil(blank)
        XCTAssertFalse(blank === a || blank === b)
        XCTAssertEqual(blank?.pixel(x: 10, y: 10), SIMD4<Float>.zero)
        XCTAssertFalse(stack.item(item.id)!.displayIsDerived)
    }

    func testOpacityAndVisibilityTracks() {
        let layer = painted("l", value: [1, 1, 1, 1])
        var item = StackItem(kind: .layer(layer), name: "l")
        var animation = ItemAnimation(base: layer)
        animation.opacity.set(0, at: 0, easing: .linear)
        animation.opacity.set(1, at: 10, easing: .linear)
        animation.visibility.set(1, at: 0, easing: .constant)
        animation.visibility.set(0, at: 8, easing: .constant)
        item.animation = animation
        let stack = LayerStack(width: 1024, height: 512, items: [item])
        let evaluator = FrameEvaluator()
        evaluator.apply(frame: 5, fps: 24, to: stack)
        XCTAssertEqual(stack.item(item.id)!.opacity, 0.5, accuracy: 1e-6)
        XCTAssertTrue(stack.item(item.id)!.isVisible)
        evaluator.apply(frame: 9, fps: 24, to: stack)
        XCTAssertFalse(stack.item(item.id)!.isVisible)
        XCTAssertTrue(stack.item(item.id)?.layer === layer)
    }

    func testYawShowsAShiftedCopyAndKeepsTheBase() {
        let layer = ramp()
        var item = StackItem(kind: .layer(layer), name: "nuages")
        var animation = ItemAnimation(base: layer)
        animation.yaw = Track([Keyframe(frame: 0, value: 0, easing: .linear), Keyframe(frame: 4, value: 360, easing: .linear)])
        item.animation = animation
        let stack = LayerStack(width: 1024, height: 512, items: [item])
        let evaluator = FrameEvaluator()

        evaluator.apply(frame: 1, fps: 24, to: stack) // 90°
        let shown = stack.item(item.id)!
        XCTAssertTrue(shown.displayIsDerived)
        XCTAssertFalse(shown.layer === layer)
        XCTAssertEqual(shown.layer?.pixel(x: 256 + 10, y: 20), layer.pixel(x: 10, y: 20))
        // La base n'est pas touchée, et elle est toujours enregistrée.
        XCTAssertTrue(stack.item(item.id)?.animation?.base === layer)
        XCTAssertTrue(stack.sourceTiledLayers.contains { $0 === layer })

        evaluator.apply(frame: 0, fps: 24, to: stack)
        XCTAssertTrue(stack.item(item.id)?.layer === layer)
        XCTAssertFalse(stack.item(item.id)!.displayIsDerived)
        XCTAssertGreaterThan(evaluator.cachedBytes, 0)
        evaluator.purge()
        XCTAssertEqual(evaluator.cachedBytes, 0)
    }

    // MARK: - Rotation sur toute la sphère

    /// La copie tournée en parallèle donne le même résultat que la référence `rotateContent`.
    func testRotatedCopyMatchesReference() {
        let layer = ramp(width: 512, height: 256)
        let rotation = FrameEvaluator.contentRotation(pitch: 30, roll: -15)
        let fast = FrameEvaluator.rotatedCopy(layer, by: rotation)
        let reference = layer.duplicate()
        reference.rotateContent(rotation)
        for (x, y) in [(10, 20), (200, 128), (500, 250), (256, 3), (0, 128)] {
            let a = fast.pixel(x: x, y: y), b = reference.pixel(x: x, y: y)
            XCTAssertEqual(a.x, b.x, accuracy: 2e-3, "(\(x), \(y))")
            XCTAssertEqual(a.y, b.y, accuracy: 2e-3)
            XCTAssertEqual(a.w, b.w, accuracy: 2e-3)
        }
    }

    /// Une inclinaison de +30° fait monter le contenu de face de 30°.
    func testTiltMovesContentUp() {
        let layer = TiledLayer(name: "lune", width: 1024, height: 512)
        var moon = LightSource(kind: .disc, longitude: 0, latitude: 0)
        moon.size = 6 * .pi / 180
        moon.softness = 0
        LightRasterizer.render(moon, into: layer)
        var item = StackItem(kind: .layer(layer), name: "lune")
        var animation = ItemAnimation(base: layer)
        animation.pitch = Track([Keyframe(frame: 0, value: 0, easing: .linear), Keyframe(frame: 10, value: 30, easing: .linear)])
        item.animation = animation
        let stack = LayerStack(width: 1024, height: 512, items: [item])
        let evaluator = FrameEvaluator()
        evaluator.apply(frame: 10, fps: 24, to: stack)
        let shown = stack.item(item.id)!
        XCTAssertTrue(shown.displayIsDerived)
        let up = Equirect.pixel(from: Equirect.direction(latitude: 30 * .pi / 180, longitude: 0), width: 1024, height: 512)
        XCTAssertGreaterThan(shown.layer?.pixel(x: Int(up.x), y: Int(up.y)).w ?? 0, 0.9, "la lune est montée")
        let before = Equirect.pixel(from: Equirect.direction(latitude: 0, longitude: 0), width: 1024, height: 512)
        XCTAssertLessThan(shown.layer?.pixel(x: Int(before.x), y: Int(before.y)).w ?? 1, 0.1, "elle n'est plus à l'horizon")
    }

    func testAnimatedLightIsRenderedForExportAndMissingOnScreen() {
        var sun = LightSource(kind: .disc, longitude: 0, latitude: 0.3)
        sun.size = 0.2
        sun.ev = 0
        let layer = TiledLayer(name: "lampe", width: 1024, height: 512)
        LightRasterizer.render(sun, into: layer)
        var item = StackItem(kind: .layer(layer), name: "lampe")
        item.light = sun
        var animation = ItemAnimation(base: layer)
        var moved = sun
        moved.longitude = 1.5
        animation.light.set(sun, at: 0, easing: .linear)
        animation.light.set(moved, at: 10, easing: .linear)
        item.animation = animation
        let stack = LayerStack(width: 1024, height: 512, items: [item])

        // Écran : la lumière de l'image 10 n'est pas calculée, elle est demandée.
        let screen = FrameEvaluator()
        screen.apply(frame: 10, fps: 24, to: stack)
        XCTAssertEqual(screen.missingLights.count, 1)
        XCTAssertEqual(screen.missingLights.first?.light.longitude ?? 0, 1.5, accuracy: 1e-9)

        // Export : copie évaluée, lumière rastérisée tout de suite ; la pile d'origine ne bouge pas.
        let exporter = FrameEvaluator()
        let copy = exporter.evaluatedCopy(of: stack, frame: 10, fps: 24)
        let reference = TiledLayer(name: "réf", width: 1024, height: 512)
        LightRasterizer.render(moved, into: reference)
        let shown = copy.item(item.id)!.layer!
        for (x, y) in [(512 + 244, 200), (512, 200), (900, 150)] {
            XCTAssertEqual(shown.pixel(x: x, y: y), reference.pixel(x: x, y: y))
        }
        XCTAssertEqual(copy.item(item.id)?.light?.longitude ?? 0, 1.5, accuracy: 1e-9)
        XCTAssertTrue(stack.item(item.id)?.animation?.base === layer)
    }

    // MARK: - Pelures d'oignon

    func testOnionSkinTintsNeighbours() {
        let empty = TiledLayer(name: "vide", width: 1024, height: 512)
        XCTAssertNil(OnionSkin.build(previous: [empty], next: [], width: 1024, height: 512))
        let previous = painted("avant", value: [1, 1, 1, 1])
        let next = painted("après", value: [1, 1, 1, 1])
        guard let onlyPrevious = OnionSkin.build(previous: [previous], next: [], width: 1024, height: 512) else {
            return XCTFail("pelure attendue")
        }
        let p = onlyPrevious.pixel(x: 100, y: 100)
        XCTAssertGreaterThan(p.x, p.y, "avant : teinte rouge")
        XCTAssertGreaterThan(p.w, 0)
        XCTAssertLessThan(p.w, 1)
        guard let onlyNext = OnionSkin.build(previous: [], next: [next], width: 1024, height: 512) else {
            return XCTFail("pelure attendue")
        }
        let n = onlyNext.pixel(x: 100, y: 100)
        XCTAssertGreaterThan(n.y, n.x, "après : teinte verte")
    }

    // MARK: - Enregistrement

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("anim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAnimatedProjectRoundTrip() throws {
        let a = painted("a", value: [1, 0, 0, 1])
        let b = painted("b", value: [0, 0, 1, 1])
        var cels = StackItem(kind: .layer(a), name: "dessin")
        var celAnimation = ItemAnimation(base: nil)
        celAnimation.cels = [Cel(start: 0, duration: 3, layer: a), Cel(start: 3, duration: 2, layer: b)]
        celAnimation.opacity.set(0.25, at: 0, easing: .easeOut)
        celAnimation.opacity.set(1, at: 4)
        cels.animation = celAnimation

        let sky = ramp()
        var clouds = StackItem(kind: .layer(sky), name: "nuages")
        var yaw = ItemAnimation(base: sky)
        yaw.yaw.set(0, at: 0, easing: .linear)
        yaw.yaw.set(360, at: 48, easing: .linear)
        clouds.animation = yaw

        var timeline = Timeline(fps: 30, frameCount: 48)
        timeline.loop = false
        timeline.rangeStart = 2
        timeline.rangeEnd = 40
        let stack = LayerStack(width: 1024, height: 512, items: [clouds, cels])
        // La pile montre une image calculée au moment d'enregistrer : c'est la base qui doit être écrite.
        FrameEvaluator().apply(frame: 3, fps: 30, to: stack)
        let url = directory.appendingPathComponent("anim.prorange")
        try ProjectPackage.save(stack: stack, to: url, timeline: timeline)

        let (manifest, loaded) = try ProjectPackage.loadStack(from: url)
        XCTAssertEqual(manifest.timeline, timeline)
        let loadedCels = try XCTUnwrap(loaded.item(cels.id)?.animation)
        XCTAssertEqual(loadedCels.cels.map(\.start), [0, 3])
        XCTAssertEqual(loadedCels.cels.map(\.duration), [3, 2])
        XCTAssertEqual(loadedCels.cels[1].layer.pixel(x: 5, y: 5), b.pixel(x: 5, y: 5))
        XCTAssertNil(loadedCels.base)
        XCTAssertEqual(loadedCels.opacity, celAnimation.opacity)
        let loadedClouds = try XCTUnwrap(loaded.item(clouds.id)?.animation)
        XCTAssertEqual(loadedClouds.yaw, yaw.yaw)
        let base = try XCTUnwrap(loadedClouds.base)
        XCTAssertEqual(base.pixel(x: 700, y: 30), sky.pixel(x: 700, y: 30), "la base, pas l'image tournée")

        // Réappliquer une image après l'ouverture donne la même chose qu'avant d'enregistrer.
        FrameEvaluator().apply(frame: 3, fps: 30, to: loaded)
        XCTAssertEqual(loaded.item(cels.id)?.layer?.pixel(x: 5, y: 5), b.pixel(x: 5, y: 5))
    }

    /// Enregistrement incrémental : les calques inchangés sont recopiés, les modifiés réécrits, tout se relit.
    func testIncrementalSaveKeepsUnchangedLayersAndRewritesChangedOnes() throws {
        let still = painted("fixe", value: [0.2, 0.4, 0.6, 1])
        let changing = painted("change", value: [1, 0, 0, 1])
        let stack = LayerStack(width: 1024, height: 512, items: [StackItem(kind: .layer(still), name: "fixe"),
                                                                  StackItem(kind: .layer(changing), name: "change")])
        let url = directory.appendingPathComponent("inc.prorange")
        try ProjectPackage.save(stack: stack, to: url)
        changing.fill([0, 1, 0, 1])
        try ProjectPackage.save(stack: stack, to: url)
        try ProjectPackage.save(stack: stack, to: url) // rien n'a changé : tout est recopié
        let (_, loaded) = try ProjectPackage.loadStack(from: url)
        XCTAssertEqual(loaded.items[0].layer?.pixel(x: 9, y: 9), still.pixel(x: 9, y: 9))
        XCTAssertEqual(loaded.items[1].layer?.pixel(x: 9, y: 9), changing.pixel(x: 9, y: 9))
    }

    func testDuplicateDeepCopiesTheAnimation() {
        let a = painted("a", value: [1, 0, 0, 1])
        var item = StackItem(kind: .layer(a), name: "anim")
        var animation = ItemAnimation(base: nil)
        animation.cels = [Cel(start: 0, duration: 2, layer: a)]
        item.animation = animation
        let copy = item.animation!.deepCopy()
        XCTAssertEqual(copy.cels.count, 1)
        XCTAssertFalse(copy.cels[0].layer === a)
        XCTAssertEqual(copy.cels[0].layer.pixel(x: 3, y: 3), a.pixel(x: 3, y: 3))
    }
}

/// Mesures (temps relevés par la CI, pas de seuil) : coût d'une image d'animation.
final class FrameAnimationBenchmarks: XCTestCase {
    func testShiftA4KLayer() {
        let layer = TiledLayer(name: "4K", width: 4096, height: 2048)
        layer.fill([0.5, 0.6, 0.7, 1])
        measure {
            _ = FrameEvaluator.shift(layer, by: 1000)
        }
    }

    func testOnionSkinOf4KCels() {
        let a = TiledLayer(name: "a", width: 4096, height: 2048)
        let b = TiledLayer(name: "b", width: 4096, height: 2048)
        a.fill([1, 1, 1, 1])
        b.fill([1, 1, 1, 1])
        measure {
            _ = OnionSkin.build(previous: [a], next: [b], width: 4096, height: 2048)
        }
    }
}
