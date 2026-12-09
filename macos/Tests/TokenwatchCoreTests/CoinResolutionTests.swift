import Foundation
import XCTest
@testable import TokenwatchCore

final class CoinResolutionTests: XCTestCase {
    private let evaa = "alpha:56:0xaa03"
    private let brevAlpha = "alpha:56:0xbb01"
    private let brevBase = "spot:BASE:0xbb02"

    private func coin(_ id: String, _ symbol: String) throws -> Coin {
        let json = #"{"id":"\#(id)","symbol":"\#(symbol)","pricing_id":null,"status":"supported","reason":null,"sources":["spot"],"deployments":[],"matched_chains":[]}"#
        return try APIClient.decoder().decode(Coin.self, from: Data(json.utf8))
    }

    private func catalog() throws -> [Coin] {
        [try coin(evaa, "EVAA"), try coin(brevAlpha, "BREV"), try coin(brevBase, "BREV")]
    }

    func testExactIDResolves() throws {
        XCTAssertEqual(CoinResolution.resolve(text: evaa, coins: try catalog()), .resolved(evaa))
    }

    func testExactLabelResolves() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "EVAA · \(evaa)", coins: try catalog()), .resolved(evaa))
    }

    func testUniqueSymbolResolvesCaseInsensitively() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "evaa", coins: try catalog()), .resolved(evaa))
    }

    func testIDWithSurroundingWhitespaceResolves() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "  \(evaa) ", coins: try catalog()), .resolved(evaa))
    }

    func testDuplicateSymbolIsUnresolved() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "BREV", coins: try catalog()), .unresolved)
    }

    func testDuplicateSymbolResolvesWhenLabelPicked() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "BREV · \(brevBase)", coins: try catalog()), .resolved(brevBase))
    }

    func testUnknownTextIsUnresolved() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "EVAX", coins: try catalog()), .unresolved)
    }

    func testPartialIDIsUnresolved() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "alpha:56", coins: try catalog()), .unresolved)
    }

    func testEmptyTextIsEmpty() throws {
        XCTAssertEqual(CoinResolution.resolve(text: "", coins: try catalog()), .empty)
        XCTAssertEqual(CoinResolution.resolve(text: "   ", coins: try catalog()), .empty)
    }

    func testEmptyCatalogLeavesTextUnresolved() {
        XCTAssertEqual(CoinResolution.resolve(text: "EVAA", coins: []), .unresolved)
    }

    func testAccessors() {
        XCTAssertEqual(CoinResolution.resolved("x").coinId, "x")
        XCTAssertNil(CoinResolution.unresolved.coinId)
        XCTAssertNil(CoinResolution.empty.coinId)
        XCTAssertTrue(CoinResolution.unresolved.isUnresolved)
        XCTAssertFalse(CoinResolution.empty.isUnresolved)
        XCTAssertFalse(CoinResolution.resolved("x").isUnresolved)
    }
}
