import Foundation
import XCTest
@testable import TokenwatchCore

final class SnapshotInterpretationTests: XCTestCase {
    private func row(_ id: String, name: String? = nil, units: Double?, usd: Double? = nil,
                     prevUnits: Double? = nil, prevUSD: Double? = nil) -> SnapshotRow {
        SnapshotRow(entityId: id, entityName: name, entityType: nil, balanceUnit: units, balanceUsd: usd,
                    prevBalanceUnit: prevUnits, prevBalanceUsd: prevUSD)
    }

    func testCompactNumberUsesKMBWithTwoDecimals() {
        XCTAssertEqual(CompactNumber.format(0), "0.00")
        XCTAssertEqual(CompactNumber.format(999.5), "999.50")
        XCTAssertEqual(CompactNumber.format(1_234), "1.23K")
        XCTAssertEqual(CompactNumber.format(1_234_567), "1.23M")
        XCTAssertEqual(CompactNumber.format(2_500_000_000), "2.50B")
        XCTAssertEqual(CompactNumber.format(626_009_665_250_000), "626.01T")
        XCTAssertEqual(CompactNumber.format(3e15), "3.00Qa")
        XCTAssertEqual(CompactNumber.format(4e18), "4.00Qi")
        XCTAssertEqual(CompactNumber.format(4e21), "4000.00Qi")
        XCTAssertEqual(CompactNumber.format(999_999_999_999), "1.00T")
        XCTAssertEqual(CompactNumber.format(.infinity), "–")
        XCTAssertEqual(CompactNumber.format(999_999), "1.00M")
        XCTAssertEqual(CompactNumber.format(-1_500), "-1.50K")
        XCTAssertEqual(CompactNumber.format(1_500, signed: true), "+1.50K")
        XCTAssertEqual(CompactNumber.format(0, signed: true), "0.00")
        XCTAssertEqual(CompactNumber.format(-0.001), "0.00")
        XCTAssertEqual(CompactNumber.format(12.3456, signed: true), "+12.35")
    }

    func testNullPreviousValuesRemainUnknown() throws {
        let json = #"{"entity_id":"x","entity_name":null,"entity_type":null,"balance_unit":3,"balance_usd":5,"prev_balance_unit":null,"prev_balance_usd":null}"#
        let decoded = try APIClient.decoder().decode(SnapshotRow.self, from: Data(json.utf8))
        XCTAssertNil(decoded.prevBalanceUnit)
        XCTAssertNil(decoded.prevBalanceUsd)
        XCTAssertNil(decoded.changeUSD)
        let zero = row("zero", units: 3, usd: 5, prevUnits: 0, prevUSD: 0)
        for ascending in [true, false] {
            XCTAssertEqual(SnapshotSort.rows([decoded, zero], .init(field: .previousUSD, ascending: ascending)).map(\.id), ["zero", "x"])
            XCTAssertEqual(SnapshotSort.rows([decoded, zero], .init(field: .changeUSD, ascending: ascending)).map(\.id), ["zero", "x"])
        }
    }

    func testRowDecodingIgnoresLegacyTokenBalances() throws {
        let json = #"{"entity_id":"x","entity_name":null,"entity_type":null,"balance_unit":3,"balance_usd":5,"prev_balance_unit":null,"prev_balance_usd":null,"token_balances":{"internal_id":"raw-1"}}"#
        let decoded = try APIClient.decoder().decode(SnapshotRow.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.entityId, "x")
        XCTAssertEqual(decoded.balanceUnit, 3)
    }

    func testIndexFiltersBySymbolOnlyAndSortsStably() {
        let coins = [
            SnapshotCoin(id: "z-id", symbol: "ETH", lastCapturedAt: nil, snapshotCount: 0),
            SnapshotCoin(id: "b-id", symbol: "BTC", lastCapturedAt: nil, snapshotCount: 1),
            SnapshotCoin(id: "a-id", symbol: "btc", lastCapturedAt: nil, snapshotCount: 2),
        ]
        XCTAssertEqual(SnapshotCoinIndex.matching(coins, query: "").map(\.id), ["a-id", "b-id", "z-id"])
        XCTAssertEqual(SnapshotCoinIndex.matching(coins, query: " bt ").map(\.id), ["a-id", "b-id"])
        // The opaque pricing ID is not searchable.
        XCTAssertEqual(SnapshotCoinIndex.matching(coins, query: "z-id"), [])
    }

