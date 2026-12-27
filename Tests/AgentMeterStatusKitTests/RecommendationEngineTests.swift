import XCTest
import AgentMeterStatusKit

final class RecommendationEngineTests: XCTestCase {
    private func fixture() throws -> StatusSnapshot {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "schema-v1-recommendations", withExtension: "json"))
        return try StatusJSON.decode(Data(contentsOf: url))
    }

    func testSchemaOneAndPublicReportMatchSyntheticDecisionInputs() throws {
        let snapshot = try fixture()
        XCTAssertEqual(try StatusJSON.decode(StatusJSON.encode(snapshot)), snapshot)
        let now = snapshot.generatedAt
        let report = RecommendationEngine.evaluate(snapshot, at: now)
        XCTAssertEqual(report.recommendationVersion, 1)
        XCTAssertTrue(report.advisory)
        XCTAssertEqual(report.decision, "recommend")
        XCTAssertEqual(report.ranked.map(\.poolKey), [
            "\(snapshot.providers[2].id)/shared", "antigravity/gemini", "codex/shared"
        ])
        let spare = report.ranked[0]
        XCTAssertEqual(spare.earliestResetAt, now.addingTimeInterval(300))
        XCTAssertEqual(spare.remainingPercent, 8)
        XCTAssertEqual(spare.limitingWindow, "weekly")
        XCTAssertEqual(spare.windows.map(\.remainingPercent), [95, 8])
        let codex = report.ranked[2]
        XCTAssertEqual(codex.providerIds, Array(snapshot.providers.prefix(2).map(\.id)))
        XCTAssertEqual(codex.reasonCodes, ["included_quota", "grouped_profiles"])
        XCTAssertEqual(codex.validUntil, now.addingTimeInterval(240))
        XCTAssertEqual(codex.resources.first?.unit, "codex_credit")
        XCTAssertEqual(report.ranked[1].resources.first?.amount, 0)
        XCTAssertEqual(report.metered.map(\.poolKey), ["openrouter/wallet"])
        XCTAssertEqual(report.metered.first?.resources.first?.amount, 12)
        XCTAssertEqual(report.excluded.map(\.poolKey), ["antigravity/thirdParty", "claude/shared"])
        XCTAssertEqual(report.excluded.map(\.reasonCodes), [["exhausted"], ["stale_observation"]])
        var reversed = snapshot
        reversed.providers.reverse()
        XCTAssertEqual(RecommendationEngine.evaluate(reversed, at: now), report)
    }

    func testNewestWholeReadingWinsAndAliasesExpireIndependently() throws {
        var snapshot = try fixture()
        snapshot.providers = Array(snapshot.providers.prefix(2))
        let now = snapshot.generatedAt
        func evaluate(_ seconds: Double = 0) -> RecommendationReport {
            RecommendationEngine.evaluate(snapshot, at: now.addingTimeInterval(seconds))
        }
        let alias = snapshot.providers[1].id
        snapshot.providers[1].windows[1].usedPercent = 100
        XCTAssertEqual(evaluate().excluded.first?.reasonCodes.first, "conflicting_observations")
        snapshot.providers[1].asOf = now
        XCTAssertEqual(evaluate().decision, "defer")
        XCTAssertEqual(evaluate().excluded.first?.providerIds, [alias, "codex"])
        XCTAssertEqual(evaluate().excluded.first?.remainingPercent, 0)
        snapshot.providers[1].windows[1].resetsAt = nil
        XCTAssertEqual(evaluate().decision, "defer")
        snapshot.providers[1].windows = snapshot.providers[0].windows
        snapshot.providers[0].codexIdentity?.expiresAt = now.addingTimeInterval(5)
        XCTAssertEqual(evaluate().ranked.first?.providerId, alias)
        XCTAssertEqual(evaluate().ranked.first?.validUntil, now.addingTimeInterval(5))
        XCTAssertEqual(evaluate(5).ranked.first?.providerIds, [alias])
        XCTAssertEqual(evaluate(5).excluded.first?.reasonCodes, ["unverified_identity"])
        snapshot.providers[0].state = "stale"
        XCTAssertEqual(evaluate().ranked.first?.providerIds, [alias])
        snapshot.providers[0].state = "ready"
        snapshot.providers[0].windows[0].resetsAt = now
        XCTAssertEqual(evaluate().ranked.first?.providerIds, [alias])
        snapshot.providers[0].asOf = now.addingTimeInterval(-300)
        XCTAssertEqual(evaluate().ranked.first?.providerIds, [alias])
        snapshot.providers[1].codexIdentity = nil
        snapshot.providers[1].accountEmail = "saved@example.test"
        XCTAssertEqual(evaluate().decision, "defer")
    }

    func testNoPromotionFromClockSnapshotRewriteOrCredits() throws {
        var snapshot = try fixture()
        let now = snapshot.generatedAt
        let later = now.addingTimeInterval(240)
        snapshot.generatedAt = later
        let expired = RecommendationEngine.evaluate(snapshot, at: later)
        XCTAssertTrue(expired.ranked.isEmpty)
        XCTAssertTrue(expired.metered.isEmpty)
        XCTAssertEqual(expired.decision, "defer")
        XCTAssertTrue(RecommendationEngine.evaluate(snapshot, at: now).ranked.isEmpty)
        snapshot.generatedAt = now
        snapshot.providers = [snapshot.providers[3]]
        snapshot.providers[0].antigravityCredits?.remainingCredits = 900
        snapshot.providers[0].windows[0].resetsAt = now
        let passed = RecommendationEngine.evaluate(snapshot, at: now)
        XCTAssertEqual(passed.decision, "defer")
        XCTAssertEqual(passed.excluded.map(\.reasonCodes), [["reset_passed"], ["exhausted"]])
        snapshot.providers[0].windows[0].resetsAt = now.addingTimeInterval(4)
        snapshot.providers[0].antigravityCredits?.asOf = now.addingTimeInterval(-299)
        let fresh = RecommendationEngine.evaluate(snapshot, at: now)
        XCTAssertEqual(fresh.ranked.first?.validUntil, now.addingTimeInterval(4))
        XCTAssertEqual(fresh.ranked.first?.resources.first?.validUntil, now.addingTimeInterval(1))
        XCTAssertEqual(RecommendationEngine.evaluate(snapshot, at: now.addingTimeInterval(1)).ranked.first?.resources, [])
        XCTAssertEqual(RecommendationEngine.evaluate(snapshot, at: now.addingTimeInterval(4)).decision, "defer")
    }

    func testWalletRequiresExplicitAvailableAccountDollarsAndNeverRecommendsAlone() throws {
        var snapshot = try fixture()
        snapshot.providers = [try XCTUnwrap(snapshot.providers.last)]
        func evaluate() -> RecommendationReport {
            RecommendationEngine.evaluate(snapshot, at: snapshot.generatedAt)
        }
        XCTAssertEqual(evaluate().decision, "defer")
        XCTAssertEqual(evaluate().metered.first?.resources.first?.scope, "account")
        for (kind, unit, scope, reason) in [
            ("spent", "USD", "account", "spend_only"), ("remaining", "USD", "key", "key_cap"),
            ("remaining", "CNY", "account", "unsupported_balance"),
            ("remaining", nil, nil, "unsupported_balance")
        ] {
            snapshot.providers[0].balance = .init(amount: 12, currency: "$", kind: kind, unit: unit, scope: scope)
            XCTAssertTrue(evaluate().metered.isEmpty)
            XCTAssertEqual(evaluate().excluded.first?.reasonCodes, [reason])
        }
        snapshot.providers[0].balance = .init(amount: 0, currency: "$", kind: "remaining", unit: "USD", scope: "account")
        XCTAssertEqual(evaluate().excluded.first?.resources.first?.amount, 0)
        for invalid in [-1.0, .infinity, .nan] {
            snapshot.providers[0].balance?.amount = invalid
            XCTAssertTrue(evaluate().metered.isEmpty)
        }
    }

    func testLabelsLegacyMetadataAndPrivateStringsCannotEnableOrLeakIntoReport() throws {
        var snapshot = try fixture()
        let secret = "private@example.test"
        for index in snapshot.providers.indices {
            snapshot.providers[index].displayName = secret
            snapshot.providers[index].accountEmail = secret
            snapshot.providers[index].planType = secret
            snapshot.providers[index].error = "/path/" + secret
            if !snapshot.providers[index].windows.isEmpty {
                snapshot.providers[index].windows[0].label = secret
                snapshot.providers[index].windows[0].pace = secret
            }
        }
        snapshot.providers[0].codexIdentity?.groupId = secret
        snapshot.providers[1].codexIdentity = nil
        snapshot.providers[2].windows[0].pool = nil
        snapshot.providers.append(.init(id: "codex:" + secret, displayName: secret, state: "ready"))
        let report = RecommendationEngine.evaluate(snapshot, at: snapshot.generatedAt)
        XCTAssertEqual(report.ranked.map(\.poolKey), ["antigravity/gemini"])
        let encoded = try StatusJSON.makeEncoder().encode(report)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(secret))
        XCTAssertEqual(try StatusJSON.makeDecoder().decode(RecommendationReport.self, from: encoded), report)
        let url = try XCTUnwrap(Bundle.module.url(forResource: "schema-v1-minimal", withExtension: "json"))
        let legacy = try StatusJSON.decode(Data(contentsOf: url))
        XCTAssertEqual(RecommendationEngine.evaluate(legacy, at: legacy.generatedAt).decision, "defer")
    }
}
