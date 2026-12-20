import PRCore
@testable import PRImaging
import simd
import XCTest

/// Scan de l'environnement : une scène connue, photographiée dans toutes les directions, est retrouvée une fois assemblée.
final class PanoramaScanTests: XCTestCase {
    /// Radiance de la scène : formes larges et détails, et une lampe à 12 (au-delà du blanc).
    private func scene(_ d: Vec3) -> SIMD3<Float> {
        let a = sin(5 * d.x + 1) * cos(4 * d.y) + sin(7 * d.z + 2 * d.x)
        let b = sin(23 * d.x) * sin(19 * d.y + 1) * cos(21 * d.z)
        let base = Float(0.25 + 0.06 * a + 0.05 * b)
        let lamp = simd_dot(d, simd_normalize(Vec3(0.3, 0.2, -1))) > 0.9962
        return lamp ? [12, 11, 9] : [base, base * 0.9, base * 0.75]
    }

    /// Photo de 200 × 150 (environ 64° × 50°) écrêtée à 1 ; `claimed` est l'orientation annoncée par le suivi.
    private func photo(_ pose: ScanPose, claimed: ScanPose? = nil, exposure: Double = 1) -> ScanPhoto {
        let width = 200, height = 150
        let focal = 160.0
        var pixels: [SIMD4<Float>] = []
        for y in 0..<height {
            for x in 0..<width {
                let a = (Double(x) + 0.5 - 100) / focal, b = (75 - Double(y) - 0.5) / focal
                let side: Vec3 = pose.right * a + pose.up * b
                let d = simd_normalize(side - pose.back)
                let c = simd_min(scene(d) * Float(exposure), SIMD3<Float>(repeating: 1))
                pixels.append(SIMD4<Float>(c.x, c.y, c.z, 1))
            }
        }
        return ScanPhoto(image: ImportedImage(width: width, height: height, pixels: pixels), focal: [focal, focal],
                         center: [100, 75], pose: claimed ?? pose, exposure: exposure)
    }

    /// Écart relatif moyen à la scène, sur les directions vues et hors de la lampe.
    private func error(_ image: ImportedImage) -> Double {
        var sum = 0.0, count = 0.0
        for y in stride(from: 1, to: image.height, by: 3) {
            for x in stride(from: 1, to: image.width, by: 3) {
                let p = image.pixels[y * image.width + x]
                let truth = scene(Equirect.direction(x: x, y: y, width: image.width, height: image.height))
                guard p.w > 0, truth.x < 1, p.x < 1 else { continue }
                sum += Double(abs(p.x - truth.x) / truth.x)
                count += 1
            }
        }
        return sum / Swift.max(1, count)
    }

    func testTargetsCoverTheWholeSphere() {
        // Plus petite demi-ouverture d'une photo d'iPad : environ 25°.
        var worst = 0.0
        for y in 0..<45 {
            for x in 0..<90 {
                let d = Equirect.direction(x: x, y: y, width: 90, height: 45)
                let nearest = ScanTargets.all.map { Sphere.angle(d, $0) }.min() ?? .pi
                worst = Swift.max(worst, nearest)
            }
        }
        XCTAssertLessThan(worst * 180 / .pi, 24.5)
    }

    private func assemble(_ photos: [ScanPhoto], width: Int, analysisWidth: Int = 256) throws -> ImportedImage {
        try XCTUnwrap(PanoramaAssembler.assemble(count: photos.count, width: width, referenceExposure: 1,
                                                 analysisWidth: analysisWidth, load: { photos[$0].merged(with: []) }))
    }

    func testFullScanRecoversTheScene() throws {
        let shots: [ScanPhoto] = ScanTargets.all.enumerated().map { i, d in
            // Une photo sur deux est plus exposée : le résultat ne doit pas le montrer.
            let main = photo(ScanPose(looking: d), exposure: i % 2 == 0 ? 1 : 1.6)
            return main.merged(with: [photo(ScanPose(looking: d), exposure: 0.06)])
        }
        let result = try XCTUnwrap(PanoramaAssembler.assemble(count: shots.count, width: 512, referenceExposure: 1, analysisWidth: 256,
                                                              load: { shots[$0] }))
        XCTAssertEqual(result.width, 512)
        XCTAssertEqual(result.height, 256)
        XCTAssertFalse(result.pixels.contains { $0.w == 0 }, "aucun trou")
        XCTAssertLessThan(error(result), 0.05)
        // La lampe garde sa puissance, bien au-delà de 1, grâce aux photos sombres.
        let p = Equirect.pixel(from: simd_normalize(Vec3(0.3, 0.2, -1)), width: 512, height: 256)
        let lamp = result.pixels[Int(p.y) * 512 + Int(p.x)]
        XCTAssertEqual(lamp.x, 12, accuracy: 1.5)
        XCTAssertEqual(lamp.z, 9, accuracy: 1.2)
    }

