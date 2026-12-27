import XCTest
import AgentMeterStatusKit
@testable import AgentMeter

final class RecommendationParityTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let alias = "codex:00000000-0000-4000-8000-000000000001"

    private func pair(_ pool: UsageWindow.Pool, reset: Double, used: Double = 80) -> [UsageWindow] {
        [
            .init(label: "A", usedPercent: 15, resetsAt: now.addingTimeInterval(reset),
                  windowDuration: 18000, pool: pool),
            .init(label: "B", usedPercent: used, resetsAt: now.addingTimeInterval(12000),
                  windowDuration: 604800, pool: pool)
        ]
    }

    private func snapshot(_ sources: [NextQuota.Source]) throws -> StatusSnapshot {
        let inputs = sources.map {
            StatusSnapshotWriter.ProviderInput(id: $0.id, displayName: $0.name, state: $0.state,
                                              accountEmail: "saved@example.test")
        }
        let written = StatusSnapshotWriter.makeSnapshot(providers: inputs, appVersion: "test", generatedAt: now)
        return try StatusJSON.decode(StatusJSON.encode(written))
    }

    func testStoredRankingMatchesMenuAtAliasExpiryResetAndObservationExpiry() throws {
        var primary = ProviderUsage(planName: nil, windows: pair(.shared, reset: 60), asOf: now.addingTimeInterval(-90))
        primary.codexAccountIdentity = .init(email: "FIRST@example.test", observedAt: now.addingTimeInterval(-290))
        var newer = ProviderUsage(planName: nil, windows: pair(.shared, reset: 180), asOf: now)
        newer.codexAccountIdentity = .init(email: "first@EXAMPLE.test", observedAt: now.addingTimeInterval(-20))
        let claude = pair(.shared, reset: 180) + pair(.opus, reset: 120, used: 100)
        let ag = pair(.gemini, reset: 90) + pair(.thirdParty, reset: 30, used: 100)
        let sources: [NextQuota.Source] = [
            .init(id: alias, name: "Alias", state: .ready(newer)),
            .init(id: "codex", name: "Primary", state: .ready(primary)),
            .init(id: "claude", name: "Claude", state: .ready(.init(planName: nil, windows: claude, asOf: now))),
            .init(id: "antigravity", name: "AG", state: .ready(.init(planName: nil, windows: ag, asOf: now)))
        ]
        let written = try snapshot(sources)
        XCTAssertEqual(written.providers[0].codexIdentity?.groupId, "codex")
        let report = RecommendationEngine.evaluate(written, at: now)
        XCTAssertEqual(report.ranked.map(\.providerId), ["antigravity", "claude", alias])
        XCTAssertEqual(report.ranked[1].reasonCodes, ["included_quota", "excludes_opus"])
        XCTAssertEqual(report.ranked.last?.providerIds, [alias, "codex"])
        XCTAssertEqual(report.ranked.last?.validUntil, now.addingTimeInterval(10))
        for offset in [0, 9, 10, 30, 60, 90, 180, 300] {
            let time = now.addingTimeInterval(Double(offset))
            let menu = NextQuota.rank(sources, at: time)
            let ranked = RecommendationEngine.evaluate(written, at: time).ranked
            XCTAssertEqual(menu.choices.map(\.id), ranked.map { "\($0.providerId)/\($0.pool)" })
            XCTAssertEqual(menu.groupedCodexProfiles, ranked.contains { $0.reasonCodes.contains("grouped_profiles") })
            XCTAssertEqual(menu.choices.map(\.reading.nextReset), ranked.compactMap(\.earliestResetAt))
        }
    }

    func testStoredReadingDoesNotCollapseDistinctSubsecondMeasurementsIntoTie() throws {
        var primary = ProviderUsage(planName: nil, windows: pair(.shared, reset: 60, used: 100),
                                    asOf: now.addingTimeInterval(-0.75))
        primary.codexAccountIdentity = .init(email: "same@example.test", observedAt: now.addingTimeInterval(-0.75))
        var newer = ProviderUsage(planName: nil, windows: pair(.shared, reset: 60.5), asOf: now.addingTimeInterval(-0.25))
        newer.codexAccountIdentity = .init(email: "same@example.test", observedAt: now.addingTimeInterval(-0.25))
        let sources: [NextQuota.Source] = [
            .init(id: "codex", name: "A", state: .ready(primary)), .init(id: alias, name: "B", state: .ready(newer))
        ]
        let written = try snapshot(sources)
        for time in [now, now.addingTimeInterval(60), now.addingTimeInterval(60.5)] {
            XCTAssertEqual(RecommendationEngine.evaluate(written, at: time).ranked.map(\.providerId),
                           NextQuota.rank(sources, at: time).choices.map(\.reading.providerID))
        }
    }

    @MainActor
    func testNewerSyntheticLogCannotRenewCachedCreditsOrIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let day = root.appendingPathComponent("2027/01/15")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let time = ISO8601DateFormatter().string(from: now)
        let log = #"{"timestamp":"\#(time)","rate_limits":{"primary":{"used_percent":23,"window_minutes":300,"resets_at":1800000600}}}"#
        try Data(log.utf8).write(to: day.appendingPathComponent("rollout-fixture.jsonl"))

        let cache = CodexAccountCache()
        let measured = now.addingTimeInterval(-290)
        let credits = CodexCredits(hasCredits: true, unlimited: false, balance: "4.25")
        let limits = CodexRateLimits(primary: nil, secondary: nil, limitId: "codex", planType: nil, credits: credits)
        let reading = CodexAccountReading(email: "sample@example.test", planType: nil, rateLimits: limits)
        cache.finishRead(reading, for: "codex", id: cache.beginRead(for: "codex"), at: measured)
        let usage = try await CodexProvider().fetch(now: now, cache: cache, logReader: .init(sessionsRoot: root)) { _ in
            XCTFail("A cache hit cannot poll the app-server")
            throw CodexAppServerError.codexNotFound
        }
        let written = try snapshot([.init(id: "codex", name: "Primary", state: .ready(usage))])
        let pool = try XCTUnwrap(RecommendationEngine.evaluate(written, at: now).ranked.first)
        XCTAssertEqual(pool.measuredAt, now)
        XCTAssertEqual(pool.resources.first?.measuredAt, measured)
        XCTAssertEqual(pool.validUntil, now.addingTimeInterval(10))
        let expired = RecommendationEngine.evaluate(written, at: now.addingTimeInterval(10))
        XCTAssertEqual(expired.decision, "defer")
        XCTAssertEqual(expired.excluded.first?.resources, [])
    }

    func testCodexCreditMappingPreservesZeroAndUnknown() throws {
        for (raw, expected) in [("0", 0.0), ("12.5", 12.5), ("not numeric", nil), ("-1", nil), ("nan", nil)] {
            let credits = CodexCredits(hasCredits: raw != "0", unlimited: false, balance: raw)
            let limits = CodexRateLimits(primary: .init(usedPercent: 40, windowMinutes: 43200,
                                                         resetsAt: now.addingTimeInterval(600)),
                                         secondary: nil, limitId: "codex", planType: nil, credits: credits)
            let observed = now.addingTimeInterval(-240)
            var usage = CodexAppServerClient.usage(from: .init(email: nil, planType: nil, rateLimits: limits),
                                                  now: observed)
            usage.codexAccountIdentity = .init(email: "sample@example.test", observedAt: observed)
            let written = try snapshot([.init(id: "codex", name: "Primary", state: .ready(usage))])
            let report = RecommendationEngine.evaluate(written, at: now)
            XCTAssertEqual(report.ranked.first?.limitingWindow, "30d")
            XCTAssertEqual(report.ranked.first?.validUntil, now.addingTimeInterval(60))
            XCTAssertEqual(report.ranked.first?.resources.first?.amount, expected.map { Decimal($0) })
            XCTAssertTrue(report.metered.isEmpty)
        }
        let missing = CodexAppServerClient.rateLimitsFromDict(["credits": ["hasCredits": true, "unlimited": false]])
        XCTAssertNil(missing.credits?.balance)
        let unlimited = CodexAppServerClient.rateLimitsFromDict(["credits": ["hasCredits": true, "unlimited": true]])
        let usage = CodexAppServerClient.usage(from: .init(email: nil, planType: nil, rateLimits: unlimited), now: now)
        XCTAssertTrue(usage.codexCredits?.unlimited == true)
        XCTAssertNil(usage.codexCredits?.remainingCredits)
        XCTAssertNil(usage.balance)
    }

    func testAccountDollarsRequireProviderEvidence() throws {
        func evaluate(_ id: String, _ usage: ProviderUsage) throws -> RecommendationReport {
            let written = try snapshot([.init(id: id, name: id, state: .ready(usage))])
            return RecommendationEngine.evaluate(written, at: now)
        }
        let decoder = JSONDecoder()
        let credits = try decoder.decode(OpenRouterProvider.CreditsResponse.self, from: Data(
            #"{"data":{"total_credits":25,"total_usage":12.6}}"#.utf8))
        let wallet = try evaluate("openrouter", OpenRouterProvider.usage(from: credits, now: now))
        XCTAssertEqual(wallet.metered.first?.resources.first?.amount, Decimal(string: "12.4"))
        let key = try decoder.decode(OpenRouterProvider.KeyResponse.self, from: Data(
            #"{"data":{"limit":100,"limit_remaining":80,"usage":20}}"#.utf8))
        let cap = try evaluate("openrouter", OpenRouterProvider.usage(from: key, now: now))
        XCTAssertEqual(cap.excluded.first?.reasonCodes, ["key_cap"])
        for available in [true, false] {
            let deepseek = DeepSeekProvider.BalanceResponse(isAvailable: available, balanceInfos: [
                .init(currency: "USD", totalBalance: "12.50")
            ])
            let deep = try evaluate("deepseek", DeepSeekProvider.usage(from: deepseek, now: now))
            XCTAssertEqual(!deep.metered.isEmpty, available)
            let venice = try decoder.decode(VeniceProvider.BalanceResponse.self, from: Data(
                #"{"canConsume":\#(available),"consumptionCurrency":"USD","balances":{"usd":12}}"#.utf8))
            let result = try evaluate("venice", VeniceProvider.usage(from: venice, now: now))
            XCTAssertEqual(!result.metered.isEmpty, available)
        }
    }
}
