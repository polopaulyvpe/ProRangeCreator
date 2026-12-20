import Metal
import PRCore
import PREngine
import PRStorage
import XCTest

/// Pinceaux à médium : `BrushEngine.encodeStroke` (kernels `stampMedium` et `applyStroke`, mélange pigmentaire, carte
/// d'humidité) contre `TiledLayer.stamp(_:into:style:)` (CPU).
final class MediumGPUTests: XCTestCase {
    func testMediumStrokesMatchCPUReference() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("pas de GPU Metal sur cette machine") }
        let engine = try BrushEngine(device: device)
        let width = 512, height = 256
        let background = SIMD4<Float>(0.3, 0.12, 0.05, 0.6)
        let now: Float = 100

        // Papier (ou peinture) encore mouillé sous la première moitié du trait.
        let wet = WetMap(canvasWidth: width, canvasHeight: height)
        wet.commit((0..<8).map { i in
            SphericalDab(center: Equirect.direction(latitude: 0, longitude: -0.6 + Double(i) * 0.06), radius: 0.12, hardness: 0.5,
                         color: [1, 1, 1, 1])
        }, now: now - 4, dryTime: 30)
        let wetTexture = try XCTUnwrap(engine.makeWetTexture(canvasWidth: width, canvasHeight: height))
        engine.upload(wet, tiles: wet.wetTiles, into: wetTexture)

        let palette: [SIMD3<Float>] = [[0.05, 0.12, 0.6], [0.9, 0.7, 0.05], [0.7, 0.1, 0.05]]
        func dabs(_ medium: (Int) -> DabMedium?) -> [SphericalDab] {
            (0..<24).map { i in
                let longitude = -0.6 + Double(i % 16) * 0.08
                let c = palette[i % palette.count]
                var dab = SphericalDab(center: Equirect.direction(latitude: 0.04 * sin(Double(i)), longitude: longitude), radius: 0.1,
                                       hardness: 0.6, color: SIMD4<Float>(c.x, c.y, c.z, Float(0.6 + 0.015 * Double(i))))
                dab.flow = 0.5
                dab.medium = medium(i)
                return dab
            }
        }

        var watercolor = StrokeStyle(color: palette[0], varyingColor: true, multiply: true,
                                     watercolor: WatercolorStyle(radius: 0.1, seed: [3.1, -7.4, 2.2], blooms: 0.6))
        watercolor.clock = now
        watercolor.dryTime = 25
        let waterDabs = dabs { _ in DabMedium(kind: .watercolor, spread: 0.8, strength: 0.7, backruns: 0.7, clock: now) }

        var oil = StrokeStyle(color: palette[0], varyingColor: true)
        oil.medium = MediumStyle(kind: .paint, body: 1.1, opacity: 0.9, pickup: 0.8, relief: 0.6, gloss: 0.5, canvas: 0.02,
                                 canvasDepth: 0.8)
        oil.clock = now
        // Brosse : tampons serrés dans le sens du trait (l'app en pose un tous les 4 % du diamètre ; ici 15 % du rayon,
        // sinon une brosse plate, mince dans le sens du trait, laisse des trous), peinture qui s'épuise, retour sur le début.
        let bristleDabs: [SphericalDab] = (0..<52).map { i in
            let c = palette[i % palette.count]
            var dab = SphericalDab(center: Equirect.direction(latitude: 0.02 * sin(Double(i)), longitude: -0.6 + Double(i % 40) * 0.03),
                                   radius: 0.1, hardness: 0.6, color: SIMD4<Float>(c.x, c.y, c.z, Float(0.6 + 0.007 * Double(i))))
            dab.flow = 0.5
            dab.medium = DabMedium(kind: .paint, bristles: BristleTip(rotation: 0.15 * sin(Double(i)), count: 18, flat: i % 2 == 0,
                                                                      load: 1 - Float(i) * 0.013, travel: Float(i) * 0.2, seed: 41))
            return dab
        }
        let roundDabs = dabs { _ in DabMedium(kind: .paint) }

        var graphite = StrokeStyle(color: [0.04, 0.04, 0.05])
        // Rayon du trait proche du grain : le grain est en partie atténué (branche à vérifier aussi sur GPU).
        graphite.medium = MediumStyle(kind: .graphite, grade: 0.7, tooth: 0.012, lead: 0.03)
        let pencilDabs = dabs { _ in nil }

        let cases: [(String, StrokeStyle, [SphericalDab], BlendSpace)] = [
            ("aquarelle", watercolor, waterDabs, .perceptual), ("huile à poils", oil, bristleDabs, .perceptual),
            ("peinture ronde", oil, roundDabs, .linear), ("graphite", graphite, pencilDabs, .perceptual)]
        for (name, style, strokeDabs, space) in cases {
            let layer = TiledLayer(name: "cpu", width: width, height: height, format: .rgba16Float)
            layer.fill(background)
            let buffer = StrokeBuffer(wet: wet)
            for dab in strokeDabs { layer.stamp(dab, into: buffer, style: style, space: space) }

            let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
            desc.usage = [.shaderRead, .shaderWrite]
            desc.storageMode = .shared
            let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
            let filled = (0..<(width * height)).flatMap { _ in [Float16(background.x), Float16(background.y), Float16(background.z), Float16(background.w)] }
            filled.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 8) }
            let original = try XCTUnwrap(engine.makeStrokeTexture(width: width, height: height))
            let mask = try XCTUnwrap(engine.makeStrokeTexture(width: width, height: height))
            var colors: (any MTLTexture)?
            if style.varyingColor { colors = try XCTUnwrap(engine.makeStrokeTexture(width: width, height: height)) }
            let queue = try XCTUnwrap(device.makeCommandQueue())
            var known = Set<TileCoord>()
            for half in [strokeDabs[0..<14], strokeDabs[14...]] {
                let commands = try XCTUnwrap(queue.makeCommandBuffer())
                known.formUnion(engine.encodeStroke(Array(half), style: style, space: space, layer: texture, original: original, mask: mask,
                                                    color: colors, wet: wetTexture, known: known, commandBuffer: commands))
                commands.commit()
                commands.waitUntilCompleted()
            }
            XCTAssertTrue(buffer.touchedTiles.isSubset(of: known), "\(name) : le GPU recalcule au moins les tuiles peintes par le CPU")

            var gpu = [Float16](repeating: 0, count: width * height * 4)
            gpu.withUnsafeMutableBytes { texture.getBytes($0.baseAddress!, bytesPerRow: width * 8, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0) }
            var outliers = 0
            var changed = 0
            for y in 0..<height {
                for x in 0..<width {
                    let ref = layer.pixel(x: x, y: y)
                    if abs(ref.x - background.x) + abs(ref.z - background.z) > 0.05 { changed += 1 }
                    for k in 0..<4 where abs(Float(gpu[(y * width + x) * 4 + k]) - ref[k]) > 0.03 { outliers += 1 }
                }
            }
            XCTAssertGreaterThan(changed, 500, "\(name) : le trait peint")
            // Demi-flottants du masque et seuils des dépôts : quelques écarts tolérés.
            XCTAssertLessThan(outliers, width * height / 150, "\(name) : \(outliers) écarts")
        }
    }
}
