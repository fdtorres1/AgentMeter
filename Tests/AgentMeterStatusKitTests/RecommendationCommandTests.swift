import XCTest
@testable import AgentMeterStatusKit

final class RecommendationCommandTests: XCTestCase {
    private let now = ISO8601DateFormatter().date(from: "2026-12-27T18:30:00Z")!

    func testRealEngineReadsSharedFixtureAtInvocationAndAfterExpiry() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "schema-v1-recommendations", withExtension: "json"))
        let snapshot = try StatusJSON.decode(Data(contentsOf: url))
        for instant in [snapshot.generatedAt, snapshot.generatedAt.addingTimeInterval(300)] {
            let result = RecommendationCommand.run(snapshotURL: url, json: true, now: instant)
            XCTAssertEqual(result.exitCode, 0)
            XCTAssertNil(result.stderr)
            let output = try XCTUnwrap(result.stdout)
            let report = try StatusJSON.makeDecoder().decode(RecommendationReport.self, from: Data(output.utf8))
            XCTAssertEqual(report, RecommendationEngine.evaluate(snapshot, at: instant))
            XCTAssertEqual(report.decision, instant == snapshot.generatedAt ? "recommend" : "defer")
        }
        let table = RecommendationCommand.run(snapshotURL: url, json: false, now: snapshot.generatedAt)
        XCTAssertTrue(try XCTUnwrap(table.stdout).contains("codex (+1)"))
        XCTAssertTrue(try XCTUnwrap(table.stdout).contains("weekly 8% left"))
    }

    func testJSONPassesSnapshotAndTimeToEvaluatorAndEncodesOnlyReport() throws {
        let snapshot = StatusSnapshot(
            generatedAt: now.addingTimeInterval(-15),
            appVersion: "synthetic",
            providers: [ProviderStatus(
                id: "codex", displayName: "Private account label", state: "ready",
                error: "Raw provider error at /synthetic/path", accountEmail: "sample@example.invalid"
            )]
        )
        let report = makeReport(generatedAt: snapshot.generatedAt)

        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("status.json")
            let original = try StatusJSON.encode(snapshot)
            try original.write(to: url)
            let result = RecommendationCommand.run(snapshotURL: url, json: true, now: now) { input, evaluationTime in
                XCTAssertEqual(input, snapshot)
                XCTAssertEqual(evaluationTime, self.now)
                return report
            }
            XCTAssertEqual(result.exitCode, 0)
            XCTAssertNil(result.stderr)
            let output = try XCTUnwrap(result.stdout)
            let data = Data(output.utf8)
            XCTAssertEqual(try StatusJSON.makeDecoder().decode(RecommendationReport.self, from: data), report)
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(fields.keys), [
                "recommendationVersion", "evaluatedAt", "generatedAt", "advisory", "decision",
                "ranked", "metered", "excluded"
            ])
            XCTAssertEqual(fields["evaluatedAt"] as? String, "2026-12-27T18:30:00Z")
            let ranked = try XCTUnwrap(fields["ranked"] as? [[String: Any]])
            XCTAssertEqual(ranked.count, 1)
            XCTAssertEqual(ranked.first?["poolKey"] as? String, "codex/shared")
            XCTAssertEqual(ranked.first?["providerIds"] as? [String], report.ranked[0].providerIds)
            for privateValue in ["Private account label", "/synthetic/path", "sample@example.invalid", url.path] {
                XCTAssertFalse(output.contains(privateValue))
            }
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
    }

    func testHumanOutputShowsOneSharedPoolAndSeparateExclusionsAndMeteredObservations() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("status.json")
            try StatusJSON.encode(emptySnapshot).write(to: url)
            let report = makeReport(generatedAt: now)
            let result = RecommendationCommand.run(snapshotURL: url, json: false, now: now) { _, _ in report }
            XCTAssertEqual(result.exitCode, 0)
            XCTAssertNil(result.stderr)
            let output = try XCTUnwrap(result.stdout)
            XCTAssertTrue(output.contains("codex (+1)"))
            XCTAssertTrue(output.contains("weekly 37% left"))
            XCTAssertTrue(output.contains("2026-12-27T18:34:00Z"))
            XCTAssertTrue(output.contains("Metered observations (authorization required)"))
            XCTAssertTrue(output.contains("12 USD"))
            XCTAssertTrue(output.contains("Excluded pools"))
            XCTAssertTrue(output.contains("stale_observation"))
        }
    }

    func testAntigravityMissingResetHasAnActionInHumanOutputAndAStableJSONReason() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("status.json")
            let provider = ProviderStatus(id: "antigravity", displayName: "Antigravity", state: "ready", windows: [
                .init(label: "Short", usedPercent: 0, windowDurationSeconds: 18_000, pool: "thirdParty"),
                .init(label: "Weekly", usedPercent: 0, resetsAt: now.addingTimeInterval(7200),
                      windowDurationSeconds: 604_800, pool: "thirdParty"),
            ], asOf: now)
            var snapshot = StatusSnapshot(generatedAt: now, appVersion: "synthetic", providers: [provider])
            try StatusJSON.encode(snapshot).write(to: url)

            let table = try XCTUnwrap(RecommendationCommand.run(snapshotURL: url, json: false, now: now).stdout)
            XCTAssertTrue(table.contains("missing_reset"))
            XCTAssertTrue(table.contains("Check /usage in Antigravity, then refresh AgentMeter"))
            let json = try XCTUnwrap(RecommendationCommand.run(snapshotURL: url, json: true, now: now).stdout)
            let report = try StatusJSON.makeDecoder().decode(RecommendationReport.self, from: Data(json.utf8))
            XCTAssertEqual(report.excluded.first(where: { $0.pool == "thirdParty" })?.reasonCodes, ["missing_reset"])
            XCTAssertTrue(report.ranked.isEmpty)

            snapshot.providers[0].windows[0].resetsAt = now.addingTimeInterval(600)
            try StatusJSON.encode(snapshot).write(to: url)
            let recovered = try XCTUnwrap(RecommendationCommand.run(snapshotURL: url, json: false, now: now).stdout)
            XCTAssertTrue(recovered.contains("100% left"))
            XCTAssertFalse(recovered.contains("Check /usage"))
        }
    }

    func testEmptySupportedSnapshotDefersSuccessfullyInBothModes() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("status.json")
            try StatusJSON.encode(emptySnapshot).write(to: url)
            let json = RecommendationCommand.run(snapshotURL: url, json: true, now: now)
            let human = RecommendationCommand.run(snapshotURL: url, json: false, now: now)

            XCTAssertEqual(json.exitCode, 0)
            XCTAssertNil(json.stderr)
            let output = try XCTUnwrap(json.stdout)
            let report = try StatusJSON.makeDecoder().decode(RecommendationReport.self, from: Data(output.utf8))
            XCTAssertEqual(report.decision, "defer")
            XCTAssertEqual(report.ranked, [])
            XCTAssertEqual(human.exitCode, 0)
            XCTAssertNil(human.stderr)
            XCTAssertTrue(try XCTUnwrap(human.stdout).contains("Defer."))
        }
    }

    func testUnavailableSnapshotErrorsAreDistinctAndRedacted() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("status.json")
            try assertError(runWithoutEvaluation(url), exitCode: 2, code: "snapshot_missing")
            try assertError(runWithoutEvaluation(directory), exitCode: 2, code: "snapshot_unreadable")

            try Data("not JSON: private value".utf8).write(to: url)
            try assertError(runWithoutEvaluation(url), exitCode: 2, code: "snapshot_invalid")

            try Data(#"{"schemaVersion": 1, "unexpected": "private value"}"#.utf8).write(to: url)
            try assertError(runWithoutEvaluation(url), exitCode: 2, code: "snapshot_invalid")

            try Data(#"{"schemaVersion": 99, "unexpected": "private value"}"#.utf8).write(to: url)
            try assertError(runWithoutEvaluation(url), exitCode: 5, code: "snapshot_unsupported")
            let human = RecommendationCommand.run(snapshotURL: url, json: false, now: now)
            XCTAssertEqual(human.exitCode, 5)
            XCTAssertNil(human.stdout)
            XCTAssertTrue(try XCTUnwrap(human.stderr).contains("snapshot version is unsupported"))
            XCTAssertFalse(try XCTUnwrap(human.stderr).contains(directory.path))
        }
    }

    func testUsageFailureUsesStructuredErrorOnStderr() throws {
        try assertError(
            RecommendationCommand.renderError(.invalidArguments, json: true),
            exitCode: 1,
            code: "invalid_arguments"
        )
    }

    func testUnencodableReportDoesNotEmitPartialJSON() throws {
        try withTemporaryDirectory { directory in
            let url = directory.appendingPathComponent("status.json")
            try StatusJSON.encode(emptySnapshot).write(to: url)
            var report = makeReport(generatedAt: now)
            report.ranked[0].remainingPercent = .infinity
            let result = RecommendationCommand.run(snapshotURL: url, json: true, now: now) { _, _ in report }
            try assertError(result, exitCode: 2, code: "recommendation_unavailable")
        }
    }

    private var emptySnapshot: StatusSnapshot {
        StatusSnapshot(generatedAt: now, appVersion: "synthetic", providers: [])
    }

    private func runWithoutEvaluation(_ url: URL) -> RecommendationCommand.Result {
        RecommendationCommand.run(snapshotURL: url, json: true, now: now) { _, _ in
            XCTFail("The command evaluated an invalid snapshot")
            return self.makeReport(generatedAt: self.now)
        }
    }

    private func assertError(_ result: RecommendationCommand.Result, exitCode: Int32, code: String) throws {
        XCTAssertEqual(result.exitCode, exitCode)
        XCTAssertNil(result.stdout)
        let output = try XCTUnwrap(result.stderr)
        XCTAssertFalse(output.contains("private value"))
        XCTAssertFalse(output.contains(FileManager.default.temporaryDirectory.path))
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
        XCTAssertEqual(Set(envelope.keys), ["recommendationVersion", "error"])
        XCTAssertEqual(envelope["recommendationVersion"] as? Int, 1)
        let error = try XCTUnwrap(envelope["error"] as? [String: Any])
        XCTAssertEqual(Set(error.keys), ["code", "message"])
        XCTAssertEqual(error["code"] as? String, code)
        XCTAssertFalse(try XCTUnwrap(error["message"] as? String).isEmpty)
    }

    private func makeReport(generatedAt: Date) -> RecommendationReport {
        let measuredAt = now.addingTimeInterval(-60)
        let validUntil = now.addingTimeInterval(240)
        let nextReset = now.addingTimeInterval(7_200)
        let included = RecommendationPool(
            poolKey: "codex/shared", providerId: "codex",
            providerIds: ["codex", "codex:11111111-1111-4111-8111-111111111111"],
            pool: "shared", funding: "included", measuredAt: measuredAt, validUntil: validUntil,
            earliestResetAt: nextReset, limitingWindow: "weekly", remainingPercent: 37,
            windows: [
                RecommendationWindow(window: "5h", remainingPercent: 64, resetsAt: nextReset, pace: "on"),
                RecommendationWindow(window: "weekly", remainingPercent: 37, resetsAt: now.addingTimeInterval(86_400))
            ],
            reasonCodes: ["included_quota", "grouped_profiles"]
        )
        let wallet = RecommendationPool(
            poolKey: "openrouter/wallet", providerId: "openrouter", providerIds: ["openrouter"],
            pool: "wallet", funding: "metered", measuredAt: measuredAt, validUntil: validUntil,
            resources: [RecommendationResource(
                kind: "remaining", unit: "USD", scope: "account",
                amount: 12, measuredAt: measuredAt, validUntil: validUntil
            )],
            reasonCodes: ["metered_balance"]
        )
        let excluded = RecommendationPool(
            poolKey: "claude/shared", providerId: "claude", providerIds: ["claude"],
            pool: "shared", funding: "included", measuredAt: now.addingTimeInterval(-600), validUntil: nil,
            reasonCodes: ["stale_observation"]
        )
        return RecommendationReport(
            evaluatedAt: now, generatedAt: generatedAt, decision: "recommend",
            ranked: [included], metered: [wallet], excluded: [excluded]
        )
    }

    private func withTemporaryDirectory(_ body: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        try body(directory)
    }
}
