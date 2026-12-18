import Foundation
import PRCore
import simd

/// Carte d'humidité du calque peint : pour chaque texel de demi-résolution, l'instant (horloge de la toile, en secondes)
/// où la peinture qui s'y trouve sera sèche (voir `WetSurface`). Mise à jour à la fin de chaque trait d'après ses tampons,
/// puis copiée sur le GPU tuile par tuile (`StackCanvas`) : le CPU et le GPU lisent exactement les mêmes valeurs.
/// Elle n'est ni enregistrée ni annulée : annuler sèche les tuiles concernées, changer de calque sèche tout.
public final class WetMap: @unchecked Sendable {
    public let canvasWidth: Int
    public let canvasHeight: Int
    /// Taille de la carte (moitié de la toile, arrondie au-dessus).
    public let width: Int
    public let height: Int
    public private(set) var values: [Float]
    /// Tuiles (de la toile) où un texel au moins a été mouillé.
    public private(set) var wetTiles = Set<TileCoord>()
    /// Calque dont la carte décrit la peinture.
    public var layerID: UUID?

    public init(canvasWidth: Int, canvasHeight: Int) {
        self.canvasWidth = canvasWidth
        self.canvasHeight = canvasHeight
        width = (canvasWidth + 1) / 2
        height = (canvasHeight + 1) / 2
        values = [Float](repeating: 0, count: width * height)
    }

    /// Instant de séchage du texel (x, y) de la toile.
    @inline(__always)
    public func until(x: Int, y: Int) -> Float {
        values[min(y / 2, height - 1) * width + min(x / 2, width - 1)]
    }

    /// Humidité du texel (x, y) de la toile à l'instant `now`, dans [0, 1].
    public func wetness(x: Int, y: Int, now: Float) -> Float {
        WetSurface.wetness(until: until(x: x, y: y), now: now)
    }

    /// Humidité dans la direction `d`.
    public func wetness(at d: Vec3, now: Float) -> Float {
        let p = Equirect.pixel(from: d, width: canvasWidth, height: canvasHeight)
        let x = min(canvasWidth - 1, max(0, Int(p.x)))
        let y = min(canvasHeight - 1, max(0, Int(p.y)))
        return wetness(x: x, y: y, now: now)
    }

    /// Mouille la carte sous les tampons d'un trait fini, posé à l'instant `now` et qui sèche en `dryTime` secondes.
    /// Couverture ronde des tampons (la forme exacte importe peu à cette résolution). Renvoie les tuiles modifiées.
    @discardableResult
    public func commit(_ dabs: [SphericalDab], now: Float, dryTime: Float) -> Set<TileCoord> {
        guard dryTime > 0 else { return [] }
        let geometry = EquirectGeometry(width: canvasWidth, height: canvasHeight)
        let pixel = geometry.pixelAngle
        let full = now + dryTime
        var touched = Set<TileCoord>()
        for dab in dabs where dab.mode == .paint && dab.color.w > 0.02 {
            let c = simd_normalize(dab.center)
            let radius = max(dab.radius, SphericalDab.minimumRadiusTexels * pixel)
            let reach = radius + pixel
            let cosReach = cos(reach)
            let span = EquirectSpan(center: c, radius: reach, width: canvasWidth, height: canvasHeight)
            for columns in span.columns {
                var y = span.rows.lowerBound + (span.rows.lowerBound & 1)
                while y <= span.rows.upperBound {
                    var x = columns.lowerBound + (columns.lowerBound & 1)
                    while x <= columns.upperBound {
                        let i = (y / 2) * width + x / 2
                        if values[i] < full {
                            let d = geometry.direction(x: x, y: y)
                            if simd_dot(d, c) >= cosReach {
                                // Corde ≈ angle à cette échelle : pas de trigonométrie par texel.
                                let a = SphericalRasterizer.coverage(distance: simd_length(d - c), radius: radius,
                                                                     hardness: dab.hardness, pixelSize: pixel)
                                let water = Float(a) * dab.color.w
                                let next = WetSurface.committed(values[i], water: water, now: now, dryTime: dryTime)
                                if next > values[i] {
                                    values[i] = next
                                    touched.insert(TileCoord(x: x / TileSize.side, y: y / TileSize.side))
                                }
                            }
                        }
                        x += 2
                    }
                    y += 2
                }
            }
        }
        wetTiles.formUnion(touched)
        return touched
    }

    /// Sèche ces tuiles d'un coup. Renvoie celles qui étaient mouillées.
    @discardableResult
    public func dry(_ tiles: some Sequence<TileCoord>) -> Set<TileCoord> {
        var dried = Set<TileCoord>()
        for coord in tiles where wetTiles.contains(coord) {
            let half = TileSize.side / 2
            let x0 = coord.x * half, y0 = coord.y * half
            for y in y0..<min(height, y0 + half) {
                for x in x0..<min(width, x0 + half) { values[y * width + x] = 0 }
            }
            wetTiles.remove(coord)
            dried.insert(coord)
        }
        return dried
    }

    /// Sèche toute la carte. Renvoie les tuiles qui étaient mouillées.
    @discardableResult
    public func dryAll() -> Set<TileCoord> {
        dry(wetTiles)
    }

    /// Région de la carte (en texels de demi-résolution) d'une tuile de la toile.
    public func region(of coord: TileCoord) -> (x: Int, y: Int, width: Int, height: Int) {
        let half = TileSize.side / 2
        let x0 = coord.x * half, y0 = coord.y * half
        return (x0, y0, max(0, min(half, width - x0)), max(0, min(half, height - y0)))
    }
}
