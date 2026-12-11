import Foundation

/// Starting values for a new rule opened from another screen. The user can edit every field before saving.
public struct RulePreset: Equatable, Sendable {
    public let name: String
    public let source: RuleSource
    public let coinIds: [String]
    public let entityIds: [String]

    /// A balance_diff rule for one entity on the given coin IDs. Nil when no coin ID is known, so callers never guess a coin.
    public static func balanceDiff(coinIds: [String], entityId: String, coinSymbol: String, entityName: String?) -> RulePreset? {
        guard !coinIds.isEmpty else { return nil }
        return RulePreset(name: "\(coinSymbol) \(entityName ?? entityId)", source: .balanceDiff,
                          coinIds: coinIds, entityIds: [entityId])
    }
}
