import Foundation
import XCTest
@testable import PRCore

final class PerformanceLogTests: XCTestCase {
    func testStatisticsAndHitches() {
        var log = PerformanceLog(hitchThreshold: 20, window: 100)
        for i in 0..<99 {
            log.record(.init(time: Double(i) / 120, interval: 8.3, cpu: 3), activity: "Trait")
        }
        log.record(.init(time: 1, interval: 50, cpu: 30), activity: "Lecture", memoryMB: 512)
        XCTAssertEqual(log.frames.count, 100)
        XCTAssertEqual(log.hitches.count, 1)
        XCTAssertEqual(log.hitches.first?.activity, "Lecture")
        XCTAssertEqual(log.peakMemoryMB, 512)
        XCTAssertEqual(log.hitchRate, 0.01, accuracy: 1e-9)
        XCTAssertEqual(log.worstInterval, 50)
        XCTAssertEqual(log.intervalPercentile(50), 8.3, accuracy: 1e-9)
        XCTAssertEqual(log.fps, 1000 / ((99 * 8.3 + 50) / 100), accuracy: 1e-6)
        XCTAssertEqual(log.worstActivities.first?.activity, "Lecture")

        // Fenêtre glissante : les anciennes images sortent, les saccades restent dans le journal.
        for i in 0..<100 { log.record(.init(time: 2 + Double(i), interval: 8, cpu: 2), activity: "Repos") }
        XCTAssertEqual(log.frames.count, 100)
        XCTAssertEqual(log.hitches.count, 1)
    }

    func testLateGPUTimeIsAttachedToItsFrame() {
        var log = PerformanceLog()
        log.record(.init(time: 0.5, interval: 8, cpu: 2), activity: "Repos")
        log.setGPU(4, forFrameAt: 0.5)
        XCTAssertEqual(log.averageGPU, 4)
        log.setGPU(40, forFrameAt: 0.5)
        XCTAssertEqual(log.hitches.last?.activity, "GPU")
        log.setGPU(1, forFrameAt: 99) // image inconnue : ignorée
        XCTAssertEqual(log.frames.count, 1)
    }

    func testReportIsValidJSON() throws {
        var log = PerformanceLog()
        log.record(.init(time: 0, interval: 30, cpu: 25), activity: "Export")
        log.recordInputLatency(12)
        let data = log.reportJSON(device: "test", context: ["calques": "3"])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(PerformanceLog.Report.self, from: data)
        XCTAssertEqual(report.device, "test")
        XCTAssertEqual(report.hitches.count, 1)
        XCTAssertEqual(report.context["calques"], "3")
        XCTAssertEqual(report.averageInputLatency, 12)
    }

    func testAdaptiveQualityHasHysteresis() {
        var quality = AdaptiveQuality(budget: 8.3)
        XCTAssertFalse(quality.observe(frameMilliseconds: 20, interacting: true))
        XCTAssertFalse(quality.observe(frameMilliseconds: 20, interacting: true))
        XCTAssertTrue(quality.observe(frameMilliseconds: 20, interacting: true))
        XCTAssertTrue(quality.reduced)
        // Une image rapide ne suffit pas à revenir.
        XCTAssertFalse(quality.observe(frameMilliseconds: 2, interacting: true))
        XCTAssertTrue(quality.reduced)
        for _ in 0..<28 { _ = quality.observe(frameMilliseconds: 2, interacting: true) }
        XCTAssertTrue(quality.reduced)
        XCTAssertTrue(quality.observe(frameMilliseconds: 2, interacting: true))
        XCTAssertFalse(quality.reduced)
        // Hors geste : pleine qualité tout de suite.
        for _ in 0..<3 { _ = quality.observe(frameMilliseconds: 20, interacting: true) }
        XCTAssertTrue(quality.observe(frameMilliseconds: 20, interacting: false))
        XCTAssertFalse(quality.reduced)
    }
}
