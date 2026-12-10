import Foundation

public enum CurveOutliers {
    /// Entities to hide by default because their maximum is far above the rest.
    /// Walks from the largest maximum down: an entity is hidden while it is more than `ratio` times the next remaining
    /// maximum. Non-positive maxima are ignored, and at least one entity always stays visible.
    public static func hiddenIds(maxByEntity: [String: Double], ratio: Double) -> Set<String> {
        let ranked = maxByEntity
            .filter { $0.value > 0 }
            .sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        var hidden: Set<String> = []
        var index = 0
        while index + 1 < ranked.count, ranked[index].value > ratio * ranked[index + 1].value {
            hidden.insert(ranked[index].key)
            index += 1
        }
        return hidden
    }
}
