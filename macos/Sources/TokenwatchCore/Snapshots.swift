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

public enum SnapshotCoinSort: Hashable, Sendable {
    case symbol, lastCaptured, holdings, price, change24h, change1d, change3d, change7d
}

/// Compact amounts for the snapshot screens: `K`, `M`, `B`, `T`, `Qa`, `Qi` suffixes with two decimals, always English
/// digits. Values beyond `Qi` stay in `Qi`.
public enum CompactNumber {
    private static let suffixes = ["", "K", "M", "B", "T", "Qa", "Qi"]

    public static func format(_ value: Double, signed: Bool = false) -> String {
        guard value.isFinite else { return "–" }
        var number = abs(value)
        var step = 0
        while number >= 1000 && step < suffixes.count - 1 {
            number /= 1000
            step += 1
        }
        // Rounding can reach the next unit (999.999K prints as 1000.00K); promote it.
        if (number * 100).rounded() / 100 >= 1000 && step < suffixes.count - 1 {
            number /= 1000
            step += 1
        }
        let text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), number) + suffixes[step]
        let negative = value < 0 && text.contains(where: { $0 != "0" && $0 != "." && !$0.isLetter })
        if negative { return "-" + text }
        return signed && value > 0 ? "+" + text : text
    }
}

/// USD spot price for the coin table. Whole-dollar-or-larger values keep cents; smaller values keep four significant
/// digits so tiny prices such as `0.00001234` are not rounded to zero.
public enum SnapshotPrice {
    public static func format(_ value: Double) -> String {
        guard value.isFinite else { return "–" }
        let style = FloatingPointFormatStyle<Double>.Currency(code: "USD")
            .locale(Locale(identifier: "en_US"))
        if value == 0 || value.magnitude >= 1 {
            return value.formatted(style.precision(.fractionLength(2)))
        }
        return value.formatted(style.precision(.significantDigits(1...4)))
    }
}

/// Subtitle for the boost indicator, e.g. "Boosted until <date>, every 1 hr".
public enum SnapshotBoost {
    public static func helpText(until: Date, intervalSeconds: Int, timeZone: TimeZone) -> String {
        let duration = Duration.seconds(intervalSeconds)
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .wide)
                .locale(Locale(identifier: "en_US_POSIX")))
        var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        style.timeZone = timeZone
        return "Boosted until \(until.formatted(style)), every \(duration)"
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
        case .price:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Double? in coin.price })
        case .change24h:
            return SnapshotOrdering.ordered(visible, ascending: sort.ascending, id: { $0.id },
                                            key: { (coin: SnapshotCoin) -> Double? in coin.change24HPercent })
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
