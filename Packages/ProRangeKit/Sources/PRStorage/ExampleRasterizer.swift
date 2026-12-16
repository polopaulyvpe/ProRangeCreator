import Foundation
import PRCore

/// Calcule les panoramas d'exemple (`ExampleScene`) dans des calques, sur tous les cœurs.
public enum ExampleRasterizer {
    /// Une pile neuve : un calque par élément, de bas en haut. `nil` si `progress` (0…1) répond `false`.
    public static func stack(_ scene: ExampleScene, width: Int, names: (String) -> String = { $0 },
                             progress: (Double) -> Bool = { _ in true }) -> LayerStack? {
        let height = width / 2
        let layers = scene.layers
        var items: [StackItem] = []
        for (i, example) in layers.enumerated() {
            let name = names(example.name)
            let layer = TiledLayer(name: name, width: width, height: height)
            let done = render(example, into: layer) { progress((Double(i) + $0) / Double(layers.count)) }
            guard done else { return nil }
            items.append(StackItem(kind: .layer(layer), name: name))
        }
        return LayerStack(width: width, height: height, items: items)
    }

    /// Rend `false` si `progress` a demandé l'arrêt. Une tuile vide n'est pas gardée.
    @discardableResult
    static func render(_ example: ExampleLayer, into layer: TiledLayer, progress: (Double) -> Bool) -> Bool {
        let width = layer.width, height = layer.height, side = TileSize.side
        let cell = Float(2 * Double.pi / Double(width))
        let list = layer.allTileCoords
        let chunk = 32
        var start = 0
        while start < list.count {
            guard progress(Double(start) / Double(list.count)) else { return false }
            let slice = Array(list[start..<min(list.count, start + chunk)])
            var results = [[SIMD4<Float>]](repeating: [], count: slice.count)
            results.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: slice.count) { i in
                    let coord = slice[i]
                    var pixels = [SIMD4<Float>](repeating: .zero, count: TileSize.pixelCount)
                    var isEmpty = true
                    for y in 0..<side where coord.y * side + y < height {
                        for x in 0..<side where coord.x * side + x < width {
                            let d = Equirect.direction(x: coord.x * side + x, y: coord.y * side + y, width: width, height: height)
                            let color = example.color(SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)), cell)
                            guard color != .zero else { continue }
                            pixels[y * side + x] = color
                            isEmpty = false
                        }
                    }
                    if !isEmpty { out[i] = pixels }
                }
            }
            for (i, coord) in slice.enumerated() where !results[i].isEmpty { layer.replaceTile(coord, withPixels: results[i]) }
            start += chunk
        }
        return true
    }

    /// Aperçu aplati, RGBA 8 bits sRGB.
    public static func preview(_ layers: [ExampleLayer], width: Int) -> [UInt8] {
        let height = width / 2
        let cell = Float(2 * Double.pi / Double(width))
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        rgba.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: height) { y in
                for x in 0..<width {
                    let d = Equirect.direction(x: x, y: y, width: width, height: height)
                    let color = ExampleScene.flatten(layers, SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)), cell: cell)
                    let i = (y * width + x) * 4
                    out[i] = ColorTransfer.encode8(color.x)
                    out[i + 1] = ColorTransfer.encode8(color.y)
                    out[i + 2] = ColorTransfer.encode8(color.z)
                }
            }
        }
        return rgba
    }
}
