import AgentMeterStatusKit
import XCTest
@testable import AgentMeterCoordinatorKit

final class CoordinatorFreshnessTests: XCTestCase {
    private var directory: URL!
    private var ledger: URL { directory.appendingPathComponent("ledger") }
    private var snapshot: URL { directory.appendingPathComponent("status.json") }
    private var file: URL { directory.appendingPathComponent("routing.json") }
    private let base = Date(timeIntervalSince1970: 1_767_268_800)
    private var now: Date!
    private var original: StatusSnapshot!
    private var elapsed: Duration = .zero
    private var steps = 0
    private var request = ""

    private func example(_ name: String) throws -> Data {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/coordinator")
        return try Data(contentsOf: folder.appendingPathComponent(name + ".json"))
    }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        now = base
        original = try StatusJSON.decode(example("status"))
        request = String(decoding: try example("request"), as: UTF8.self)
        try example("bindings").write(to: file)
        try publish(stale)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    private var stale: StatusSnapshot {
        var copy = original!
        copy.providers[0].asOf = base.addingTimeInterval(-300)
        return copy
    }

    private func publish(_ value: StatusSnapshot) throws {
        try StatusJSON.encode(value).write(to: snapshot, options: .atomic)
    }

    private func perform(
        _ command: String = "plan", wait: Int? = 2, body: String? = nil, preferences: Bool = false,
        failure: String? = nil, tick: @escaping (Int) throws -> Void = { _ in }
    ) throws -> [String: Any] {
        let stdin = directory.appendingPathComponent(UUID().uuidString)
        try Data((body ?? request).utf8).write(to: stdin)
        let input = try FileHandle(forReadingFrom: stdin)
        defer { try? input.close() }
        var args = [command, "--json", preferences ? "--preferences" : "--bindings", file.path, "--request", "-"]
        if let wait { args += ["--wait-for-fresh", String(wait)] }
        var clock = ObservationWaitClock()
        let start = ContinuousClock.now
        clock.instant = { start + self.elapsed }
        clock.sleep = { duration in
            self.elapsed += duration
            self.steps += 1
            self.now.addTimeInterval(0.25)
            try tick(self.steps)
        }
        let result = CoordinatorCommand.run(arguments: args, input: input, snapshotURL: snapshot,
                                            ledgerDirectory: ledger, waitClock: clock, now: { self.now })
        if let failure {
            XCTAssertNil(result.stdout)
            XCTAssertEqual(result.stderr, #"{"coordinatorVersion":1,"error":{"code":"\#(failure)"}}"#)
            return [:]
        }
        XCTAssertEqual(result.exitCode, 0, result.stderr ?? "")
        let data = Data(try XCTUnwrap(result.stdout).utf8)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["dryRun"] as? Bool, command == "plan")
        XCTAssertEqual(json["coordinatorVersion"] as? Int, 1)
        return json
    }

