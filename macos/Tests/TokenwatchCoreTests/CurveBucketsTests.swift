import Foundation
import XCTest
@testable import TokenwatchCore

final class CurveBucketsTests: XCTestCase {
    func testVisibleWindows() {
        XCTAssertEqual(CurveGranularity.snapshot.visibleSeconds, 30 * 86_400)
        XCTAssertEqual(CurveGranularity.day.visibleSeconds, 30 * 86_400)
        XCTAssertEqual(CurveGranularity.week.visibleSeconds, 26 * 7 * 86_400)
        XCTAssertEqual(CurveGranularity.month.visibleSeconds, 365 * 86_400)
    }

    func testWindowShorterThanGranularityFillsDataSpan() {
        let now = at("2026-12-06T00:00:00Z")
        let oldest = at("2026-01-01T00:00:00Z")
        let newest = at("2026-01-16T00:00:00Z")
        let window = CurveWindow.make(granularity: .day, times: [newest, oldest], now: now)
        let padding = 15 * 86_400 * 0.03
        XCTAssertEqual(window.length, 15 * 86_400 + 2 * padding, accuracy: 1e-6)
        XCTAssertEqual(window.scrollStart.timeIntervalSince(oldest), -padding, accuracy: 1e-6)
    }

    func testWindowLongerThanGranularityKeepsGranularityLength() {
        let now = at("2026-12-06T00:00:00Z")
        let oldest = at("2026-01-01T00:00:00Z")
        let newest = at("2026-04-01T00:00:00Z")
        let window = CurveWindow.make(granularity: .day, times: [oldest, newest], now: now)
        XCTAssertEqual(window.length, 30 * 86_400, accuracy: 1e-6)
        let padding = 90 * 86_400 * 0.03
        XCTAssertEqual(window.scrollStart.timeIntervalSince(newest), padding - 30 * 86_400, accuracy: 1e-6)
    }

    func testSinglePointUsesMinimumSpan() {
        let point = at("2026-01-16T00:00:00Z")
        let day = CurveWindow.make(granularity: .day, times: [point], now: point)
        XCTAssertEqual(day.length, 86_400 * 1.06, accuracy: 1e-6)
        XCTAssertEqual(day.scrollStart.timeIntervalSince(point), -86_400 * 1.03, accuracy: 1e-6)

        let snapshot = CurveWindow.make(granularity: .snapshot, times: [point], now: point)
        XCTAssertEqual(snapshot.length, 3_600 * 1.06, accuracy: 1e-6)
    }

    func testIdenticalPointsUseMinimumSpan() {
        let point = at("2026-01-16T00:00:00Z")
        let window = CurveWindow.make(granularity: .snapshot, times: [point, point, point], now: point)
        XCTAssertEqual(window.length, 3_600 * 1.06, accuracy: 1e-6)
    }

    func testEmptyUsesFullWindowEndingAtNow() {
        let now = at("2026-12-06T00:00:00Z")
        let window = CurveWindow.make(granularity: .month, times: [], now: now)
        XCTAssertEqual(window.length, 365 * 86_400, accuracy: 1e-6)
        XCTAssertEqual(window.scrollStart.timeIntervalSince(now), -365 * 86_400, accuracy: 1e-6)
    }

    func testQueryValueOmittedForSnapshot() {
        XCTAssertNil(CurveGranularity.snapshot.queryValue)
        XCTAssertEqual(CurveGranularity.day.queryValue, "day")
        XCTAssertEqual(CurveGranularity.week.queryValue, "week")
        XCTAssertEqual(CurveGranularity.month.queryValue, "month")
    }

    func testSnapshotStartIsUTCDateNinetyDaysBefore() {
        let now = ISO8601DateFormatter().date(from: "2026-12-06T23:30:00Z")!
        XCTAssertEqual(CurveQuery.snapshotStart(now: now), "2026-09-07")
    }

    private func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    func testSnapshotSegmentsBreakOnlyWhereGridIsSkipped() {
        let grid = ["2026-01-01T00:00:00Z", "2026-01-01T01:00:00Z", "2026-01-01T02:00:00Z", "2026-01-01T03:00:00Z"].map(at)
        let entity = [grid[0], grid[1], grid[3]]
        XCTAssertEqual(CurveSegments.segments(for: entity, granularity: .snapshot, snapshotTimes: grid, utcOffsetSeconds: 0),
                       [0, 0, 1])
    }

    func testDaySegmentsBreakOnMissingDay() {
        let entity = ["2026-01-05T20:00:00Z", "2026-01-06T08:00:00Z", "2026-01-08T10:00:00Z"].map(at)
        XCTAssertEqual(CurveSegments.segments(for: entity, granularity: .day, snapshotTimes: [], utcOffsetSeconds: 0),
                       [0, 0, 1])
    }

    func testDaySegmentsUseOffsetForDayBoundary() {
        // At UTC, the points are on Jan 1 and Jan 2 (adjacent). At UTC+8 they are Jan 1 23:30 and Jan 3 00:30, so Jan 2 is skipped.
        let entity = ["2026-01-01T15:30:00Z", "2026-01-02T16:30:00Z"].map(at)
        XCTAssertEqual(CurveSegments.segments(for: entity, granularity: .day, snapshotTimes: [], utcOffsetSeconds: 0),
                       [0, 0])
        XCTAssertEqual(CurveSegments.segments(for: entity, granularity: .day, snapshotTimes: [], utcOffsetSeconds: 8 * 3_600),
                       [0, 1])
    }

    func testWeekSegmentsStartMonday() {
        // Monday-start weeks: Sun 2026-11-29 is in the week of Nov 23, and Mon 2026-12-07 starts the week of Dec 7,
        // so the week of Nov 30 is skipped. A Sunday-start week would have made these two weeks adjacent.
        let entity = ["2026-11-29T10:00:00Z", "2026-12-07T10:00:00Z"].map(at)
        XCTAssertEqual(CurveSegments.segments(for: entity, granularity: .week, snapshotTimes: [], utcOffsetSeconds: 0),
                       [0, 1])
    }

    func testMonthSegmentsBreakOnSkippedMonth() {
        let entity = ["2026-01-31T10:00:00Z", "2026-02-01T10:00:00Z", "2026-04-02T10:00:00Z"].map(at)
        XCTAssertEqual(CurveSegments.segments(for: entity, granularity: .month, snapshotTimes: [], utcOffsetSeconds: 0),
                       [0, 0, 1])
    }
}
