import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import Foundation
import XCTest

final class RoutingPreferencesTests: XCTestCase {
    func testExamplesExpandAndFeedExistingPlanner() throws {
        let preferences = try fixture("docs/coordinator/routing-preferences.json")
        XCTAssertEqual(preferences, RoutingPreferences.examplePreferences)
        try RoutingPreferences.validate(preferences)
        let output = try RoutingPreferences.expand(
            queueData: fixture("docs/coordinator/routing-queue.json"), preferencesData: preferences
        )
        XCTAssertEqual(
            try object(output.bindingsData),
            try object(data("""
            {"bindingsVersion":1,"bindings":[
              {"routeId":"build","providerId":"codex","pool":"shared",
               "instanceId":"demo-codex","model":"demo-coding-model"},
              {"routeId":"research","providerId":"antigravity","pool":"gemini",
               "instanceId":"demo-antigravity","model":"gemini-demo-research-model"}
            ]}
            """))
        )
        XCTAssertEqual(
            try object(output.workloadData),
            try object(data("""
            {"requestVersion":1,"policy":{"prioritizeExpiringQuota":false},
             "routes":[{"routeId":"build","providerId":"codex","pool":"shared"},
                       {"routeId":"research","providerId":"antigravity","pool":"gemini"}],
             "jobs":[{"jobId":"j1","eligibleRouteIds":["build"],"priority":1},
                     {"jobId":"j2","eligibleRouteIds":["build"],"priority":3},
                     {"jobId":"j3","eligibleRouteIds":["research"],"priority":2}],
             "inFlight":[]}
            """))
        )

        let plan = try WorkloadPlanner.plan(request: output.workloadData, report: report())
        XCTAssertEqual(plan.decisions.map(\.routeId), [nil, "build", "research"])
        XCTAssertEqual(plan.decisions[0].blocked.first?.reasonCodes, ["pool_slots_full"])
    }

