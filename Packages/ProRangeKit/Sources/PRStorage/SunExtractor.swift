import Foundation
import PRCore
import simd

/// Extraction du soleil d'un HDRI importé : la zone la plus brillante devient une lumière modifiable (position, taille,
/// couleur, énergie), et elle est retirée du calque (remplacée par le ciel qui l'entoure).
public enum SunExtractor {
    /// Soleil trouvé dans le calque et zone qu'il occupe.
    public struct Sun: Sendable {
        /// Disque à énergie constante équivalent (même éclairement de face, même couleur, même taille apparente).
        public var light: LightSource
        /// Rayon angulaire de la zone brillante (radians).
        public var radius: Double
        /// Luminance qui sépare le soleil du ciel.
        public var threshold: Float
    }

    /// Cône de recherche autour du pixel le plus brillant (radians).
    static let searchRadius: Double = 15 * .pi / 180

    /// Cherche le soleil : le pixel le plus brillant (luminance d'au moins `minimumPeak`), puis les pixels voisins qui
    /// dépassent `fraction` de son éclat. nil s'il n'y a rien d'assez brillant (HDRI couvert, peinture).
    public static func find(in layer: TiledLayer, fraction: Float = 0.2, minimumPeak: Float = 50) -> Sun? {
        let width = layer.width, height = layer.height
        let side = TileSize.side
        // 1. Pixel le plus brillant (tuiles en parallèle).
        let coords = layer.storedTiles
        guard !coords.isEmpty else { return nil }
        var peaks = [(luminance: Float, x: Int, y: Int)](repeating: (0, 0, 0), count: coords.count)
        peaks.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: coords.count) { i in
                let coord = coords[i]
                let pixels = layer.tileFloatPixels(coord)
                var best: (luminance: Float, x: Int, y: Int) = (0, 0, 0)
                for p in 0..<TileSize.pixelCount {
                    let c = pixels[p]
                    let l = Photometry.luminance(SIMD3<Float>(c.x, c.y, c.z))
                    if l > best.luminance { best = (l, coord.x * side + p % side, coord.y * side + p / side) }
                }
                out[i] = best
            }
        }
        guard let peak = peaks.max(by: { $0.luminance < $1.luminance }), peak.luminance >= minimumPeak,
              peak.x < width, peak.y < height else { return nil }
        let peakDirection = Equirect.direction(x: peak.x, y: peak.y, width: width, height: height)
        let threshold = peak.luminance * fraction

        // 2. Zone brillante autour du pic : énergie (Σ L dΩ), direction moyenne, angle solide.
        var energy = SIMD3<Double>.zero
        var weighted = SIMD3<Double>.zero
        var solidAngle = 0.0
        let pixelAngle: Double = (2 * Double.pi / Double(width)) * (Double.pi / Double(height))
        visit(layer, around: peakDirection, radius: searchRadius) { _, _, d, c in
            let l = Photometry.luminance(SIMD3<Float>(c.x, c.y, c.z))
            guard l >= threshold else { return }
            let dOmega: Double = pixelAngle * Swift.max(0, cos(Equirect.latitude(of: d)))
            energy += SIMD3<Double>(Double(c.x), Double(c.y), Double(c.z)) * dOmega
            weighted += SIMD3<Double>(d.x, d.y, d.z) * Double(l) * dOmega
            solidAngle += dOmega
        }
        guard solidAngle > 0, simd_length(weighted) > 0 else { return nil }
        let center = simd_normalize(weighted)
        let luminance = 0.2126 * energy.x + 0.7152 * energy.y + 0.0722 * energy.z
        guard luminance > 0 else { return nil }
        // Ω = 2π(1 − cos r)
        let radius = acos(Swift.max(-1, 1 - solidAngle / (2 * Double.pi)))

        var light = LightSource(kind: .sun, longitude: Equirect.longitude(of: Vec3(center.x, center.y, center.z)),
                                latitude: Equirect.latitude(of: Vec3(center.x, center.y, center.z)))
        light.size = Swift.max(0.3 * Double.pi / 180, 2 * radius)
        light.softness = 0.1
        light.constantEnergy = true
        light.ev = log2(luminance)
        light.usesKelvin = false
        light.color = energy / luminance
        return Sun(light: light, radius: radius, threshold: threshold)
    }

    /// Retire le soleil du calque : ses pixels (un peu au-delà de sa zone) prennent la couleur moyenne du ciel qui l'entoure.
    /// À appeler dans une opération du calque (historique). Rend les tuiles modifiées.
    @discardableResult
    public static func remove(_ sun: Sun, from layer: TiledLayer) -> Set<TileCoord> {
        let center = sun.light.center
        let inner = sun.radius + 1.5 * Double.pi / 180
        let outer = inner + 4 * Double.pi / 180
        // Ciel autour : anneau entre `inner` et `outer`, sans les pixels encore brillants.
        var sum = SIMD4<Double>.zero
        var count = 0.0
        visit(layer, around: center, radius: outer) { _, _, d, c in
            let a = Sphere.angle(d, center)
            guard a >= inner, Photometry.luminance(SIMD3<Float>(c.x, c.y, c.z)) < sun.threshold else { return }
            sum += SIMD4<Double>(Double(c.x), Double(c.y), Double(c.z), Double(c.w))
            count += 1
        }
        let fill: SIMD4<Float> = count > 0
            ? SIMD4<Float>(Float(sum.x / count), Float(sum.y / count), Float(sum.z / count), Float(sum.w / count))
            : SIMD4<Float>(0, 0, 0, 1)
        let fillLuminance = Photometry.luminance(SIMD3<Float>(fill.x, fill.y, fill.z))
        // Halo compris : tout ce qui, près du soleil, est nettement plus brillant que le ciel autour.
        let cut = Swift.max(fillLuminance * 3, fillLuminance + 1e-3)
        var changed: [TileCoord: [SIMD4<Float>]] = [:]
        visit(layer, around: center, radius: inner) { coord, index, d, c in
            guard Sphere.angle(d, center) <= inner, Photometry.luminance(SIMD3<Float>(c.x, c.y, c.z)) > cut else { return }
            if changed[coord] == nil { changed[coord] = layer.tileFloatPixels(coord) }
            changed[coord]![index] = fill
        }
        for (coord, pixels) in changed { layer.replaceTile(coord, withPixels: pixels) }
        return Set(changed.keys)
    }

    /// Parcourt les pixels peints à moins de `radius` de `center` : (tuile, index dans la tuile, direction, couleur).
    static func visit(_ layer: TiledLayer, around center: Vec3, radius: Double,
                      _ body: (TileCoord, Int, Vec3, SIMD4<Float>) -> Void) {
        let width = layer.width, height = layer.height
        let side = TileSize.side
        var probe = LightSource(kind: .disc, longitude: Equirect.longitude(of: center), latitude: Equirect.latitude(of: center))
        probe.size = 2 * radius
        probe.softness = 0
        let tiles = LightRasterizer.affectedTiles(probe, width: width, height: height)
        for coord in tiles.sorted(by: { ($0.y, $0.x) < ($1.y, $1.x) }) where layer.isStored(coord) {
            let pixels = layer.tileFloatPixels(coord)
            for index in 0..<TileSize.pixelCount {
                let x = coord.x * side + index % side, y = coord.y * side + index / side
                guard x < width, y < height else { continue }
                let d = Equirect.direction(x: x, y: y, width: width, height: height)
                guard Sphere.angle(d, center) <= radius else { continue }
                body(coord, index, d, pixels[index])
            }
        }
    }
}
