@testable import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import XCTest

final class QuotaPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_767_268_800)
    private let alias = "codex:11111111-1111-4111-8111-111111111111"
    private var directory: URL!
    private var policyURL: URL { directory.appendingPathComponent("policy") }
    private var snapshotURL: URL { directory.appendingPathComponent("snapshot") }
    private var ledger: URL { directory.appendingPathComponent("ledger") }
    private var example: Data!
    private let burn = #"{"quotaPolicyVersion":1,"burnBeforeResetMinutes":60,"reserves":[]}"#

    private struct Output: Decodable {
        struct Evidence: Decodable {
            struct Pool: Decodable {
                let poolKey: String
                let minimumRemainingPercent: Double
                let usableHeadroomPercent: Double
                let limitingResetAt: Date
                let reasonCodes: [String]
                let burnRank: Int?
            }
            let pools: [Pool]
        }
        let quotaPolicy: Evidence?
        let plan: WorkloadPlan
        let retryGuidance: RetryGuidance.ByJob
        let reservations: [ReservationRecord]?
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        example = try Data(contentsOf: root.appendingPathComponent("docs/coordinator/quota-policy.json"))
        try example.write(to: policyURL)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    private func profile(_ id: String, _ short: Double, _ seconds: Double,
                         weekly: Double = 95, later: Double = 5000) -> ProviderStatus {
        let windows = [
            WindowStatus(label: "", usedPercent: 100 - short, resetsAt: now.addingTimeInterval(seconds),
                         windowDurationSeconds: 18000, pool: "shared"),
            WindowStatus(label: "", usedPercent: 100 - weekly, resetsAt: now.addingTimeInterval(later),
                         windowDurationSeconds: 604800, pool: "shared")
        ]
        var row = ProviderStatus(id: id, displayName: "private", state: "ready", windows: windows, asOf: now)
        if id.hasPrefix("codex") {
            row.codexIdentity = .init(groupId: "codex", observedAt: now, expiresAt: now.addingTimeInterval(250))
        }
        return row
    }

    private func publish(_ rows: [ProviderStatus], defaults: WorkloadPolicy = .init()) throws {
        let snapshot = StatusSnapshot(generatedAt: now, appVersion: "test", providers: rows, planningPolicy: defaults)
        try StatusJSON.encode(snapshot).write(to: snapshotURL)
    }

    private func command(
        _ operation: String, _ ids: [String], preferences: Bool = false, job: String = "j",
        eligible: [String]? = nil, extraJobs: [[String: Any]] = [], policy: [String: Any] = [:],
        flags: [String]? = nil, tick: (() throws -> Void)? = nil
    ) throws -> CoordinatorCommand.Result {
        let names = ids.indices.map { "r\($0)" }
        let bindings = zip(names, ids).map { name, id in
            ["routeId": name, "providerId": id, "pool": id == "openrouter" ? "wallet" : "shared",
             "instanceId": name, "model": id == "claude" ? "claude-sonnet-5" : "demo-model"]
        }
        var jobs = [["jobId": job, "priority": 2, "eligibleRouteIds": eligible ?? names, "maxCostUSD": 2] as [String: Any]]
        jobs += extraJobs
        var queue: [String: Any] = ["policy": policy, "inFlight": []]
        let routing: [String: Any]
        if preferences {
            routing = ["preferencesVersion": 1, "routes": bindings,
                       "tasks": [["taskType": "code", "eligibleRouteIds": names]]]
            queue["queueVersion"] = 1
            for index in jobs.indices { jobs[index]["taskType"] = "code" }
        } else {
            routing = ["bindingsVersion": 1, "bindings": bindings]
            queue["requestVersion"] = 1
            queue["routes"] = bindings.map { $0.filter { !["instanceId", "model"].contains($0.key) } }
        }
        queue["jobs"] = jobs
        let file = directory.appendingPathComponent("routes")
        let stdin = directory.appendingPathComponent("input")
        try JSONSerialization.data(withJSONObject: routing).write(to: file)
        try JSONSerialization.data(withJSONObject: queue).write(to: stdin)
        let input = try FileHandle(forReadingFrom: stdin)
        defer { try? input.close() }
        var args = [operation, "--json", preferences ? "--preferences" : "--bindings", file.path, "--request", "-"]
        args += flags ?? ["--quota-policy", policyURL.path]
        var clock = ObservationWaitClock()
        if let tick {
            args += ["--wait-for-fresh", "1"]
            var instant = ContinuousClock.now
            clock.instant = { instant }
            clock.sleep = { duration in instant += duration; try tick() }
        }
        return CoordinatorCommand.run(arguments: args, input: input, snapshotURL: snapshotURL,
                                      ledgerDirectory: ledger, waitClock: clock, now: { self.now })
    }

    private func output(_ result: CoordinatorCommand.Result) throws -> Output {
        XCTAssertEqual(result.exitCode, 0, result.stderr ?? "")
        let json = try XCTUnwrap(result.stdout)
        XCTAssertFalse(json.contains("private"))
        return try StatusJSON.makeDecoder().decode(Output.self, from: Data(json.utf8))
    }

    private func checkFailure(_ result: CoordinatorCommand.Result, _ code: String, exit: Int32 = 1) {
        XCTAssertEqual(result.exitCode, exit)
        XCTAssertNil(result.stdout)
        XCTAssertEqual(result.stderr, #"{"coordinatorVersion":1,"error":{"code":"\#(code)"}}"#)
    }

    private func both(_ ids: [String], preferences: Bool = false, policy: [String: Any] = [:],
                      check: (Output) throws -> Void) throws {
        for op in ["plan", "reserve"] {
            let response = try output(command(op, ids, preferences: preferences, policy: policy))
            try check(response)
            if op == "reserve" {
                let rows = try XCTUnwrap(response.reservations)
                XCTAssertEqual(rows.map(\.poolKey), response.plan.decisions.compactMap(\.poolKey))
                for row in rows { try ReservationLedger(directory: ledger).release(id: row.id) }
            } else { XCTAssertNil(response.reservations) }
        }
    }

    func testWorkedExampleAndLegacyOrdering() throws {
        let ids = ["codex", "claude"]
        try publish([profile("codex", 90, 60, weekly: 25), profile("claude", 45, 1800)])
        let legacy = try output(command("plan", ids, flags: []))
        XCTAssertNil(legacy.quotaPolicy)
        XCTAssertEqual(legacy.plan.decisions[0].routeId, "r0")
        for preferences in [false, true] {
            try both(ids, preferences: preferences, policy: ["prioritizeExpiringQuota": false]) { result in
                XCTAssertEqual(result.plan.decisions[0].routeId, "r1")
                let pools = try XCTUnwrap(result.quotaPolicy?.pools)
                XCTAssertEqual(pools.count, 2)
                XCTAssertEqual(pools[0].usableHeadroomPercent, 5)
                XCTAssertEqual(pools[0].limitingResetAt, now.addingTimeInterval(5000))
                XCTAssertEqual(pools[0].reasonCodes, ["pool_reserve", "outside_horizon"])
                XCTAssertNil(pools[0].burnRank)
                XCTAssertEqual(pools[1].usableHeadroomPercent, 35)
                XCTAssertEqual(pools[1].burnRank, 1)
            }
        }
    }

    func testHeadroomHorizonAndEqualLimits() throws {
        let ids = ["codex", "claude"]
        for first in [profile("codex", 20.01, 60), profile("codex", 50, 60),
                      profile("codex", 80, 60, weekly: 80), profile("codex", 80, 3600.1)] {
            try publish([first, profile("claude", 45, 3600)])
            try both(ids) { XCTAssertEqual($0.plan.decisions[0].routeId, "r1") }
        }
        try Data(burn.utf8).write(to: policyURL)
        try publish([profile("codex", 50, 60), profile("claude", 50, 60)])
        for order in [ids, Array(ids.reversed())] {
            try both(order) {
                XCTAssertEqual($0.quotaPolicy?.pools.map(\.burnRank), [1, 1])
                XCTAssertEqual($0.plan.decisions[0].routeId, "r0")
            }
        }
        try publish([profile("codex", 50, 61), profile("claude", 50, 60)])
        try both(ids) { XCTAssertEqual($0.plan.decisions[0].routeId, "r1") }
        try publish([profile("codex", 50, 4200), profile("claude", 90, 4100)])
        try both(ids) { XCTAssertEqual($0.plan.decisions[0].routeId, "r0") }
    }

    func testOutsidePrimaryStrictestAliasReserveAndRetry() throws {
        var primary = profile("codex", 90, 200)
        primary.asOf = now.addingTimeInterval(-1)
        try publish([primary, profile(alias, 15, 60, weekly: 20)])
        try both([alias], preferences: true) { result in
            XCTAssertEqual(result.plan.decisions[0].blocked.first?.reasonCodes, ["below_reserve"])
            XCTAssertEqual(result.retryGuidance["j"]?["r0"]?.recheckAfter, now.addingTimeInterval(5000))
            XCTAssertEqual(result.quotaPolicy?.pools.first?.poolKey, "codex/shared")
        }
        let reserves = """
        {"quotaPolicyVersion":1,"reserves":[
          {"providerId":"codex","pool":"shared","minimumRemainingPercent":12},
          {"providerId":"\(alias)","pool":"shared","minimumRemainingPercent":20}]}
        """
        try Data(reserves.utf8).write(to: policyURL)
        try publish([primary, profile(alias, 20, 60)])
        try both(["codex", alias]) { result in
            XCTAssertEqual(result.quotaPolicy?.pools.count, 1)
            XCTAssertEqual(result.plan.decisions[0].blocked.map(\.reasonCodes), [["below_reserve"], ["below_reserve"]])
        }
        try both(["codex"], policy: ["minimumRemainingPercent": 100]) { result in
            XCTAssertEqual(result.quotaPolicy?.pools.first?.minimumRemainingPercent, 100)
            XCTAssertEqual(result.retryGuidance["j"]?["r0"]?.actions, [.reviewPolicy])
        }
        try publish([primary, profile(alias, 0, 60, weekly: 18)])
        try both([alias]) {
            XCTAssertEqual($0.retryGuidance["j"]?["r0"]?.recheckAfter, now.addingTimeInterval(5000))
        }
    }

    func testAugmentAndExistingHoldsRespectTaskRestrictions() throws {
        let ids = ["codex", alias, "claude"]
        try publish([profile("codex", 90, 300), profile(alias, 90, 300), profile("claude", 40, 600)])
        let extra: [[String: Any]] = [["jobId": "narrow", "priority": 1, "eligibleRouteIds": ["r1"]]]
        for operation in ["plan", "reserve"] {
            let result = try output(command(operation, ids, preferences: true, extraJobs: extra))
            XCTAssertEqual(result.plan.decisions.map(\.routeId), ["r2", "r1"])
            XCTAssertEqual(result.quotaPolicy?.pools.count, 2)
            XCTAssertEqual(result.plan.decisions.last?.validUntil, now.addingTimeInterval(250))
        }
        for operation in ["plan", "reserve"] {
            let result = try output(command(operation, ["codex"], job: "next"))
            XCTAssertEqual(result.plan.decisions[0].blocked.first?.reasonCodes, ["pool_slots_full"])
            XCTAssertEqual(result.retryGuidance["next"]?["r0"]?.actions, [.waitForSlot])
        }
        XCTAssertEqual(try ReservationLedger(directory: ledger).reservations().count, 2)
    }

    func testStaleAndPaidSafeguards() throws {
        let wallet = ProviderStatus(id: "openrouter", displayName: "", state: "ready",
                                    balance: .init(amount: 2, currency: "USD", kind: "remaining",
                                                   unit: "USD", scope: "account"), asOf: now)
        var stale = profile("claude", 90, 20)
        stale.asOf = now.addingTimeInterval(-300)
        let ids = ["codex", "claude", "openrouter"]
        let rows = [profile("codex", 20, 50), stale, wallet]
        let paid: [String: Any] = ["allowMetered": true, "maxSpendUSD": 2]
        try publish(rows)
        try both(ids, policy: paid) { result in
            XCTAssertEqual(result.plan.decisions[0].blocked.map(\.reasonCodes),
                           [["below_reserve"], ["stale_observation"], ["metered_disabled"]])
            XCTAssertEqual(result.quotaPolicy?.pools.count, 1)
        }
        try publish(rows, defaults: .init(allowMetered: true, maxSpendUSD: 1))
        try both(ids) { XCTAssertEqual($0.plan.decisions[0].blocked.last?.reasonCodes, ["metered_disabled"]) }
        try both(ids, policy: paid) { XCTAssertEqual($0.plan.decisions[0].blocked.last?.reasonCodes, ["budget_exceeded"]) }
        try publish(rows, defaults: .init(allowMetered: true, maxSpendUSD: 2))
        try both(ids, policy: paid) { XCTAssertEqual($0.plan.decisions[0].funding, "metered") }
    }

    func testUnverifiablePrimaryFailsClosedAndWaitReloadsPolicy() throws {
        var stale = profile("codex", 50, 600)
        stale.asOf = now.addingTimeInterval(-300)
        let fresh = profile(alias, 50, 600)
        var expired = profile("codex", 50, 600)
        expired.codexIdentity?.expiresAt = now
        for rows in [[fresh], [stale, fresh], [expired, fresh], [fresh, stale, stale]] {
            try publish(rows)
            for op in ["plan", "reserve"] {
                checkFailure(try command(op, [alias]), "quota_policy_pool_unavailable", exit: 2)
            }
        }
        for op in ["plan", "reserve"] {
            try example.write(to: policyURL)
            try publish([stale, fresh])
            var steps = 0
            let result = try output(command(op, [alias], preferences: true) {
                steps += 1
                try self.publish([self.profile("codex", 50, 600), fresh])
                let tighter = String(decoding: self.example, as: UTF8.self).replacingOccurrences(of: ": 20", with: ": 100")
                try Data(tighter.utf8).write(to: self.policyURL)
            })
            XCTAssertEqual(steps, 1)
            XCTAssertEqual(result.retryGuidance["j"]?["r0"]?.actions, [.reviewPolicy])
            XCTAssertEqual(result.plan.decisions.first?.decision, "defer")
        }
        XCTAssertTrue(try ReservationLedger(directory: ledger).reservations().isEmpty)
    }

    func testAdmissionRechecksEveryWindowAgainstPoolReserve() throws {
        let snapshot = StatusSnapshot(generatedAt: now, appVersion: "test",
                                      providers: [profile("codex", 80, 100, weekly: 20)])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/coordinator")
        let evaluation = try CoordinatorPlanning.evaluate(request: Data(contentsOf: root.appendingPathComponent("request.json")),
            bindings: Data(contentsOf: root.appendingPathComponent("bindings.json")), loadSnapshot: { snapshot }, now: { now })
        var proposal = try evaluation.proposal()
        XCTAssertEqual(proposal.claims.count, 1)
        proposal.poolRules.reserves["codex/shared"] = 20
        XCTAssertThrowsError(try proposal.validate(active: [], at: now)) {
            XCTAssertEqual($0 as? ReservationError, .unavailable)
        }
    }

    func testFractionalFloorAtEqualityAndReserveOnlyOrdering() throws {
        let policy = """
        {"quotaPolicyVersion":1,"reserves":[
          {"providerId":"codex","pool":"shared","minimumRemainingPercent":20.4}]}
        """
        try Data(policy.utf8).write(to: policyURL)
        // 100 - 79.6 is just above 20.4 in binary floating point.
        try publish([profile("codex", 20.4, 60)])
        try both(["codex"]) { result in
            XCTAssertEqual(result.plan.decisions[0].blocked.first?.reasonCodes, ["below_reserve"])
            XCTAssertEqual(result.quotaPolicy?.pools.first?.usableHeadroomPercent, 0)
            XCTAssertEqual(result.retryGuidance["j"]?["r0"]?.recheckAfter, now.addingTimeInterval(60))
        }
        try publish([profile("codex", 20.41, 60), profile("claude", 90, 900)])
        try both(["claude", "codex"]) { XCTAssertEqual($0.plan.decisions.first?.routeId, "r1") }
        try both(["claude", "codex"], policy: ["prioritizeExpiringQuota": false]) {
            XCTAssertEqual($0.plan.decisions.first?.routeId, "r0")
        }
    }

    func testStrictPolicyAndFileFailuresPrecedeLedgerWrites() throws {
        let row = #"{"providerId":"codex","pool":"shared","minimumRemainingPercent":20}"#
        for invalid in ["{}", burn + "{}", burn.replacingOccurrences(of: "60", with: "0"),
                        burn.replacingOccurrences(of: "60", with: "1441"),
                        burn.replacingOccurrences(of: "60", with: "1.5"),
                        burn.replacingOccurrences(of: "60", with: "null"),
                        burn.replacingOccurrences(of: "60", with: "6e1"),
                        burn.replacingOccurrences(of: "60", with: "60,\"allowMetered\":true"),
                        burn.replacingOccurrences(of: "60", with: "60,\"reserves\":[]"),
                        burn.replacingOccurrences(of: "[]", with: "[\(row),\(row)]"),
                        burn.replacingOccurrences(of: "[]", with: "[\(row)]").replacingOccurrences(of: "20", with: "101"),
                        burn.replacingOccurrences(of: "[]", with: "[\(row)]").replacingOccurrences(of: "codex", with: "openrouter")] {
            try Data(invalid.utf8).write(to: policyURL)
            checkFailure(try command("reserve", ["codex"]), "invalid_quota_policy")
        }
        try Data(burn.replacingOccurrences(of: ":1,", with: ":2,").utf8).write(to: policyURL)
        checkFailure(try command("reserve", ["codex"]), "unsupported_quota_policy_version", exit: 5)
        try Data(repeating: 32, count: QuotaPolicy.maxBytes + 1).write(to: policyURL)
        checkFailure(try command("reserve", ["codex"]), "quota_policy_too_large")
        for flags in [["--quota-policy"], ["--quota-policy", "-"], ["--quota-policy", "a", "--quota-policy", "b"]] {
            checkFailure(try command("reserve", ["codex"], flags: flags), "invalid_arguments")
        }
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: policyURL)
        checkFailure(try command("reserve", ["codex"], flags: ["--quota-policy", link.path]), "quota_policy_unreadable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
    }
}
