import Metal
import PRCore

extension StackCanvas {
    /// Panorama composé tel qu'affiché (tous les chemins), en radiances linéaires, à basse résolution
    /// (moyennes des mipmaps) : aperçu d'éclairage, histogramme, mesures. Lignes du zénith au nadir.
    public func environment(renderer: PanoramaRenderer, width: Int = 256) throws -> [SIMD3<Float>]? {
        let height = width / 2
        guard let layers = panoramaLayers(), let texture = below?.texture else { return nil }
        var view = ViewState()
        view.mode = .unfolded
        view.morph = 1
        var uniforms = ViewUniforms(view.parameters(aspect: 2), viewportHeight: height, textureHeight: texture.height)
        configure(&uniforms)
        uniforms.setAnalysis(zebra: false, raw: true)
        let out = try renderer.renderOffscreen(layers: layers, width: width, height: height, uniforms: uniforms)
        return stride(from: 0, to: out.count, by: 4).map { SIMD3<Float>(Float(out[$0]), Float(out[$0 + 1]), Float(out[$0 + 2])) }
    }
}
