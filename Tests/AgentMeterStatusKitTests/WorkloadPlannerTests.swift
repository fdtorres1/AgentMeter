import XCTest
@testable import AgentMeterStatusKit

final class WorkloadPlannerTests: XCTestCase {
    private let paid = WorkloadPolicy(maxConcurrentPerPool: 4, allowMetered: true, maxSpendUSD: 100)

    private func report() throws -> RecommendationReport {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "workload-report", withExtension: "json"))
        return try StatusJSON.makeDecoder().decode(RecommendationReport.self, from: Data(contentsOf: url))
    }

    private func example(_ file: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent("docs/examples/workload-\(file).json"))
    }

    private func request(
        jobs: [[String: Any]]? = nil, policy: [String: Any]? = nil,
        active: [[String: Any]] = [], routes: [[String: Any]]? = nil
    ) throws -> Data {
        var input = try XCTUnwrap(JSONSerialization.jsonObject(with: example("request")) as? [String: Any])
        if let jobs { input["jobs"] = jobs }
        if let routes { input["routes"] = routes }
        input["policy"] = policy
        input["inFlight"] = active
        return try JSONSerialization.data(withJSONObject: input)
    }

    private func job(_ id: String, _ ids: [String], priority: Int = 1, cost: Int? = nil) -> [String: Any] {
        var job: [String: Any] = ["jobId": id, "eligibleRouteIds": ids, "priority": priority]
        job["maxCostUSD"] = cost
        return job
    }

    private func plan(_ input: Data, _ observations: RecommendationReport? = nil,
                      defaults: WorkloadPolicy = .init()) throws -> WorkloadPlan {
        try WorkloadPlanner.plan(request: input, report: observations ?? report(), defaults: defaults)
    }

    func testWorkedExamples() throws {
        let original = try example("request")
        let normal = try plan(original)
        let encoded = try StatusJSON.makeEncoder().encode(normal)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: encoded) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: example("response")) as? NSDictionary)
        XCTAssertEqual(try StatusJSON.makeDecoder().decode(WorkloadPlan.self, from: encoded), normal)
        let routes: [String?] = ["gemini", "build", nil]
        XCTAssertTrue(normal.advisory)
        XCTAssertEqual(normal.decisions.map(\.jobId), ["notes", "patch", "review"])
        XCTAssertEqual(normal.decisions.map(\.routeId), routes)
        XCTAssertEqual(normal.evidence.first?.remainingPercent, 37)
        XCTAssertEqual(normal.evidence.first?.windows.count, 2)
        XCTAssertEqual(normal.decisions[1].alternatives.map(\.routeId), ["build-alt"])
        XCTAssertEqual(Set(normal.decisions[2].blocked.flatMap(\.reasonCodes)),
                       ["pool_slots_full", "below_reserve", "stale_observation", "metered_disabled"])
        let active = try request(active: [["jobId": "running", "routeId": "build-alt"]])
        XCTAssertEqual(try plan(active).decisions.map(\.routeId), ["gemini", nil, nil])

        var spare = try report()
        spare.ranked[1].windows[1].remainingPercent = 27
        spare.ranked[1].remainingPercent = 27
        XCTAssertEqual(try plan(original, spare).decisions.map(\.routeId), ["gemini", "build", "spare"])

        var expired = try report()
        expired.excluded.append(expired.ranked.removeFirst())
        expired.excluded[1].reasonCodes = ["unverified_identity"]
        XCTAssertEqual(try plan(original, expired).decisions.map(\.routeId), ["gemini", nil, nil])
        XCTAssertThrowsError(try plan(active, expired))

        var exhausted = try report()
        exhausted.ranked[2].windows[0].remainingPercent = 0
        exhausted.ranked[2].remainingPercent = 0
        exhausted.ranked[2].resources[0].amount = 1000
        XCTAssertEqual(try plan(original, exhausted).decisions.map(\.routeId), [nil, "build", nil])

        var reset = try report()
        reset.ranked[2].windows[0].resetsAt = reset.evaluatedAt
        XCTAssertEqual(try plan(original, reset).decisions.map(\.routeId), [nil, "build", nil])

        let unbounded = try request(policy: ["allowMetered": true, "maxSpendUSD": 10, "maxConcurrentPerPool": 1])
        let result = try plan(unbounded, defaults: paid)
        XCTAssertEqual(result.decisions.map(\.routeId), routes)
        XCTAssertTrue(result.decisions[2].blocked.flatMap(\.reasonCodes).contains("missing_cost_bound"))

        var stale = try report()
        stale.evaluatedAt.addTimeInterval(301)
        XCTAssertEqual(try plan(original, stale).decisions.map(\.routeId), [nil, nil, nil])
    }

    func testAugmentingPathAcrossPriorityTiersAndAliases() throws {
        let input = try request(jobs: [
            job("last", ["build-alt"]), job("first", ["build", "gemini"], priority: 3),
            job("middle", ["gemini", "spare"], priority: 2), job("wait", ["build"], priority: 0)
        ], policy: ["minimumRemainingPercent": 5, "prioritizeExpiringQuota": false])
        let result = try plan(input)
        XCTAssertEqual(result.decisions.map(\.routeId), ["build-alt", "gemini", "spare", nil])
        XCTAssertEqual(try plan(input), result)
        let three = try plan(input, defaults: .init(maxConcurrentTotal: 3))
        XCTAssertEqual(three.decisions.map(\.routeId), result.decisions.map(\.routeId))
        XCTAssertEqual(three.decisions.last?.blocked.first?.reasonCodes, ["total_slots_full"])
        let two = try plan(input, defaults: .init(maxConcurrentTotal: 2))
        XCTAssertEqual(two.decisions.map(\.routeId), [nil, "build", "gemini", nil])
        XCTAssertEqual(two.decisions[0].blocked.first?.reasonCodes, ["total_slots_full"])
        XCTAssertTrue(two.decisions[0].alternatives.isEmpty)
        XCTAssertEqual(two.decisions[2].alternatives.map(\.routeId), ["spare"])
    }

    func testTotalCountsMixedWorkOnceAndRejectsOverrides() throws {
        let jobs = [job("low", ["gemini", "api"], cost: 1), job("high", ["api"], priority: 3, cost: 2),
                    job("first", ["spare"], priority: 4), job("middle", ["build", "build-alt"], priority: 2)]
        let outside: [[String: Any]] = [["jobId": "x", "routeId": "build-alt"],
                                        ["jobId": "y", "routeId": "api", "maxCostUSD": 1]]
        var policy: [String: Any] = ["allowMetered": true, "maxSpendUSD": 4, "maxConcurrentPerPool": 64]
        let input = try request(jobs: jobs, policy: policy, active: outside)
        var local = paid
        local.maxConcurrentTotal = 4
        let result = try plan(input, defaults: local)
        XCTAssertEqual(result.decisions.map(\.routeId), [nil, "api", nil, "build"])
        XCTAssertEqual(result.decisions[3].alternatives.map(\.routeId), ["build-alt"])
        XCTAssertEqual(result.decisions[0].blocked.map(\.reasonCodes), [["total_slots_full"], ["total_slots_full"]])
        XCTAssertTrue(result.decisions[0].alternatives.isEmpty)
        XCTAssertEqual(result.decisions[2].blocked.first?.reasonCodes, ["below_reserve"])
        for limit in [1, 2] {
            local.maxConcurrentTotal = limit
            let full = try plan(input, defaults: local)
            XCTAssertTrue(full.decisions.allSatisfy { $0.decision == "defer" && $0.alternatives.isEmpty })
            XCTAssertEqual(full.decisions[1].blocked.first?.reasonCodes, ["total_slots_full"])
        }
        local.maxConcurrentTotal = nil
        XCTAssertEqual(try plan(input, defaults: local).decisions.map(\.routeId), ["gemini", "api", nil, "build"])
        policy["maxConcurrentTotal"] = 64
        XCTAssertThrowsError(try plan(request(jobs: jobs, policy: policy), defaults: .init(maxConcurrentTotal: 1))) {
            XCTAssertEqual($0 as? WorkloadValidationError, .invalidRequest)
        }
    }

    func testScarcityCountsPoolsAndReserveUsesEveryWindow() throws {
        let input = try request(jobs: [job("a", ["build", "gemini"]), job("z", ["build", "build-alt"])])
        let defaults = WorkloadPolicy(prioritizeExpiringQuota: false)
        XCTAssertEqual(try plan(input, defaults: defaults).decisions.map(\.routeId), ["gemini", "build"])
        let one = try request(jobs: [job("a", ["build", "gemini"])])
        XCTAssertEqual(try plan(one).decisions.first?.routeId, "gemini")
        XCTAssertEqual(try plan(one, defaults: defaults).decisions.first?.routeId, "build")
        let threshold = try request(jobs: [job("a", ["spare"])], policy: ["minimumRemainingPercent": 8])
        XCTAssertEqual(try plan(threshold).decisions.first?.decision, "defer")
    }

    func testPaidAuthorityRequiresBothCapsAndBothOptIns() throws {
        let jobs = [job("a", ["api"], cost: 3)]
        let input = try request(jobs: jobs, policy: ["allowMetered": true, "maxSpendUSD": 9])
        for disabled in [WorkloadPolicy(), .init(maxSpendUSD: 9), .init(allowMetered: true),
                         .init(allowMetered: true, maxSpendUSD: 2)] {
            XCTAssertNil(try plan(input, defaults: disabled).decisions.first?.routeId)
        }
        for policy: [String: Any] in [[:], ["allowMetered": true], ["maxSpendUSD": 9],
                                      ["allowMetered": true, "maxSpendUSD": 2]] {
            XCTAssertNil(try plan(request(jobs: jobs, policy: policy), defaults: paid).decisions.first?.routeId)
        }
        let enabled = try plan(input, defaults: paid)
        XCTAssertEqual(enabled.decisions.first?.maxCostUSD, 3)
        let both = [job("a", ["api", "build"], cost: 3)]
        let policy: [String: Any] = ["allowMetered": true, "maxSpendUSD": 9]
        XCTAssertEqual(try plan(request(jobs: both, policy: policy), defaults: paid).decisions.first?.routeId, "build")
        var callerOrder = paid
        callerOrder.preferSubscriptions = false
        XCTAssertEqual(try plan(request(jobs: both, policy: policy), defaults: callerOrder).decisions.first?.routeId, "api")
    }

    func testDecimalRouteBoundsAcrossAliasesAndActiveCommitments() throws {
        let dime = NSDecimalNumber(string: "0.10")
        let routes: [[String: Any]] = ["one", "two"].map {
            ["routeId": $0, "providerId": "openrouter", "pool": "wallet", "maxCostUSD": dime]
        }
        let jobs = [job("a", ["one"]), job("b", ["two"]), job("c", ["one"])]
        let active: [[String: Any]] = [["jobId": "busy", "routeId": "two", "maxCostUSD": dime]]
        let input = try request(jobs: jobs, policy: ["allowMetered": true, "maxSpendUSD": NSDecimalNumber(string: "0.30")],
                                active: active, routes: routes)
        let decisions = try plan(input, defaults: paid).decisions
        XCTAssertEqual(decisions.map(\.routeId), ["one", "two", nil])
        XCTAssertEqual(decisions[2].blocked.first?.reasonCodes, ["budget_exceeded"])
        var limited = try report()
        limited.metered[0].resources[0].amount = Decimal(string: "0.299")
        let reduced = try plan(input, limited, defaults: paid).decisions
        XCTAssertEqual(reduced.map(\.routeId), ["one", nil, nil])
        XCTAssertEqual(reduced[1].blocked.first?.reasonCodes, ["insufficient_balance"])
    }

    func testWalletMustBeUnambiguousFreshRemainingAccountUSD() throws {
        let input = try request(jobs: [job("a", ["api"], cost: 1)], policy: ["allowMetered": true, "maxSpendUSD": 1])
        let original = try report()
        let now = original.evaluatedAt
        let mutations: [(inout RecommendationResource) -> Void] = [
            { $0.unit = "EUR" }, { $0.unit = "credits" }, { $0.kind = "spent" }, { $0.scope = "key" },
            { $0.amount = nil }, { $0.amount = 0 }, { $0.amount = .nan }, { $0.measuredAt = nil },
            { $0.measuredAt = now.addingTimeInterval(-300) }, { $0.measuredAt = now.addingTimeInterval(1) },
            { $0.validUntil = now }
        ]
        for change in mutations {
            var altered = original
            change(&altered.metered[0].resources[0])
            XCTAssertNil(try plan(input, altered, defaults: paid).decisions.first?.routeId)
        }
        var duplicate = original
        duplicate.metered[0].resources += original.metered[0].resources
        XCTAssertNil(try plan(input, duplicate, defaults: paid).decisions.first?.routeId)
    }

    func testStableKeyCanReferToOlderAliasButAnOverlappingGroupIsAmbiguous() throws {
        var observed = try report()
        let alias = observed.ranked[0].providerIds[1]
        observed.ranked[0].providerId = alias
        let jobs = [job("a", ["build-alt"]), job("b", ["build"])]
        let input = try request(jobs: jobs)
        let decisions = try plan(input, observed).decisions
        XCTAssertEqual(decisions.map(\.poolKey), ["codex/shared", nil])
        let active = try request(jobs: [job("b", ["build"])], active: [["jobId": "a", "routeId": "build-alt"]])
        XCTAssertEqual(try plan(active, observed).decisions[0].blocked.first?.reasonCodes, ["pool_slots_full"])
        observed.ranked[1].providerIds.append(alias)
        XCTAssertEqual(try plan(input, observed).decisions[1].blocked.first?.reasonCodes, ["ambiguous_pool"])
        XCTAssertThrowsError(try plan(active, observed))
    }

    func testAmbiguousAndUnknownMappingsNeverSupplyCapacityOrHideActiveWork() throws {
        var ambiguous = try report()
        ambiguous.ranked[1].providerIds.append("codex")
        let one = try request(jobs: [job("a", ["build"])])
        XCTAssertEqual(try plan(one, ambiguous).decisions.first?.blocked.first?.reasonCodes, ["ambiguous_pool"])
        let active = try request(active: [["jobId": "active", "routeId": "build"]])
        XCTAssertThrowsError(try plan(active, ambiguous))
        var unknown = try report()
        unknown.ranked.removeFirst()
        XCTAssertEqual(try plan(one, unknown).decisions.first?.blocked.first?.reasonCodes, ["unknown_pool"])
        XCTAssertThrowsError(try plan(active, unknown))
        let busy = try request(active: [["jobId": "busy", "routeId": "api"]])
        XCTAssertThrowsError(try plan(busy, defaults: paid)) { error in
            XCTAssertEqual(error as? WorkloadValidationError, .invalidInFlight)
        }
    }

    func testAccountAndBatchCapsAreIndependentAcrossWallets() throws {
        var observed = try report()
        var second = observed.metered[0]
        second.providerId = "second"
        second.providerIds = ["second"]
        second.poolKey = "second/wallet"
        observed.metered.append(second)
        let routes = ["openrouter", "second"].map { ["routeId": $0, "providerId": $0, "pool": "wallet"] }
        let input = try request(
            jobs: [job("a", ["openrouter"], cost: 7), job("b", ["second"], cost: 6), job("c", ["second"], cost: 1)],
            policy: ["allowMetered": true, "maxSpendUSD": 12],
            active: [["jobId": "busy", "routeId": "openrouter", "maxCostUSD": 6]], routes: routes
        )
        let result = try plan(input, observed, defaults: paid)
        XCTAssertEqual(result.decisions.map(\.routeId), [nil, "second", nil])
        XCTAssertEqual(result.decisions[2].blocked.first?.reasonCodes, ["budget_exceeded"])
    }

    func testInvalidInputsReturnOnlyStableCodes() throws {
        let base = try XCTUnwrap(String(data: example("request"), encoding: .utf8))
        let invalid = [
            ("\"requestVersion\": 1", "\"requestVersion\": 2"),
            ("\"requestVersion\": 1", "\"requestVersion\": 1, \"requestVersion\": 1"),
            ("\"allowMetered\": false", "\"allowMetered\": false, \"allowMetered\": true"),
            ("\"allowMetered\": false", "\"allowMetered\": null"),
            ("\"allowMetered\": false", "\"maxSpendUSD\": 0.009"),
            ("\"allowMetered\": false", "\"maxSpendUSD\": 1.0000000000000000000000000000000000000001"),
            ("\"allowMetered\": false", "\"maxSpendUSD\": 1e999"),
            ("\"priority\": 2", "\"priority\": 1000001"),
            ("\"maxConcurrentPerPool\": 1", "\"maxConcurrentPerPool\": 0"),
            ("\"minimumRemainingPercent\": 10", "\"minimumRemainingPercent\": -1"),
            ("\"jobId\": \"notes\"", "\"jobId\": \"patch\""),
            ("\"jobId\": \"notes\"", "\"jobId\": \"person@example.invalid\""),
            ("\"jobId\": \"notes\"", "\"jobId\": \"a/b\""),
            ("\"jobId\": \"notes\",", ""),
            ("\"routeId\": \"build\"", "\"routeId\": \"spare\""),
            ("\"pool\": \"gemini\"", "\"pool\": \"gemini\", \"prompt\": \"private\""),
            ("\"jobId\": \"patch\"", "\"jobId\": \"patch\", \"name\": \"private\""),
            ("\"policy\":", "\"secret\": true, \"policy\":"),
            ("\"build-alt\"", "\"build\""),
            ("\"notes\"", "\"\"")
        ]
        for (before, after) in invalid {
            let data = Data(base.replacingOccurrences(of: before, with: after).utf8)
            XCTAssertThrowsError(try plan(data)) { error in
                XCTAssertEqual(error.localizedDescription, (error as? WorkloadValidationError)?.rawValue)
            }
        }
        let malformed = try [
            request(jobs: [job("a", ["build", "build"])]), request(jobs: [job("a", ["unknown"])]),
            request(jobs: [job("a", [])]), request(active: [["jobId": "notes", "routeId": "build"]]),
            request(active: [["jobId": "active", "routeId": "other"]]), Data([255]), Data(),
            Data(repeating: 32, count: WorkloadPlanner.maxRequestBytes + 1)
        ]
        for data in malformed { XCTAssertThrowsError(try plan(data)) }
        for defaults in [WorkloadPolicy(minimumRemainingPercent: .nan), .init(maxConcurrentPerPool: 65),
                         .init(maxConcurrentTotal: 0), .init(maxConcurrentTotal: 65),
                         .init(maxSpendUSD: .nan), .init(maxSpendUSD: -1)] {
            XCTAssertThrowsError(try defaults.validate())
            XCTAssertThrowsError(try plan(example("request"), defaults: defaults))
        }
    }

    func testLargeBatchBoundsAndPrivacy() throws {
        let ids = (0..<16).map { "r\($0)" }
        let routes = ids.map { ["routeId": $0, "providerId": "codex", "pool": "shared"] }
        let jobs = (0..<512).map { job("j\($0)", ids) }
        let input = try request(jobs: jobs, policy: ["maxConcurrentPerPool": 8], routes: routes)
        let result = try plan(input)
        XCTAssertEqual(result.decisions.count, 512)
        XCTAssertEqual(result.decisions.compactMap(\.routeId).count, 8)
        let encoded = String(decoding: try StatusJSON.makeEncoder().encode(result), as: UTF8.self)
        for marker in ["providerId", "11111111-1111-4111-8111-111111111111", "priority",
                       "eligibleRouteIds", "policy", "inFlight"] {
            XCTAssertFalse(encoded.contains(marker))
        }
        XCTAssertThrowsError(try plan(request(jobs: jobs + [job("extra", ids)], routes: routes)))
        var more = jobs
        more[0] = job("j0", ids + ["extra"])
        XCTAssertThrowsError(try plan(request(jobs: more, routes: routes + [
            ["routeId": "extra", "providerId": "codex", "pool": "shared"]
        ])))
    }

    func testScopeCaveatsAndExcludedReasonsAreSafe() throws {
        var observed = try report()
        var claude = observed.excluded.removeFirst()
        claude.measuredAt = observed.ranked[0].measuredAt
        claude.validUntil = observed.ranked[0].validUntil
        claude.reasonCodes = ["excludes_opus", "private@example.invalid"]
        observed.ranked.append(claude)
        let input = try request(jobs: [job("a", ["claude"])])
        let decision = try plan(input, observed).decisions[0]
        XCTAssertEqual(decision.reasonCodes, ["included_quota", "above_reserve", "excludes_opus"])
        observed.excluded.append(observed.ranked.removeLast())
        observed.excluded[0].reasonCodes = ["private@example.invalid", "reset_passed"]
        XCTAssertEqual(try plan(input, observed).decisions[0].blocked.first?.reasonCodes, ["reset_passed"])
        observed.excluded[0].poolKey = "some/path/other"
        let encoded = try StatusJSON.makeEncoder().encode(plan(input, observed))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("private"))
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("path"))
    }

    func testWalletExclusionsKeepKnownReasonsAndHidePrivateOnes() throws {
        var observed = try report()
        var wallet = observed.metered.removeFirst()
        let input = try request(jobs: [job("review", ["api"], cost: 1)])
        for code in ["key_cap", "spend_only", "empty_balance", "unsupported_balance", "not_ready"] {
            wallet.reasonCodes = ["private@example.invalid", code]
            observed.excluded = [wallet]
            let result = try plan(input, observed, defaults: paid).decisions[0]
            XCTAssertEqual(result.decision, "defer")
            XCTAssertEqual(result.blocked.first?.reasonCodes, [code])
        }
        observed.excluded[0].reasonCodes = ["private@example.invalid"]
        XCTAssertEqual(try plan(input, observed).decisions[0].blocked.first?.reasonCodes, ["excluded_pool"])
    }

    func testOvercommitmentBlocksOnlyAffectedWork() throws {
        let input = try request(
            jobs: [job("a", ["api", "build", "gemini"], cost: 1)],
            policy: ["allowMetered": true, "maxSpendUSD": 2],
            active: [
                ["jobId": "x", "routeId": "build"], ["jobId": "y", "routeId": "build-alt"],
                ["jobId": "z", "routeId": "api", "maxCostUSD": 15]
            ]
        )
        let result = try plan(input, defaults: .init(allowMetered: true, maxSpendUSD: 10))
        XCTAssertEqual(result.decisions.first?.routeId, "gemini")
        XCTAssertEqual(result.decisions.first?.blocked.count, 2)
    }
}
