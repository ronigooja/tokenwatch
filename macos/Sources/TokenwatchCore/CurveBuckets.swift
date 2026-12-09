import Foundation

/// Time resolution of the snapshot curve chart. The server aggregates; the client only sends `queryValue`.
public enum CurveGranularity: String, CaseIterable, Identifiable, Sendable {
    case snapshot, day, week, month

    public var id: Self { self }

    /// `granularity` query value. Nil for `.snapshot`, which is the server default and is not sent.
    public var queryValue: String? {
        self == .snapshot ? nil : rawValue
    }

    /// Length of the default visible window. Months use 365 days for twelve months.
    public var visibleSeconds: TimeInterval {
        switch self {
        case .snapshot, .day: 30 * 86_400
        case .week: 26 * 7 * 86_400
        case .month: 365 * 86_400
        }
    }
}

/// Request parameters derived from the clock.
public enum CurveQuery {
    /// UTC calendar date (`YYYY-MM-DD`) 90 days before `now`, sent as `start` for Snapshot granularity.
    public static func snapshotStart(now: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = calendar.date(byAdding: .day, value: -90, to: now) ?? now
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: start)
    }
}

/// Line breaks for one entity's curve. A new segment starts where the entity has no point in the unit immediately before.
public enum CurveSegments {
    /// `times` are one entity's point times, sorted ascending. Returns a segment number per point, or nil for a Snapshot
    /// point that is not on the snapshot grid (such points are not drawn). Day, week, and month units are calendar units in
    /// the fixed UTC offset `utcOffsetSeconds`, with Monday-start weeks.
    public static func segments(for times: [Date], granularity: CurveGranularity, snapshotTimes: [Date],
                                utcOffsetSeconds: Int) -> [Int?] {
        switch granularity {
        case .snapshot:
            let positions = Dictionary(snapshotTimes.sorted().enumerated().map { ($0.element, $0.offset) },
                                       uniquingKeysWith: { first, _ in first })
            return numbered(times.map { positions[$0] }) { $1 == $0 + 1 }
        case .day, .week, .month:
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = DisplayTimeZone.timeZone(offsetSeconds: utcOffsetSeconds)
            calendar.firstWeekday = 2
            let unit: Calendar.Component = granularity == .day ? .day : granularity == .week ? .weekOfYear : .month
            return numbered(times.map { calendar.dateInterval(of: unit, for: $0) }) { previous, next in
                previous == next || previous.end == next.start
            }
        }
    }

    private static func numbered<Unit>(_ units: [Unit?], continuous: (Unit, Unit) -> Bool) -> [Int?] {
        var segment = 0
        var previous: Unit?
        return units.map { unit in
            guard let unit else { return nil }
            if let previous, !continuous(previous, unit) { segment += 1 }
            previous = unit
            return segment
        }
    }
}