    private func plan(_ result: [String: Any]) throws -> WorkloadPlan {
        let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(result["plan"]))
        return try StatusJSON.makeDecoder().decode(WorkloadPlan.self, from: data)
    }

    func testArgumentsAndDefaultImmediate() throws {
        for flags in [["0"], ["61"], ["-1"], ["1.5"], ["+1"], ["2", "--wait-for-fresh", "3"], []] {
            let args = ["plan", "--json", "--bindings", file.path, "--request", "-", "--wait-for-fresh"] + flags
            let result = CoordinatorCommand.run(arguments: args, input: .nullDevice, snapshotURL: snapshot,
                                                ledgerDirectory: ledger)
            XCTAssertEqual(result.exitCode, 1)
            XCTAssertTrue(result.stderr?.contains("invalid_arguments") == true)
        }
        XCTAssertEqual(try plan(perform(wait: nil)).decisions.map(\.decision), ["defer", "defer"])
        XCTAssertEqual(steps, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
    }

    func testTimeoutIgnoresRewritesUnrelatedAndIncompleteObservations() throws {
        let result = try perform("reserve", wait: 1) { step in
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.ledger.path))
            var update = self.stale
            update.generatedAt = self.now
            if step >= 2 {
                update.providers.append(.init(id: "claude", displayName: "", state: "ready", asOf: self.now))
            }
            if step == 3 {
                update.providers[0].asOf = self.now
                update.providers[0].codexIdentity = nil
            }
            try self.publish(update)
        }
        XCTAssertEqual(elapsed, .seconds(1))
        let output = try plan(result)
        XCTAssertEqual(output.evaluatedAt, base.addingTimeInterval(1))
        XCTAssertEqual(output.decisions.first?.blocked.first?.reasonCodes, ["stale_observation"])
        XCTAssertEqual((result["reservations"] as? [Any])?.count, 0)
        XCTAssertEqual((result["retryGuidance"] as? [String: Any])?.count, 2)
    }

    func testIdentityRenewalAloneCanRestoreNewerSessionAndReloadPreferences() throws {
        try example("routing-preferences").write(to: file)
        let queue = String(decoding: try example("routing-queue"), as: UTF8.self)
        var expired = original!
        expired.providers[0].codexIdentity = .init(groupId: "codex", observedAt: base.addingTimeInterval(-300),
                                                   expiresAt: base)
        try publish(expired)
        let result = try perform(wait: 60, body: queue, preferences: true) { step in
            if step == 1 { try self.publish(expired) }
            if step == 2 {
                let updated = String(decoding: try self.example("routing-preferences"), as: UTF8.self)
                    .replacingOccurrences(of: "demo-codex", with: "changed")
                try Data(updated.utf8).write(to: self.file)
                try self.publish(self.original)
            }
        }
        XCTAssertEqual(steps, 2)
        XCTAssertEqual((result["targets"] as? [[String: String]])?.first?["instanceId"], "changed")
        XCTAssertEqual(try plan(result).decisions[1].measuredAt, original.providers[0].asOf)
    }

    func testSeparatePublicationsNeedBothProfilesAndCompletePool() throws {
        try example("routing-preferences").write(to: file)
        let queue = String(decoding: try example("routing-queue"), as: UTF8.self)
        var update = stale
        let short = WindowStatus(label: "", usedPercent: 10, resetsAt: base.addingTimeInterval(500),
                                 windowDurationSeconds: 18_000, pool: "gemini")
        let weekly = WindowStatus(label: "", usedPercent: 25, resetsAt: base.addingTimeInterval(5000),
                                  windowDurationSeconds: 604_800, pool: "gemini")
        update.providers.append(.init(id: "antigravity", displayName: "", state: "ready",
                                      windows: [short, weekly], asOf: base.addingTimeInterval(-301)))
        try publish(update)
        let result = try perform(body: queue, preferences: true) { step in
            switch step {
            case 1: update.providers[0] = self.original.providers[0]
            case 2:
                update.providers[1].asOf = self.now
                update.providers[1].windows = [short]
            case 3:
                update.providers[1].asOf = self.now
                update.providers[1].windows = [short, weekly]
            default: XCTFail("Complete observations should end the wait")
            }
            try self.publish(update)
        }
        XCTAssertEqual(steps, 3)
        XCTAssertEqual(try plan(result).decisions.map(\.routeId), [nil, "build", "research"])
    }

    func testHealthyExhaustedAndStaticReserveDoNotSleep() throws {
        try publish(original)
        XCTAssertEqual(try plan(perform()).decisions.last?.funding, "included")
        var empty = original!
        empty.providers[0].windows[0].usedPercent = 100
        try publish(empty)
        XCTAssertEqual(try plan(perform()).decisions.last?.blocked.first?.reasonCodes, ["exhausted"])
        var blocked = stale
        blocked.planningPolicy = .init(minimumRemainingPercent: 100)
        try publish(blocked)
        XCTAssertEqual(try plan(perform()).decisions.last?.decision, "defer")
        XCTAssertEqual(steps, 0)
    }

    func testPaidFallbackWaitsAndFinalEvaluationUsesChangedPolicyAndBindings() throws {
        let body = """
        {"requestVersion":1,"policy":{"allowMetered":true,"maxSpendUSD":3},
         "routes":[{"routeId":"build","providerId":"codex","pool":"shared"},
                   {"routeId":"api","providerId":"openrouter","pool":"wallet","maxCostUSD":1}],
         "jobs":[{"jobId":"job","priority":1,"eligibleRouteIds":["build","api"]}],"inFlight":[]}
        """
        let bindings = """
        {"bindingsVersion":1,"bindings":[
          {"routeId":"build","providerId":"codex","pool":"shared","instanceId":"old","model":"model-id"},
          {"routeId":"api","providerId":"openrouter","pool":"wallet","instanceId":"api","model":"model-id"}]}
        """
        try Data(bindings.utf8).write(to: file)
        var paid = stale
        paid.planningPolicy = .init(allowMetered: true, maxSpendUSD: 3)
        paid.providers.append(.init(id: "openrouter", displayName: "", state: "ready",
                                    balance: .init(amount: 4, currency: "USD", kind: "remaining",
                                                   unit: "USD", scope: "account"), asOf: base))
        try publish(paid)
        XCTAssertEqual(try plan(perform(wait: nil, body: body)).decisions[0].funding, "metered")
        let restored = try perform(body: body) { _ in
            var fresh = paid
            fresh.providers[0] = self.original.providers[0]
            try self.publish(fresh)
        }
        XCTAssertEqual(steps, 1)
        XCTAssertEqual(try plan(restored).decisions[0].funding, "included")
        try publish(paid)
        let result = try perform("reserve", body: body) { step in
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.ledger.path))
            if step == 3 {
                paid.providers[0] = self.original.providers[0]
                paid.planningPolicy = .init(minimumRemainingPercent: 70)
                try self.publish(paid)
            }
        }
        XCTAssertEqual(steps, 3)
        XCTAssertEqual(try plan(result).decisions[0].blocked.map(\.reasonCodes), [["below_reserve"], ["metered_disabled"]])
        XCTAssertEqual((result["reservations"] as? [Any])?.count, 0)
        try publish(stale)
        _ = try perform("reserve", body: body, failure: "invalid_bindings") { _ in
            try self.publish(self.original)
            try Data("{}".utf8).write(to: self.file)
        }
    }

    func testTotalAcrossPoolsBothFormsAndDisableWithExistingHolds() throws {
        var limited = try StatusJSON.decode(example("status-total-limit"))
        try publish(limited)
        try example("routing-preferences").write(to: file)
        let queue = String(decoding: try example("routing-queue"), as: UTF8.self)
        func checkFull(_ result: [String: Any], job: String, route: String) throws {
            let decision = try XCTUnwrap(plan(result).decisions.first { $0.jobId == job })
            XCTAssertEqual(decision.decision, "defer")
            XCTAssertEqual(decision.blocked.first?.reasonCodes, ["total_slots_full"])
            let guidance = try XCTUnwrap(result["retryGuidance"] as? [String: [String: [String: [String]]]])
            XCTAssertEqual(guidance[job]?[route], ["actions": ["wait_for_slot"]])
        }
        for command in ["plan", "reserve"] {
            let result = try perform(command, body: queue, preferences: true)
            XCTAssertEqual(try plan(result).decisions.map(\.routeId), [nil, "build", nil])
            try checkFull(result, job: "j3", route: "research")
        }
        let holds = ReservationLedger(directory: ledger)
        let first = try XCTUnwrap(holds.reservations().first)
        XCTAssertEqual(first.jobId, "j2")
        let outside = """
        {"queueVersion":1,"jobs":[{"jobId":"new","taskType":"coding","priority":1}],
         "inFlight":[{"jobId":"outside","routeId":"build"}]}
        """
        limited.planningPolicy?.maxConcurrentTotal = 2
        try publish(limited)
        try checkFull(perform("reserve", body: outside, preferences: true), job: "new", route: "build")
        let research = """
        {"queueVersion":1,"jobs":[{"jobId":"research","taskType":"summarize","priority":1}],"inFlight":[]}
        """
        let next = try perform("reserve", body: research, preferences: true)
        XCTAssertEqual(try plan(next).decisions.first?.routeId, "research")
        limited.planningPolicy?.maxConcurrentTotal = 1
        try publish(limited)
        try example("bindings").write(to: file)
        let other = request.replacingOccurrences(of: "j2", with: "other")
        for command in ["plan", "reserve"] {
            let full = try perform(command, body: other)
            try checkFull(full, job: "other", route: "build")
            XCTAssertEqual((full["targets"] as? [Any])?.count, 0)
            XCTAssertEqual(try holds.reservations().count, 2)
        }
        try holds.release(id: first.id)
        try checkFull(perform(body: other), job: "other", route: "build")
        limited.planningPolicy?.maxConcurrentTotal = nil
        try publish(limited)
        let restored = try perform("reserve", body: other)
        XCTAssertEqual((restored["reservations"] as? [Any])?.count, 2)
        XCTAssertEqual(try holds.reservations().map(\.jobId), ["research", "j1", "other"])
        XCTAssertEqual(steps, 0)
    }

    func testWaitRechecksTotalAfterAnotherPoolReservesAndReleaseRestoresCapacity() throws {
        let limited = try StatusJSON.decode(example("status-total-limit"))
        let research = """
        {"queueVersion":1,"jobs":[{"jobId":"other","taskType":"summarize","priority":1}],"inFlight":[]}
        """
        let result = try perform("reserve") { _ in
            try self.publish(limited)
            try self.example("routing-preferences").write(to: self.file)
            let winner = try self.perform("reserve", wait: nil, body: research, preferences: true)
            XCTAssertEqual((winner["reservations"] as? [Any])?.count, 1)
            try self.example("bindings").write(to: self.file)
        }
        XCTAssertEqual(steps, 1)
        XCTAssertEqual((result["reservations"] as? [Any])?.count, 0)
        XCTAssertEqual(try plan(result).decisions[1].blocked.first?.reasonCodes, ["total_slots_full"])
        var staleJob = limited
        staleJob.providers[0].asOf = base.addingTimeInterval(-300)
        try publish(staleJob)
        _ = try perform("reserve") { _ in XCTFail("Usage cannot free an outstanding slot") }
        let holds = ReservationLedger(directory: ledger)
        try holds.release(id: XCTUnwrap(holds.reservations().first?.id))
        try publish(limited)
        XCTAssertEqual(try plan(perform("reserve")).decisions.map(\.routeId), [nil, "build"])
    }

    func testConcurrentReservationWinsDuringSleepAndStaleHoldStillCounts() throws {
        let other = request.replacingOccurrences(of: "j2", with: "other")
        let result = try perform("reserve") { step in
            guard step == 1 else { return }
            try self.publish(self.original)
            let winner = try self.perform("reserve", wait: nil, body: other)
            XCTAssertEqual((winner["reservations"] as? [Any])?.count, 1)
        }
        XCTAssertEqual(steps, 1)
        XCTAssertEqual((result["reservations"] as? [Any])?.count, 0)
        XCTAssertEqual(try plan(result).decisions[0].blocked[0].reasonCodes, ["pool_slots_full"])
        try publish(stale)
        let blocked = try perform("reserve") { _ in
            // The initialized ledger must also be available during a wait.
            XCTAssertEqual(try ReservationLedger(directory: self.ledger).reservations().map(\.jobId), ["other"])
            try self.publish(self.original)
        }
        XCTAssertEqual(steps, 2)
        XCTAssertEqual(try plan(blocked).decisions[1].blocked[0].reasonCodes, ["pool_slots_full"])
        try publish(stale)
        _ = try perform("reserve", wait: 1, failure: "reservation_pool_unavailable")
        XCTAssertEqual(try ReservationLedger(directory: ledger).reservations().map(\.jobId), ["other"])
    }

    func testStaleInFlightIsNeverDropped() throws {
        let body = request.replacingOccurrences(of: #""inFlight": []"#,
                                                 with: #""inFlight":[{"jobId":"active","routeId":"build"}]"#)
        _ = try perform(wait: 1, body: body, failure: "invalid_in_flight")
        XCTAssertEqual(elapsed, .seconds(1))
        let result = try perform(body: body) { _ in try self.publish(self.original) }
        XCTAssertEqual(steps, 5)
        XCTAssertEqual(try plan(result).decisions.last?.blocked.first?.reasonCodes, ["pool_slots_full"])
    }
}
