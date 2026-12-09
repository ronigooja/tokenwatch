import Foundation

/// Time resolution of the snapshot curve chart.
public enum CurveGranularity: String, CaseIterable, Identifiable, Sendable {
    case snapshot, day, week, month

    public var id: Self { self }

    /// Length of the default visible window. Months use 365 days for twelve months.
    public var visibleSeconds: TimeInterval {
        switch self {
        case .snapshot, .day: 30 * 86_400
        case .week: 26 * 7 * 86_400
        case .month: 365 * 86_400
        }
    }
}

/// One plotted value. Points of one entity with the same `segment` are joined by a line.
public struct CurvePlotPoint: Equatable, Sendable {
    public let entityId: String
    public let at: Date
    public let balanceUnit: Double
    public let segment: Int
}

public enum CurveBuckets {
    /// Snapshot keeps every snapshot. Day, week, and month keep each entity's last snapshot value per bucket, placed at the
    /// bucket's last snapshot time. Buckets are calendar days, Monday-start weeks, and calendar months in `timeZone`.
    /// An entity without a point in a bucket starts a new segment; no value is filled in.
    public static func plotPoints(series: [String: [SnapshotCurvePoint]], snapshotTimes: [Date],
                                  granularity: CurveGranularity, timeZone: TimeZone) -> [CurvePlotPoint] {
        guard let unit = granularity.calendarUnit else {
            return snapshotPoints(series: series, snapshotTimes: snapshotTimes)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.firstWeekday = 2
        return bucketedPoints(series: series, snapshotTimes: snapshotTimes, unit: unit, calendar: calendar)
    }

    private static func snapshotPoints(series: [String: [SnapshotCurvePoint]], snapshotTimes: [Date]) -> [CurvePlotPoint] {
        let positions = Dictionary(snapshotTimes.sorted().enumerated().map { ($0.element, $0.offset) },
                                   uniquingKeysWith: { first, _ in first })
        return series.keys.sorted().flatMap { id -> [CurvePlotPoint] in
            var previous: Int?
            var segment = 0
            return (series[id] ?? []).sorted { $0.at < $1.at }.compactMap { point in
                guard let index = positions[point.at] else { return nil }
                if let previous, index != previous + 1 { segment += 1 }
                previous = index
                return CurvePlotPoint(entityId: id, at: point.at, balanceUnit: point.balanceUnit, segment: segment)
            }
        }
    }

    private static func bucketedPoints(series: [String: [SnapshotCurvePoint]], snapshotTimes: [Date],
                                       unit: Calendar.Component, calendar: Calendar) -> [CurvePlotPoint] {
        var lastSnapshot: [Date: Date] = [:]
        for time in snapshotTimes {
            guard let start = calendar.dateInterval(of: unit, for: time)?.start else { continue }
            lastSnapshot[start] = max(lastSnapshot[start] ?? time, time)
        }
        return series.keys.sorted().flatMap { id -> [CurvePlotPoint] in
            var latest: [Date: (interval: DateInterval, point: SnapshotCurvePoint)] = [:]
            for point in (series[id] ?? []).sorted(by: { $0.at < $1.at }) {
                guard let interval = calendar.dateInterval(of: unit, for: point.at) else { continue }
                latest[interval.start] = (interval, point)
            }
            var previousEnd: Date?
            var segment = 0
            return latest.keys.sorted().compactMap { start -> CurvePlotPoint? in
                guard let entry = latest[start] else { return nil }
                if let previousEnd, previousEnd != start { segment += 1 }
                previousEnd = entry.interval.end
                return CurvePlotPoint(entityId: id, at: lastSnapshot[start] ?? entry.point.at,
                                      balanceUnit: entry.point.balanceUnit, segment: segment)
            }
        }
    }
}

private extension CurveGranularity {
    var calendarUnit: Calendar.Component? {
        switch self {
        case .snapshot: nil
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        }
    }
}
