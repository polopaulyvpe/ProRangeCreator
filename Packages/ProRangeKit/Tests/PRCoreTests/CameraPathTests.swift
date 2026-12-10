import PRCore
import simd
import XCTest

/// Trajet de caméra de la vidéo plate, exposition animée, rotation complète d'un contenu.
final class CameraPathTests: XCTestCase {
    /// Panorama noir avec une tache rouge en (longitude, latitude).
    private func panorama(width: Int, spotLongitude: Double, spotLatitude: Double) -> [SIMD4<Float>] {
        let height = width / 2
        let spot = Equirect.direction(latitude: spotLatitude, longitude: spotLongitude)
        return (0..<(width * height)).map { i in
            let d = Equirect.direction(x: i % width, y: i / width, width: width, height: height)
            return Sphere.angle(d, spot) < 0.06 ? SIMD4<Float>(1, 0, 0, 1) : SIMD4<Float>(0, 0, 0, 1)
        }
    }

    func testCameraLooksAtItsTarget() {
        let source = panorama(width: 512, spotLongitude: 40 * .pi / 180, spotLatitude: 20 * .pi / 180)
        let width = 64, height = 36
        let aimed = CameraProjection.render(source, sourceWidth: 512, camera: CameraKey(yaw: 40, pitch: 20, fov: 30),
                                            width: width, height: height)
        XCTAssertGreaterThan(aimed[(height / 2) * width + width / 2].x, 0.9, "la tache est au centre")
        let away = CameraProjection.render(source, sourceWidth: 512, camera: CameraKey(yaw: -140, pitch: 0, fov: 30),
                                           width: width, height: height)
        XCTAssertLessThan(away.map(\.x).max() ?? 1, 0.01, "à l'opposé : rien")
        // Caméra un peu à gauche de la tache : la tache apparaît à droite du centre.
        let left = CameraProjection.render(source, sourceWidth: 512, camera: CameraKey(yaw: 30, pitch: 20, fov: 40),
                                           width: width, height: height)
        let row = (height / 2) * width
        let brightest = (0..<width).max { left[row + $0].x < left[row + $1].x } ?? 0
        XCTAssertGreaterThan(brightest, width / 2 + 4)
    }

    func testCameraTrackTakesTheShortWay() {
        let a = CameraKey(yaw: 170, pitch: 0, fov: 60)
        let b = CameraKey(yaw: -170, pitch: 10, fov: 90)
        let mid = CameraKey.interpolate(a, b, 0.5)
        XCTAssertEqual(abs(mid.yaw), 180, accuracy: 1e-6, "par l'arrière, pas par l'avant")
        XCTAssertEqual(mid.pitch, 5, accuracy: 1e-9)
        XCTAssertEqual(mid.fov, 75, accuracy: 1e-9)
    }

    func testTimelineVideoTracks() throws {
        var timeline = Timeline(fps: 24, frameCount: 48)
        XCTAssertEqual(timeline.exposureOffset(at: 10), 0)
        XCTAssertEqual(timeline.cameraKey(at: 10), CameraKey())
        var exposure = Track<Double>()
        exposure.set(0, at: 0, easing: .linear)
        exposure.set(-4, at: 40, easing: .linear)
        timeline.exposure = exposure
        XCTAssertEqual(timeline.exposureOffset(at: 20), -2, accuracy: 1e-9)
        // Les projets d'avant (sans ces pistes) se relisent.
        let old = try JSONEncoder().encode(Timeline())
        XCTAssertNil(try JSONDecoder().decode(Timeline.self, from: old).camera)
        let back = try JSONDecoder().decode(Timeline.self, from: try JSONEncoder().encode(timeline))
        XCTAssertEqual(back, timeline)
    }
}
