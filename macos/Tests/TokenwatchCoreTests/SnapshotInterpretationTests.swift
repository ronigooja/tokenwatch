import Foundation
import XCTest
@testable import TokenwatchCore

final class SnapshotInterpretationTests: XCTestCase {
    private func detail(_ id: Int, at seconds: TimeInterval, lookback: Lookback = .week, truncated: Bool = false,
                        rows: [SnapshotRow]) -> SnapshotDetail {
        SnapshotDetail(id: id, createdAt: Date(timeIntervalSince1970: seconds), lookback: lookback,
                       pricingIds: nil, truncated: truncated, rows: rows)
    }

    private func row(_ id: String, name: String? = nil, units: Double?, usd: Double? = nil,
                     prevUnits: Double? = nil, prevUSD: Double? = nil) -> SnapshotRow {
        SnapshotRow(entityId: id, entityName: name, entityType: nil, balanceUnit: units, balanceUsd: usd,
                    prevBalanceUnit: prevUnits, prevBalanceUsd: prevUSD, tokenBalances: nil)
    }

    private func snapshot(_ id: Int, at seconds: TimeInterval, lookback: Lookback = .week,
                          truncated: Bool = false) -> Snapshot {
        Snapshot(id: id, createdAt: Date(timeIntervalSince1970: seconds), lookback: lookback,
                 pricingIds: nil, truncated: truncated)
    }

    func testNullPreviousValuesRemainUnknown() throws {
        let json = #"{"entity_id":"x","entity_name":null,"entity_type":null,"balance_unit":3,"balance_usd":5,"prev_balance_unit":null,"prev_balance_usd":null,"token_balances":null}"#
        let decoded = try APIClient.decoder().decode(SnapshotRow.self, from: Data(json.utf8))
        XCTAssertNil(decoded.prevBalanceUnit)
        XCTAssertNil(decoded.prevBalanceUsd)
        XCTAssertNil(decoded.tokenBalances)
        XCTAssertNil(decoded.changeUSD)
        let zero = row("zero", units: 3, usd: 5, prevUnits: 0, prevUSD: 0)
        for ascending in [true, false] {
            XCTAssertEqual(SnapshotSort.rows([decoded, zero], .init(field: .previousUSD, ascending: ascending)).map(\.id), ["zero", "x"])
            XCTAssertEqual(SnapshotSort.rows([decoded, zero], .init(field: .changeUSD, ascending: ascending)).map(\.id), ["zero", "x"])
        }
    }

    // MARK: Coin index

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

