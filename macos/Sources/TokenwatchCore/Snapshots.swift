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

public enum SnapshotCoinSort: Hashable, Sendable { case symbol, lastCaptured, holdings, change1d, change3d, change7d }

public enum SnapshotColumnScale: String, Sendable {
    case raw = "", thousand = "K", million = "M", billion = "B"

    private var divisor: Double {
        switch self {
        case .raw: 1
        case .thousand: 1e3
        case .million: 1e6
        case .billion: 1e9
        }
    }

    /// Choose the largest scale no greater than the median absolute finite value, including zeros.
    /// For an even count use the mean of the middle values; missing values are excluded.
    /// Empty columns use raw units. Selection uses unrounded values, so rounding never changes a column's scale.
    public static func select(_ values: [Double?]) -> Self {
        let sorted = values.compactMap { $0 }.filter(\.isFinite).map { abs($0) }.sorted()
        guard !sorted.isEmpty else { return .raw }
        let middle = sorted.count / 2
        let median = sorted.count.isMultiple(of: 2)
            ? sorted[middle - 1] / 2 + sorted[middle] / 2 : sorted[middle]
        switch median {
        case 1e9...: return .billion
        case 1e6...: return .million
        case 1e3...: return .thousand
        default: return .raw
        }
    }

    public var unitLabel: String { self == .raw ? "units" : "\(rawValue) units" }

    public func format(_ value: Double?, signed: Bool = false) -> String {
        guard let value, value.isFinite else { return "–" }
        let number = value / divisor
        let magnitude = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), abs(number))
        if magnitude != "0.00" && number < 0 { return "-" + magnitude }
        if signed && number > 0 && magnitude != "0.00" { return "+" + magnitude }
        return magnitude
    }
}

/// Compact amounts for the snapshot screens: `K`, `M`, `B` suffixes with two decimals, always English digits.
public enum CompactNumber {
    public static func format(_ value: Double, signed: Bool = false) -> String {
        let magnitude = abs(value)
        let scaled: (Double, String) = switch magnitude {
        case 1e9...: (magnitude / 1e9, "B")
        case 1e6...: (magnitude / 1e6, "M")
        case 1e3...: (magnitude / 1e3, "K")
        default: (magnitude, "")
        }
        // Rounding can reach the next unit (999.999k prints as 1000.00k); promote it.
        var (number, suffix) = scaled
        if (number * 100).rounded() / 100 >= 1000, let next = ["": "K", "K": "M", "M": "B"][suffix] {
            number /= 1000
            suffix = next
        }
        let text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), number) + suffix
        let negative = value < 0 && text.contains(where: { $0 != "0" && $0 != "." && !$0.isLetter })
        if negative { return "-" + text }
        return signed && value > 0 ? "+" + text : text
    }
}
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
        case .holdings:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Double? in coin.holdingsUnits })
        case .change1d:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Double? in coin.change1DPercent })
        case .change3d:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Double? in coin.change3DPercent })
        case .change7d:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Double? in coin.change7DPercent })
        }
    }
}

/// Typed ordering for one coin's history and entity rows.
public enum SnapshotSort {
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
