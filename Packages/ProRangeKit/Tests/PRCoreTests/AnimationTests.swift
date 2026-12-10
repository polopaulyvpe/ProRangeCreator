import Foundation
import XCTest
@testable import PRCore

final class AnimationTests: XCTestCase {
    // MARK: - Ligne de temps

    func testTimelineLoopsAndStopsInsideItsRange() {
        var timeline = Timeline(fps: 24, frameCount: 48)
        timeline.rangeStart = 10
        timeline.rangeEnd = 19
        XCTAssertEqual(timeline.range, 10...19)
        XCTAssertEqual(timeline.next(after: 12), 13)
        XCTAssertEqual(timeline.next(after: 19), 10)
        // 1 s à 24 i/s depuis l'image 10 : 24 images plus loin, bouclé sur 10 images.
        XCTAssertEqual(timeline.frame(startingAt: 10, elapsed: 1), 14)
        timeline.loop = false
        XCTAssertEqual(timeline.next(after: 19), 19)
        XCTAssertEqual(timeline.frame(startingAt: 10, elapsed: 5), 19)
    }

    func testTimelineRangeStaysValid() {
        var timeline = Timeline(fps: 24, frameCount: 10)
        timeline.rangeStart = 8
        timeline.rangeEnd = 3
        XCTAssertEqual(timeline.range, 8...8)
        timeline.rangeEnd = 40
        XCTAssertEqual(timeline.range, 8...9)
    }

    func testTimecode() {
        let timeline = Timeline(fps: 24, frameCount: 2000)
        XCTAssertEqual(timeline.timecode(0), "00:00:00")
        XCTAssertEqual(timeline.timecode(24 * 61 + 5), "01:01:05")
    }

    // MARK: - Pistes

    func testTrackInterpolatesWithEasing() {
        var track = Track<Double>()
        track.set(0, at: 0, easing: .linear)
        track.set(10, at: 10, easing: .linear)
        XCTAssertEqual(track.value(at: -5), 0)
        XCTAssertEqual(track.value(at: 5)!, 5, accuracy: 1e-9)
        XCTAssertEqual(track.value(at: 20), 10)

        track.set(0, at: 0, easing: .easeInOut)
        XCTAssertEqual(track.value(at: 5)!, 5, accuracy: 1e-9) // symétrique au milieu
        XCTAssertLessThan(track.value(at: 2)!, 2)               // démarre doucement

        track.set(0, at: 0, easing: .constant)
        XCTAssertEqual(track.value(at: 9), 0)
        XCTAssertEqual(track.value(at: 10), 10)
    }

    func testTrackKeepsKeysSortedAndReplacesSameFrame() {
        var track = Track<Double>()
        track.set(3, at: 30)
        track.set(1, at: 10)
        track.set(2, at: 20)
        track.set(5, at: 20)
        XCTAssertEqual(track.frames, [10, 20, 30])
        XCTAssertEqual(track.key(at: 20)?.value, 5)
        track.move(from: 30, to: 5)
        XCTAssertEqual(track.frames, [5, 10, 20])
        track.remove(at: 10)
        XCTAssertEqual(track.frames, [5, 20])
        XCTAssertTrue(Track<Double>().value(at: 3) == nil)
    }

    func testCloseLoopCopiesTheStartValue() {
        var track = Track<Double>()
        track.set(0.2, at: 0)
        track.set(0.9, at: 12)
        track.closeLoop(start: 0, end: 47)
        XCTAssertEqual(track.value(at: 47), 0.2)
    }

    func testAngleInterpolationTakesTheShortWay() {
        let a = 170 * Double.pi / 180, b = -170 * Double.pi / 180
        let middle = interpolateAngle(a, b, 0.5)
        XCTAssertEqual(abs(middle), .pi, accuracy: 1e-9)
    }

    func testLightInterpolation() {
        var a = LightSource(kind: .sun, longitude: 0, latitude: 0.2)
        a.ev = 2
        var b = a
        b.ev = 6
        b.longitude = 1
        let mid = LightSource.interpolate(a, b, 0.5)
        XCTAssertEqual(mid.ev, 4, accuracy: 1e-9)
        XCTAssertEqual(mid.longitude, 0.5, accuracy: 1e-9)
        XCTAssertEqual(mid.kind, .sun)
    }

    func testTracksAreCodable() throws {
        var track = Track<LightSource>()
        track.set(LightSource(kind: .disc, longitude: 0.3, latitude: 0.1), at: 4, easing: .easeOut)
        let data = try JSONEncoder().encode(track)
        XCTAssertEqual(try JSONDecoder().decode(Track<LightSource>.self, from: data), track)
    }

