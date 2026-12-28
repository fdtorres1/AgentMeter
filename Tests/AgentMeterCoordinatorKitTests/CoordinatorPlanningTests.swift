@testable import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import XCTest

final class CoordinatorPlanningTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_767_268_800)
    private let alias = "codex:11111111-1111-4111-8111-111111111111"
    private let primary = ["routeId": "a", "providerId": "codex", "pool": "shared",
                           "instanceId": "local", "model": "gpt-6.2-sol"]

    private func evaluate(
        _ bindings: [[String: String]], _ providers: [ProviderStatus],
        declared: [[String: String]]? = nil, policy: [String: Any] = [:],
        defaults: WorkloadPolicy? = nil, active: [[String: Any]] = []
    ) throws -> CoordinatorPlanning {
        let routes = (declared ?? bindings).map { $0.filter { !["instanceId", "model"].contains($0.key) } }
        let request: [String: Any] = [
            "requestVersion": 1, "policy": policy, "routes": routes, "inFlight": active,
            "jobs": [["jobId": "job", "priority": 0, "eligibleRouteIds": [routes[0]["routeId"]!], "maxCostUSD": 2]]
        ]
        return try CoordinatorPlanning.evaluate(
            request: JSONSerialization.data(withJSONObject: request),
            bindings: JSONSerialization.data(withJSONObject: ["bindingsVersion": 1, "bindings": bindings],
                                             options: .withoutEscapingSlashes),
            loadSnapshot: { StatusSnapshot(generatedAt: now, appVersion: "test", providers: providers,
                                           planningPolicy: defaults) },
            now: { now }
        )
    }

    private func quota(_ id: String, pool: String = "shared") -> ProviderStatus {
        let windows = [18000.0, 604800.0].map {
            WindowStatus(label: "private", usedPercent: 20, resetsAt: now.addingTimeInterval($0),
                         windowDurationSeconds: $0, pool: pool)
        }
        var provider = ProviderStatus(id: id, displayName: "private", state: "ready", windows: windows, asOf: now)
        if id.hasPrefix("codex") {
            provider.codexIdentity = .init(groupId: "codex", observedAt: now, expiresAt: now.addingTimeInterval(250))
        }
        return provider
    }

    func testMissingDuplicateMismatchedAndAmbiguousBindingsFailClosed() throws {
        for (key, value) in [("routeId", "b"), ("providerId", alias), ("pool", "other")] {
            var declared = primary
            declared[key] = value
            XCTAssertThrowsError(try evaluate([primary], [], declared: [declared])) {
                XCTAssertEqual($0 as? CoordinatorFailure, .bindingMismatch)
            }
        }
        XCTAssertThrowsError(try evaluate([primary, primary], [], declared: [primary]))
        var other = primary
        other["routeId"] = "b"
        other["model"] = "another-model"
        other["providerId"] = alias
        XCTAssertThrowsError(try evaluate([primary, other], [], declared: [primary])) {
            XCTAssertEqual($0 as? CoordinatorFailure, .ambiguousBinding)
        }
        other["instanceId"] = "second"
        let result = try evaluate([primary, other], [quota("codex")], declared: [primary])
        XCTAssertEqual(result.preview.targets.map(\.instanceId), ["local"])
        XCTAssertEqual(result.request.routes.count, 1)
        XCTAssertEqual(result.report.ranked.first?.providerId, "codex")
    }

    func testNoTargetsForUnavailableOrSharedActiveSlots() throws {
        var second = primary
        second["routeId"] = "b"
        second["instanceId"] = "second"
        second["providerId"] = alias
        let result = try evaluate([primary, second], [quota("codex"), quota(alias)],
                                  active: [["jobId": "running", "routeId": "b"]])
        XCTAssertEqual(result.request.inFlight.first?.jobId, "running")
        XCTAssertTrue(result.preview.targets.isEmpty)
        XCTAssertEqual(result.preview.plan.evidence.count, 1)
        XCTAssertEqual(result.preview.plan.decisions[0].blocked.first?.reasonCodes, ["pool_slots_full"])
        var stale = quota("codex")
        stale.asOf = now.addingTimeInterval(-300)
        var unverified = quota("codex")
        unverified.codexIdentity = nil
        for rows in [[], [stale], [unverified], [quota("codex"), quota("codex")]] {
            let preview = try evaluate([primary], rows).preview
            XCTAssertTrue(preview.targets.isEmpty)
            XCTAssertEqual(preview.plan.decisions.first?.decision, "defer")
        }
    }

    func testExcludedModelsAndSeparateAntigravityPools() throws {
        var binding = primary
        binding["providerId"] = "claude"
        var claude = quota("claude")
        claude.windows.append(WindowStatus(label: "private", usedPercent: 100, pool: "opus"))
        for model in ["claude-OpUs-5-5", "unknown-family", "claude-sonnet-5-opus"] {
            binding["model"] = model
            XCTAssertThrowsError(try evaluate([binding], [claude]))
        }
        binding["model"] = "claude-sonnet-5-5"
        let preview = try evaluate([binding], [claude]).preview
        XCTAssertEqual(preview.targets.first?.model, "claude-sonnet-5-5")
        XCTAssertTrue(preview.plan.decisions[0].reasonCodes.contains("excludes_opus"))

        binding["providerId"] = "antigravity"
        binding["pool"] = "gemini"
        let provider = quota("antigravity", pool: "gemini")
        XCTAssertThrowsError(try evaluate([binding], [provider]))
        binding["model"] = "gemini-4-carbon"
        XCTAssertEqual(try evaluate([binding], [provider]).preview.targets.count, 1)
        binding["pool"] = "thirdParty"
        XCTAssertThrowsError(try evaluate([binding], [provider]))
    }

    func testPaidTargetsRespectBothCapsAndCommitments() throws {
        let paid = ["routeId": "api", "providerId": "openrouter", "pool": "wallet",
                    "instanceId": "paid", "model": "vendor/model-1.2"]
        var dynamic = paid
        dynamic["model"] = "openrouter/auto"
        XCTAssertThrowsError(try evaluate([dynamic], [])) {
            XCTAssertEqual($0 as? CoordinatorFailure, .invalidBindings)
        }
        var wallet = ProviderStatus(id: "openrouter", displayName: "private", state: "ready",
                                    balance: .init(amount: 3, currency: "$", kind: "remaining",
                                                   unit: "USD", scope: "account"), asOf: now)
        let policy: [String: Any] = ["allowMetered": true, "maxSpendUSD": 4, "maxConcurrentPerPool": 2]
        let defaults = WorkloadPolicy(allowMetered: true, maxSpendUSD: 3)
        let active: [[String: Any]] = [["jobId": "running", "routeId": "api", "maxCostUSD": 1]]
        let allowed = try evaluate([paid], [wallet], policy: policy, defaults: defaults, active: active)
        XCTAssertEqual(allowed.policy.maxSpendUSD, 3)
        XCTAssertEqual(allowed.preview.targets.first?.model, "vendor/model-1.2")
        XCTAssertEqual(allowed.preview.plan.decisions.first?.maxCostUSD, 2)
        XCTAssertTrue(try evaluate([paid], [wallet], policy: policy).preview.targets.isEmpty)
        XCTAssertTrue(try evaluate([paid], [wallet], defaults: defaults).preview.targets.isEmpty)
        var small = policy
        small["maxSpendUSD"] = 2
        XCTAssertTrue(try evaluate([paid], [wallet], policy: small, defaults: defaults, active: active)
            .preview.targets.isEmpty)
        wallet.balance?.amount = 2.99
        XCTAssertTrue(try evaluate([paid], [wallet], policy: policy, defaults: defaults, active: active)
            .preview.targets.isEmpty)
    }
}
