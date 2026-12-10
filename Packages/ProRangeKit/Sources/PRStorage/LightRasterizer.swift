import Foundation
import PRCore

/// Pixels d'un calque de lumière, tirés de sa `LightSource` : la source, opaque là où elle est pleine
/// (elle cache ce qui est derrière elle, comme un vrai soleil devant le ciel), en RGB linéaire prémultiplié.
public enum LightRasterizer {
    /// Remplace tout le contenu de `layer` par la lumière (dans l'opération en cours du calque, si elle existe).
    /// Sources locales : 4 échantillons par pixel pour un bord propre même pour un petit soleil.
    public static func render(_ light: LightSource, into layer: TiledLayer) {
        let width = layer.width, height = layer.height
        let tiles = affectedTiles(light, width: width, height: height)
        layer.fill(.zero)
        let sky = light.kind == .sky ? PhysicalSky(light) : nil
        let radiance = pointwiseMin(light.radiance, SIMD3<Float>(repeating: LightSource.halfFloatLimit))
        let list = Array(tiles)
        let side = TileSize.side
        let offsets: [(Double, Double)] = [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75), (0.75, 0.75)]
        let chunk = 32
        var start = 0
        while start < list.count {
            let slice = Array(list[start..<min(list.count, start + chunk)])
            var results = [[SIMD4<Float>]](repeating: [], count: slice.count)
            results.withUnsafeMutableBufferPointer { out in
                DispatchQueue.concurrentPerform(iterations: slice.count) { i in
                    let coord = slice[i]
                    var pixels = [SIMD4<Float>](repeating: .zero, count: TileSize.pixelCount)
                    for y in 0..<side {
                        let py = coord.y * side + y
                        guard py < height else { continue }
                        for x in 0..<side {
                            let px = coord.x * side + x
                            guard px < width else { continue }
                            if let sky {
                                let c = sky.radiance(Equirect.direction(x: px, y: py, width: width, height: height))
                                pixels[y * side + x] = SIMD4<Float>(c.x, c.y, c.z, 1)
                            } else {
                                var cover = 0.0
                                for (sx, sy) in offsets {
                                    let d = Equirect.direction(u: (Double(px) + sx) / Double(width),
                                                               v: (Double(py) + sy) / Double(height))
                                    cover += light.coverage(d)
                                }
                                let a = Float(cover / 4)
                                if a > 0 { pixels[y * side + x] = SIMD4<Float>(radiance.x * a, radiance.y * a, radiance.z * a, a) }
                            }
                        }
                    }
                    out[i] = pixels
                }
            }
            for (i, coord) in slice.enumerated() { layer.replaceTile(coord, withPixels: results[i]) }
            start += chunk
        }
    }

    /// Tuiles que la lumière peut toucher (toutes pour le ciel).
    public static func affectedTiles(_ light: LightSource, width: Int, height: Int) -> Set<TileCoord> {
        let side = TileSize.side
        let across = (width + side - 1) / side, down = (height + side - 1) / side
        var result = Set<TileCoord>()
        let reach = light.reach + 2 * .pi / Double(width)
        if light.kind == .sky || reach >= .pi / 2 {
            for ty in 0..<down { for tx in 0..<across { result.insert(TileCoord(x: tx, y: ty)) } }
            return result
        }
        // Bande de latitudes, puis de longitudes (toutes près d'un pôle).
        let top = light.latitude + reach, bottom = light.latitude - reach
        let halfPi: Double = .pi / 2
        let rows = Double(height)
        let vTop: Double = 0.5 - min(halfPi, top) / Double.pi
        let vBottom: Double = 0.5 - max(-halfPi, bottom) / Double.pi
        let rowTop = max(0, Int(floor(vTop * rows)))
        let rowBottom = min(height - 1, Int(floor(vBottom * rows)))
        var columns: [Int]
        if top >= .pi / 2 || bottom <= -.pi / 2 {
            columns = Array(0..<width)
        } else {
            let maxLatitude = max(abs(top), abs(bottom))
            let halfWidth = asin(min(1, sin(reach) / max(1e-9, cos(maxLatitude))))
            let center = (light.longitude / (2 * .pi) + 0.5) * Double(width)
            let span = halfWidth / (2 * .pi) * Double(width)
            let first = Int(floor(center - span)), last = Int(ceil(center + span))
            columns = last - first >= width ? Array(0..<width) : (first...last).map { (($0 % width) + width) % width }
        }
        let tileColumns = Set(columns.map { $0 / side })
        for ty in (rowTop / side)...(rowBottom / side) {
            for tx in tileColumns where tx < across { result.insert(TileCoord(x: tx, y: ty)) }
        }
        return result
    }
}