    func testUnseenDirectionsStayTransparent() throws {
        let result = try assemble([photo(ScanPose(looking: [0, 0, -1]))], width: 256)
        XCTAssertEqual(result.pixels[64 * 256 + 128].w, 1, "devant")
        XCTAssertEqual(result.pixels[64 * 256], .zero, "derrière")
        XCTAssertEqual(result.pixels[128], .zero, "zénith")
        let seen = result.pixels.filter { $0.w > 0 }.count
        XCTAssertGreaterThan(seen, 1200)
        XCTAssertLessThan(seen, 2300)
    }

    /// Photo inventée : orientation, place de l'iPad, exposition réelle et assombrissement des bords inconnus du calcul.
    private func flawed(_ source: ScanPhoto, gain: Float, tint: Float, vignette: Float) -> ScanPhoto {
        var copy = source
        for y in 0..<source.image.height {
            for x in 0..<source.image.width {
                let dx = (Float(x) + 0.5 - 100) / 125, dy = (Float(y) + 0.5 - 75) / 125
                let fade = gain * (1 - vignette * (dx * dx + dy * dy))
                let i = y * source.image.width + x
                let c = source.image.pixels[i]
                copy.image.pixels[i] = SIMD4<Float>(c.x * fade * tint, c.y * fade, c.z * fade, 1)
            }
        }
        return copy
    }

    /// Plus grand écart de luminosité, sur une zone large, entre le résultat et la scène (une échelle globale est permise).
    private func unevenness(_ image: ImportedImage) -> Float {
        var ratios: [Float] = []
        for cy in stride(from: 8, to: image.height - 16, by: 16) {
            for cx in stride(from: 0, to: image.width, by: 16) {
                var got: Float = 0, want: Float = 0
                for y in cy..<(cy + 8) {
                    for x in cx..<(cx + 8) {
                        let truth = scene(Equirect.direction(x: x, y: y, width: image.width, height: image.height)).y
                        guard truth < 1 else { continue }
                        got += image.pixels[y * image.width + x].y
                        want += truth
                    }
                }
                if want > 0 { ratios.append(log2(got / want)) }
            }
        }
        ratios.sort()
        return ratios[ratios.count * 95 / 100] - ratios[ratios.count * 5 / 100]
    }

    func testLightIsEvenAcrossPhotos() throws {
        // Jusqu'à 0,5 EV d'écart entre photos voisines, bords 35 % plus sombres, teinte changeante.
        let gains: [Float] = [1, 1.25, 0.88, 1.1, 0.8], tints: [Float] = [1, 1.06, 0.95]
        let shots: [ScanPhoto] = ScanTargets.all.enumerated().map { i, d in
            // Photo prise sombre, pour que rien ne soit brûlé par le gain.
            flawed(photo(ScanPose(looking: d), exposure: 0.8), gain: gains[i % 5], tint: tints[i % 3], vignette: 0.35)
        }
        let result = try assemble(shots, width: 512)
        XCTAssertLessThan(unevenness(result), 0.2)
    }

    func testTrackingErrorsAreCorrectedAllTheWayRound() throws {
        // Orientation annoncée à 0,5° près, différente à chaque photo.
        let shots: [ScanPhoto] = ScanTargets.all.enumerated().map { i, d in
            let a = Double(i) * 2.4
            let drift: Vec3 = [0.009 * cos(a), 0.009 * sin(a), 0.004 * cos(3 * a)]
            let pose = ScanPose(looking: d)
            return photo(pose, claimed: pose.rotated(by: drift))
        }
        let result = try assemble(shots, width: 512, analysisWidth: 512)
        XCTAssertLessThan(error(result), 0.06)
    }