    func testChangeDecodingAndSorting() throws {
        let json = #"[{"id":"a","symbol":"A","last_captured_at":null,"snapshot_count":1,"change_1d_units":12,"change_1d_percent":25},{"id":"b","symbol":"B","last_captured_at":null,"snapshot_count":1,"change_1d_units":null}]"#
        let coins = try APIClient.decoder().decode([SnapshotCoin].self, from: Data(json.utf8))
        XCTAssertEqual(coins[0].change1DUnits, 12)
        XCTAssertEqual(coins[0].change1DPercent, 25)
        XCTAssertNil(coins[1].change1DUnits)
        for ascending in [true, false] {
            XCTAssertEqual(SnapshotCoinIndex.matching(coins, query: "", sort: .init(field: .change1d, ascending: ascending)).map(\.id), ["a", "b"])
        }
    }

    func testChangeColumnsSortByPercentNotUnits() throws {
        let json = #"[{"id":"big","symbol":"BIG","last_captured_at":null,"snapshot_count":1,"change_7d_units":900,"change_7d_percent":1},{"id":"small","symbol":"SMALL","last_captured_at":null,"snapshot_count":1,"change_7d_units":5,"change_7d_percent":50}]"#
        let coins = try APIClient.decoder().decode([SnapshotCoin].self, from: Data(json.utf8))
        let descending = SnapshotCoinIndex.matching(coins, query: "", sort: .init(field: .change7d, ascending: false))
        XCTAssertEqual(descending.map(\.id), ["small", "big"])
    }

    func testCoinLastCapturedSortPutsNeverCapturedLastInBothDirections() {
        let early = Date(timeIntervalSince1970: 1000)
        let late = Date(timeIntervalSince1970: 2000)
        let coins = [
            SnapshotCoin(id: "none", symbol: "N", lastCapturedAt: nil, snapshotCount: 0),
            SnapshotCoin(id: "late", symbol: "L", lastCapturedAt: late, snapshotCount: 1),
            SnapshotCoin(id: "early", symbol: "E", lastCapturedAt: early, snapshotCount: 1),
        ]
        let ascending = SnapshotCoinIndex.matching(coins, query: "", sort: .init(field: .lastCaptured))
        XCTAssertEqual(ascending.map(\.id), ["early", "late", "none"])
        let descending = SnapshotCoinIndex.matching(coins, query: "",
                                                    sort: .init(field: .lastCaptured, ascending: false))
        XCTAssertEqual(descending.map(\.id), ["late", "early", "none"])
    }

    func testPriceFormattingKeepsSignificantDigitsForTinyPrices() {
        XCTAssertEqual(SnapshotPrice.format(0.00001234), "$0.00001234")
        XCTAssertEqual(SnapshotPrice.format(1.5), "$1.50")
        XCTAssertEqual(SnapshotPrice.format(64000.5), "$64,000.50")
        XCTAssertEqual(SnapshotPrice.format(.infinity), "–")
    }

    func testPriceAndChange24hSortPutMissingLastAndNeverTreatAsZero() throws {
        let json = #"[{"id":"zero","symbol":"Z","last_captured_at":null,"snapshot_count":0,"price":0,"change_24h_percent":0},{"id":"missing","symbol":"M","last_captured_at":null,"snapshot_count":0,"price":null,"change_24h_percent":null},{"id":"up","symbol":"U","last_captured_at":null,"snapshot_count":0,"price":2,"change_24h_percent":-3.5}]"#
        let coins = try APIClient.decoder().decode([SnapshotCoin].self, from: Data(json.utf8))
        for ascending in [true, false] {
            let price = SnapshotCoinIndex.matching(coins, query: "", sort: .init(field: .price, ascending: ascending))
            XCTAssertEqual(price.last?.id, "missing")
            let change = SnapshotCoinIndex.matching(coins, query: "", sort: .init(field: .change24h, ascending: ascending))
            XCTAssertEqual(change.last?.id, "missing")
        }
        XCTAssertEqual(SnapshotCoinIndex.matching(coins, query: "", sort: .init(field: .price)).map(\.id), ["zero", "up", "missing"])
        XCTAssertEqual(SnapshotCoinIndex.matching(coins, query: "", sort: .init(field: .change24h)).map(\.id), ["up", "zero", "missing"])
    }

