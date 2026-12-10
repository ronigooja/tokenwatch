import XCTest
@testable import TokenwatchCore

final class CurveOutliersTests: XCTestCase {
    func testNoOutlierHidesNothing() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: ["a": 1, "b": 2, "c": 3], ratio: 10)

        XCTAssertEqual(hidden, [])
    }

    func testRatioBoundaryIsNotOutlier() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: ["a": 10, "b": 1], ratio: 10)

        XCTAssertEqual(hidden, [])
    }

    func testOneOutlierIsHidden() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: ["wlfi": 50e9, "a": 1e9, "b": 0.9e9], ratio: 10)

        XCTAssertEqual(hidden, ["wlfi"])
    }

    func testTwoStackedOutliersAreHidden() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: ["a": 1000, "b": 50, "c": 1], ratio: 10)

        XCTAssertEqual(hidden, ["a", "b"])
    }

    func testSingleEntityStaysVisible() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: ["a": 5], ratio: 10)

        XCTAssertEqual(hidden, [])
    }

    func testTopEntityIsHiddenWhenOnlyOneRemainsBelow() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: ["a": 1000, "b": 1], ratio: 10)

        XCTAssertEqual(hidden, ["a"])
    }

    func testAllEqualHidesNothing() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: ["a": 1, "b": 1, "c": 1], ratio: 10)

        XCTAssertEqual(hidden, [])
    }

    func testZerosAndNegativesAreIgnored() {
        XCTAssertEqual(CurveOutliers.hiddenIds(maxByEntity: ["a": 0, "b": 0, "c": 5, "d": 0], ratio: 10), [])
        XCTAssertEqual(CurveOutliers.hiddenIds(maxByEntity: ["a": 100, "b": 0, "c": -4, "d": 1], ratio: 10), ["a"])
    }

    func testEmptyInputHidesNothing() {
        let hidden = CurveOutliers.hiddenIds(maxByEntity: [:], ratio: 10)

        XCTAssertEqual(hidden, [])
    }
}
