import XCTest
import AgentMeterStatusKit

final class WorkloadCommandTests: XCTestCase {
    private func fixture(_ name: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"))
    }

    private var request: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("docs/examples/workload-request.json")
    }

    private func run(_ data: Data, against file: URL) throws -> RecommendationCommand.Result {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let now = try StatusJSON.decode(Data(contentsOf: file)).generatedAt
        return RecommendationCommand.plan(snapshotURL: file, input: handle) { now }
    }

    private func decode(_ result: RecommendationCommand.Result) throws -> WorkloadPlan {
        XCTAssertNil(result.stderr)
        XCTAssertEqual(result.exitCode, 0)
        return try StatusJSON.makeDecoder().decode(WorkloadPlan.self, from: Data(XCTUnwrap(result.stdout).utf8))
    }

    func testWorkloadOnlyAcceptsJSONAndStandardInput() {
        for flags in [["--json", "--request", "-"], ["--request", "-", "--json"]] {
            XCTAssertEqual(CLIArgumentParser.parse(["recommend"] + flags), .success(.workload))
        }
        for flags in [["--request", "-"], ["--json", "--request"], ["--json", "--request", "file"],
                      ["--json", "--request", "-", "--json"], ["--json", "--request", "-", "--request", "-"]] {
            XCTAssertEqual(CLIArgumentParser.parse(["recommend"] + flags), .failure(.usage))
        }
        XCTAssertTrue(CLIHelp.text.contains("recommend --json --request -"))
    }

    func testDocumentedRequestThroughEngineAndRealPipe() throws {
        let url = try fixture("schema-v1-recommendations")
        let original = try Data(contentsOf: url)
        let snapshot = try StatusJSON.decode(original)
        XCTAssertNil(snapshot.planningPolicy)
        let pipe = Pipe()
        let bytes = try Data(contentsOf: request)
        XCTAssertLessThan(bytes.count, 4096)
        try pipe.fileHandleForWriting.write(contentsOf: bytes)
        try pipe.fileHandleForWriting.close()
        let handle = pipe.fileHandleForReading
        defer { try? handle.close() }
        let plan = try decode(RecommendationCommand.plan(snapshotURL: url, input: handle) { snapshot.generatedAt })
        XCTAssertTrue(plan.advisory)
        XCTAssertEqual(plan.decisions.map(\.jobId), ["notes", "patch", "review"])
        XCTAssertEqual(plan.decisions.map(\.routeId), ["gemini", "build", nil])
        XCTAssertEqual(plan.decisions.last?.decision, "defer")
        XCTAssertEqual(Set(try XCTUnwrap(plan.decisions.last).blocked.flatMap(\.reasonCodes)),
                       ["pool_slots_full", "below_reserve", "stale_observation", "metered_disabled"])
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testSnapshotPolicyLimitsPaidWorkAndRoundTrips() throws {
        let file = try fixture("schema-v1-planning")
        let snapshot = try StatusJSON.decode(Data(contentsOf: file))
        XCTAssertEqual(snapshot.schemaVersion, 1)
        XCTAssertEqual(try StatusJSON.decode(StatusJSON.encode(snapshot)), snapshot)
        let policy = try XCTUnwrap(snapshot.planningPolicy)
        XCTAssertEqual(policy.maxConcurrentTotal, 2)
        XCTAssertEqual(policy.maxSpendUSD, Decimal(125) / 100)
        let paid = """
        {"requestVersion":1,"routes":[{"routeId":"api","providerId":"openrouter","pool":"wallet"}],
         "inFlight":[{"jobId":"active","routeId":"api","maxCostUSD":0.01}],
         "jobs":[{"jobId":"review","priority":1,"eligibleRouteIds":["api"],"maxCostUSD":1.24}],
         "policy":{"allowMetered":true,"maxSpendUSD":5}}
        """
        let allowed = try decode(run(Data(paid.utf8), against: file))
        XCTAssertEqual(allowed.decisions.first?.routeId, "api")
        XCTAssertEqual(allowed.decisions.first?.maxCostUSD, Decimal(124) / 100)
        let limited = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: limited) }
        var copy = snapshot
        copy.planningPolicy?.maxConcurrentTotal = 1
        try StatusJSON.encode(copy).write(to: limited)
        let full = try decode(run(Data(paid.utf8), against: limited))
        XCTAssertEqual(full.decisions.first?.blocked.first?.reasonCodes, ["total_slots_full"])
        copy.planningPolicy?.maxConcurrentTotal = 65
        try StatusJSON.encode(copy).write(to: limited)
        XCTAssertTrue(try run(Data(paid.utf8), against: limited).stderr?.contains("snapshot_invalid") == true)
        for text in [paid.replacingOccurrences(of: "1.24", with: "1.25"),
                     paid.replacingOccurrences(of: "true", with: "false")] {
            XCTAssertEqual(try decode(run(Data(text.utf8), against: file)).decisions.first?.decision, "defer")
        }
    }

    func testBoundedInputAndSanitizedFailures() throws {
        let file = try fixture("schema-v1-minimal")
        var largest = try Data(contentsOf: request)
        largest.append(Data(repeating: 32, count: WorkloadPlanner.maxRequestBytes - largest.count))
        XCTAssertTrue(try decode(run(largest, against: file)).decisions.allSatisfy { $0.decision == "defer" })
        let nextVersion = Data(#"{"requestVersion":42,"jobs":[],"routes":[],"inFlight":[]}"#.utf8)
        for (input, code, name) in [(largest + Data([32]), Int32(1), "request_too_large"),
                                    (Data(), 1, "invalid_request"),
                                    (Data("personal@example.invalid".utf8), 1, "invalid_request"),
                                    (nextVersion, 5, "unsupported_request_version")] {
            let result = try run(input, against: file)
            XCTAssertEqual(result.exitCode, code)
            XCTAssertNil(result.stdout)
            let error = try XCTUnwrap(result.stderr)
            XCTAssertFalse(error.contains("@"))
            XCTAssertFalse(error.contains(file.path))
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(error.utf8)) as? [String: Any])
            XCTAssertEqual(payload["recommendationVersion"] as? Int, 1)
            XCTAssertEqual((payload["error"] as? [String: String])?["code"], name)
        }
    }
}
