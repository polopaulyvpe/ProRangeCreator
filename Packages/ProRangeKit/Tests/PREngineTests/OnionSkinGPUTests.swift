import Metal
import PRCore
import PREngine
import PRStorage
import XCTest

/// Pelures d'oignon : le shader les pose par-dessus la toile comme la référence CPU (« over » prémultiplié).
final class OnionSkinGPUTests: XCTestCase {
    private func uniformTexture(_ device: any MTLDevice, _ value: SIMD4<Float>, width: Int, height: Int) throws -> any MTLTexture {
        let texel: [Float16] = [Float16(value.x), Float16(value.y), Float16(value.z), Float16(value.w)]
        var pixels = [Float16](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) { for c in 0..<4 { pixels[i * 4 + c] = texel[c] } }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        let texture = try XCTUnwrap(device.makeTexture(descriptor: desc))
        pixels.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: width * 8)
        }
        return texture
    }

    func testOnionIsCompositedOverTheCanvas() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("pas de GPU Metal sur cette machine") }
        let renderer = try PanoramaRenderer(device: device)
        let canvas: SIMD4<Float> = [0.2, 0.3, 0.4, 1]
        // Référence CPU : pelure de l'image précédente sur un dessin blanc.
        let drawing = TiledLayer(name: "avant", width: 1024, height: 512)
        drawing.fill([1, 1, 1, 1])
        let onionLayer = try XCTUnwrap(OnionSkin.build(previous: [drawing], next: [], width: 1024, height: 512))
        let onion = onionLayer.pixel(x: 10, y: 10)
        let expected = SIMD3<Float>(onion.x, onion.y, onion.z) + SIMD3<Float>(canvas.x, canvas.y, canvas.z) * (1 - onion.w)

        var layers = PanoramaLayers(below: try uniformTexture(device, canvas, width: 64, height: 32))
        layers.onion = try uniformTexture(device, onion, width: 64, height: 32)
        var view = ViewState()
        view.mode = .unfolded
        view.morph = 1
        var uniforms = ViewUniforms(view.parameters(aspect: 2), viewportHeight: 32, textureHeight: 32)
        uniforms.layer = .zero
        uniforms.tParams.w = 1
        let out = try renderer.renderOffscreen(layers: layers, width: 64, height: 32, uniforms: uniforms, filtering: .nearest)
        for i in stride(from: 0, to: out.count, by: 4 * 97) {
            XCTAssertEqual(Float(out[i]), expected.x, accuracy: 2e-3)
            XCTAssertEqual(Float(out[i + 1]), expected.y, accuracy: 2e-3)
            XCTAssertEqual(Float(out[i + 2]), expected.z, accuracy: 2e-3)
        }

        // Sans le drapeau, la pelure n'est pas montrée.
        uniforms.tParams.w = 0
        let plain = try renderer.renderOffscreen(layers: layers, width: 64, height: 32, uniforms: uniforms, filtering: .nearest)
        XCTAssertEqual(Float(plain[0]), canvas.x, accuracy: 2e-3)
    }
}
