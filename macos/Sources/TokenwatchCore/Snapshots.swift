import Foundation

/// Sort state for one table. `Field` is one of the typed sort fields below; the view never compares values itself.
public struct SnapshotSortState<Field: Hashable & Sendable>: Equatable, Sendable {
    public var field: Field
    public var ascending: Bool

    public init(field: Field, ascending: Bool = true) {
        self.field = field
        self.ascending = ascending
    }

    /// Selecting the active column flips its direction; selecting another column sorts it ascending.
    public func selecting(_ next: Field) -> Self {
        next == field ? Self(field: field, ascending: !ascending) : Self(field: next)
    }
}

public enum SnapshotCoinSort: Hashable, Sendable { case symbol, lastCaptured, snapshotCount }
public enum SnapshotHistorySort: Hashable, Sendable { case captured, lookback, coverage }
public enum SnapshotRowSort: Hashable, Sendable { case entity, units, usd, previousUnits, previousUSD, changeUSD }

/// Typed ordering for the snapshot tables.
///
/// A missing key (nil) sorts last in both directions and is never treated as zero. Equal keys, and all missing keys,
/// fall back to an ascending opaque ID, so every order is total and repeatable.
enum SnapshotOrdering {
    static func ordered<T, ID: Comparable, Key: Comparable>(
        _ items: [T], ascending: Bool, id: (T) -> ID, key: (T) -> Key?
    ) -> [T] {
        items.sorted { lhs, rhs in
            switch (key(lhs), key(rhs)) {
            case (nil, nil): return id(lhs) < id(rhs)
            case (nil, _): return false
            case (_, nil): return true
            case let (left?, right?):
                if left == right { return id(lhs) < id(rhs) }
                return ascending ? left < right : right < left
            }
        }
    }
}

/// Filters and orders the coin index. The opaque coin ID is only a tie-breaker; it is never shown or searched.
public enum SnapshotCoinIndex {
    public static func matching(_ coins: [SnapshotCoin], query: String,
                                sort: SnapshotSortState<SnapshotCoinSort> = .init(field: .symbol)) -> [SnapshotCoin] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let visible = coins.filter { text.isEmpty || $0.symbol.lowercased().contains(text) }
        switch sort.field {
        case .symbol:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> String? in coin.symbol.lowercased() })
        case .lastCaptured:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Date? in coin.lastCapturedAt })
        case .snapshotCount:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Int? in coin.snapshotCount })
        }
    }
}

/// Typed ordering for one coin's history and entity rows.
public enum SnapshotSort {
    public static func history(_ rows: [Snapshot], _ sort: SnapshotSortState<SnapshotHistorySort>) -> [Snapshot] {
        switch sort.field {
        case .captured:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.id },
                                            key: { (row: Snapshot) -> Date? in row.createdAt })
        case .lookback:
            // Windows order by length, not by their wire strings ("14d" sorts before "7d" as text).
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.id },
                                            key: { (row: Snapshot) -> Int? in Lookback.allCases.firstIndex(of: row.lookback) })
        case .coverage:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.id },
                                            key: { (row: Snapshot) -> Int? in row.truncated ? 1 : 0 })
        }
    }

    public static func rows(_ rows: [SnapshotRow], _ sort: SnapshotSortState<SnapshotRowSort>) -> [SnapshotRow] {
        switch sort.field {
        case .entity:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.entityId },
                                            key: { (row: SnapshotRow) -> String? in row.entityName?.lowercased() })
        case .units:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.entityId },
                                            key: { (row: SnapshotRow) -> Double? in row.balanceUnit })
        case .usd:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.entityId },
                                            key: { (row: SnapshotRow) -> Double? in row.balanceUsd })
        case .previousUnits:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.entityId },
                                            key: { (row: SnapshotRow) -> Double? in row.prevBalanceUnit })
        case .previousUSD:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.entityId },
                                            key: { (row: SnapshotRow) -> Double? in row.prevBalanceUsd })
        case .changeUSD:
            return SnapshotOrdering.ordered(rows, ascending: sort.ascending, id: { $0.entityId },
                                            key: { (row: SnapshotRow) -> Double? in row.changeUSD })
        }
    }
}