    func testCoinCountSortIsNumericAndDescendingKeepsTieBreak() {
        let coins = [
            SnapshotCoin(id: "c", symbol: "C", lastCapturedAt: nil, snapshotCount: 2),
            SnapshotCoin(id: "a", symbol: "A", lastCapturedAt: nil, snapshotCount: 10),
            SnapshotCoin(id: "b", symbol: "B", lastCapturedAt: nil, snapshotCount: 10),
        ]
        let sort = SnapshotSortState(field: SnapshotCoinSort.snapshotCount, ascending: false)
        // 10 sorts above 2 (numeric, not text); equal counts break by ascending ID.
        XCTAssertEqual(SnapshotCoinIndex.matching(coins, query: "", sort: sort).map(\.id), ["a", "b", "c"])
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

    func testSortSelectionFlipsActiveColumnAndStartsOtherColumnsAscending() {
        let state = SnapshotSortState(field: SnapshotCoinSort.symbol)
        XCTAssertEqual(state.selecting(.symbol), SnapshotSortState(field: .symbol, ascending: false))
        XCTAssertEqual(state.selecting(.snapshotCount), SnapshotSortState(field: .snapshotCount, ascending: true))
    }

    // MARK: History

    func testHistoryLookbackSortsByWindowLengthNotText() {
        let rows = [
            snapshot(1, at: 1000, lookback: .week),
            snapshot(2, at: 2000, lookback: .fortnight),
            snapshot(3, at: 3000, lookback: .month),
        ]
        let sorted = SnapshotSort.history(rows, .init(field: .lookback))
        XCTAssertEqual(sorted.map(\.lookback), [.week, .fortnight, .month])
    }

    func testHistoryCapturedSortIsChronologicalWithIDTieBreak() {
        let rows = [snapshot(9, at: 1000), snapshot(3, at: 1000), snapshot(5, at: 2000)]
        let ascending = SnapshotSort.history(rows, .init(field: .captured))
        XCTAssertEqual(ascending.map(\.id), [3, 9, 5])
        let descending = SnapshotSort.history(rows, .init(field: .captured, ascending: false))
        XCTAssertEqual(descending.map(\.id), [5, 3, 9])
    }

    // MARK: Entity rows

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

    // MARK: History paging cap

    func testCapIndicatorOnlyAtFullPage() {
        XCTAssertFalse(SnapshotHistory.isCapped(count: 49))
        XCTAssertTrue(SnapshotHistory.isCapped(count: 50))
        XCTAssertEqual(SnapshotHistory.pageLimit, 50)
    }

    // MARK: Comparison

    func testComparisonColumnsAreChronologicalWithStableTieBreak() {
        let late = detail(9, at: 2000, rows: [row("e1", units: 1)])
        let tieHigh = detail(8, at: 1000, rows: [row("e1", units: 2)])
        let tieLow = detail(3, at: 1000, rows: [row("e1", units: 3)])
        let comparison = SnapshotComparison([late, tieHigh, tieLow])
        XCTAssertEqual(comparison.columns.map(\.id), [3, 8, 9])
    }

    func testMissingEntityIsNotZeroAndMissingAmountIsDistinct() {
        let first = detail(1, at: 1000, rows: [row("a", name: "Alpha", units: 5, usd: 10), row("b", units: nil)])
        let second = detail(2, at: 2000, rows: [row("b", units: 0, usd: 0)])
        let comparison = SnapshotComparison([second, first])
        let alpha = comparison.rows.first { $0.entityId == "a" }
        XCTAssertEqual(alpha?.cells, [.returned(units: 5, usd: 10), .notReturned])
        let beta = comparison.rows.first { $0.entityId == "b" }
        XCTAssertEqual(beta?.cells, [.returned(units: nil, usd: nil), .returned(units: 0, usd: 0)])
    }

    func testRowsAreUnionOfEntitiesAndUnchangedRowsStay() {
        let first = detail(1, at: 1000, rows: [row("a", units: 1), row("c", units: 7)])
        let second = detail(2, at: 2000, rows: [row("a", units: 1), row("b", units: 2)])
        let comparison = SnapshotComparison([first, second])
        XCTAssertEqual(Set(comparison.rows.map(\.entityId)), ["a", "b", "c"])
        let unchanged = comparison.rows.first { $0.entityId == "a" }
        XCTAssertEqual(unchanged?.cells, [.returned(units: 1, usd: nil), .returned(units: 1, usd: nil)])
    }

    func testRowOrderIsDeterministicWithNamedFirst() {
        let snapshot = detail(1, at: 1000, rows: [
            row("z", units: 1), row("m", name: "beta", units: 1), row("y", name: "Alpha", units: 1), row("x", units: 1),
        ])
        let comparison = SnapshotComparison([snapshot])
        XCTAssertEqual(comparison.rows.map(\.entityId), ["y", "m", "x", "z"])
    }

    func testDuplicateEntityInOneSnapshotKeepsFirstRow() {
        let snapshot = detail(1, at: 1000, rows: [row("a", units: 1), row("a", units: 99)])
        let comparison = SnapshotComparison([snapshot])
        XCTAssertEqual(comparison.rows.first?.cells, [.returned(units: 1, usd: nil)])
    }

    func testIntervalAndTruncationContext() {
        let mixed = SnapshotComparison([
            detail(1, at: 1000, lookback: .week, rows: []),
            detail(2, at: 2000, lookback: .month, truncated: true, rows: []),
        ])
        XCTAssertTrue(mixed.lookbacksDiffer)
        XCTAssertTrue(mixed.hasTruncatedColumn)
        let same = SnapshotComparison([detail(1, at: 1000, rows: []), detail(2, at: 2000, rows: [])])
        XCTAssertFalse(same.lookbacksDiffer)
        XCTAssertFalse(same.hasTruncatedColumn)
    }

    func testBoundedConcurrencyNeverExceedsLimitAndKeepsOrder() async throws {
        let counter = InFlightCounter()
        let inputs = Array(0..<20)
        let output = try await BoundedConcurrency.map(inputs, limit: 4) { value -> Int in
            await counter.enter()
            try await Task.sleep(nanoseconds: 1_000_000)
            await counter.leave()
            return value * 2
        }
        XCTAssertEqual(output, inputs.map { $0 * 2 })
        let peak = await counter.peak
        XCTAssertLessThanOrEqual(peak, 4)
    }
}

private actor InFlightCounter {
    private(set) var peak = 0
    private var current = 0

    func enter() {
        current += 1
        peak = max(peak, current)
    }

    func leave() { current -= 1 }
}
