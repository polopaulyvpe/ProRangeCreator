import simd

/// Géométrie d'une toile équirectangulaire : directions des centres de texels, précalculées par rangée et par colonne.
/// Partagée par la toile CPU de référence et les calques tuilés, pour que les deux calculent exactement les mêmes directions.
public struct EquirectGeometry: Sendable {
    public let width: Int
    public let height: Int

    private let rowSin: [Double]
    private let rowCos: [Double]
    private let colSin: [Double]
    private let colCos: [Double]

    public init(width: Int, height: Int) {
        precondition(width == 2 * height, "ratio 2:1 obligatoire")
        self.width = width
        self.height = height
        let rowStep: Double = .pi / Double(height)
        let columnStep: Double = 2 * .pi / Double(width)
        let thetas: [Double] = (0..<height).map { y in (Double(y) + 0.5) * rowStep }
        let phis: [Double] = (0..<width).map { x in (Double(x) + 0.5) * columnStep - .pi }
        rowSin = thetas.map(sin)
        rowCos = thetas.map(cos)
        colSin = phis.map(sin)
        colCos = phis.map(cos)
    }

    /// Identique à `Equirect.direction(x:y:width:height:)`.
    @inline(__always)
    public func direction(x: Int, y: Int) -> Vec3 {
        [rowSin[y] * colSin[x], rowCos[y], -rowSin[y] * colCos[x]]
    }

    /// Pas angulaire d'une rangée de texels.
    public var pixelAngle: Double { .pi / Double(height) }

    /// Angle solide (stéradians) d'un texel de la rangée `y`.
    public func texelSolidAngle(row y: Int) -> Double {
        let t0: Double = Double(y) / Double(height) * .pi
        let t1: Double = Double(y + 1) / Double(height) * .pi
        return 2 * .pi / Double(width) * (cos(t0) - cos(t1))
    }
}

/// Évalue la couverture d'un dab en n'importe quelle direction. Même calcul pour toutes les cibles (toile CPU, tuiles, futur kernel Metal).
public struct DabEvaluator: Sendable {
    public let dab: SphericalDab
    public let frame: TangentFrame
    public let pixelAngle: Double
    /// Rayon au-delà duquel la couverture est nulle (rayon + un texel de marge).
    public let reach: Double
    private let cosReach: Double
    /// Niveaux de réduction de la forme et du grain pour cette toile (voir `DabTip.shapeLOD`).
    public let shapeLOD: Float
    public let grainLOD: Float

    public init(_ dab: SphericalDab, pixelAngle: Double) {
        self.dab = dab.resolved(pixelAngle: pixelAngle)
        self.frame = TangentFrame(center: dab.center)
        self.pixelAngle = pixelAngle
        // Une forme occupe le carré circonscrit au disque : sa portée va jusqu'aux coins.
        let extent = self.dab.tip?.shape != nil ? self.dab.radius * 2.0.squareRoot() : self.dab.radius
        self.reach = extent + pixelAngle
        self.cosReach = cos(reach)
        shapeLOD = self.dab.tip?.shapeLOD(radius: self.dab.radius, pixelAngle: pixelAngle) ?? 0
        grainLOD = dab.tip?.grainLOD(pixelAngle: pixelAngle) ?? 0
    }

    /// Zone de texels à parcourir sur une toile de cette géométrie.
    public func span(in geometry: EquirectGeometry) -> EquirectSpan {
        EquirectSpan(center: frame.center, radius: reach, width: geometry.width, height: geometry.height)
    }

    @inline(__always)
    public func coverage(at d: Vec3) -> Float { coverageAndCeiling(at: d).coverage }

    /// Couverture du dab, et sa couverture avant le grain : le plafond d'un trait à glacis (le grain ralentit la
    /// peinture sans l'empêcher de monter, comme dans ProCraft).
    @inline(__always)
    public func coverageAndCeiling(at d: Vec3) -> (coverage: Float, ceiling: Float) {
        if simd_dot(d, frame.center) < cosReach { return (0, 0) }
        var p = frame.project(d)
        var pixel = pixelAngle
        if let squash = dab.squash {
            let local = squash.unsquash(p)
            p = local.point
            pixel *= local.pixelScale
        }
        guard let tip = dab.tip else {
            let a = Float(SphericalRasterizer.coverage(distance: simd_length(p), radius: dab.radius,
                                                       hardness: dab.hardness, pixelSize: pixel))
            return (a, a)
        }
        let base = tip.shapeValue(at: p, radius: dab.radius, lod: shapeLOD)
            ?? Float(SphericalRasterizer.coverage(distance: simd_length(p), radius: dab.radius,
                                                  hardness: dab.hardness, pixelSize: pixel))
        guard base > 0, tip.grain != nil else { return (base, base) }
        return (tip.applyGrain(base, tip.grainValue(at: d, local: p, lod: grainLOD)), base)
    }
}