    func testBoostHelpTextNamesEndAndInterval() {
        let until = Date(timeIntervalSince1970: 1_800_000_000)
        let text = SnapshotBoost.helpText(until: until, intervalSeconds: 900, timeZone: DisplayTimeZone.timeZone(offsetSeconds: 28_800))
        XCTAssertTrue(text.hasPrefix("Boosted until "))
        XCTAssertTrue(text.hasSuffix(", every 15 minutes"))
    }

    func testBoostHelpTextUsesGivenTimeZone() {
        let until = Date(timeIntervalSince1970: 1_800_000_000)
        let utc = SnapshotBoost.helpText(until: until, intervalSeconds: 900, timeZone: DisplayTimeZone.timeZone(offsetSeconds: 0))
        let east = SnapshotBoost.helpText(until: until, intervalSeconds: 900, timeZone: DisplayTimeZone.timeZone(offsetSeconds: 14 * 3_600))
        let west = SnapshotBoost.helpText(until: until, intervalSeconds: 900, timeZone: DisplayTimeZone.timeZone(offsetSeconds: -12 * 3_600))
        XCTAssertNotEqual(utc, east)
        XCTAssertNotEqual(utc, west)
        XCTAssertNotEqual(east, west)
        XCTAssertTrue(east.hasSuffix(", every 15 minutes"))
    }

    func testSortSelectionFlipsActiveColumnAndStartsOtherColumnsAscending() {
        let state = SnapshotSortState(field: SnapshotCoinSort.symbol)
        XCTAssertEqual(state.selecting(.symbol), SnapshotSortState(field: .symbol, ascending: false))
        XCTAssertEqual(state.selecting(.change1d), SnapshotSortState(field: .change1d, ascending: true))
    }


    func testRowUnitsAndUSDMissingValuesSortLastAndAreNotZero() {
        let rows = [
            row("zero", units: 0, usd: 0),
            row("missing", units: nil, usd: nil),
            row("big", units: 10, usd: 100),
            row("small", units: 2, usd: 20),
        ]
        XCTAssertEqual(SnapshotSort.rows(rows, .init(field: .units)).map(\.entityId),
                       ["zero", "small", "big", "missing"])
        XCTAssertEqual(SnapshotSort.rows(rows, .init(field: .usd, ascending: false)).map(\.entityId),
                       ["big", "small", "zero", "missing"])
    }

    func testChangeUSDIsDifferenceOnlyWhenBothValuesReported() {
        XCTAssertEqual(row("a", units: 1, usd: 150, prevUSD: 100).changeUSD, 50)
        XCTAssertNil(row("b", units: 1, usd: 150, prevUSD: nil).changeUSD)
        XCTAssertNil(row("c", units: 1, usd: nil, prevUSD: 100).changeUSD)
    }

    func testChangeSortPlacesUnreportedLast() {
        let rows = [
            row("up", units: 1, usd: 150, prevUSD: 100),
            row("unknown", units: 1, usd: 10, prevUSD: nil),
            row("down", units: 1, usd: 50, prevUSD: 100),
        ]
        XCTAssertEqual(SnapshotSort.rows(rows, .init(field: .changeUSD)).map(\.entityId), ["down", "up", "unknown"])
    }

    func testEntityNameSortIsCaseInsensitiveWithIDTieBreak() {
        let rows = [row("b", name: "beta", units: 1), row("a", name: "Alpha", units: 1), row("c", units: 1)]
        XCTAssertEqual(SnapshotSort.rows(rows, .init(field: .entity)).map(\.entityId), ["a", "b", "c"])
    }

}
