@testable import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import XCTest

final class MCPServerTests: XCTestCase {
    private typealias Object = [String: Any]
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var examples: URL { root.appendingPathComponent("docs/coordinator") }
    private var directory: URL!
    private var snapshot: URL { directory.appendingPathComponent("status.json") }
    private var ledger: URL { directory.appendingPathComponent("ledger") }
    private var preferences: URL { directory.appendingPathComponent("preferences.json") }
    private var arguments: ArraySlice<String> { ["--preferences", preferences.path] }
    private let now = Date(timeIntervalSince1970: 1_767_268_800)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try RoutingPreferences.examplePreferences.write(to: preferences)
        try FileManager.default.copyItem(at: examples.appendingPathComponent("status.json"), to: snapshot)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testIndependentStdioClient() throws {
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
            .appendingPathComponent("agentmeter-coordinator")
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = [root.appendingPathComponent("scripts/check-mcp.py").path, helper.path]
        try child.run()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
    }

    private let meta = #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}"#
    private let queue = #"{"queueVersion":1,"jobs":[{"jobId":"privateJob","taskType":"coding","priority":1}],"inFlight":[]}"#

    private func makeServer(_ args: ArraySlice<String>? = nil, after seconds: Double = 0) throws -> MCPServer {
        try MCPServer(arguments: args ?? arguments, snapshotURL: snapshot, ledgerDirectory: ledger,
                      now: { self.now.addingTimeInterval(seconds) })
    }

    private func response(_ server: inout MCPServer, _ line: String) throws -> Object {
        let bytes = try XCTUnwrap(server.reply(to: Data(line.utf8)))
        let wire = String(decoding: bytes, as: UTF8.self)
        for omitted in ["private", "demo-", "11111111", "accountEmail", "instanceId", "poolKey"] {
            XCTAssertFalse(wire.contains(omitted), omitted)
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? Object)
    }

