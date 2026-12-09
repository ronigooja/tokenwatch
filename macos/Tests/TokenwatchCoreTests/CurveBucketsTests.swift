import Foundation
import XCTest
@testable import TokenwatchCore

final class CurveBucketsTests: XCTestCase {
    private let utc = TimeZone(secondsFromGMT: 0)!

    private func at(_ text: String) -> Date {
        ISO8601DateFormatter().date(from: text)!
    }

    private func point(_ id: String, _ text: String, _ value: Double) -> SnapshotCurvePoint {
        SnapshotCurvePoint(at: at(text), entityId: id, entityName: nil, balanceUnit: value)
    }

    private func plot(_ series: [String: [SnapshotCurvePoint]], _ times: [String], _ granularity: CurveGranularity,
                      _ zone: TimeZone) -> [CurvePlotPoint] {
        CurveBuckets.plotPoints(series: series, snapshotTimes: times.map(at), granularity: granularity, timeZone: zone)
    }

    func testVisibleWindows() {
        XCTAssertEqual(CurveGranularity.snapshot.visibleSeconds, 30 * 86_400)
        XCTAssertEqual(CurveGranularity.day.visibleSeconds, 30 * 86_400)
        XCTAssertEqual(CurveGranularity.week.visibleSeconds, 26 * 7 * 86_400)
        XCTAssertEqual(CurveGranularity.month.visibleSeconds, 365 * 86_400)
    }

    func testSnapshotKeepsEverySnapshotAndBreaksOnMissingSnapshot() {
        let times = ["2026-01-05T10:00:00Z", "2026-01-05T11:00:00Z", "2026-01-05T12:00:00Z", "2026-01-05T13:00:00Z"]
        let series = [
            "a": [point("a", times[0], 1), point("a", times[1], 2), point("a", times[3], 4)],
            "b": times.enumerated().map { point("b", $0.element, Double($0.offset)) },
        ]
        let result = plot(series, times, .snapshot, utc)
        XCTAssertEqual(result.filter { $0.entityId == "a" }.map(\.segment), [0, 0, 1])
        XCTAssertEqual(result.filter { $0.entityId == "a" }.map(\.balanceUnit), [1, 2, 4])
        XCTAssertEqual(Set(result.filter { $0.entityId == "b" }.map(\.segment)), [0])
        XCTAssertEqual(result.count, 7)
    }

    func testDayKeepsLastSnapshotValueAndLastSnapshotTime() {
        let times = ["2026-01-05T08:00:00Z", "2026-01-05T20:00:00Z", "2026-01-06T08:00:00Z"]
        let series = ["a": [point("a", times[0], 1), point("a", times[1], 2), point("a", times[2], 3)]]
        let result = plot(series, times, .day, utc)
        XCTAssertEqual(result, [
            CurvePlotPoint(entityId: "a", at: at("2026-01-05T20:00:00Z"), balanceUnit: 2, segment: 0),
            CurvePlotPoint(entityId: "a", at: at("2026-01-06T08:00:00Z"), balanceUnit: 3, segment: 0),
        ])
    }

    func testWeekStartsOnMonday() {
        // 2026-11-30 is a Monday, 2026-12-06 a Sunday, 2026-12-07 the next Monday.
        let times = ["2026-11-30T10:00:00Z", "2026-12-06T20:00:00Z", "2026-12-07T09:00:00Z"]
        let series = ["a": [point("a", times[0], 1), point("a", times[1], 2), point("a", times[2], 3)]]
        let result = plot(series, times, .week, utc)
        XCTAssertEqual(result, [
            CurvePlotPoint(entityId: "a", at: at("2026-12-06T20:00:00Z"), balanceUnit: 2, segment: 0),
            CurvePlotPoint(entityId: "a", at: at("2026-12-07T09:00:00Z"), balanceUnit: 3, segment: 0),
        ])
    }

    func testMonthBuckets() {
        let times = ["2026-01-31T10:00:00Z", "2026-02-01T10:00:00Z", "2026-02-02T10:00:00Z"]
        let series = ["a": [point("a", times[0], 1), point("a", times[1], 2), point("a", times[2], 3)]]
        let result = plot(series, times, .month, utc)
        XCTAssertEqual(result, [
            CurvePlotPoint(entityId: "a", at: at("2026-01-31T10:00:00Z"), balanceUnit: 1, segment: 0),
            CurvePlotPoint(entityId: "a", at: at("2026-02-02T10:00:00Z"), balanceUnit: 3, segment: 0),
        ])
    }

    func testTimeZoneMovesDayBoundary() {
        // 15:30Z is 23:30 on Jan 1 at UTC+8; 16:30Z is 00:30 on Jan 2 at UTC+8. Both fall on Jan 1 in UTC.
        let times = ["2026-01-01T15:30:00Z", "2026-01-01T16:30:00Z"]
        let series = ["a": [point("a", times[0], 1), point("a", times[1], 2)]]
        let sameDay = plot(series, times, .day, utc)
        XCTAssertEqual(sameDay.map(\.balanceUnit), [2])
        let shifted = plot(series, times, .day, TimeZone(secondsFromGMT: 8 * 3_600)!)
        XCTAssertEqual(shifted, [
            CurvePlotPoint(entityId: "a", at: at("2026-01-01T15:30:00Z"), balanceUnit: 1, segment: 0),
            CurvePlotPoint(entityId: "a", at: at("2026-01-01T16:30:00Z"), balanceUnit: 2, segment: 0),
        ])
    }

    func testEntityMissingInBucketBreaksOnlyItsLine() {
        // Jan 6 and Jan 7 have snapshots, but only b has a value there. a must break after Jan 5 and
        // must not be filled in; b stays one unbroken line.
        let times = ["2026-01-05T10:00:00Z", "2026-01-06T10:00:00Z", "2026-01-07T10:00:00Z", "2026-01-08T10:00:00Z"]
        let series = [
            "a": [point("a", times[0], 1), point("a", times[3], 3)],
            "b": times.enumerated().map { point("b", $0.element, Double(10 + $0.offset)) },
        ]
        let result = plot(series, times, .day, utc)
        XCTAssertEqual(result.filter { $0.entityId == "a" }, [
            CurvePlotPoint(entityId: "a", at: at(times[0]), balanceUnit: 1, segment: 0),
            CurvePlotPoint(entityId: "a", at: at(times[3]), balanceUnit: 3, segment: 1),
        ])
        XCTAssertEqual(result.filter { $0.entityId == "b" }.map(\.segment), [0, 0, 0, 0])
        XCTAssertEqual(result.filter { $0.entityId == "b" }.map(\.balanceUnit), [10, 11, 12, 13])
    }
}