    /// L'iPad tenu à bout de bras dans une sphère de 1,5 m : sans relief, l'écart serait de 8°.
    func testNearbySceneIsAlignedWhenTheDeviceMoves() throws {
        let radius = 1.5
        func room(_ origin: Vec3, _ d: Vec3) -> SIMD3<Float> {
            let b = simd_dot(origin, d)
            let t = -b + (b * b - simd_length_squared(origin) + radius * radius).squareRoot()
            let p: Vec3 = (origin + d * t) / radius
            let a = sin(9 * p.x + 1) * cos(8 * p.y) + sin(11 * p.z + 2 * p.x)
            let v = Float(0.3 + 0.1 * a)
            return [v, v * 0.9, v * 0.8]
        }
        let shots: [ScanPhoto] = ScanTargets.all.map { d in
            let flat = Vec3(d.x, 0, d.z)
            let place: Vec3 = flat * 0.2
            let pose = ScanPose(looking: d)
            var shot = photo(pose)
            for y in 0..<150 {
                for x in 0..<200 {
                    let side: Vec3 = pose.right * ((Double(x) + 0.5 - 100) / 160) + pose.up * ((75 - Double(y) - 0.5) / 160)
                    let c = room(place, simd_normalize(side - pose.back))
                    shot.image.pixels[y * 200 + x] = SIMD4<Float>(c.x, c.y, c.z, 1)
                }
            }
            shot.position = place
            return shot
        }
        func difference(_ image: ImportedImage) -> Double {
            var sum = 0.0, count = 0.0
            for y in stride(from: 20, to: image.height - 20, by: 3) {
                for x in stride(from: 1, to: image.width, by: 3) {
                    let truth = room(.zero, Equirect.direction(x: x, y: y, width: image.width, height: image.height)).x
                    sum += Double(abs(image.pixels[y * image.width + x].x - truth) / truth)
                    count += 1
                }
            }
            return sum / count
        }
        let flat = shots.map { shot -> ScanPhoto in
            var copy = shot
            copy.position = .zero
            return copy
        }
        let placed = difference(try assemble(shots, width: 512))
        let unplaced = difference(try assemble(flat, width: 512))
        XCTAssertLessThan(placed, 0.08)
        XCTAssertLessThan(placed, unplaced * 0.75, "la position de l'iPad sert")
    }

    /// Photo prise avec `exposure` mais annoncée avec `claimed` (exposition mal lue sur l'appareil).
    private func mislabelled(_ pose: ScanPose, exposure: Double, claimed: Double) -> ScanPhoto {
        let shot = photo(pose, exposure: exposure)
        return ScanPhoto(image: shot.image, focal: shot.focal, center: shot.center, pose: shot.pose, exposure: claimed)
    }

    /// Luminance moyenne hors de la lampe.
    private func meanLevel(_ image: ImportedImage) -> Float {
        let kept = image.pixels.filter { $0.y < 0.9 }
        return kept.reduce(Float(0)) { $0 + $1.y } / Float(Swift.max(1, kept.count))
    }

    /// Ampoule nue : −2 EV ne suffit pas (encore brûlée), −5 EV la retrouve. Chaque point brûlé prend la moins sombre qui ne
    /// l'est pas, dans quelque ordre que les photos arrivent.
    func testBareBulbIsRecoveredFromTheDarkestShotThatIsNotBurnt() {
        let pose = ScanPose(looking: simd_normalize(Vec3(0.3, 0.2, -1)))
        let main = photo(pose, exposure: 1)
        XCTAssertEqual(main.image.pixels[75 * 200 + 100].x, 1, "ampoule brûlée")
        let merged = main.merged(with: [photo(pose, exposure: 1.0 / 32), photo(pose, exposure: 0.25)])
        let bulb = merged.image.pixels[75 * 200 + 100]
        XCTAssertEqual(bulb.x, 12, accuracy: 0.6)
        XCTAssertEqual(bulb.w, 1, "valeur fiable")
    }

