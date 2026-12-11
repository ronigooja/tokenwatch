import Foundation

/// Resolves coin text typed into a coin filter. Empty text means no filter; `unresolved` means the text names no single coin.
public enum CoinResolution: Equatable, Sendable {
    case empty
    case resolved(String)
    case unresolved

    public var coinId: String? {
        if case .resolved(let id) = self { return id }
        return nil
    }

    public var isUnresolved: Bool { self == .unresolved }

    public static func label(_ coin: Coin) -> String { "\(coin.symbol) · \(coin.id)" }

    /// Coin IDs whose Arkham pricing ID equals a snapshot coin ID, in catalog order. Empty when none match.
    public static func coinIds(pricingId: String, coins: [Coin]) -> [String] {
        coins.filter { $0.pricingId == pricingId }.map(\.id)
    }

    /// Matches an exact id or label first, then a symbol that names exactly one coin (case-insensitive).
    public static func resolve(text: String, coins: [Coin]) -> CoinResolution {
        let query = text.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return .empty }
        if let coin = coins.first(where: { $0.id == query || label($0) == query }) { return .resolved(coin.id) }
        let bySymbol = coins.filter { $0.symbol.caseInsensitiveCompare(query) == .orderedSame }
        return bySymbol.count == 1 ? .resolved(bySymbol[0].id) : .unresolved
    }
}