    func testNarrowingKeepsSavedOrderAndCannotRouteAroundUnavailableQuota() throws {
        let both = try expand(queue(eligible: #"["build","research"]"#))
        var observed = try report()
        XCTAssertEqual(try WorkloadPlanner.plan(request: both.workloadData, report: observed)
            .decisions.first?.routeId, "research")
        // With expiring quota preferred, the same queue follows the earlier reset.
        let expiring = WorkloadPolicy(prioritizeExpiringQuota: true)
        observed.ranked[0].windows[0].resetsAt = observed.evaluatedAt.addingTimeInterval(120)
        XCTAssertEqual(try WorkloadPlanner.plan(request: both.workloadData, report: observed, defaults: expiring)
            .decisions.first?.routeId, "build")
        XCTAssertEqual(try WorkloadPlanner.plan(
            request: both.workloadData, report: observed, defaults: .init(prioritizeExpiringQuota: false)
        ).decisions.first?.routeId, "research")

        let narrowed = try expand(queue(eligible: #"["research"]"#))
        observed.ranked.removeAll { $0.pool == "gemini" }
        let decision = try XCTUnwrap(WorkloadPlanner.plan(request: narrowed.workloadData, report: observed).decisions.first)
        XCTAssertNil(decision.routeId)
        XCTAssertEqual(decision.blocked.map(\.routeId), ["research"])
        XCTAssertEqual(decision.blocked.first?.reasonCodes, ["unknown_pool"])
    }

    func testInFlightRoutesAreKeptEvenWhenAbsentFromTaskAllowlists() throws {
        let preferences = """
        {"preferencesVersion":1,"routes":[
          {"routeId":"build","providerId":"codex","pool":"shared","instanceId":"demo-codex","model":"coding"},
          {"routeId":"old","providerId":"codex:11111111-1111-4111-8111-111111111111",
           "pool":"shared","instanceId":"demo-codex-alt","model":"coding"}
        ],"tasks":[{"taskType":"coding","eligibleRouteIds":["build"]}]}
        """
        let input = """
        {"queueVersion":1,"jobs":[{"jobId":"j1","taskType":"coding","priority":1}],
         "inFlight":[{"jobId":"running","routeId":"old"}]}
        """
        let output = try expand(input, preferences: data(preferences))
        let plan = try WorkloadPlanner.plan(request: output.workloadData, report: report())
        XCTAssertEqual(plan.decisions[0].blocked.first?.reasonCodes, ["pool_slots_full"])
    }

    func testCustomTaskPreservesExactCostsAndPaidAuthorityStaysPerRequest() throws {
        let preferences = data("""
        {"preferencesVersion":1,
         "routes":[{"routeId":"api","providerId":"openrouter","pool":"wallet",
                    "instanceId":"demo-api","model":"demo/worker-v1.2"}],
         "tasks":[{"taskType":"summarize","eligibleRouteIds":["api"]}]}
        """)
        let input = """
        {"queueVersion":1,"policy":{"allowMetered":true,"maxSpendUSD":0.30,"maxConcurrentPerPool":2,
           "minimumRemainingPercent":0.00000000000001},
         "routeCosts":[{"routeId":"api","maxCostUSD":0.20}],
         "jobs":[{"jobId":"next","taskType":"summarize","priority":-4,"maxCostUSD":0.11}],
         "inFlight":[{"jobId":"already","routeId":"api","maxCostUSD":0.10}]}
        """
        var observed = try report()
        observed.metered[0].resources[0].amount = Decimal(string: "0.30")
        let paidDefaults = WorkloadPolicy(allowMetered: true, maxSpendUSD: 2)
        let output = try expand(input, preferences: preferences)
        XCTAssertTrue(String(decoding: output.bindingsData, as: UTF8.self).contains("demo/worker-v1.2"))
        XCTAssertEqual(try WorkloadPlanner.plan(request: output.workloadData, report: observed, defaults: paidDefaults)
            .decisions.first?.maxCostUSD, Decimal(string: "0.20"))
        XCTAssertNil(try WorkloadPlanner.plan(request: output.workloadData, report: observed).decisions.first?.routeId)
        let noRequestConsent = try expand(input.replacingOccurrences(of: #""allowMetered":true,"#, with: ""),
                                          preferences: preferences)
        XCTAssertNil(try WorkloadPlanner.plan(
            request: noRequestConsent.workloadData, report: observed, defaults: paidDefaults
        ).decisions.first?.routeId)
        observed.metered[0].resources[0].amount = Decimal(string: "0.299")
        XCTAssertEqual(try WorkloadPlanner.plan(request: output.workloadData, report: observed, defaults: paidDefaults)
            .decisions.first?.blocked.first?.reasonCodes, ["insufficient_balance"])
    }

    func testPreferencesRejectAmbiguousAndUnsafeDeclarations() {
        let example = String(decoding: RoutingPreferences.examplePreferences, as: UTF8.self)
        let invalid: [(String, String, RoutingPreferencesError)] = [
            (#""preferencesVersion": 1"#, #""preferencesVersion": 2"#, .unsupportedPreferencesVersion),
            (#""preferencesVersion": 1"#, #""preferencesVersion": 1, "allowMetered": true"#, .invalidPreferences),
            (#""routeId": "research""#, #""routeId": "build""#, .conflictingRoute),
            (#""instanceId": "demo-antigravity""#, #""instanceId": "demo-codex""#, .conflictingRoute),
            (#""taskType": "review""#, #""taskType": "coding""#, .invalidTask),
            (#"["research", "build"]"#, #"["research", "research"]"#, .invalidTask),
            (#"["research", "build"]"#, #"[]"#, .invalidTask),
            (#"["research", "build"]"#, #"["unknown"]"#, .unknownRoute),
            (#""pool": "shared""#, #""pool": "shared", "pool": "wallet""#, .invalidPreferences),
            (#""pool": "shared""#, #""pool": "shared", "maxCostUSD": 1"#, .invalidPreferences),
            (#""pool": "shared""#, #""pool": "shared", "token": "private-value""#, .invalidPreferences),
            (#""demo-coding-model""#, #""d\u0065mo""#, .invalidPreferences),
            (#""demo-coding-model""#, #""demo user@example.com""#, .invalidRoute),
            (#""demo-coding-model""#, #""demo/../private""#, .invalidRoute),
            (#""demo-coding-model""#, #""auto""#, .invalidRoute),
            (#""demo-coding-model""#, #""vendor/claude-opus-5-5""#, .invalidRoute),
            (#""gemini-demo-research-model""#, #""gpt-unknown""#, .invalidRoute),
            (#""demo-coding-model""#, #""demo-coding-model","#, .invalidPreferences)
        ]
        for (from, to, code) in invalid {
            XCTAssertThrowsError(try RoutingPreferences.validate(data(example.replacingOccurrences(of: from, with: to)))) {
                XCTAssertEqual($0 as? RoutingPreferencesError, code)
                XCTAssertEqual($0.localizedDescription, code.rawValue)
            }
        }
        let duplicateWorker = example.replacingOccurrences(of: "demo-antigravity", with: "demo-codex")
            .replacingOccurrences(of: "gemini-demo-research-model", with: "demo-coding-model")
            .replacingOccurrences(of: #""providerId": "antigravity""#, with: #""providerId": "codex""#)
        XCTAssertThrowsError(try RoutingPreferences.validate(data(duplicateWorker))) {
            XCTAssertEqual($0 as? RoutingPreferencesError, .conflictingRoute)
        }
    }

    func testQueueRejectsUnsafeAndIncompatibleInputs() {
        let invalid: [(String, RoutingPreferencesError)] = [
            (queue(task: "missing"), .unknownTaskType),
            (queue(task: "review", eligible: #"["research","build"]"#), .routeNotAllowed),
            (queue(eligible: #"["missing"]"#), .unknownRoute),
            (queue(eligible: #"["build","build"]"#), .invalidJob),
            (queue(eligible: "[]"), .noCompatibleRoutes),
            (queue(eligible: "null"), .invalidQueue),
            (queue().replacingOccurrences(of: #""inFlight":[]"#, with: #""inFlight":[{"jobId":"j1","routeId":"build"}]"#),
             .invalidInFlight),
            (queue().replacingOccurrences(of: #""inFlight":[]"#, with: #""inFlight":[{"jobId":"active","routeId":"missing"}]"#),
             .unknownRoute),
            (queue().replacingOccurrences(of: #""inFlight":[]"#, with: #""inFlight":[{"jobId":"active","routeId":"build","prompt":"private"}]"#),
             .invalidQueue),
            (queue().replacingOccurrences(of: #","inFlight":[]"#, with: ""), .invalidQueue),
            (queue().replacingOccurrences(of: #""queueVersion":1"#, with: #""queueVersion":2"#), .unsupportedQueueVersion),
            (queue().replacingOccurrences(of: #""queueVersion":1"#, with: #""queueVersion":true"#), .invalidQueue),
            (queue().replacingOccurrences(of: #""priority":1"#, with: #""priority":1, "priority":2"#), .invalidQueue),
            (queue().replacingOccurrences(of: #""priority":1"#, with: #""priority":1000001"#), .invalidJob),
            (queue().replacingOccurrences(of: #""priority":1"#, with: #""priority":1, "maxCostUSD":0.009"#), .invalidJob),
            (queue().replacingOccurrences(of: #""priority":1"#, with: #""priority":1, "maxCostUSD":0.01e0"#), .invalidQueue),
            (queue().replacingOccurrences(of: #""priority":1"#, with: #""priority":1, "maxCostUSD":0.0100000000000001"#),
             .invalidQueue),
            (queue(extra: #","policy":{"maxConcurrentPerPool":65}"#), .invalidPolicy),
            (queue(extra: #","policy":{"maxConcurrentTotal":64}"#), .invalidQueue),
            (queue(extra: #","routeCosts":[{"routeId":"build","maxCostUSD":0.16},{"routeId":"build","maxCostUSD":0.16}]"#),
             .invalidRouteCost),
            (queue(extra: #","policy":{"maxSpendUSD":0,"finish":"private"}"#), .invalidQueue),
            (queue(extra: #","policy":{"maxSpendUSD":0,"maxSpendUSD":1}"#), .invalidQueue)
        ]
        for (value, code) in invalid {
            XCTAssertThrowsError(try expand(value)) {
                XCTAssertEqual($0 as? RoutingPreferencesError, code)
                XCTAssertEqual($0.localizedDescription, code.rawValue)
            }
        }
    }

    func testInputAndExpandedEligibilityBounds() throws {
        let tooLarge = Data(repeating: 32, count: RoutingPreferences.maxInputBytes + 1)
        XCTAssertThrowsError(try RoutingPreferences.validate(tooLarge)) {
            XCTAssertEqual($0 as? RoutingPreferencesError, .preferencesTooLarge)
        }
        XCTAssertThrowsError(try RoutingPreferences.expand(
            queueData: tooLarge, preferencesData: RoutingPreferences.examplePreferences
        )) {
            XCTAssertEqual($0 as? RoutingPreferencesError, .queueTooLarge)
        }
        let routes = (0..<128).map {
            #"{"routeId":"r\#($0)","providerId":"codex","pool":"shared","instanceId":"demo","model":"model\#($0)"}"#
        }.joined(separator: ",")
        let ids = (0..<128).map { #""r\#($0)""# }.joined(separator: ",")
        let preferences = data("""
        {"preferencesVersion":1,"routes":[\(routes)],"tasks":[{"taskType":"coding","eligibleRouteIds":[\(ids)]}]}
        """)
        func expandJobs(_ count: Int) throws -> RoutingPreferences.Expansion {
            let jobs = (0..<count).map { #"{"jobId":"j\#($0)","taskType":"coding","priority":1}"# }.joined(separator: ",")
            return try expand(#"{"queueVersion":1,"jobs":[\#(jobs)],"inFlight":[]}"#, preferences: preferences)
        }
        XCTAssertEqual(try WorkloadPlanner.plan(request: expandJobs(64).workloadData, report: report()).decisions.count, 64)
        XCTAssertThrowsError(try expandJobs(65)) {
            XCTAssertEqual($0 as? RoutingPreferencesError, .expansionTooLarge)
        }
    }

    private func data(_ string: String) -> Data {
        Data(string.utf8)
    }

    private func expand(
        _ queue: String, preferences: Data = RoutingPreferences.examplePreferences
    ) throws -> RoutingPreferences.Expansion {
        try RoutingPreferences.expand(queueData: data(queue), preferencesData: preferences)
    }

    private func queue(task: String = "research", eligible: String? = nil, extra: String = "") -> String {
        let narrowing = eligible.map { #","eligibleRouteIds":\#($0)"# } ?? ""
        return #"{"queueVersion":1,"jobs":[{"jobId":"j1","taskType":"\#(task)","priority":1\#(narrowing)}],"inFlight":[]\#(extra)}"#
    }

    private func fixture(_ relativePath: String) throws -> Data {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try Data(contentsOf: root.appendingPathComponent(relativePath))
    }

    private func report() throws -> RecommendationReport {
        try StatusJSON.makeDecoder().decode(
            RecommendationReport.self, from: fixture("Tests/AgentMeterStatusKitTests/Fixtures/workload-report.json")
        )
    }

    private func object(_ data: Data) throws -> NSDictionary {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }
}