    func testBrighterShotFillsDarkAreasWithoutWhiteSpots() {
        let pose = ScanPose(looking: [0, 0, -1])
        let dark = photo(pose, exposure: 0.1)
        let truth = meanLevel(dark.image)
        // Bonne exposition : les zones sombres sont reprises de la photo claire, au même niveau.
        let good = dark.merged(with: [photo(pose, exposure: 1)])
        XCTAssertEqual(meanLevel(good.image), truth, accuracy: truth * 0.1)
        // Exposition mal annoncée (2,5 fois trop faible) : pas de zone éclaircie au-delà du double.
        let wrong = dark.merged(with: [mislabelled(pose, exposure: 1, claimed: 0.4)])
        XCTAssertLessThan(meanLevel(wrong.image), truth * 2.05)
        for (merged, original) in zip(wrong.image.pixels, dark.image.pixels) where original.y < 0.9 {
            XCTAssertLessThanOrEqual(merged.y, original.y * 2 + 0.0041)
        }
    }

    /// Balayage serré, l'iPad au bout des bras, dans une pièce carrée avec un meuble tout proche. Chaque photo a une profondeur
    /// estimée comme sur l'iPad : échelle et décalage inconnus, dérive lente, et des points mesurés dont certains sont faux.
    private func sweep(withDepth: Bool) -> (shots: [ScanPhoto], truth: (Vec3) -> Float) {
        func hit(_ origin: Vec3, _ d: Vec3) -> (distance: Double, isBox: Bool) {
            var t = Double.infinity
            for axis in 0..<3 where abs(d[axis]) > 1e-9 {
                let wall: Double = axis == 1 ? 1.4 : 2
                t = Swift.min(t, ((d[axis] > 0 ? wall : -wall) - origin[axis]) / d[axis])
            }
            let low: Vec3 = [-0.35, -0.5, -1.0], high: Vec3 = [0.35, 0.3, -0.8]
            var enter = -Double.infinity, leave = Double.infinity
            for axis in 0..<3 {
                let step = abs(d[axis]) < 1e-9 ? 1e-9 : d[axis]
                let a = (low[axis] - origin[axis]) / step, b = (high[axis] - origin[axis]) / step
                enter = Swift.max(enter, Swift.min(a, b))
                leave = Swift.min(leave, Swift.max(a, b))
            }
            return enter > 0 && enter < leave && enter < t ? (enter, true) : (t, false)
        }
        func room(_ origin: Vec3, _ d: Vec3) -> Float {
            let (t, isBox) = hit(origin, d)
            let p: Vec3 = origin + d * t
            let a = sin(4.1 * p.x + 1) * cos(3.7 * p.y) + sin(4.6 * p.z + 1.3 * p.x)
            return Float((isBox ? 0.6 : 0.3) + 0.1 * a)
        }
        var shots: [ScanPhoto] = []
        for (latitude, count) in [(0.0, 18), (26.0, 16), (-26.0, 16), (52.0, 11), (-52.0, 11), (78.0, 4), (-78.0, 4)] {
            for i in 0..<count {
                let d = Equirect.direction(latitude: latitude * .pi / 180, longitude: Double(i) / Double(count) * 2 * .pi)
                let place: Vec3 = d * 0.2
                let pose = ScanPose(looking: d)
                var pixels: [SIMD4<Float>] = []
                for y in 0..<75 {
                    for x in 0..<100 {
                        let side: Vec3 = pose.right * ((Double(x) + 0.5 - 50) / 80) + pose.up * ((37.5 - Double(y) - 0.5) / 80)
                        let v = room(place, simd_normalize(side - pose.back))
                        pixels.append(SIMD4<Float>(v, v, v, 1))
                    }
                }
                var shot = ScanPhoto(image: ImportedImage(width: 100, height: 75, pixels: pixels), focal: [80, 80], center: [50, 37.5],
                                     pose: pose, exposure: 1, position: place)
                if withDepth {
                    func inverse(_ u: Double, _ v: Double) -> Double {
                        let a = (u * 100 - 50) / 80, b = (37.5 - v * 75) / 80
                        let side: Vec3 = pose.right * a + pose.up * b
                        let ray: Vec3 = side - pose.back
                        return simd_length(ray) / hit(place, simd_normalize(ray)).distance
                    }
                    var relative: [Float] = []
                    for y in 0..<75 {
                        for x in 0..<100 {
                            let u = (Double(x) + 0.5) / 100, v = (Double(y) + 0.5) / 75
                            let wave: Double = sin(5 * u + Double(i)) * cos(4 * v)
                            let drift: Double = 1 + 0.08 * wave
                            relative.append(Float(inverse(u, v) * drift * 3 + 1.5))
                        }
                    }
                    let points = (0..<90).map { n -> SIMD3<Double> in
                        let u = (Double(n) * 0.618_034).truncatingRemainder(dividingBy: 1), v = (Double(n) + 0.5) / 90
                        let noise: Double = 1 + 0.03 * sin(Double(n) * 7)
                        let factor: Double = n % 9 == 0 ? 1.8 : noise
                        return SIMD3<Double>(u, v, inverse(u, v) * factor)
                    }
                    shot.depth = ScanDepth(relative: relative, width: 100, height: 75, points: points)
                }
                shots.append(shot)
            }
        }
        return (shots, { room(.zero, $0) })
    }

