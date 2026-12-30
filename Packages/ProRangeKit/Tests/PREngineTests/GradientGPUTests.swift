import Foundation
import Metal
import PRCore
import PREngine
import PRStorage
import simd
import XCTest

/// Dégradé calculé par le GPU (`FilterEngine.runGradient`, `StackCanvas.applyGradient`) contre la référence CPU
/// (`TiledLayer.applyGradient`) : linéaire et radial, perceptuel et linéaire, sur un calque déjà peint.
final class GradientGPUTests: XCTestCase {
    private let from = SIMD4<Float>(0.9, 0.5, 0.1, 0.9)
    private let to = SIMD4<Float>(0.9, 0.5, 0.1, 0)

    private func paintedLayer() -> TiledLayer {
        let layer = TiledLayer(name: "t", width: 1024, height: 512)
        layer.stamp(SphericalDab(center: [0, 0, -1], radius: 0.6, hardness: 0.5, color: [0.1, 0.4, 0.2, 0.8]))
        layer.stamp(SphericalDab(center: [1, 0, 0], radius: 0.4, hardness: 1, color: [0.6, 0.1, 0.1, 1]))
        layer.stamp(SphericalDab(center: [0, 1, 0], radius: 0.3, hardness: 0.8, color: [0.05, 0.05, 0.3, 0.5]))
        return layer
    }

    private func gradient(_ shape: SphericalGradient.Shape) -> SphericalGradient {
        SphericalGradient(shape: shape, start: Equirect.direction(latitude: 0.3, longitude: -0.5),
                          end: Equirect.direction(latitude: -0.4, longitude: 1.2))
    }

    /// Pixels qui s'écartent de plus de `tolerance` (un demi-flottant vaut environ 1e-3 près de 1). Quelques pixels sur la
    /// coupure du dégradé linéaire (à l'opposé de A) peuvent tomber d'un côté ou de l'autre selon l'arrondi.
    private func differences(_ a: TiledLayer, _ b: TiledLayer, tolerance: Float = 4e-3) -> Int {
        var count = 0
        for ty in 0..<a.tilesDown {
            for tx in 0..<a.tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                let pa = a.tileFloatPixels(coord), pb = b.tileFloatPixels(coord)
                for i in pa.indices {
                    let d = pa[i] - pb[i]
                    if max(max(abs(d.x), abs(d.y)), max(abs(d.z), abs(d.w))) > tolerance { count += 1 }
                }
            }
        }
        return count
    }

    func testGradientKernelMatchesCPU() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("pas de GPU Metal sur cette machine") }
        let engine = try FilterEngine(device: device)
        for shape in SphericalGradient.Shape.allCases {
            for space in BlendSpace.allCases {
                let cpu = paintedLayer()
                let gpu = paintedLayer()
                cpu.applyGradient(gradient(shape), from: from, to: to, space: space)
                let source = try engine.upload(gpu)
                let result = try engine.makeTexture(width: gpu.width, height: gpu.height)
                try engine.runGradient(gradient(shape), from: from, to: to, space: space, source: source, destination: result)
                _ = engine.readBack(result, into: gpu, selection: nil)
                XCTAssertLessThanOrEqual(differences(cpu, gpu), 50, "\(shape) \(space)")
            }
        }
    }

    func testCanvasGradientMatchesCPUAndRecords() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("pas de GPU Metal sur cette machine") }
        let stack = LayerStack(width: 1024, height: 512)
        let layer = try XCTUnwrap(stack.items[0].layer)
        layer.stamp(SphericalDab(center: [0, 0, -1], radius: 0.6, hardness: 0.5, color: [0.1, 0.4, 0.2, 0.8]))
        let before = layer.duplicate()
        let reference = layer.duplicate()
        let canvas = StackCanvas(stack: stack, device: device)
        canvas.activeID = stack.items[0].id
        let queue = try XCTUnwrap(device.makeCommandQueue())
        func frame() throws {
            let commands = try XCTUnwrap(queue.makeCommandBuffer())
            canvas.encodeFrame(into: commands)
            commands.commit()
            commands.waitUntilCompleted()
        }
        // Une image d'abord : la texture du calque actif tient le calque, la copie de départ se fait de GPU à GPU.
        try frame()
        XCTAssertTrue(canvas.usesFastPath)
        let result = try XCTUnwrap(canvas.applyGradient(gradient(.radial), from: from, to: to, space: .perceptual))
        XCTAssertEqual(result.layerID, layer.id)
        XCTAssertFalse(result.deltas.isEmpty, "le dégradé est enregistré")
        // La texture du calque actif (résultat recopié par le GPU) tient exactement le calque relu.
        try frame()
        for coord in layer.allTileCoords {
            XCTAssertEqual(canvas.active?.readTile(coord), layer.tileBytes(coord), "\(coord) affichée")
        }
        reference.applyGradient(gradient(.radial), from: from, to: to, space: .perceptual)
        XCTAssertLessThanOrEqual(differences(reference, layer), 50)
        // Annuler (états d'avant enregistrés) rend le calque d'avant, au bit près.
        for delta in result.deltas { layer.restore(delta.before, at: delta.coord) }
        XCTAssertEqual(differences(before, layer, tolerance: 0), 0)

        // Avec une sélection (moitié haute), le bas ne bouge pas et le haut reçoit le dégradé.
        let selection = SelectionMask(width: 1024, height: 512)
        selection.apply((0..<(1024 * 512)).map { $0 < 1024 * 256 }, mode: .replace)
        canvas.selection = selection
        let limited = try XCTUnwrap(canvas.applyGradient(gradient(.radial), from: from, to: to, space: .perceptual))
        XCTAssertFalse(limited.deltas.isEmpty)
        let side = TileSize.side
        var outside = 0, inside = 0
        for ty in 0..<layer.tilesDown {
            for tx in 0..<layer.tilesAcross {
                let coord = TileCoord(x: tx, y: ty)
                let now = layer.tileFloatPixels(coord), old = before.tileFloatPixels(coord), ref = reference.tileFloatPixels(coord)
                for i in now.indices {
                    let y = ty * side + i / side
                    if y >= 256 {
                        if now[i] != old[i] { outside += 1 }
                    } else {
                        let d = now[i] - ref[i]
                        if max(max(abs(d.x), abs(d.y)), max(abs(d.z), abs(d.w))) > 4e-3 { inside += 1 }
                    }
                }
            }
        }
        XCTAssertEqual(outside, 0, "hors sélection, rien ne change")
        XCTAssertLessThanOrEqual(inside, 50, "dans la sélection, le dégradé est posé")
    }
}
