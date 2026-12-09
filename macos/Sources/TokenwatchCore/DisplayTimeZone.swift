import Foundation

/// Fixed UTC offset used for every date and time the client displays. Stored as seconds east of UTC.
public enum DisplayTimeZone {
    public static let storageKey = "displayTimeZoneOffsetSeconds"
    public static let defaultOffsetSeconds = 28_800

    /// Whole-hour offsets offered in Settings, UTC-12 through UTC+14, in ascending order.
    public static let offsetSeconds: [Int] = (-12...14).map { $0 * 3_600 }

    public static func timeZone(offsetSeconds: Int) -> TimeZone {
        TimeZone(secondsFromGMT: offsetSeconds) ?? .gmt
    }

    /// Short label for a whole-hour offset, e.g. "UTC+8", "UTC-12", or "UTC" for zero.
    public static func label(offsetSeconds: Int) -> String {
        let hours = offsetSeconds / 3_600
        if hours == 0 { return "UTC" }
        return hours > 0 ? "UTC+\(hours)" : "UTC\(hours)"
    }

    /// Date and time style rendered in the given offset, using the system locale and date conventions.
    public static func dateTimeStyle(offsetSeconds: Int) -> Date.FormatStyle {
        var style = Date.FormatStyle.dateTime
        style.timeZone = timeZone(offsetSeconds: offsetSeconds)
        return style
    }
}