    /// Écart relatif moyen entre le panorama et ce qu'on verrait du centre.
    private func difference(_ result: ImportedImage, _ truth: (Vec3) -> Float) -> Double {
        var sum = 0.0, count = 0.0
        for y in stride(from: 8, to: 120, by: 2) {
            for x in stride(from: 0, to: 256, by: 2) {
                let want = truth(Equirect.direction(x: x, y: y, width: 256, height: 128))
                sum += Double(abs(result.pixels[y * 256 + x].x - want) / want)
                count += 1
            }
        }
        return sum / count
    }

    func testDepthKeepsWallsAndNearObjectsInPlace() throws {
        let (shots, truth) = sweep(withDepth: true)
        let result = try assemble(shots, width: 256)
        XCTAssertFalse(result.pixels.contains { $0.w == 0 }, "aucun trou")
        let deep = difference(result, truth)
        let flat = difference(try assemble(sweep(withDepth: false).shots, width: 256), truth)
        print("SCAN écart avec profondeur \(deep), sans \(flat)")
        XCTAssertLessThan(deep, 0.06)
        XCTAssertLessThan(deep, flat * 0.8, "la profondeur sert")
    }

    /// Bords du meuble sur une grille d'analyse grossière (une case = 4 pixels) : le bord suit la profondeur fine de chaque
    /// photo, pas les marches de la grille (lit, chaise et sac de frappe en escalier sur le scan de Paul du 2026-12-20).
    func testObjectEdgesFollowTheFineDepthNotTheGrid() throws {
        let (shots, truth) = sweep(withDepth: true)
        let width = 512, height = 256
        let result = try assemble(shots, width: width, analysisWidth: 128)
        func value(_ x: Int, _ y: Int) -> Float {
            truth(Equirect.direction(x: (x + width) % width, y: y, width: width, height: height))
        }
        var wrong = 0, total = 0
        for y in 4..<(height - 4) {
            for x in 0..<width {
                let here = value(x, y)
                // Bande de quelques pixels de part et d'autre du bord (le meuble est 0,3 plus clair que les murs).
                let isEdge = [(-3, 0), (3, 0), (0, -2), (0, 2)].contains { abs(value(x + $0.0, y + $0.1) - here) > 0.15 }
                guard isEdge else { continue }
                total += 1
                let p = result.pixels[y * width + x]
                if p.w == 0 || abs(p.x - here) / here > 0.2 { wrong += 1 }
            }
        }
        let share = Double(wrong) / Double(Swift.max(1, total))
        print("SCAN bord du meuble : \(wrong) pixels faux sur \(total) (\(share))")
        XCTAssertGreaterThan(total, 100)
        XCTAssertLessThan(share, 0.3)
    }

    func testDepthIsScaledByMeasuredPoints() {
        // Plan incliné et objet proche ; estimation à une autre échelle, un point sur six est faux.
        func inverse(_ u: Double, _ v: Double) -> Double { u > 0.6 && v > 0.5 ? 1.6 : 0.3 + 0.4 * v }
        var relative: [Float] = []
        for y in 0..<60 {
            for x in 0..<80 { relative.append(Float(inverse((Double(x) + 0.5) / 80, (Double(y) + 0.5) / 60) * 12 + 4)) }
        }
        let points = (0..<60).map { n -> SIMD3<Double> in
            let u = (Double(n) * 0.618_034).truncatingRemainder(dividingBy: 1), v = (Double(n) + 0.5) / 60
            let q: Double = n % 6 == 0 ? 2.5 : inverse(u, v)
            return SIMD3<Double>(u, v, q)
        }
        let depth = ScanDepth(relative: relative, width: 80, height: 60, points: points)
        XCTAssertTrue(depth.isMeasured)
        XCTAssertEqual(Double(depth.values[10 * 80 + 20]), inverse(20.5 / 80, 10.5 / 60), accuracy: 0.05)
        XCTAssertEqual(Double(depth.values[50 * 80 + 70]), 1.6, accuracy: 0.12)
        // Trop peu de points : l'échelle est supposée, sans valeur impossible.
        let guess = ScanDepth(relative: relative, width: 80, height: 60, points: Array(points.prefix(5)))
        XCTAssertFalse(guess.isMeasured)
        XCTAssertTrue(guess.values.allSatisfy { $0 >= 0.02 && $0 <= 6 })
    }

