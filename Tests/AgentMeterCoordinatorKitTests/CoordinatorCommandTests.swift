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
        XCTAssertEqual(Set(json.keys), ["coordinatorVersion", "dryRun", "plan", "targets"])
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
