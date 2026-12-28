import AgentMeterCoordinatorKit
import Foundation
import XCTest
@testable import AgentMeterStatusKit

final class RetryGuidanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testMixedRoutesGiveIndependentActionsAndPreserveThePlan() throws {
        let report = report([
            quota("claude", windows: [short(42), weekly(91)]),
            quota("codex", windows: [short(12)]),
            quota("antigravity", age: 300, windows: [short(100, pool: "gemini"), weekly(100, pool: "gemini")]),
            wallet(50),
            .init(id: "cursor", displayName: "unused", state: "ready", asOf: now)
        ])
        let input = try request(
            routes: [route("review", "claude"), route("in-use", "codex"), route("old", "antigravity", "gemini"),
                     route("paid", "openrouter", "wallet"), route("unmapped", "claude", "typo"), route("cursor", "cursor")],
            jobs: [job("queue", ["review", "in-use", "old", "paid", "unmapped", "cursor"])],
            active: [["jobId": "already-started", "routeId": "in-use"]]
        )
        let plan = try WorkloadPlanner.plan(request: input, report: report)
        let wireBefore = try StatusJSON.makeEncoder().encode(plan)
        let result = RetryGuidance.evaluate(plan: plan, report: report, policy: .init())
        XCTAssertEqual(try StatusJSON.makeEncoder().encode(plan), wireBefore)
        XCTAssertEqual(plan.decisions.first?.blocked.map(\.reasonCodes), [
            ["below_reserve"], ["pool_slots_full"], ["stale_observation"],
            ["metered_disabled"], ["unknown_pool"], ["unsupported_provider"]
        ])
        let routes = try XCTUnwrap(result["queue"])
        assertGuidance(routes["review"], [.checkUsageAfterReset], after: now.addingTimeInterval(80_000))
        assertGuidance(routes["in-use"], [.waitForSlot])
        assertGuidance(routes["old"], [.refreshUsage])
        assertGuidance(routes["paid"], [.obtainAuthorization])
        assertGuidance(routes["unmapped"], [.fixBinding])
        assertGuidance(routes["cursor"], [.chooseSupportedRoute])
    }

    func testExhaustionWaitsForAllBlockingWindowsAndKeepsAlternativeTimesSeparate() throws {
        let report = report([
            quota("claude", windows: [short(100, in: 120), weekly(90, in: 900)]),
            quota("codex", windows: [short(100, in: 300.25)])
        ])
        XCTAssertEqual(report.excluded.count, 2)
        let input = try request(routes: [route("a", "claude"), route("b", "codex")], jobs: [job("j", ["a", "b"])])
        let (plan, guidance) = try evaluate(input, report: report)
        XCTAssertEqual(plan.decisions[0].blocked.map(\.reasonCodes), [["exhausted"], ["exhausted"]])
        assertGuidance(guidance["j"]?["a"], [.checkUsageAfterReset], after: now.addingTimeInterval(900))
        assertGuidance(guidance["j"]?["b"], [.checkUsageAfterReset], after: now.addingTimeInterval(301))
        let wire = try StatusJSON.makeEncoder().encode(guidance)
        XCTAssertEqual(try StatusJSON.makeDecoder().decode(RetryGuidance.ByJob.self, from: wire), guidance)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: wire) as? [String: [String: [String: Any]]])
        XCTAssertEqual(json["j"]?["a"]?["actions"] as? [String], ["check_usage_after_reset"])
        XCTAssertEqual(json["j"]?["b"]?["recheckAfter"] as? String, "2027-01-15T08:05:01Z")
    }

    func testEffectiveReserveAndImpossiblePolicy() throws {
        let report = report([quota("claude", windows: [short(91, in: 120), weekly(82, in: 900)])])
        let routes = [route("r", "claude")]
        let jobs = [job("j", ["r"])]
        for (reserve, reset) in [(10.0, 120.0), (18.0, 900.0)] {
            let input = try request(routes: routes, jobs: jobs, policy: ["minimumRemainingPercent": reserve])
            let (_, guidance) = try evaluate(input, report: report, policy: .init(minimumRemainingPercent: reserve))
            assertGuidance(guidance["j"]?["r"], [.checkUsageAfterReset], after: now.addingTimeInterval(reset))
        }
        let input = try request(routes: routes, jobs: jobs)
        let (_, guidance) = try evaluate(input, report: report, policy: .init(minimumRemainingPercent: 100))
        assertGuidance(guidance["j"]?["r"], [.reviewPolicy])
    }

    func testMissingMalformedAndPassedResetsRequireNewObservations() throws {
        let input = try request(routes: [route("r", "antigravity", "gemini")], jobs: [job("j", ["r"])])
        let windows = [short(100, in: 120, pool: "gemini"), weekly(95, in: 900, pool: "gemini")]
        let unusableResets: [TimeInterval?] = [nil, 0, -10, 18_006, .infinity]
        for reset in unusableResets {
            var bad = windows
            bad[0].resetsAt = reset.map { now.addingTimeInterval($0) }
            let (_, guidance) = try evaluate(input, report: report([quota("antigravity", windows: bad)]))
            assertGuidance(guidance["j"]?["r"], [.refreshUsage])
        }

        var missingReset = report([quota("antigravity", windows: windows)])
        missingReset.excluded[0].reasonCodes = ["missing_reset"]
        let (_, guidance) = try evaluate(input, report: missingReset)
        assertGuidance(guidance["j"]?["r"], [.refreshUsage])

        let afterReset = now.addingTimeInterval(120)
        let (stillDeferred, afterGuidance) = try evaluate(
            input, report: report([quota("antigravity", windows: windows)], at: afterReset)
        )
        XCTAssertEqual(stillDeferred.decisions[0].decision, "defer")
        assertGuidance(afterGuidance["j"]?["r"], [.refreshUsage])

        let fresh = ProviderStatus(id: "antigravity", displayName: "unused", state: "ready",
                                   windows: [short(8, in: 18_120, pool: "gemini"), weekly(12, pool: "gemini")],
                                   asOf: afterReset)
        let (recovered, refreshed) = try evaluate(input, report: report([fresh], at: afterReset))
        XCTAssertEqual(recovered.decisions[0].decision, "recommend")
        XCTAssertTrue(refreshed.isEmpty)
    }

    func testMeasurementAndClockValidationSuppressTimingEvenWithRetainedWindows() throws {
        let input = try request(routes: [route("r", "claude")], jobs: [job("j", ["r"])])
        let observed = report([quota("claude", windows: [short(100), weekly(12)])])
        let plan = try WorkloadPlanner.plan(request: input, report: observed)
        let mutations: [(inout RecommendationReport) -> Void] = [
            { $0.evaluatedAt.addTimeInterval(1) },
            { $0.generatedAt.addTimeInterval(1) },
            { $0.excluded[0].measuredAt = nil },
            { $0.excluded[0].measuredAt = self.now.addingTimeInterval(-300) },
            { $0.excluded[0].measuredAt = self.now.addingTimeInterval(1) },
            { $0.excluded[0].validUntil = self.now },
            { $0.excluded[0].windows[1].resetsAt = self.now },
            { $0.excluded[0].windows[1].resetsAt = Date(timeIntervalSince1970: .infinity) },
            { $0.excluded[0].windows[1].remainingPercent = 101 },
            { $0.excluded[0].windows.removeLast() },
            { $0.excluded[0].windows.append($0.excluded[0].windows[0]) },
            { $0.excluded[0].reasonCodes.append("missing_reset") },
            { $0.excluded += $0.excluded }
        ]
        for mutate in mutations {
            var altered = observed
            mutate(&altered)
            let guidance = RetryGuidance.evaluate(plan: plan, report: altered, policy: .init())
            assertGuidance(guidance["j"]?["r"], [.refreshUsage])
        }
    }

    func testPaidRestrictionsAndSlotChangesHaveNoPredictedTime() throws {
        let routes = [route("paid", "openrouter", "wallet")]
        let authorized: [String: Any] = ["allowMetered": true, "maxSpendUSD": 10]
        let policy = WorkloadPolicy(allowMetered: true, maxSpendUSD: 10)
        let cases: [(Int?, Double, RetryAction)] = [
            (nil, 99, .setCostBound), (12, 99, .reviewBudget), (4, 3, .verifyFunds), (4, 0, .verifyFunds)
        ]
        for (cost, balance, action) in cases {
            let input = try request(routes: routes, jobs: [job("j", ["paid"], cost: cost)], policy: authorized)
            let (_, guidance) = try evaluate(input, report: report([wallet(balance)]), policy: policy)
            assertGuidance(guidance["j"]?["paid"], [action])
        }
        let unfunded = try request(routes: routes, jobs: [job("j", ["paid"], cost: 4)])
        let (blocked, paidDisabled) = try evaluate(unfunded, report: report([wallet(0)]))
        XCTAssertEqual(blocked.decisions[0].blocked[0].reasonCodes, ["empty_balance"])
        assertGuidance(paidDisabled["j"]?["paid"], [.obtainAuthorization, .verifyFunds])

        let observed = report([wallet(30)])
        let jobs = [job("j", ["paid"], cost: 4)]
        let full = try request(routes: routes, jobs: jobs,
                               active: [["jobId": "busy", "routeId": "paid", "maxCostUSD": 6]], policy: authorized)
        let (_, waiting) = try evaluate(full, report: observed, policy: policy)
        assertGuidance(waiting["j"]?["paid"], [.waitForSlot])
        let open = try request(routes: routes, jobs: jobs, policy: authorized)
        let (recommended, guidance) = try evaluate(open, report: observed, policy: policy)
        XCTAssertEqual(recommended.decisions[0].decision, "recommend")
        XCTAssertTrue(guidance.isEmpty)
    }

    func testModelExclusionAndUnknownCodesCannotInheritAnIncludedPoolTimer() throws {
        let report = report([quota("claude", windows: [short(100), weekly(91)])])
        let blocked = [
            WorkloadCandidate(routeId: "model", poolKey: "claude/shared", maxCostUSD: nil,
                              reasonCodes: ["excluded_model", "exhausted"]),
            WorkloadCandidate(routeId: "unknown", poolKey: "claude/shared", maxCostUSD: nil,
                              reasonCodes: ["synthetic_diagnostic"])
        ]
        let job = WorkloadDecision(jobId: "j", decision: "defer", routeId: nil, poolKey: nil, funding: nil,
                                   measuredAt: nil, validUntil: nil, maxCostUSD: nil,
                                   reasonCodes: ["no_available_route"], alternatives: [], blocked: blocked)
        let plan = WorkloadPlan(recommendationVersion: 1, evaluatedAt: now, advisory: true,
                                decisions: [job], evidence: [])
        let guidance = RetryGuidance.evaluate(plan: plan, report: report, policy: .init())
        assertGuidance(guidance["j"]?["model"], [.chooseSupportedRoute, .refreshUsage])
        assertGuidance(guidance["j"]?["unknown"], [.reviewBlocker])
        let wire = try StatusJSON.makeEncoder().encode(guidance)
        let json = String(decoding: wire, as: UTF8.self)
        XCTAssertFalse(json.contains("synthetic_diagnostic"))
        XCTAssertFalse(json.contains("recheckAfter"))
    }

    private func assertGuidance(
        _ guidance: RetryRouteGuidance?, _ actions: [RetryAction], after date: Date? = nil,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(guidance?.actions, actions, file: file, line: line)
        XCTAssertEqual(guidance?.recheckAfter, date, file: file, line: line)
    }

    private func evaluate(_ input: Data, report: RecommendationReport, policy: WorkloadPolicy = .init()) throws
        -> (WorkloadPlan, RetryGuidance.ByJob) {
        let plan = try WorkloadPlanner.plan(request: input, report: report, defaults: policy)
        return (plan, RetryGuidance.evaluate(plan: plan, report: report, policy: policy))
    }

    private func report(_ providers: [ProviderStatus], at clock: Date? = nil) -> RecommendationReport {
        let evaluatedAt = clock ?? now
        return RecommendationEngine.evaluate(.init(generatedAt: evaluatedAt, appVersion: "test", providers: providers),
                                             at: evaluatedAt)
    }

    private func quota(_ id: String, age: TimeInterval = 0, windows: [WindowStatus]) -> ProviderStatus {
        let measured = now.addingTimeInterval(-age)
        let identity = id == "codex"
            ? CodexIdentityStatus(groupId: id, observedAt: measured, expiresAt: measured.addingTimeInterval(300))
            : nil
        return .init(id: id, displayName: "unused", state: "ready", windows: windows, asOf: measured, codexIdentity: identity)
    }

    private func wallet(_ balance: Double) -> ProviderStatus {
        .init(id: "openrouter", displayName: "unused", state: "ready",
              balance: .init(amount: balance, currency: "USD", kind: "remaining", unit: "USD", scope: "account"),
              asOf: now)
    }

    private func short(_ used: Double, in seconds: TimeInterval = 100, pool: String = "shared") -> WindowStatus {
        .init(label: "unused", usedPercent: used, resetsAt: now.addingTimeInterval(seconds),
              windowDurationSeconds: 18_000, pool: pool)
    }

    private func weekly(_ used: Double, in seconds: TimeInterval = 80_000, pool: String = "shared") -> WindowStatus {
        .init(label: "unused", usedPercent: used, resetsAt: now.addingTimeInterval(seconds),
              windowDurationSeconds: 604_800, pool: pool)
    }

    private func route(_ id: String, _ provider: String, _ pool: String = "shared") -> [String: String] {
        ["routeId": id, "providerId": provider, "pool": pool]
    }

    private func job(_ id: String, _ routes: [String], cost: Int? = nil) -> [String: Any] {
        var job: [String: Any] = ["jobId": id, "eligibleRouteIds": routes, "priority": 0]
        job["maxCostUSD"] = cost
        return job
    }

    private func request(
        routes: [[String: String]], jobs: [[String: Any]], active: [[String: Any]] = [], policy: [String: Any]? = nil
    ) throws -> Data {
        var input: [String: Any] = ["requestVersion": 1, "routes": routes, "jobs": jobs, "inFlight": active]
        input["policy"] = policy
        return try JSONSerialization.data(withJSONObject: input)
    }
}