    func testPicturesAreTurnedUpright() {
        let level = ScanPose(looking: [0, 0, -1])
        // Photo couchée : le haut de la pièce est à droite de l'image.
        let side = ScanPose(right: level.up, up: -level.right, back: level.back)
        XCTAssertEqual(ScanUpright(level), ScanUpright.none)
        XCTAssertEqual(ScanUpright(side), ScanUpright.right)
        for turn in [ScanUpright.none, .half, .left, .right] {
            let p = turn.upright(0.2, 0.7)
            let back = turn.photo(p.x, p.y)
            XCTAssertEqual(back.x, 0.2, accuracy: 1e-12)
            XCTAssertEqual(back.y, 0.7, accuracy: 1e-12)
        }
        // Le haut de l'image debout est bien le côté droit de la photo.
        XCTAssertEqual(ScanUpright.right.photo(0.5, 0).x, 1, accuracy: 1e-12)
    }

    func testSmallClosedHolesAreFilledAndLargeVoidsKept() {
        let width = 256, height = 128
        var pixels = [SIMD4<Float>](repeating: SIMD4<Float>(0.5, 0.4, 0.3, 1), count: width * height)
        // Plafond jamais filmé : 20 rangées. Trou derrière un objet : 6 × 6 points.
        for i in 0..<(20 * width) { pixels[i] = .zero }
        for y in 60..<66 { for x in 100..<106 { pixels[y * width + x] = .zero } }
        let labels = [Int16](repeating: -1, count: width * height)
        PanoramaAssembler.finish(&pixels, width: width, labels: labels, size: width)
        XCTAssertTrue((0..<(20 * width)).allSatisfy { pixels[$0].w == 0 }, "le grand vide reste à peindre")
        for y in 60..<66 {
            for x in 100..<106 {
                XCTAssertEqual(pixels[y * width + x].w, 1)
                XCTAssertEqual(pixels[y * width + x].x, 0.5, accuracy: 1e-5)
            }
        }
    }

    func testObjectEdgesAreNotAveragedWithTheBackground() {
        // Objet proche (1 m) à gauche, mur (5 m) à droite.
        let map: [Float] = [1, 1, 0.2, 0.2, 1, 1, 0.2, 0.2]
        for u in stride(from: 0.3, through: 0.7, by: 0.02) {
            guard let q = ScanGrid.known(map, 4, u, 0.5) else { return XCTFail("valeur attendue") }
            XCTAssertTrue(q == 1 || q == 0.2, "point flottant \(q) à u = \(u)")
        }
        // Surface continue : interpolée normalement.
        let slope: [Float] = [0.40, 0.41, 0.42, 0.43, 0.40, 0.41, 0.42, 0.43]
        XCTAssertEqual(ScanGrid.known(slope, 4, 0.5, 0.5) ?? 0, 0.415, accuracy: 1e-4)
    }

    func testCoverageFillsAsTheCameraSweeps() throws {
        var coverage = ScanCoverage()
        XCTAssertEqual(coverage.fraction, 0)
        let front: Vec3 = [0, 0, -1]
        // Une photo seule n'efface rien : le cercle du milieu de l'écran doit passer dessus.
        coverage.add(ScanPose(looking: front), halfWidth: 0.7, halfHeight: 0.5)
        XCTAssertEqual(coverage.count, 0)
        coverage.sweep(forward: front)
        XCTAssertGreaterThan(coverage.count, 10)
        XCTAssertLessThan(coverage.fraction, 0.2)
        let gap = try XCTUnwrap(coverage.nearestGap(to: front))
        XCTAssertGreaterThan(Sphere.angle(gap, front), 0.2, "le milieu est déjà vu")
        for d in ScanCoverage.points {
            coverage.add(ScanPose(looking: d), halfWidth: 0.7, halfHeight: 0.5)
            coverage.sweep(forward: d)
        }
        XCTAssertEqual(coverage.fraction, 1)
        XCTAssertNil(coverage.nearestGap(to: front))
    }

