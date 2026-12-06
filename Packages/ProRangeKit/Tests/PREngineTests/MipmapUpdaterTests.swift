import Metal
import PRCore
import PREngine
import PRStorage
import simd
import XCTest

/// Mipmaps partielles : chaque niveau recalculé sous les tuiles modifiées, contre la moyenne 2 × 2 de référence (CPU).
final class MipmapUpdaterTests: XCTestCase {
    private func read(_ texture: any MTLTexture, level: Int) -> (pixels: [SIMD4<Float>], width: Int, height: Int) {
        let w = max(1, texture.width >> level), h = max(1, texture.height >> level)
        var halves = [Float16](repeating: 0, count: w * h * 4)
        halves.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: w * 8, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: level)
        }
        let pixels = (0..<(w * h)).map { i in
            SIMD4<Float>(Float(halves[i * 4]), Float(halves[i * 4 + 1]), Float(halves[i * 4 + 2]), Float(halves[i * 4 + 3]))
        }
        return (pixels, w, h)
    }

    func testPartialMipmapsMatchCPUUnderChangedTiles() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("pas de GPU Metal sur cette machine") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let updater = try XCTUnwrap(MipmapUpdater(device: device))
        let layer = TiledLayer(name: "test", width: 1024, height: 512, format: .rgba16Float)
        layer.stamp(SphericalDab(center: [0, 0, -1], radius: 0.6, hardness: 0.4, color: [0.8, 0.3, 0.1, 1]))
        let display = try DisplayTexture(device: device, layerWidth: 1024)
        display.uploadAll(layer)
        var commands = try XCTUnwrap(queue.makeCommandBuffer())
        display.finishUpdates(commands, mipmapper: updater)
        commands.commit()
        commands.waitUntilCompleted()

        // Une petite touche : seules ses tuiles sont renvoyées, leurs mipmaps refaites par le kernel.
        let touched = layer.stamp(SphericalDab(center: Equirect.direction(latitude: 0.2, longitude: 0.3), radius: 0.15,
                                               hardness: 1, color: [0.1, 0.9, 0.4, 1]))
        XCTAssertFalse(touched.isEmpty)
        display.upload(layer, tiles: touched)
        commands = try XCTUnwrap(queue.makeCommandBuffer())
        display.finishUpdates(commands, mipmapper: updater)
        commands.commit()
        commands.waitUntilCompleted()

        let texture = display.texture
        let side = TileSize.side
        for level in 1..<texture.mipmapLevelCount {
            let previous = read(texture, level: level - 1)
            let expected = MipmapUpdater.downsample(previous.pixels, width: previous.width, height: previous.height)
            let actual = read(texture, level: level)
            let size = max(1, side >> level)
            var worst: Float = 0
            for coord in touched {
                let x0 = (coord.x * side) >> level, y0 = (coord.y * side) >> level
                for y in y0..<min(actual.height, y0 + size) {
                    for x in x0..<min(actual.width, x0 + size) {
                        let d = simd_abs(actual.pixels[y * actual.width + x] - expected[y * actual.width + x])
                        worst = max(worst, d.max())
                    }
                }
            }
            XCTAssertLessThan(worst, 2e-3, "niveau \(level)")
        }
        // Le niveau 1 sous la touche a bien changé (la mise à jour a eu lieu).
        let level0 = read(texture, level: 0)
        let level1 = read(texture, level: 1)
        let coord = try XCTUnwrap(touched.first)
        let reference = MipmapUpdater.downsample(level0.pixels, width: level0.width, height: level0.height)
        let x = (coord.x * side) / 2 + side / 4, y = (coord.y * side) / 2 + side / 4
        XCTAssertEqual(level1.pixels[y * level1.width + x].y, reference[y * level1.width + x].y, accuracy: 2e-3)
    }
}
