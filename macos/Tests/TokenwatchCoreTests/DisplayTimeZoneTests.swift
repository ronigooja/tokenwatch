import Foundation
import XCTest
@testable import TokenwatchCore

final class DisplayTimeZoneTests: XCTestCase {
    func testDefaultIsUTCPlusEight() {
        XCTAssertEqual(DisplayTimeZone.defaultOffsetSeconds, 28_800)
        XCTAssertEqual(DisplayTimeZone.label(offsetSeconds: DisplayTimeZone.defaultOffsetSeconds), "UTC+8")
        XCTAssertEqual(DisplayTimeZone.timeZone(offsetSeconds: DisplayTimeZone.defaultOffsetSeconds).secondsFromGMT(), 28_800)
    }

    func testOffersWholeHoursFromMinusTwelveToPlusFourteen() {
        XCTAssertEqual(DisplayTimeZone.offsetSeconds.count, 27)
        XCTAssertEqual(DisplayTimeZone.offsetSeconds.first, -12 * 3_600)
        XCTAssertEqual(DisplayTimeZone.offsetSeconds.last, 14 * 3_600)
        XCTAssertEqual(DisplayTimeZone.offsetSeconds, DisplayTimeZone.offsetSeconds.sorted())
    }

    func testLabels() {
        XCTAssertEqual(DisplayTimeZone.label(offsetSeconds: 0), "UTC")
        XCTAssertEqual(DisplayTimeZone.label(offsetSeconds: -12 * 3_600), "UTC-12")
        XCTAssertEqual(DisplayTimeZone.label(offsetSeconds: 14 * 3_600), "UTC+14")
    }

    func testTimeZoneMatchesOffsetForEveryOption() {
        for seconds in DisplayTimeZone.offsetSeconds {
            XCTAssertEqual(DisplayTimeZone.timeZone(offsetSeconds: seconds).secondsFromGMT(), seconds)
        }
    }

    func testDateTimeStyleCarriesTimeZone() {
        let style = DisplayTimeZone.dateTimeStyle(offsetSeconds: -5 * 3_600)
        XCTAssertEqual(style.timeZone.secondsFromGMT(), -5 * 3_600)
    }

    func testDateTimeStyleRendersInSelectedOffset() {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let utc = date.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: 0))
        let plusEight = date.formatted(DisplayTimeZone.dateTimeStyle(offsetSeconds: 8 * 3_600))
        XCTAssertNotEqual(utc, plusEight)
    }
}