    // MARK: - Effets

    func testLightEffectsAreDeterministicAndBounded() {
        let none = LightEffect()
        XCTAssertEqual(none.evOffset(at: 1.3), 0)
        for kind in [LightEffect.Kind.flicker, .pulse, .blink] {
            let effect = LightEffect(kind: kind, amount: 2, speed: 3, seed: 42)
            for i in 0..<200 {
                let t = Double(i) * 0.037
                let v = effect.evOffset(at: t)
                XCTAssertEqual(v, effect.evOffset(at: t), "\(kind) déterministe")
                XCTAssertLessThanOrEqual(v, 1e-9, "\(kind) n'éclaire jamais plus que la clé")
                XCTAssertGreaterThanOrEqual(v, -2 - 1e-9, "\(kind) reste dans l'amplitude")
            }
        }
        let blink = LightEffect(kind: .blink, amount: 3, speed: 1)
        XCTAssertEqual(blink.evOffset(at: 0.25), 0)
        XCTAssertEqual(blink.evOffset(at: 0.75), -3)
    }

    // MARK: - Soleil

    private func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Double) -> Date {
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.timeZone = TimeZone(identifier: "UTC")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: components)!.addingTimeInterval(hour * 3600)
    }

    func testSunAtEquinoxNoonOnTheEquatorIsOverhead() {
        // Midi solaire à Greenwich le 20 mars ≈ 12 h 07 UTC (équation du temps).
        let r = SolarPosition.compute(latitude: 0, longitude: 0, date: utc(2024, 3, 20, 12 + 7.5 / 60))
        XCTAssertGreaterThan(r.elevation * 180 / .pi, 88.5)
    }

    func testSunInParisAtSummerSolstice() {
        // Paris (48,85° N, 2,35° E), 21 juin, midi solaire ≈ 11 h 53 UTC : hauteur ≈ 64,6°, plein sud.
        let r = SolarPosition.compute(latitude: 48.85, longitude: 2.35, date: utc(2024, 6, 21, 11 + 53.0 / 60))
        XCTAssertEqual(r.elevation * 180 / .pi, 64.6, accuracy: 0.5)
        XCTAssertEqual(r.azimuth * 180 / .pi, 180, accuracy: 3)
        // Le matin, le soleil est à l'est (azimut < 180°) ; la nuit, sous l'horizon.
        let morning = SolarPosition.compute(latitude: 48.85, longitude: 2.35, date: utc(2024, 6, 21, 6))
        XCTAssertLessThan(morning.azimuth * 180 / .pi, 120)
        XCTAssertGreaterThan(morning.elevation, 0)
        let night = SolarPosition.compute(latitude: 48.85, longitude: 2.35, date: utc(2024, 6, 21, 23))
        XCTAssertLessThan(night.elevation, 0)
    }

    func testLightAnglesPutNorthInFront() {
        let south = SolarPosition.Result(elevation: 0.5, azimuth: .pi)
        let east = SolarPosition.Result(elevation: 0.5, azimuth: .pi / 2)
        XCTAssertEqual(abs(SolarPosition.lightAngles(south).longitude), .pi, accuracy: 1e-9)
        XCTAssertEqual(SolarPosition.lightAngles(east).longitude, .pi / 2, accuracy: 1e-9)
        XCTAssertEqual(SolarPosition.lightAngles(east, northOffset: .pi / 2).longitude, .pi, accuracy: 1e-9)
    }

    func testDayCycleKeysCoverTheRange() {
        let cycle = DayCycle(latitude: 45, startHour: 6, endHour: 20)
        var base = LightSource(kind: .sky, longitude: 0, latitude: 0.5)
        base.ev = 0
        let keys = cycle.keys(base: base, frames: 0...47, step: 4)
        XCTAssertEqual(keys.first?.frame, 0)
        XCTAssertEqual(keys.last?.frame, 47)
        XCTAssertEqual(keys.count, 13)
        // Midi plus lumineux que le petit matin, soleil plus chaud près de l'horizon.
        let noon = cycle.sky(base: base, hour: 12)
        let dawn = cycle.sky(base: base, hour: 5)
        XCTAssertGreaterThan(noon.ev, dawn.ev)
        XCTAssertGreaterThan(noon.kelvin, dawn.kelvin)
        XCTAssertGreaterThan(noon.latitude, 0.5)
    }
}
