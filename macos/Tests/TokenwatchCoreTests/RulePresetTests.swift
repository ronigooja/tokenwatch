import Foundation
import XCTest
@testable import TokenwatchCore

final class RulePresetTests: XCTestCase {
    private func coin(_ id: String, _ symbol: String, pricingId: String?) throws -> Coin {
        let pricing = pricingId.map { "\"\($0)\"" } ?? "null"
        let json = #"{"id":"\#(id)","symbol":"\#(symbol)","pricing_id":\#(pricing),"status":"supported","reason":null,"sources":["spot"],"deployments":[],"matched_chains":[]}"#
        return try APIClient.decoder().decode(Coin.self, from: Data(json.utf8))
    }

    func testCoinIDsMatchByPricingID() throws {
        let coins = [
            try coin("alpha:56:0xaa03", "EVAA", pricingId: "evaa-pricing"),
            try coin("spot:BASE:0xbb02", "BREV", pricingId: "brev-pricing"),
            try coin("native:bitcoin", "BTC", pricingId: nil),
            try coin("alpha:1:0xcc01", "EVAA", pricingId: "evaa-pricing"),
        ]

        XCTAssertEqual(CoinResolution.coinIds(pricingId: "evaa-pricing", coins: coins), ["alpha:56:0xaa03", "alpha:1:0xcc01"])
        XCTAssertEqual(CoinResolution.coinIds(pricingId: "brev-pricing", coins: coins), ["spot:BASE:0xbb02"])
    }

    func testCoinIDsAreEmptyWhenNothingMatches() throws {
        let coins = [try coin("native:bitcoin", "BTC", pricingId: nil), try coin("native:x", "X", pricingId: "x")]

        XCTAssertEqual(CoinResolution.coinIds(pricingId: "bitcoin", coins: coins), [])
        XCTAssertEqual(CoinResolution.coinIds(pricingId: "x", coins: []), [])
    }

    func testBalanceDiffPresetNamesRuleFromSymbolAndEntity() {
        let preset = RulePreset.balanceDiff(coinIds: ["alpha:56:0xaa03"], entityId: "kucoin", coinSymbol: "EVAA",
                                            entityName: "KuCoin")

        XCTAssertEqual(preset, RulePreset(name: "EVAA KuCoin", source: .balanceDiff, coinIds: ["alpha:56:0xaa03"],
                                          entityIds: ["kucoin"]))
    }

    func testBalanceDiffPresetFallsBackToEntityIDWithoutName() {
        let preset = RulePreset.balanceDiff(coinIds: ["c"], entityId: "owner_a", coinSymbol: "BTC", entityName: nil)

        XCTAssertEqual(preset?.name, "BTC owner_a")
        XCTAssertEqual(preset?.entityIds, ["owner_a"])
    }

    func testBalanceDiffPresetIsNilWithoutCoinIDs() {
        XCTAssertNil(RulePreset.balanceDiff(coinIds: [], entityId: "kucoin", coinSymbol: "EVAA", entityName: "KuCoin"))
    }
}
