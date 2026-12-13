import PRCore
import PRImaging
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

    func testFullScanRecoversTheScene() {
        let stitcher = PanoramaStitcher(width: 512, referenceExposure: 1, alignmentWidth: 512)
        for (i, d) in ScanTargets.all.enumerated() {
            // Exposition automatique : elle change d'une photo à l'autre, sans se voir dans le résultat.
            stitcher.add(photo(ScanPose(looking: d), exposure: i % 2 == 0 ? 1 : 1.6))
            stitcher.add(photo(ScanPose(looking: d), exposure: 0.06), sameAim: true)
        }
        let result = stitcher.finish()
        XCTAssertEqual(result.width, 512)
        XCTAssertEqual(result.height, 256)
        XCTAssertFalse(result.pixels.contains { $0.w == 0 }, "aucun trou")
        XCTAssertLessThan(error(result), 0.03)
        // La lampe garde sa puissance, bien au-delà de 1, grâce aux photos sombres.
        let p = Equirect.pixel(from: simd_normalize(Vec3(0.3, 0.2, -1)), width: 512, height: 256)
        let lamp = result.pixels[Int(p.y) * 512 + Int(p.x)]
        XCTAssertEqual(lamp.x, 12, accuracy: 1.2)
        XCTAssertEqual(lamp.z, 9, accuracy: 0.9)
    }

    func testUnseenDirectionsStayTransparent() {
        let stitcher = PanoramaStitcher(width: 256, referenceExposure: 1, alignmentWidth: 256)
        stitcher.add(photo(ScanPose(looking: [0, 0, -1])))
        let result = stitcher.finish()
        XCTAssertEqual(result.pixels[64 * 256 + 128].w, 1, "devant")
        XCTAssertEqual(result.pixels[64 * 256], .zero, "derrière")
        XCTAssertEqual(result.pixels[128], .zero, "zénith")
        let seen = result.pixels.filter { $0.w > 0 }.count
        XCTAssertGreaterThan(seen, 1200)
        XCTAssertLessThan(seen, 2200)
    }

    func testSmallTrackingErrorsAreCorrected() {
        let aims: [Vec3] = (0..<3).map { Equirect.direction(latitude: 0, longitude: Double($0) * 0.5) }
        // La deuxième et la troisième photo sont annoncées avec 1° d'erreur.
        let drift: Vec3 = [0.008, -0.013, 0.008]
        func stitch(_ alignmentWidth: Int) -> ImportedImage {
            let stitcher = PanoramaStitcher(width: 1024, referenceExposure: 1, alignmentWidth: alignmentWidth)
            for (i, aim) in aims.enumerated() {
                let pose = ScanPose(looking: aim)
                stitcher.add(photo(pose, claimed: i == 0 ? pose : pose.rotated(by: drift)))
            }
            return stitcher.finish()
        }
        XCTAssertLessThan(error(stitch(1024)), 0.02)
    }

    func testRecentringPutsTheFirstAimInFront() {
        let pose = ScanPose(looking: Equirect.direction(latitude: 0.3, longitude: 2.1))
        let turned = pose.recentred(onLongitude: 2.1)
        XCTAssertEqual(Equirect.longitude(of: turned.forward), 0, accuracy: 1e-9)
        XCTAssertEqual(Equirect.latitude(of: turned.forward), 0.3, accuracy: 1e-9)
        // Toujours un repère direct.
        XCTAssertEqual(simd_dot(simd_cross(turned.right, turned.up), turned.back), 1, accuracy: 1e-9)
    }
}