extension SnapshotRow {
    /// Plain difference of the two reported USD values. Nil unless both are reported. Not a percentage.
    public var changeUSD: Double? {
        guard let balanceUsd, let prevBalanceUsd else { return nil }
        return balanceUsd - prevBalanceUsd
    }
}

/// History paging. The server returns newest first; a full page means older snapshots may exist.
public enum SnapshotHistory {
    public static let pageLimit = 50

    public static func isCapped(count: Int) -> Bool { count >= pageLimit }
}

/// Aligns several historical snapshots for side-by-side comparison. Pure data interpretation; performs no requests.
///
/// Columns are chronological (ties broken by snapshot ID). Rows are the union of entities returned by any selected
/// snapshot, and unchanged rows are kept. An entity missing from a snapshot is `.notReturned`, never a zero amount.
public struct SnapshotComparison: Sendable, Equatable {
    public struct Column: Sendable, Equatable, Identifiable {
        /// Internal snapshot ID. Used for identity only; never displayed.
        public let id: Int
        public let createdAt: Date
        public let lookback: Lookback
        public let truncated: Bool
    }

    public enum Cell: Sendable, Equatable {
        /// The entity was not returned by this snapshot. This does not mean a zero balance.
        case notReturned
        /// The entity was returned. A nil amount means the server did not report that amount.
        case returned(units: Double?, usd: Double?)
    }

    public struct Row: Sendable, Equatable, Identifiable {
        /// Internal entity ID. Used for identity only; never displayed.
        public let entityId: String
        public let name: String?
        public let type: String?
        /// Aligned with `SnapshotComparison.columns`.
        public let cells: [Cell]
        public var id: String { entityId }
    }

    public let columns: [Column]
    public let rows: [Row]

    public var lookbacksDiffer: Bool { Set(columns.map(\.lookback)).count > 1 }
    public var hasTruncatedColumn: Bool { columns.contains(where: \.truncated) }

    public init(_ details: [SnapshotDetail]) {
        let sorted = details.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        columns = sorted.map {
            Column(id: $0.id, createdAt: $0.createdAt, lookback: $0.lookback, truncated: $0.truncated)
        }

        // Within one snapshot the first occurrence of an entity wins; later duplicates are ignored.
        var perColumn: [[String: SnapshotRow]] = []
        var labels: [String: (name: String?, type: String?)] = [:]
        for detail in sorted {
            var byEntity: [String: SnapshotRow] = [:]
            for row in detail.rows where byEntity[row.entityId] == nil {
                byEntity[row.entityId] = row
            }
            perColumn.append(byEntity)
            // Labels come from the latest chronological snapshot that reports them.
            for row in detail.rows {
                let current = labels[row.entityId]
                labels[row.entityId] = (row.entityName ?? current?.name, row.entityType ?? current?.type)
            }
        }

        let entityIDs = Set(perColumn.flatMap(\.keys))
        rows = entityIDs.map { entityId in
            let label = labels[entityId]
            let cells: [Cell] = perColumn.map { byEntity in
                guard let row = byEntity[entityId] else { return .notReturned }
                return .returned(units: row.balanceUnit, usd: row.balanceUsd)
            }
            return Row(entityId: entityId, name: label?.name, type: label?.type, cells: cells)
        }
        .sorted { Self.sortKey($0) < Self.sortKey($1) }
    }

    /// Named entities first, alphabetical by name (case-insensitive), then by internal ID as a stable tie-breaker.
    private static func sortKey(_ row: Row) -> (Int, String, String) {
        (row.name == nil ? 1 : 0, row.name?.lowercased() ?? "", row.entityId)
    }
}

/// Runs `work` for each input with at most `limit` requests in flight. Results keep the input order.
public enum BoundedConcurrency {
    public static func map<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], limit: Int, _ work: @escaping @Sendable (Input) async throws -> Output
    ) async throws -> [Output] {
        precondition(limit > 0, "limit must be positive")
        var results = [Output?](repeating: nil, count: inputs.count)
        try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var next = 0
            while next < min(limit, inputs.count) {
                let index = next
                let input = inputs[index]
                group.addTask { (index, try await work(input)) }
                next += 1
            }
            for try await (index, output) in group {
                results[index] = output
                if next < inputs.count {
                    let index = next
                    let input = inputs[index]
                    group.addTask { (index, try await work(input)) }
                    next += 1
                }
            }
        }
        return results.compactMap { $0 }
    }
}