    /// Le cercle efface au fil du geste, mais seulement ce qu'une photo voit : sans photo, rien ne s'efface.
    func testSweepErasesOnlyUnderTheCircleWhatAPhotoSees() {
        var coverage = ScanCoverage()
        let front: Vec3 = [0, 0, -1]
        coverage.sweep(forward: front)
        XCTAssertEqual(coverage.count, 0, "aucune photo : rien ne s'efface")
        coverage.add(ScanPose(looking: front), halfWidth: 0.7, halfHeight: 0.5)
        XCTAssertGreaterThan(coverage.count, 30)
        for (i, d) in ScanCoverage.points.enumerated() where coverage.isDone(i) {
            XCTAssertLessThan(Sphere.angle(d, front), ScanCoverage.brush + 1e-9)
        }
        // Points serrés : moins de 4° entre voisins.
        XCTAssertGreaterThan(ScanCoverage.points.count, 3000)
    }

    func testStoppingReturnsNothing() {
        let shot = photo(ScanPose(looking: [0, 0, -1]))
        XCTAssertNil(PanoramaAssembler.assemble(count: 1, width: 256, referenceExposure: 1, analysisWidth: 256, load: { _ in shot },
                                                progress: { _ in false }))
    }

    func testRecentringPutsTheFirstAimInFront() {
        let pose = ScanPose(looking: Equirect.direction(latitude: 0.3, longitude: 2.1))
        let turned = pose.recentred(onLongitude: 2.1)
        XCTAssertEqual(Equirect.longitude(of: turned.forward), 0, accuracy: 1e-9)
        XCTAssertEqual(Equirect.latitude(of: turned.forward), 0.3, accuracy: 1e-9)
        // Toujours un repère direct.
        XCTAssertEqual(simd_dot(simd_cross(turned.right, turned.up), turned.back), 1, accuracy: 1e-9)
    }

    /// Couverture comptée depuis le centre du scan : un iPad décalé à droite devant un mur proche ne voit pas, vu du centre,
    /// ce qu'un iPad au centre verrait (le 100 % ne doit pas mentir).
    func testCoverageIsCountedFromTheScanCentre() {
        let pose = ScanPose(looking: [0, 0, -1])
        let half = tan(30 * Double.pi / 180)
        func covers(_ d: Vec3, offset: Vec3) -> Bool {
            var coverage = ScanCoverage()
            coverage.add(pose, halfWidth: half, halfHeight: half, offset: offset, distance: 1)
            let points = ScanCoverage.points
            let i = points.indices.max { simd_dot(points[$0], d) < simd_dot(points[$1], d) }!
            return coverage.seen[i]
        }
        let ahead = Vec3(0, 0, -1), right = simd_normalize(Vec3(0.5, 0, -1))
        XCTAssertTrue(covers(ahead, offset: .zero))
        XCTAssertFalse(covers(ahead, offset: [0.5, 0, 0]), "vu du centre, l'iPad décalé regarde plus à droite")
        XCTAssertTrue(covers(right, offset: [0.5, 0, 0]))
    }

    /// Au bord d'un objet, la grille rend les deux distances (objet, fond) ; ailleurs, rien.
    func testEdgeOfAnObjectGivesBothDistances() throws {
        let width = 8
        var map = [Float](repeating: 0.5, count: width * width / 2)
        map[1 * width + 4] = 2
        map[2 * width + 3] = -1
        let pair = try XCTUnwrap(ScanGrid.edge(map, width, 4.0 / 8, 1.5 / 4))
        XCTAssertEqual(pair.near, 2)
        XCTAssertEqual(pair.far, 0.5)
        XCTAssertNil(ScanGrid.edge(map, width, 0.5 / 8 + 0.0625, 3.0 / 4), "fond uni : pas de bord")
    }
}
