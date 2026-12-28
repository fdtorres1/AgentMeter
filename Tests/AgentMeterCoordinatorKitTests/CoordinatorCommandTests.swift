import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import XCTest

final class CoordinatorCommandTests: XCTestCase {
    private var examples: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("docs/coordinator")
    }

    private func example(_ name: String) throws -> Data {
        try Data(contentsOf: examples.appendingPathComponent(name + ".json"))
    }

    private func run(
        request: Data? = nil, bindings: Data? = nil, snapshot: Data? = nil,
        flags: [String] = ["plan", "--json", "--bindings", "FILE", "--request", "-"]
    ) throws -> CoordinatorCommand.Result {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("bindings.json")
        let stdin = dir.appendingPathComponent("stdin")
        let status = dir.appendingPathComponent("status.json")
        try (request ?? example("request")).write(to: stdin)
        if let bindings { try bindings.write(to: file) }
        if let snapshot { try snapshot.write(to: status) }
        let input = try FileHandle(forReadingFrom: stdin)
        defer { try? input.close() }
        return CoordinatorCommand.run(
            arguments: flags.map { $0 == "FILE" ? file.path : $0 }, input: input, snapshotURL: status,
            ledgerDirectory: dir.appendingPathComponent("ledger")
        ) {
            XCTAssertEqual(try? input.offset(), (try? Data(contentsOf: stdin)).map { UInt64($0.count) })
            return Date(timeIntervalSince1970: 1_767_268_800)
        }
    }

    func testPreferencesCommandsWorkOfflineAndFeedBothModes() throws {
        let file = try example("routing-preferences")
        let queue = try example("routing-queue")
        let status = try example("status")
        let printed = try run(flags: ["preferences", "example"])
        XCTAssertEqual(try XCTUnwrap(printed.stdout) + "\n", String(decoding: file, as: UTF8.self))
        let validate = ["preferences", "validate", "--preferences", "FILE", "--json"]
        XCTAssertEqual(try run(bindings: file, flags: validate).exitCode, 0)
        let bad = Data(String(decoding: file, as: UTF8.self)
            .replacingOccurrences(of: "gemini-demo-research-model", with: "gpt-wrong-pool").utf8)
        check(try run(bindings: bad, flags: validate), "invalid_routing_route")
        let options = ["--json", "--preferences", "FILE", "--request", "-"]
        check(try run(flags: ["plan"] + options + ["--bindings", "FILE"]), "invalid_arguments")
        for operation in ["plan", "reserve"] {
            let result = try run(request: queue, bindings: file, snapshot: status, flags: [operation] + options)
            let encoded = Data(try XCTUnwrap(result.stdout, result.stderr ?? "").utf8)
            let output = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            // The example snapshot only contains Codex. The research job can't use it.
            let targets = try XCTUnwrap(output["targets"] as? [[String: String]])
            XCTAssertEqual(targets.map { $0["jobId"] }, ["j2"])
            XCTAssertEqual(targets.first?["instanceId"], "demo-codex")
            XCTAssertEqual(output["dryRun"] as? Bool, operation == "plan")
            XCTAssertEqual((output["reservations"] as? [[String: Any]])?.count, operation == "reserve" ? 1 : nil)
        }
    }

    func testOfflineHelpAndInstalledVersion() throws {
        let help = try run(flags: ["--help"])
        XCTAssertEqual(help.exitCode, 0)
        XCTAssertTrue(try XCTUnwrap(help.stdout).contains("plan --json --bindings FILE --request -"))
        let version = try run(flags: ["--version"])
        XCTAssertEqual(version.exitCode, 0)
        XCTAssertEqual(version.stdout, "agentmeter-coordinator dev")
    }

    func testOfflineExample() throws {
        let request = try example("request")
        let snapshot = try example("status")
        let result = try run(request: request, bindings: example("bindings"), snapshot: snapshot)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertNil(result.stderr)
        let output = try XCTUnwrap(result.stdout)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["coordinatorVersion", "dryRun", "plan", "targets", "retryGuidance"])
        let guidance = try XCTUnwrap(json["retryGuidance"] as? [String: [String: [String: [String]]]])
        XCTAssertEqual(guidance, ["j1": ["build": ["actions": ["wait_for_slot"]]]])
        XCTAssertEqual(json["coordinatorVersion"] as? Int, 1)
        XCTAssertEqual(json["dryRun"] as? Bool, true)
        XCTAssertEqual(json["targets"] as? [[String: String]], [
            ["jobId": "j2", "routeId": "build", "instanceId": "codex", "model": "model-id"]
        ])
        let data = try JSONSerialization.data(withJSONObject: XCTUnwrap(json["plan"]))
        let plan = try StatusJSON.makeDecoder().decode(WorkloadPlan.self, from: data)
        let source = try StatusJSON.decode(snapshot)
        let report = RecommendationEngine.evaluate(source, at: source.generatedAt)
        XCTAssertEqual(plan, try WorkloadPlanner.plan(request: request, report: report))
        XCTAssertEqual(plan.decisions.map(\.decision), ["defer", "recommend"])
        XCTAssertEqual(plan.decisions[0].blocked.first?.reasonCodes, ["pool_slots_full"])
        XCTAssertEqual(plan.decisions[1].validUntil, source.providers[0].codexIdentity?.expiresAt)
        XCTAssertEqual(plan.evidence.first?.remainingPercent, 60)
        XCTAssertFalse(output.contains("Synthetic"))
        print(output)
    }

    private func check(_ result: CoordinatorCommand.Result, _ code: String, _ exit: Int32 = 1) {
        XCTAssertNil(result.stdout)
        XCTAssertEqual(result.exitCode, exit)
        XCTAssertEqual(result.stderr, #"{"coordinatorVersion":1,"error":{"code":"\#(code)"}}"#)
    }

    func testReconciliationFlagsAndBoundedWireFormat() throws {
        let flags = ["reconcile", "--apply", "--request", "-", "--json"]
        for bad in [flags + ["--apply"], flags + ["--json"], flags + ["--request", "-"],
                    flags + ["--bindings", "FILE"], ["reconcile", "--request", "-"],
                    ["reconcile", "--json", "--request", "FILE"], ["reconcile", "--json"],
                    ["release", "--json", "--apply"]] {
            check(try run(flags: bad), "invalid_arguments")
        }
        let row = #"{"jobId":"job","reservationId":"12FA0F2B-81BD-4561-AFA8-A4B83A1B0F25","outcome":"cancelled"}"#
        func batch(_ rows: String, version: Int = 1) -> Data {
            Data(#"{"outcomesVersion":\#(version),"outcomes":[\#(rows)]}"#.utf8)
        }
        for invalid in ["", row + ",", row.replacingOccurrences(of: "12FA", with: "12fa"),
                        row.replacingOccurrences(of: "job\"", with: #"j\u006fb""#),
                        row.replacingOccurrences(of: "{", with: #"{"outcome":"running","#),
                        row.replacingOccurrences(of: "{", with: #"{"secret":"private","#),
                        Array(repeating: row, count: 513).joined(separator: ",")] {
            check(try run(request: batch(invalid), flags: flags), "invalid_outcomes")
        }
        check(try run(request: batch(row, version: 2), flags: flags), "unsupported_outcomes_version", 5)
        let full = batch(Array(repeating: row, count: 512).joined(separator: ","))
        let limit = full + Data(repeating: 32, count: 131_072 - full.count)
        XCTAssertEqual(try run(request: limit, flags: flags).exitCode, 0)
        check(try run(request: limit + Data([32]), flags: flags), "outcomes_too_large")
    }

    func testStrictArgumentsAndSafeFailures() throws {
        let bindings = try example("bindings")
        for flags in [
            [], ["plan", "--bindings", "FILE", "--request", "-"],
            ["plan", "--json", "--bindings", "-", "--request", "-"],
            ["plan", "--json", "--bindings", "FILE", "--request", "/private/path"],
            ["plan", "--json", "--bindings", "FILE", "--request", "-", "--json"],
            ["plan", "--json", "--bindings", "FILE", "--request", "-", "--execute"]
        ] {
            check(try run(flags: flags), "invalid_arguments")
        }
        check(try run(), "bindings_unreadable")
        check(try run(bindings: bindings), "snapshot_missing", 2)
        check(try run(bindings: bindings, snapshot: Data("private data".utf8)), "snapshot_invalid", 2)
        check(try run(bindings: bindings, snapshot: Data(#"{"schemaVersion":2}"#.utf8)), "snapshot_unsupported", 5)
        let malformed = Data(#"{"requestVersion":1,"requestVersion":1,"prompt":"private"}"#.utf8)
        check(try run(request: malformed, bindings: bindings), "invalid_request")
        let future = Data(#"{"requestVersion":2,"routes":[],"jobs":[],"inFlight":[]}"#.utf8)
        check(try run(request: future, bindings: bindings), "unsupported_request_version", 5)
    }

    func testBothCommandsUseFreshExhaustedWindowsAndDropTimingWithoutEvidence() throws {
        let original = String(decoding: try example("status"), as: UTF8.self)
        let empty = original.replacingOccurrences(of: #""usedPercent": 40"#, with: #""usedPercent": 100"#)
        let stale = empty.replacingOccurrences(of: "11:59:30Z", with: "11:50:00Z")
        for command in ["plan", "reserve"] {
            let flags = [command, "--json", "--request", "-", "--bindings", "FILE"]
            for (source, timed) in [(empty, true), (stale, false)] {
                let result = try run(bindings: example("bindings"), snapshot: Data(source.utf8), flags: flags)
                let data = Data(try XCTUnwrap(result.stdout, result.stderr ?? "").utf8)
                let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let guidance = try XCTUnwrap(json["retryGuidance"] as? [String: [String: [String: Any]]])
                XCTAssertEqual(Set(guidance.keys), ["j1", "j2"])
                for id in ["j1", "j2"] {
                    let route = try XCTUnwrap(guidance[id]?["build"])
                    XCTAssertEqual(route["actions"] as? [String], [timed ? "check_usage_after_reset" : "refresh_usage"])
                    XCTAssertEqual(route["recheckAfter"] as? String, timed ? "2026-01-01T13:00:00Z" : nil)
                }
                XCTAssertEqual((json["targets"] as? [Any])?.count, 0)
                if command == "reserve" { XCTAssertEqual((json["reservations"] as? [Any])?.count, 0) }
            }
        }
    }

    func testInputBoundsAndStrictWireKeys() throws {
        let text = String(decoding: try example("bindings"), as: UTF8.self)
        for replacement in [
            #""model": "private@example.invalid""#, #""model": "bad model""#, #""model": "a", "model": "b""#,
            #""model": "a", "prompt": "private""#, #""model": "auto""#, #""model": "a","#,
            #""model": "\u0061""#, #""model": null"#, #""model": "../secret""#
        ] {
            let malformed = text.replacingOccurrences(of: #""model": "model-id""#, with: replacement)
            check(try run(bindings: Data(malformed.utf8)), "invalid_bindings")
        }
        let future = text.replacingOccurrences(of: "Version\": 1", with: "Version\": 2")
        check(try run(bindings: Data(future.utf8)), "unsupported_bindings_version", 5)
        var bindings = Data(text.utf8)
        bindings.append(Data(repeating: 32, count: 128 * 1024 - bindings.count))
        var request = try example("request")
        request.append(Data(repeating: 32, count: WorkloadPlanner.maxRequestBytes - request.count))
        check(try run(request: request, bindings: bindings), "snapshot_missing", 2)
        check(try run(request: request + Data([32]), bindings: bindings), "request_too_large")
        check(try run(request: request, bindings: bindings + Data([32])), "bindings_too_large")
    }
}
