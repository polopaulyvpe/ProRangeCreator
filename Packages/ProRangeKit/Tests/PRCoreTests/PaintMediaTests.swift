import PRCore
import simd
import XCTest

/// Médiums de peinture (PaintMedia.swift, PigmentMix.swift) : mélange pigmentaire, poils, papier mouillé, graphite,
/// peinture épaisse, coulures.
final class PaintMediaTests: XCTestCase {
    private func linear(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> { ColorTransfer.toLinear(SIMD3<Float>(r, g, b)) }
    private func float(_ d: Vec3) -> SIMD3<Float> { SIMD3<Float>(Float(d.x), Float(d.y), Float(d.z)) }

    func testBlueAndYellowPigmentsMakeGreen() {
        let blue = linear(0, 33 / 255, 133 / 255)
        let yellow = linear(252 / 255, 210 / 255, 0)
        let mixed = PigmentMix.mix(blue, yellow, 0.5)
        XCTAssertGreaterThan(mixed.y, mixed.x, "vert : \(mixed)")
        XCTAssertGreaterThan(mixed.y, mixed.z, "vert : \(mixed)")
        // Un mélange de lumières (moyenne RGB) donnerait du gris : le vert doit être nettement plus saturé.
        let average = (blue + yellow) / 2
        XCTAssertGreaterThan(mixed.y - mixed.x, average.y - average.x)
    }

    func testPigmentMixKeepsItsEndsGreysAndHDR() {
        let colors: [SIMD3<Float>] = [linear(1, 1, 1), linear(0.9, 0.75, 0.1), linear(0.1, 0.3, 0.8), linear(0.8, 0.15, 0.1)]
        for a in colors {
            for b in colors {
                XCTAssertLessThan(simd_length(PigmentMix.mix(a, b, 0) - a), 0.03, "\(a) seul")
                XCTAssertLessThan(simd_length(PigmentMix.mix(a, b, 1) - b), 0.03, "\(b) seul")
            }
        }
        let grey = PigmentMix.mix(.zero, .one, 0.5)
        XCTAssertLessThan(grey.max() - grey.min(), 0.02, "noir et blanc : gris neutre \(grey)")
        XCTAssertTrue(grey.x > 0.005 && grey.x < 0.5, "\(grey)")
        let bright = SIMD3<Float>(4, 3, 2)
        let kept = PigmentMix.mix(bright, bright, 0.5)
        XCTAssertLessThan(simd_length(kept - bright) / simd_length(bright), 0.05, "HDR gardé : \(kept)")
        XCTAssertTrue(PigmentMix.mix(.zero, .zero, 0.3).x.isFinite)
        XCTAssertFalse(PigmentMix.metalSource.isEmpty)
    }

    /// Bourrelet : sur les côtés du trait, la peinture chassée fait une crête, éclairée d'un côté et dans l'ombre de
    /// l'autre ; rien au milieu (pinceau sans poils visibles, pour ne voir qu'elle).
    func testPaintPushedAsideMakesALipAlongTheEdges() throws {
        let tip = BristleTip(rotation: 0, count: 20, load: 1, seed: 5, strength: 0)
        let left = try XCTUnwrap(tip.texel(x: 0, y: 0.79)).shade
        let right = try XCTUnwrap(tip.texel(x: 0, y: -0.79)).shade
        let middle = try XCTUnwrap(tip.texel(x: 0, y: 0)).shade
        XCTAssertLessThan(left, -0.2)
        XCTAssertGreaterThan(right, 0.2)
        XCTAssertEqual(middle, 0, accuracy: 0.01)
        let dry = BristleTip(rotation: 0, count: 20, load: 0.1, seed: 5, strength: 0)
        XCTAssertLessThan(abs(try XCTUnwrap(dry.texel(x: 0, y: 0.79)).shade), abs(left), "pinceau presque vide : petit bourrelet")
    }

    /// Bord net : sur un gros pinceau, le bord tient en un texel et demi au lieu de 14 % du rayon (bord flou) ; un petit
    /// pinceau garde son bord d'origine.
    func testLargeBrushHasACrispEdge() throws {
        let tip = BristleTip(rotation: 0, count: 20, load: 1, seed: 5, strength: 0)
        let soft = BristleTip.edge(radius: 0.05, pixel: 0.05 / 100) // 100 texels de rayon
        XCTAssertEqual(soft, 0.02, accuracy: 1e-6)
        let center = try XCTUnwrap(tip.texel(x: 0, y: 0, soft: soft)).contact
        let nearEdge = try XCTUnwrap(tip.texel(x: 0, y: 0.95, soft: soft)).contact
        XCTAssertEqual(nearEdge, center, accuracy: 1e-5, "plein jusqu'au bord")
        XCTAssertLessThan(try XCTUnwrap(tip.texel(x: 0, y: 0.95)).contact, center * 0.5, "ancien bord : flou sur 14 % du rayon")
        XCTAssertEqual(BristleTip.edge(radius: 0.05, pixel: 0.05 / 4), 0.14, accuracy: 1e-6, "petit pinceau : bord d'origine")
    }

    func testBristlesLeaveGroovesAndRunDry() {
        let full = BristleTip(rotation: 0, count: 20, load: 1, seed: 5)
        var across: [Float] = []
        for i in 0..<200 {
            let v = -0.95 + 1.9 * Float(i) / 199
            // x = 0, y = v : le travers d'une brosse tournée de 0 est l'axe y.
            across.append(full.texel(x: 0, y: v)?.coverage ?? 0)
        }
        XCTAssertGreaterThan(across.max()!, 0.5)
        XCTAssertLessThan(across.min()!, across.max()! * 0.8, "sillons des poils")
        let empty = BristleTip(rotation: 0, count: 20, load: 0, travel: 3, seed: 5)
        var total: (full: Float, empty: Float) = (0, 0)
        for i in 0..<400 {
            let x = -0.3 + 0.6 * Float(i % 20) / 19
            let y = -0.95 + 1.9 * Float(i / 20) / 19
            total.full += full.texel(x: x, y: y)?.coverage ?? 0
            total.empty += empty.texel(x: x, y: y)?.coverage ?? 0
        }
        XCTAssertLessThan(total.empty, total.full * 0.7, "un pinceau vide se casse")
        XCTAssertNil(full.texel(x: 0, y: 1.2), "hors du pinceau")
        XCTAssertEqual(full.resolved(radiusTexels: 10).count, 4.5, accuracy: 1e-5, "pas plus d'une touffe pour 2,2 texels")
    }

    private func watercolorDab(_ color: SIMD3<Float>, spread: Float = 0, clock: Float = 0) -> SphericalDab {
        var dab = SphericalDab(center: Equirect.direction(latitude: 0, longitude: 0), radius: 0.05, hardness: 0.55,
                               color: SIMD4<Float>(color.x, color.y, color.z, 1))
        dab.flow = 0.5
        dab.medium = DabMedium(kind: .watercolor, spread: spread, strength: 1, clock: clock)
        return dab
    }

    func testWatercolorMixesPigmentsByMass() throws {
        let pixel = Double.pi / 2048
        let center = Equirect.direction(latitude: 0, longitude: 0)
        var m = SIMD4<Float>.zero, c = SIMD4<Float>.zero
        let blue = linear(0, 33 / 255, 133 / 255), yellow = linear(252 / 255, 210 / 255, 0)
        let first = try XCTUnwrap(MediumStamp(watercolorDab(blue), pixelAngle: pixel))
        XCTAssertTrue(first.apply(at: center, until: 0, mask: &m, color: &c))
        XCTAssertLessThan(simd_length(SIMD3<Float>(c.x, c.y, c.z) - blue), 0.03, "texel vierge : la couleur du pinceau")
        let mass = c.w
        XCTAssertGreaterThan(mass, 0)
        let second = try XCTUnwrap(MediumStamp(watercolorDab(yellow), pixelAngle: pixel))
        XCTAssertTrue(second.apply(at: center, until: 0, mask: &m, color: &c))
        XCTAssertGreaterThan(c.w, mass, "la masse de pigment s'ajoute")
        XCTAssertGreaterThan(c.y, c.x, "bleu + jaune = vert : \(c)")
        XCTAssertGreaterThan(c.y, c.z, "bleu + jaune = vert : \(c)")
        XCTAssertEqual(m.w, 1, accuracy: 1e-5, "somme des flux")
        // Force par texel : masse / flux.
        XCTAssertEqual(c.w / m.w, 1, accuracy: 1e-5)
    }

    func testWatercolorSpreadsOnlyOnWetPaper() throws {
        let pixel = Double.pi / 2048
        let now: Float = 50
        let stamp = try XCTUnwrap(MediumStamp(watercolorDab([0.2, 0.3, 0.6], spread: 1, clock: now), pixelAngle: pixel))
        let frame = TangentFrame(center: stamp.dab.center)
        var wet = 0, dry = 0
        for k in 0..<64 {
            let a = Double(k) / 64 * 2 * .pi
            let d = frame.unproject([cos(a) * 0.05 * 1.2, sin(a) * 0.05 * 1.2])
            var m = SIMD4<Float>.zero, c = SIMD4<Float>.zero
            if stamp.apply(at: d, until: now + 30, mask: &m, color: &c) { wet += 1 }
            m = .zero
            if stamp.apply(at: d, until: 0, mask: &m, color: &c) { dry += 1 }
        }
        XCTAssertEqual(dry, 0, "papier sec : la tache garde sa taille")
        XCTAssertGreaterThan(wet, 8, "papier mouillé : la tache s'étale en franges")
        XCTAssertLessThan(wet, 64, "franges irrégulières, pas un cercle plus grand")
        XCTAssertGreaterThan(stamp.reach, 0.05 * 2)
    }

    func testWetSurfaceDriesOverTime() {
        XCTAssertEqual(WetSurface.wetness(until: 100, now: 50), 1)
        XCTAssertEqual(WetSurface.wetness(until: 100, now: 96), 0.5, accuracy: 1e-6)
        XCTAssertEqual(WetSurface.wetness(until: 100, now: 120), 0)
        XCTAssertEqual(WetSurface.committed(0, water: 1, now: 10, dryTime: 20), 30)
        XCTAssertEqual(WetSurface.committed(5, water: 0.01, now: 10, dryTime: 20), 5, "trop peu d'eau")
        XCTAssertEqual(WetSurface.dampness(0), 0)
        XCTAssertEqual(WetSurface.dampness(0.9), 0, "trempé : pas d'auréole")
        XCTAssertGreaterThan(WetSurface.dampness(0.375), 0.99)
        XCTAssertEqual(WetSurface.spreadFactor(wetness: 0, spread: 1, at: [0, 0, -1], radius: 0.05, pixel: 0.001), 1)
    }

    func testGraphiteHardLeadStaysLighterAndSaturates() {
        let mask = SIMD4<Float>(3, 1, 0, 0)
        func average(_ style: MediumStyle, before: SIMD4<Float> = .zero) -> Float {
            var sum: Float = 0
            for i in 0..<400 {
                let d = Equirect.direction(latitude: 0.001 * Double(i / 20), longitude: 0.001 * Double(i % 20))
                sum += style.graphite(before: before, mask: mask, color: [0.05, 0.05, 0.06], at: float(d)).alpha
            }
            return sum / 400
        }
        let hard = average(MediumStyle(kind: .graphite, grade: 0, tooth: 0.002))
        let soft = average(MediumStyle(kind: .graphite, grade: 1, tooth: 0.002))
        XCTAssertGreaterThan(hard, 0.05)
        XCTAssertLessThan(hard, soft, "une mine dure fonce moins")
        XCTAssertLessThanOrEqual(soft, MediumStyle(kind: .graphite, grade: 1).darkest + 1e-4)
        // Déjà plus noir que la mine : repasser n'ajoute rien.
        let dark = SIMD4<Float>(0.05, 0.05, 0.06, 1) * 0.95
        XCTAssertEqual(average(MediumStyle(kind: .graphite, grade: 0, tooth: 0.002), before: dark), 0, accuracy: 1e-5)
        // Peu de pression, un seul passage : seulement le haut du grain.
        let light = MediumStyle(kind: .graphite, grade: 0.4, tooth: 0.002)
        var touched = 0
        for i in 0..<400 {
            let d = Equirect.direction(latitude: 0.001 * Double(i / 20), longitude: 0.001 * Double(i % 20))
            if light.graphite(before: .zero, mask: [0.5, 0.25, 0, 0], color: .zero, at: float(d)).alpha > 0.05 { touched += 1 }
        }
        XCTAssertTrue(touched > 10 && touched < 360, "grain du papier visible : \(touched) / 400")
    }

    /// Retour de Paul (2026-12-20) sur le toucher des crayons : à pression ordinaire, une mine tendre donne un ton franc ;
    /// un grain aussi gros que le trait ne le casse plus en taches.
    func testGraphiteGivesAClearToneAtOrdinaryPressureAndStaysWhole() {
        func samples(_ style: MediumStyle, mask: SIMD4<Float>) -> [Float] {
            (0..<400).map { i in
                let d = Equirect.direction(latitude: 0.001 * Double(i / 20), longitude: 0.001 * Double(i % 20))
                return style.graphite(before: .zero, mask: mask, color: [0.05, 0.05, 0.06], at: float(d)).alpha
            }
        }
        func mean(_ values: [Float]) -> Float { values.reduce(0, +) / Float(values.count) }
        let ordinary = SIMD4<Float>(1, 0.7, 0, 0)
        let soft = mean(samples(MediumStyle(kind: .graphite, grade: 0.68, tooth: 0.002), mask: ordinary))
        let hard = mean(samples(MediumStyle(kind: .graphite, grade: 0.1, tooth: 0.002), mask: ordinary))
        XCTAssertGreaterThan(soft, 0.4, "4B à pression ordinaire : \(soft)")
        XCTAssertLessThan(hard, 0.6 * soft, "2H à pression ordinaire : \(hard)")

        let coarse = MediumStyle(kind: .graphite, grade: 0.4, tooth: 0.004, lead: 0.004)
        let unknown = MediumStyle(kind: .graphite, grade: 0.4, tooth: 0.004)
        let medium = SIMD4<Float>(1, 0.5, 0, 0)
        let holes = samples(coarse, mask: medium).filter { $0 < 0.05 }.count
        let rawHoles = samples(unknown, mask: medium).filter { $0 < 0.05 }.count
        XCTAssertEqual(holes, 0, "grain aussi gros que le trait : plus de trous")
        XCTAssertGreaterThan(rawHoles, 20, "sans le rayon du trait, le grain reste entier : \(rawHoles)")
        XCTAssertEqual(mean(samples(coarse, mask: medium)), mean(samples(unknown, mask: medium)), accuracy: 0.12, "même ton moyen")
    }

    func testThickPaintCoversAndPicksUpWetColor() {
        let style = MediumStyle(kind: .paint, body: 1.2, pickup: 1, relief: 0, canvas: 0.003, canvasDepth: 0.8)
        func cover(_ thickness: Float) -> Float {
            var sum: Float = 0
            for i in 0..<400 {
                let d = Equirect.direction(latitude: 0.0004 * Double(i / 20), longitude: 0.0004 * Double(i % 20))
                sum += style.paint(before: .zero, mask: [thickness, 1, 0.8, 0], color: [0.1, 0.2, 0.7], at: float(d),
                                   wetness: 0, pixel: 0.0003).alpha
            }
            return sum / 400
        }
        let thin = cover(0.08), thick = cover(1)
        XCTAssertGreaterThan(thick, 0.9, "pâte épaisse : couvre")
        XCTAssertLessThan(thin, thick * 0.7, "peu de peinture : la toile ressort")
        let red = SIMD4<Float>(0.8, 0.1, 0.05, 1)
        let d = SIMD3<Float>(0, 0, -1)
        let blue = SIMD3<Float>(0.1, 0.2, 0.7)
        let wet = style.paint(before: red, mask: [0.5, 1, 0.3, 0], color: blue, at: d, wetness: 1, pixel: 0.0003).color
        let dry = style.paint(before: red, mask: [0.5, 1, 0.3, 0], color: blue, at: d, wetness: 0, pixel: 0.0003).color
        XCTAssertLessThan(simd_length(dry - blue), 1e-5, "sur du sec, la couleur reste")
        XCTAssertGreaterThan(wet.x, blue.x + 0.05, "dans le frais, le rouge dessous se mélange : \(wet)")
    }

    func testDripsRunDownAndEndInABead() throws {
        var dabs: [SphericalDab] = []
        for i in 0..<80 {
            var dab = SphericalDab(center: Equirect.direction(latitude: 0.2, longitude: -0.8 + Double(i) * 0.02), radius: 0.05,
                                   hardness: 0.5, color: [0.3, 0.2, 0.1, 1])
            dab.flow = 0.2
            dab.medium = DabMedium(kind: .watercolor, spread: 0.8, strength: 0.6)
            dabs.append(dab)
        }
        let runs = DripPlanner.drips(for: dabs, amount: 1, radius: 0.05, pixelAngle: .pi / 2048, seed: 9)
        XCTAssertGreaterThan(runs.count, 0)
        XCTAssertLessThanOrEqual(runs.count, 4, "coulures rares")
        for run in runs {
            let first = try XCTUnwrap(run.first), last = try XCTUnwrap(run.last)
            XCTAssertLessThan(last.center.y, first.center.y - 0.005, "la coulure descend")
            XCTAssertTrue(run.allSatisfy { $0.radius < 0.05 * 0.2 }, "coulures fines")
            XCTAssertEqual(last.medium?.spread, 0)
            XCTAssertTrue(run.allSatisfy { $0.radius > 0 && $0.flow <= 1 })
        }
        XCTAssertTrue(DripPlanner.drips(for: dabs, amount: 0, radius: 0.05, pixelAngle: .pi / 2048, seed: 9).isEmpty)
        // Même tirage, mêmes coulures.
        XCTAssertEqual(DripPlanner.drips(for: dabs, amount: 1, radius: 0.05, pixelAngle: .pi / 2048, seed: 9).count, runs.count)
    }

    func testBuiltInMediumBrushesMakeMediumDabs() throws {
        for medium in [PaintMedium.watercolor, .oil, .acrylic, .graphite] {
            let brush = try XCTUnwrap(BuiltInBrushes.all.first { $0.settings.medium == medium && $0.settings.shape == nil },
                                      "\(medium)").settings
            let style = brush.strokeStyle(color: [0.5, 0.3, 0.2], mode: .paint, seed: 3, clock: 12)
            let dab = brush.dab(at: [0, 0, -1], pressure: 0.8, color: [0.5, 0.3, 0.2], mode: .paint)
            switch medium {
            case .watercolor:
                XCTAssertNotNil(style.watercolor)
                XCTAssertEqual(dab.medium?.kind, .watercolor)
                XCTAssertGreaterThan(style.dryTime, 0)
            case .oil, .acrylic:
                XCTAssertEqual(style.medium?.kind, .paint)
                XCTAssertEqual(dab.medium?.kind, .paint)
                XCTAssertNotNil(dab.medium?.bristles)
                XCTAssertTrue(style.varyingColor)
                XCTAssertEqual(style.clock, 12)
            case .graphite:
                XCTAssertEqual(style.medium?.kind, .graphite)
                XCTAssertNil(dab.medium, "le graphite passe par les tampons ordinaires")
            case .none:
                break
            }
            // La gomme n'a pas de médium.
            XCTAssertNil(brush.strokeStyle(color: .one, mode: .erase, seed: 3).medium)
            XCTAssertNil(brush.dab(at: [0, 0, -1], pressure: 0.8, color: .one, mode: .erase).medium)
        }
    }
}