    private func call(_ server: inout MCPServer, _ arguments: String,
                      name: String = "agentmeter_preview", error: String? = nil) throws -> Object {
        let params = #"{\#(meta),"name":"\#(name)","arguments":\#(arguments)}"#
        let line = #"{"jsonrpc":"2.0","method":"tools/call","id":42,"params":\#(params)}"#
        let result = try XCTUnwrap(response(&server, line)["result"] as? Object)
        XCTAssertEqual(result["resultType"] as? String, "complete")
        XCTAssertEqual(result["isError"] as? Bool, error != nil)
        let payload = try XCTUnwrap(result["structuredContent"] as? Object)
        XCTAssertEqual((payload["error"] as? Object)?["code"] as? String, error)
        let content = try XCTUnwrap(result["content"] as? [[String: String]])
        let text = try XCTUnwrap(content.first?["text"])
        XCTAssertFalse(text.contains("jobId"))
        XCTAssertFalse(text.contains("routeId"))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary, payload as NSDictionary)
        return payload
    }

    func testHelpSetupAndVersionFailures() throws {
        let help = CoordinatorCommand.run(arguments: ["--help"], input: .nullDevice)
        XCTAssertTrue(try XCTUnwrap(help.stdout).contains("mcp [--preferences FILE [--quota-policy FILE]]"))
        for flags in [["--request", "-"], ["--preferences"], ["--preferences", "-"], ["--bindings", "private"],
                      ["--quota-policy", "private"], ["--preferences", "a", "--preferences", "b"], ["--apply"]] {
            let result = CoordinatorCommand.run(arguments: ["mcp"] + flags, input: .nullDevice)
            XCTAssertEqual(result.exitCode, 1)
            XCTAssertNil(result.stdout)
            XCTAssertEqual(result.stderr, #"{"coordinatorVersion":1,"error":{"code":"invalid_arguments"}}"#)
        }
        var missing = try makeServer([])
        _ = try call(&missing, queue, error: "preferences_required")
        var server = try makeServer()
        _ = try call(&server, queue.replacingOccurrences(of: "Version\":1", with: "Version\":2"),
                     error: "unsupported_routing_queue_version")
        let initial = try Data(contentsOf: snapshot)
        try Data(#"{"schemaVersion":9}"#.utf8).write(to: snapshot)
        _ = try call(&server, "{}", name: MCPTools.recommend, error: "snapshot_unsupported")
        try Data("private".utf8).write(to: snapshot)
        _ = try call(&server, queue, error: "snapshot_invalid")
        try initial.write(to: snapshot)
        try FileManager.default.removeItem(at: preferences)
        _ = try call(&server, queue, error: "routing_preferences_unreadable")
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
    }

    func testNoReflectionsOrBypassThroughNestedArguments() throws {
        var server = try makeServer()
        for id in ["true", "null", "0.25", "{}", "[]", #""private@example.invalid""#, #""/private/file""#,
                   #""private\ntext""#, "\"" + String(repeating: "x", count: 129) + "\""] {
            let line = #"{"jsonrpc":"2.0","method":"ping","id":\#(id)}"#
            let result = try response(&server, line)
            XCTAssertNil(result["id"])
            XCTAssertEqual((result["error"] as? Object)?["code"] as? Int, -32600)
        }
        for extra in [#""prompt":"private""#, #""preferences":"/private""#, #""maxCostUSD":1e0"#,
                      #""maxCostUSD":1.0000000000000001"#, #""eligibleRouteIds":null"#] {
            let malformed = queue.replacingOccurrences(of: #""priority":1"#, with: #""priority":1,"# + extra)
            _ = try call(&server, malformed, error: "invalid_routing_queue")
        }
        _ = try call(&server, queue.replacingOccurrences(of: "coding", with: #"c\u006fding"#),
                     error: "invalid_routing_queue")
        _ = try call(&server, queue.replacingOccurrences(of: "coding", with: "private"), error: "unknown_task_type")
        _ = try call(&server, queue.replacingOccurrences(of: #""priority":1"#,
                     with: #""priority":1,"eligibleRouteIds":["research"]"#), error: "routing_route_not_allowed")
        _ = try call(&server, #"{"path":"private"}"#, name: MCPTools.recommend, error: "invalid_arguments")
        for malformed in [
            #"{"jsonrpc":"2.0","id":1,"method":"ping","params":{"arguments":{"jobId":"private","job\u0049d":"x"}}}"#,
            #"{"jsonrpc":"2.0","id":1,"method":"ping",}"#,
            String(repeating: "[", count: 33) + String(repeating: "]", count: 33)
        ] {
            let reply = try response(&server, malformed)
            XCTAssertEqual((reply["error"] as? Object)?["code"] as? Int, -32700)
        }
        _ = try call(&server, queue)
    }

    func testMetadataAndLegacyHandshakeStaySeparate() throws {
        var server = try makeServer()
        func request(_ method: String, _ params: String) throws -> Object {
            let line = #"{"jsonrpc":"2.0","id":"abc","method":"\#(method)","params":{\#(params)}}"#
            return try response(&server, line)
        }
        let initParams = #""protocolVersion":"1900-01-01","capabilities":{},"clientInfo":{"name":"private","version":"1"}"#
        let initialized = Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        XCTAssertNil(server.reply(to: initialized))
        XCTAssertNotNil(try request("tools/list", meta)["result"])
        XCTAssertNotNil(try request("tools/list", "")["error"])
        let legacy = try XCTUnwrap(request("initialize", initParams)["result"] as? Object)
        XCTAssertEqual(legacy["protocolVersion"] as? String, MCPServer.legacy)
        XCTAssertNotNil(try request("tools/list", "")["error"])
        XCTAssertNil(server.reply(to: initialized))
        XCTAssertNotNil(try request("tools/list", "")["result"])
        XCTAssertNotNil(try request("initialize", initParams)["error"])
        for bad in [#""_meta":{"io.modelcontextprotocol/clientCapabilities":{}}"#,
                    #""_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28"}"#,
                    #""_meta":{"io.modelcontextprotocol/clientInfo":"private"}"#] {
            XCTAssertEqual((try request("tools/list", bad)["error"] as? Object)?["code"] as? Int, -32602)
        }
        for name in ["reserve", "release", "sign-in", "refresh", "dispatch", "private"] {
            XCTAssertEqual((try request("tools/call", meta + ",\"name\":\"\(name)\"")["error"] as? Object)?["code"] as? Int, -32602)
        }
        XCTAssertNil(server.reply(to: Data(#"{"jsonrpc":"2.0","method":"tools/call","params":{"name":"private"}}"#.utf8)))
    }

    func testRedactedQuotaAndStaleEvidence() throws {
        let id = "codex:11111111-1111-4111-8111-111111111111"
        var data = try StatusJSON.decode(Data(contentsOf: snapshot))
        data.providers[0].id = id
        data.providers[0].codexIdentity?.groupId = id
        data.providers[0].displayName = "private"
        data.providers[0].accountEmail = "private@example.invalid"
        data.providers[0].error = "private"
        try StatusJSON.encode(data).write(to: snapshot)
        var server = try makeServer()
        let ranking = try call(&server, "{}", name: MCPTools.recommend)
        let row = try XCTUnwrap((ranking["ranked"] as? [Object])?.first)
        XCTAssertEqual(row["remainingPercent"] as? Int, 60)
        XCTAssertEqual(row["provider"] as? String, "codex")
        XCTAssertEqual(row["validUntil"] as? String, "2026-01-01T12:04:00Z")
        data.providers[0].id = "codex"
        data.providers[0].codexIdentity?.groupId = "codex"
        try StatusJSON.encode(data).write(to: snapshot)
        var stale = try makeServer(after: 300)
        let unavailable = try call(&stale, "{}", name: MCPTools.recommend)
        XCTAssertEqual(unavailable["decision"] as? String, "defer")
        let row2 = try XCTUnwrap((unavailable["excluded"] as? [Object])?.first)
        XCTAssertEqual(row2["reasonCodes"] as? [String], ["stale_observation"])
        let deferred = try decision(&stale, queue)
        XCTAssertEqual(deferred["blockedReasonCodes"] as? [String], ["stale_observation"])
        XCTAssertNil(deferred["routeIndex"])
        let hint = try XCTUnwrap((deferred["retryGuidance"] as? [Object])?.first)
        XCTAssertEqual(hint["actions"] as? [String], ["refresh_usage"])
        XCTAssertNil(hint["recheckAfter"])
    }

    func testDeferredRoutesKeepDistinctRetryTimesAndCombineIdenticalGuidance() throws {
        var server = try makeServer()
        let research = queue.replacingOccurrences(of: "coding", with: "research")
        let source = examples.appendingPathComponent("status-total-limit.json")
        var data = try StatusJSON.decode(Data(contentsOf: source))
        data.providers[0].windows[0].usedPercent = 99
        data.providers[1].windows[1].usedPercent = 99
        try StatusJSON.encode(data).write(to: snapshot)
        let result = try decision(&server, research)
        XCTAssertNil(result["routeIndex"])
        let hints = try XCTUnwrap(result["retryGuidance"] as? [Object])
        XCTAssertEqual(hints.compactMap { $0["routeIndexes"] as? [Int] }, [[0], [1]])
        XCTAssertEqual(hints.compactMap { $0["actions"] as? [String] },
                       [["check_usage_after_reset"], ["check_usage_after_reset"]])
        XCTAssertEqual(hints.compactMap { $0["recheckAfter"] as? String },
                       ["2026-01-01T13:00:00Z", "2026-01-04T12:00:00Z"])

        var stale = try makeServer(after: 300)
        let combined = try XCTUnwrap(try decision(&stale, research)["retryGuidance"] as? [Object])
        XCTAssertEqual(combined.count, 1)
        XCTAssertEqual(combined.first?["routeIndexes"] as? [Int], [0, 1])
        XCTAssertEqual(combined.first?["actions"] as? [String], ["refresh_usage"])
        XCTAssertNil(combined.first?["recheckAfter"])
    }

    private func decision(_ server: inout MCPServer, _ input: String) throws -> Object {
        let result = try call(&server, input)
        XCTAssertEqual(result["dryRun"] as? Bool, true)
        return try XCTUnwrap((result["decisions"] as? [Object])?.first)
    }

    func testHeldSlotsOutsideWorkAndQuotaFloor() throws {
        let policy = directory.appendingPathComponent("policy.json")
        try Data(#"{"quotaPolicyVersion":1,"reserves":[{"providerId":"codex","pool":"shared","minimumRemainingPercent":60}]}"#.utf8)
            .write(to: policy)
        var limited = try makeServer(["--quota-policy", policy.path, "--preferences", preferences.path])
        XCTAssertEqual(try decision(&limited, queue)["blockedReasonCodes"] as? [String], ["below_reserve"])
        var server = try makeServer()
        let outside = queue.replacingOccurrences(of: "[]", with: #"[{"jobId":"privateActive","routeId":"build"}]"#)
        XCTAssertEqual(try decision(&server, outside)["blockedReasonCodes"] as? [String], ["pool_slots_full"])
        XCTAssertEqual(try decision(&server, queue)["routeIndex"] as? Int, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))

        // Seed only the injected test ledger using the coordinator's fixture API.
        let storage = ReservationLedger(directory: ledger, clock: { self.now })
        let other = queue.replacingOccurrences(of: "privateJob", with: "privateHeld")
        let (request, routes) = try CoordinatorPlanning.resolve(queue: Data(other.utf8), preferences: RoutingPreferences.examplePreferences)
        let held = try storage.reserve { active, instant in
            try CoordinatorPlanning.evaluate(request: request, routes: routes, active: active, loadSnapshot: {
                try StatusJSON.decode(Data(contentsOf: self.snapshot))
            }, now: { instant }).proposal()
        }
        XCTAssertEqual(held.count, 1)
        let file = ledger.appendingPathComponent("reservations.json")
        let original = try Data(contentsOf: file)
        XCTAssertEqual(try decision(&server, queue)["blockedReasonCodes"] as? [String], ["pool_slots_full"])
        _ = try call(&server, other, error: "reservation_job_conflict")
        try FileManager.default.removeItem(at: snapshot)
        _ = try call(&server, other, error: "snapshot_missing")
        _ = try call(&server, queue.replacingOccurrences(of: "coding", with: "private"), error: "snapshot_missing")
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testWalletRequiresBothOptInsAndCostCeilings() throws {
        let file = """
        {"preferencesVersion":1,"routes":[{"routeId":"private","providerId":"openrouter","pool":"wallet",
        "instanceId":"private","model":"private"}],"tasks":[{"taskType":"coding","eligibleRouteIds":["private"]}]}
        """
        try Data(file.utf8).write(to: preferences)
        let wallet = ProviderStatus(id: "openrouter", displayName: "private", state: "ready",
                                    balance: .init(amount: 25, currency: "$", kind: "remaining",
                                                   unit: "USD", scope: "account"), asOf: now)
        var data = StatusSnapshot(generatedAt: now, appVersion: "private", providers: [wallet])
        try StatusJSON.encode(data).write(to: snapshot)
        var server = try makeServer()
        let cost = queue.replacingOccurrences(of: #""priority":1"#, with: #""priority":1,"maxCostUSD":2"#)
        let paid = cost.replacingOccurrences(of: #""jobs":"#, with: #""policy":{"allowMetered":true,"maxSpendUSD":2},"jobs":"#)
        XCTAssertEqual(try decision(&server, paid)["decision"] as? String, "defer")
        data.planningPolicy = WorkloadPolicy(allowMetered: true, maxSpendUSD: 1)
        try StatusJSON.encode(data).write(to: snapshot)
        XCTAssertEqual(try decision(&server, paid)["decision"] as? String, "defer")
        data.planningPolicy?.maxSpendUSD = 2
        try StatusJSON.encode(data).write(to: snapshot)
        XCTAssertEqual(try decision(&server, cost)["decision"] as? String, "defer")
        let allowed = try decision(&server, paid)
        XCTAssertEqual(allowed["funding"] as? String, "metered")
        XCTAssertEqual(allowed["maxCostUSD"] as? Int, 2)
        XCTAssertNil(allowed["balanceUSD"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: ledger.path))
    }
}
