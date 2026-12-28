import AgentMeterStatusKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import AgentMeter

// MARK: - Fixtures

private enum AGYFixtures {
    static let isoPlain = ISO8601DateFormatter()

    static func bucket(
        id: String?,
        fraction: String? = "0.5",
        reset: String? = "2026-12-01T00:00:00Z",
        name: String? = nil,
        window: String? = nil,
        extra: String = ""
    ) -> String {
        var fields: [String] = []
        if let id { fields.append("\"id\":\"\(id)\"") }
        if let name { fields.append("\"name\":\"\(name)\"") }
        if let window { fields.append("\"window\":\"\(window)\"") }
        if let fraction { fields.append("\"remaining_fraction\":\(fraction)") }
        if let reset { fields.append("\"reset_time\":\"\(reset)\"") }
        if !extra.isEmpty { fields.append(extra) }
        return "{" + fields.joined(separator: ",") + "}"
    }

    static func group(name: String?, buckets: [String]) -> String {
        let nameField = name.map { "\"name\":\"\($0)\"," } ?? ""
        return "{\(nameField)\"buckets\":[\(buckets.joined(separator: ","))]}"
    }

    static func payload(groups: [String], status: String = "SUCCESS", commandName: String = "usage") -> String {
        """
        {"status":"\(status)","response":"ok","num_turns":0,"command":{"name":"\(commandName)","data":{"description":"usage","groups":[\(groups.joined(separator: ","))]}}}
        """
    }

    static func decode(_ json: String) throws -> AntigravityUsageReport {
        try JSONDecoder().decode(AntigravityUsageReport.self, from: Data(json.utf8))
    }

    static func usage(
        buckets: [String],
        groupName: String? = "Group",
        now: Date = Date(timeIntervalSince1970: 1_800_000_000)
    ) throws -> ProviderUsage {
        let report = try decode(payload(groups: [group(name: groupName, buckets: buckets)]))
        return try AntigravityCLIClient.usage(from: report, now: now)
    }

    static func output(exit: Int32 = 0, stdout: String = "", stderr: String = "") -> AntigravityCLIClient.ProcessOutput {
        .init(exitCode: exit, stdout: Data(stdout.utf8), stderr: Data(stderr.utf8))
    }

    /// A trivially valid report whose single window encodes `remaining`.
    static func report(remaining: Double) -> AntigravityUsageReport {
        let json = payload(groups: [group(name: "Gemini", buckets: [bucket(id: "gemini-5h", fraction: "\(remaining)")])])
        return try! decode(json)
    }

    static func parseError(_ output: AntigravityCLIClient.ProcessOutput) -> AntigravityCLIError? {
        do {
            _ = try AntigravityCLIClient.parseProcessOutput(output)
            return nil
        } catch {
            return error as? AntigravityCLIError
        }
    }
}

private actor AGYCounter {
    private(set) var value = 0
    func increment() -> Int {
        value += 1
        return value
    }
}

private actor AGYGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}

private final class AGYClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { current = date }
    var now: Date { lock.withLock { current } }
    func set(_ date: Date) { lock.withLock { current = date } }
}

private final class AGYMismatchCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func record() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

private func waitUntil(timeout: TimeInterval = 5, _ condition: @escaping () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return await condition()
}

// MARK: - Parsing

final class AntigravityParsingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testLivePayloadParsesInDeterministicOrder() throws {
        // Input order deliberately differs from the display order.
        let json = AGYFixtures.payload(groups: [
            AGYFixtures.group(name: "Gemini", buckets: [
                AGYFixtures.bucket(id: "gemini-weekly", fraction: "0.75", reset: "2026-12-01T00:00:00Z", window: "weekly"),
                AGYFixtures.bucket(id: "gemini-5h", fraction: "0.9", reset: "2026-11-30T17:30:00.250Z", window: "5h"),
            ]),
            AGYFixtures.group(name: "Claude & GPT", buckets: [
                AGYFixtures.bucket(id: "3p-weekly", fraction: "0.2", reset: "2026-12-02T00:00:00Z"),
                AGYFixtures.bucket(id: "3p-5h", fraction: "0.55", reset: "2026-11-30T18:00:00Z"),
            ]),
        ])
        let usage = try AntigravityCLIClient.usage(from: AGYFixtures.decode(json), now: now)

        XCTAssertEqual(
            usage.windows.map(\.label),
            ["Gemini (5h)", "Gemini (weekly)", "Claude & GPT (5h)", "Claude & GPT (weekly)"]
        )
        XCTAssertNil(usage.planName)
        XCTAssertEqual(usage.windows.map(\.windowDuration), [18_000, 604_800, 18_000, 604_800])
        XCTAssertEqual(usage.windows.map(\.pool), [.gemini, .gemini, .thirdParty, .thirdParty])
        XCTAssertEqual(usage.asOf, now)
        let used = usage.windows.map(\.usedPercent)
        XCTAssertEqual(used[0], 10, accuracy: 1e-9)
        XCTAssertEqual(used[1], 25, accuracy: 1e-9)
        XCTAssertEqual(used[2], 45, accuracy: 1e-9)
        XCTAssertEqual(used[3], 80, accuracy: 1e-9)

        let plain = try XCTUnwrap(AGYFixtures.isoPlain.date(from: "2026-11-30T17:30:00Z"))
        let fractional = try XCTUnwrap(usage.windows[0].resetsAt)
        XCTAssertEqual(fractional.timeIntervalSince1970, plain.timeIntervalSince1970 + 0.25, accuracy: 0.001)
        XCTAssertEqual(usage.windows[1].resetsAt, AGYFixtures.isoPlain.date(from: "2026-12-01T00:00:00Z"))
        XCTAssertEqual(usage.windows[2].resetsAt, AGYFixtures.isoPlain.date(from: "2026-11-30T18:00:00Z"))
        XCTAssertEqual(usage.windows[3].resetsAt, AGYFixtures.isoPlain.date(from: "2026-12-02T00:00:00Z"))
    }

    func testProcessOutputRoundTripsLivePayload() throws {
        let json = AGYFixtures.payload(groups: [
            AGYFixtures.group(name: "Gemini", buckets: [AGYFixtures.bucket(id: "gemini-5h", fraction: "0.5")]),
        ])
        let report = try AntigravityCLIClient.parseProcessOutput(AGYFixtures.output(stdout: "\n\(json)\n"))
        XCTAssertEqual(try AntigravityCLIClient.usage(from: report, now: now).windows.count, 1)
    }

    func testOnlyMissingAndNonpositiveResetsPreserveKnownDurationsWithoutADate() throws {
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "gemini-5h", reset: "1970-01-01T00:00:00Z"),
            AGYFixtures.bucket(id: "gemini-weekly", reset: "1969-12-31T23:59:59Z"),
            AGYFixtures.bucket(id: "3p-5h", reset: "not-a-date"),
            AGYFixtures.bucket(id: "3p-weekly", reset: nil),
        ])
        XCTAssertEqual(usage.windows.count, 4)
        XCTAssertTrue(usage.windows.allSatisfy { $0.resetsAt == nil })
        XCTAssertEqual(usage.windows.map(\.windowDuration), [18_000, 604_800, nil, 604_800])
    }

    func testMissingAndPartialResetsFlowFromAntigravityToSnapshotAndPlanner() throws {
        let shortReset = AGYFixtures.isoPlain.string(from: now.addingTimeInterval(600))
        let weekReset = AGYFixtures.isoPlain.string(from: now.addingTimeInterval(7200))
        let gemini = [
            AGYFixtures.bucket(id: "gemini-5h", reset: shortReset),
            AGYFixtures.bucket(id: "gemini-weekly", reset: weekReset),
        ]
        let request = Data("""
            {"requestVersion":1,"routes":[
                {"routeId":"gem","providerId":"antigravity","pool":"gemini"},
                {"routeId":"other","providerId":"antigravity","pool":"thirdParty"}
             ],"jobs":[
                {"jobId":"notes","priority":0,"eligibleRouteIds":["gem"]},
                {"jobId":"patch","priority":0,"eligibleRouteIds":["other"]}
             ],"inFlight":[]}
            """.utf8)

        let cases: [(String?, String?, Int)] = [
            (nil, nil, 0), ("1970-01-01T00:00:00Z", nil, 0), (nil, weekReset, 1), (shortReset, nil, 1),
        ]
        for (short, weekly, validResets) in cases {
            let usage = try AGYFixtures.usage(buckets: gemini + [
                AGYFixtures.bucket(id: "3p-5h", fraction: "1", reset: short),
                AGYFixtures.bucket(id: "3p-weekly", fraction: "1", reset: weekly),
            ], now: now)
            let input = StatusSnapshotWriter.ProviderInput(id: "antigravity", displayName: "Antigravity", state: .ready(usage))
            let snapshot = StatusSnapshotWriter.makeSnapshot(providers: [input], appVersion: "test", generatedAt: now)
            let written = try StatusJSON.decode(StatusJSON.encode(snapshot))
            let observed = written.providers[0].windows.filter { $0.pool == "thirdParty" }
            XCTAssertEqual(observed.map(\.usedPercent), [0, 0])
            XCTAssertEqual(observed.map(\.windowDurationSeconds), [18_000, 604_800])
            XCTAssertEqual(observed.compactMap(\.resetsAt).count, validResets)

            let report = RecommendationEngine.evaluate(written, at: now)
            XCTAssertEqual(report.ranked.map(\.pool), ["gemini"])
            let blocked = try XCTUnwrap(report.excluded.first)
            XCTAssertEqual(blocked.pool, "thirdParty")
            XCTAssertEqual(blocked.reasonCodes, ["missing_reset"])
            XCTAssertTrue(blocked.windows.isEmpty)
            XCTAssertNil(blocked.remainingPercent)
            XCTAssertNil(blocked.earliestResetAt)
            XCTAssertNil(blocked.validUntil)
            let plan = try WorkloadPlanner.plan(request: request, report: report, defaults: .init())
            XCTAssertEqual(plan.evidence.map(\.poolKey), ["antigravity/gemini"])
            XCTAssertEqual(plan.decisions.map(\.routeId), ["gem", nil])
            XCTAssertEqual(plan.decisions[1].blocked.first?.reasonCodes, ["missing_reset"])
            XCTAssertEqual(plan.decisions[1].blocked.first?.poolKey, "antigravity/thirdParty")

            let assessments = ResetGuidance.assessments(providerID: "antigravity", usage: usage, now: now)
            XCTAssertEqual(ResetGuidanceRows.missingResetText(assessments), L("Claude & GPT reset times unavailable"))
            let guidance = assessments.compactMap(ResetGuidance.init)
            XCTAssertEqual(guidance.map(\.pool), [.gemini])
            let source = NextQuota.Source(id: "antigravity", name: "Antigravity", state: .ready(usage))
            XCTAssertEqual(NextQuota.rank([source], at: now).choices.map(\.id), ["antigravity/gemini"])

            let expiry = now.addingTimeInterval(300)
            let stale = RecommendationEngine.evaluate(written, at: expiry)
            XCTAssertEqual(stale.excluded.map(\.reasonCodes), [["stale_observation"], ["stale_observation"]])
            XCTAssertNil(ResetGuidanceRows.missingResetText(
                ResetGuidance.assessments(providerID: "antigravity", usage: usage, now: expiry)))
        }
    }

    func testResetRequiresAnEntireValidTimestamp() throws {
        for invalid in ["2026-12-01T00:00:00Z-extra", "2026-02-31T00:00:00Z", "2026-12-01T25:00:00Z",
                        "2026-12-01T00:00:00.25Zgarbage", "2026-12-01T00:00:00+99:00"] {
            let usage = try AGYFixtures.usage(buckets: [AGYFixtures.bucket(id: "3p-5h", reset: invalid)])
            XCTAssertNil(usage.windows.first?.resetsAt, invalid)
            XCTAssertNil(usage.windows.first?.windowDuration, invalid)
        }
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "3p-5h", reset: "2026-12-01T02:30:00.125+02:30"),
            AGYFixtures.bucket(id: "3p-weekly", reset: "0001-01-01T00:00:00Z")
        ])
        let expected = try XCTUnwrap(AGYFixtures.isoPlain.date(from: "2026-12-01T00:00:00Z"))
        XCTAssertEqual(try XCTUnwrap(usage.windows.first?.resetsAt).timeIntervalSince(expected), 0.125, accuracy: 0.001)
        XCTAssertNil(usage.windows.last?.resetsAt)
        XCTAssertEqual(usage.windows.last?.windowDuration, 604_800)
    }

    func testMalformedResetOnlyInvalidatesItsPoolEvenWithAMissingCompanion() throws {
        let short = AGYFixtures.isoPlain.string(from: now.addingTimeInterval(600))
        let weekly = AGYFixtures.isoPlain.string(from: now.addingTimeInterval(7200))
        for invalid in [
            AGYFixtures.bucket(id: "3p-weekly", reset: "not-a-date"),
            AGYFixtures.bucket(id: "3p-weekly", reset: nil, extra: #""reset_time":{}"#),
            AGYFixtures.bucket(id: "3p-weekly", reset: "2028-01-15T09:00:00Z"),
        ] {
            let usage = try AGYFixtures.usage(buckets: [
                AGYFixtures.bucket(id: "gemini-5h", reset: short),
                AGYFixtures.bucket(id: "gemini-weekly", reset: weekly),
                AGYFixtures.bucket(id: "3p-5h", reset: nil), invalid,
            ], now: now)
            let assessments = ResetGuidance.assessments(providerID: "antigravity", usage: usage, now: now)
            XCTAssertEqual(assessments.map(\.reason), [nil, "invalid_window"])
            XCTAssertEqual(assessments[0].limits.count, 2)
            XCTAssertNil(ResetGuidanceRows.missingResetText(assessments))
        }
    }

    func testRemainingFractionClampingAndEdges() throws {
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "gemini-5h", fraction: "-0.5"),
            AGYFixtures.bucket(id: "gemini-weekly", fraction: "1.5"),
            AGYFixtures.bucket(id: "3p-5h", fraction: "0.0"),
            AGYFixtures.bucket(id: "3p-weekly", fraction: "1.0"),
        ])
        XCTAssertEqual(usage.windows.map(\.usedPercent), [100, 0, 100, 0])
    }

    func testMissingAndNullFractionsAreSkipped() throws {
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "gemini-5h", fraction: nil),
            AGYFixtures.bucket(id: "gemini-weekly", fraction: "null"),
            AGYFixtures.bucket(id: "3p-5h", fraction: "0.5"),
        ])
        XCTAssertEqual(usage.windows.map(\.label), ["Claude & GPT (5h)"])
    }

    func testNaNAndInfinityFractionsAreSkipped() throws {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity", negativeInfinity: "-Infinity", nan: "NaN"
        )
        let json = AGYFixtures.payload(groups: [
            AGYFixtures.group(name: "Gemini", buckets: [
                AGYFixtures.bucket(id: "gemini-5h", fraction: "\"NaN\""),
                AGYFixtures.bucket(id: "gemini-weekly", fraction: "\"Infinity\""),
                AGYFixtures.bucket(id: "3p-5h", fraction: "\"-Infinity\""),
                AGYFixtures.bucket(id: "3p-weekly", fraction: "0.25"),
            ]),
        ])
        let report = try decoder.decode(AntigravityUsageReport.self, from: Data(json.utf8))
        let nonFinite = report.command?.data?.groups?.first?.buckets?.compactMap(\.remainingFraction).filter { !$0.isFinite }
        XCTAssertEqual(nonFinite?.count, 3, "fixture must really contain non-finite fractions")
        let usage = try AntigravityCLIClient.usage(from: report, now: now)
        XCTAssertEqual(usage.windows.map(\.label), ["Claude & GPT (weekly)"])
        XCTAssertEqual(usage.windows[0].usedPercent, 75, accuracy: 1e-9)
    }

    func testDisabledBucketsAreSkipped() throws {
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "gemini-5h", extra: "\"disabled\":true"),
            AGYFixtures.bucket(id: "gemini-weekly", extra: "\"status\":\"disabled\""),
            AGYFixtures.bucket(id: "3p-5h", extra: "\"status\":\"DISABLED\""),
            AGYFixtures.bucket(id: "3p-weekly", extra: "\"disabled\":false,\"status\":\"enabled\""),
        ])
        XCTAssertEqual(usage.windows.map(\.label), ["Claude & GPT (weekly)"])
    }

    func testEmptyAndAllDisabledGroupsYieldNoWindows() throws {
        let empty = try AntigravityCLIClient.usage(
            from: AGYFixtures.decode(AGYFixtures.payload(groups: [])), now: now
        )
        XCTAssertTrue(empty.windows.isEmpty)
        XCTAssertEqual(empty.asOf, now)

        let disabled = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "gemini-5h", extra: "\"disabled\":true"),
            AGYFixtures.bucket(id: "x", extra: "\"disabled\":true"),
        ])
        XCTAssertTrue(disabled.windows.isEmpty)

        let noBuckets = try AntigravityCLIClient.usage(
            from: AGYFixtures.decode(#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"G"}]}}}"#),
            now: now
        )
        XCTAssertTrue(noBuckets.windows.isEmpty)
    }

    func testUnknownBucketsFollowKnownOnesWithUniqueLabels() throws {
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "x1", window: "weekly"),
            AGYFixtures.bucket(id: "gemini-5h"),
            AGYFixtures.bucket(id: "x2", reset: "2026-12-02T00:00:00Z", window: "weekly"),
        ], groupName: "Future")
        XCTAssertEqual(usage.windows.map(\.label), ["Gemini (5h)", "Future (weekly)", "Future (weekly) (x2)"])
        XCTAssertNotNil(usage.windows.last?.resetsAt)
        XCTAssertNil(usage.windows.last?.windowDuration)
    }

    func testIdenticalUnknownBucketsStillGetUniqueLabels() throws {
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "dup", window: "weekly"),
            AGYFixtures.bucket(id: "dup", window: "weekly"),
            AGYFixtures.bucket(id: "dup", window: "weekly"),
            AGYFixtures.bucket(id: nil, window: "weekly"),
        ], groupName: "Future")
        XCTAssertEqual(usage.windows.count, 4)
        XCTAssertEqual(Set(usage.windows.map(\.label)).count, usage.windows.count, "\(usage.windows.map(\.label))")
        XCTAssertEqual(usage.windows[0].label, "Future (weekly)")
    }

    func testUnknownBucketLabelFallbacks() throws {
        let usage = try AGYFixtures.usage(buckets: [
            AGYFixtures.bucket(id: "n1", name: "Named"),
        ], groupName: "Grp")
        XCTAssertEqual(usage.windows.map(\.label), ["Grp (Named)"])

        let noGroup = try AGYFixtures.usage(buckets: [AGYFixtures.bucket(id: "only-id")], groupName: nil)
        XCTAssertEqual(noGroup.windows.map(\.label), ["only-id"])

        let unlabeled = try AGYFixtures.usage(buckets: [AGYFixtures.bucket(id: nil)], groupName: nil)
        XCTAssertTrue(unlabeled.windows.isEmpty)
    }
}

// MARK: - Errors

final class AntigravityErrorClassificationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let secret = "ya29.super-secret-token"

    func testNonSuccessStatusClassification() {
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(exit: 1, stdout: #"{"status":"ERROR","error":"boom"}"#)), .executionFailed)
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(exit: 0, stdout: #"{"status":"ERROR","error":"boom"}"#)), .unexpectedResponse)
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(exit: 1, stdout: #"{"status":"UNAUTHENTICATED"}"#)), .notSignedIn)
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(exit: 1, stdout: #"{"status":"TIMEOUT"}"#)), .timeout)
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(exit: 1, stdout: #"{"status":"TIMED_OUT"}"#)), .timeout)
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(exit: 1, stdout: #"{"response":"no status"}"#)), .executionFailed)
    }

    func testNestedErrorObjectIsClassified() {
        let stdout = #"{"status":"ERROR","error":{"message":"Authentication required"}}"#
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(exit: 1, stdout: stdout)), .notSignedIn)
        let decoded = try? AGYFixtures.decode(stdout)
        XCTAssertEqual(decoded?.errorMessage, "Authentication required")
    }

    func testSuccessWithoutCommandIsOutdated() {
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(stdout: #"{"status":"SUCCESS","response":"hi"}"#)), .cliOutdated)
        let report = try? AGYFixtures.decode(#"{"status":"SUCCESS"}"#)
        XCTAssertThrowsError(try AntigravityCLIClient.usage(from: XCTUnwrap(report), now: now)) {
            XCTAssertEqual($0 as? AntigravityCLIError, .cliOutdated)
        }
    }

    func testWrongCommandNameAndMissingGroupsAreUnexpected() throws {
        let wrongName = AGYFixtures.payload(groups: [], commandName: "other")
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(stdout: wrongName)), .unexpectedResponse)
        XCTAssertThrowsError(try AntigravityCLIClient.usage(from: AGYFixtures.decode(wrongName), now: now)) {
            XCTAssertEqual($0 as? AntigravityCLIError, .unexpectedResponse)
        }

        let noGroups = #"{"status":"SUCCESS","command":{"name":"usage","data":{"description":"x"}}}"#
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(stdout: noGroups)), .unexpectedResponse)
        XCTAssertThrowsError(try AntigravityCLIClient.usage(from: AGYFixtures.decode(noGroups), now: now)) {
            XCTAssertEqual($0 as? AntigravityCLIError, .unexpectedResponse)
        }

        let noData = #"{"status":"SUCCESS","command":{"name":"usage"}}"#
        XCTAssertEqual(AGYFixtures.parseError(AGYFixtures.output(stdout: noData)), .unexpectedResponse)
    }

    func testUsageFromNonSuccessReportIsUnexpected() throws {
        let report = try AGYFixtures.decode(AGYFixtures.payload(groups: [], status: "ERROR"))
        XCTAssertThrowsError(try AntigravityCLIClient.usage(from: report, now: now)) {
            XCTAssertEqual($0 as? AntigravityCLIError, .unexpectedResponse)
        }
    }

    func testUnparseableOutputClassification() {
        let cases: [(AntigravityCLIClient.ProcessOutput, AntigravityCLIError)] = [
            (AGYFixtures.output(exit: 2, stderr: "flag provided but not defined: -output-format"), .cliOutdated),
            (AGYFixtures.output(exit: 2, stderr: "unknown flag: --output-format"), .cliOutdated),
            (AGYFixtures.output(exit: 2, stderr: "Error: unknown flag --print-timeout"), .cliOutdated),
            (AGYFixtures.output(exit: 1, stderr: "You are not signed in"), .notSignedIn),
            (AGYFixtures.output(exit: 1, stderr: "failed to open browser for login"), .notSignedIn),
            (AGYFixtures.output(exit: 1, stdout: "Authentication required"), .notSignedIn),
            (AGYFixtures.output(exit: 1, stderr: "request timed out"), .timeout),
            (AGYFixtures.output(exit: 0, stdout: "{not json"), .unexpectedResponse),
            (AGYFixtures.output(exit: 0), .unexpectedResponse),
            (AGYFixtures.output(exit: 1, stderr: "segfault"), .executionFailed),
            (AGYFixtures.output(exit: -9), .executionFailed),
        ]
        for (output, expected) in cases {
            XCTAssertEqual(AGYFixtures.parseError(output), expected, "stderr=\(String(decoding: output.stderr, as: UTF8.self)) exit=\(output.exitCode)")
        }
    }

    func testSensitiveTokensNeverAppearInErrorDescriptions() {
        let outputs = [
            AGYFixtures.output(exit: 1, stderr: "\(secret) not signed in"),
            AGYFixtures.output(exit: 1, stderr: "Bearer \(secret) timed out"),
            AGYFixtures.output(exit: 2, stderr: "unknown flag --output-format token=\(secret)"),
            AGYFixtures.output(exit: 1, stdout: "garbage \(secret)"),
            AGYFixtures.output(exit: 0, stdout: "{\"oops\": \"\(secret)\""),
            AGYFixtures.output(exit: 1, stdout: "{\"status\":\"ERROR\",\"error\":\"token \(secret) rejected\"}"),
            AGYFixtures.output(exit: 1, stdout: "{\"status\":\"ERROR\",\"error\":{\"message\":\"\(secret)\"}}"),
            AGYFixtures.output(exit: 0, stdout: "{\"status\":\"SUCCESS\",\"response\":\"\(secret)\"}"),
        ]
        for output in outputs {
            guard let error = AGYFixtures.parseError(output) else {
                XCTFail("expected an error for \(output)")
                continue
            }
            XCTAssertFalse(error.localizedDescription.contains(secret))
            XCTAssertFalse(error.localizedDescription.contains("ya29"))
            XCTAssertFalse("\(error)".contains(secret))
            XCTAssertFalse(error.debugCategory.contains(secret))
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testProviderNeverLeaksArbitraryFetcherErrors() async {
        struct Leaky: LocalizedError {
            let message: String
            var errorDescription: String? { message }
        }
        let secret = secret
        let provider = AntigravityProvider(
            detector: { true },
            clock: { Date(timeIntervalSince1970: 1_800_000_000) },
            fetcher: { throw Leaky(message: "boom \(secret)") },
            cache: AntigravityUsageCache()
        )
        do {
            _ = try await provider.fetch()
            XCTFail("expected failure")
        } catch {
            XCTAssertEqual(error as? AntigravityCLIError, .executionFailed)
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }
    }
}

// MARK: - Cache

final class AntigravityCacheTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeProvider(
        clock: AGYClock,
        cache: AntigravityUsageCache = AntigravityUsageCache(),
        fetcher: @escaping @Sendable () async throws -> AntigravityUsageReport
    ) -> AntigravityProvider {
        AntigravityProvider(detector: { true }, clock: { clock.now }, fetcher: fetcher, cache: cache)
    }

    func testAutomaticRefreshReusesCacheForFiveMinutes() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let provider = makeProvider(clock: clock) {
            _ = await counter.increment()
            return AGYFixtures.report(remaining: 0.5)
        }
        let first = try await provider.fetch()
        clock.set(t0.addingTimeInterval(299))
        let second = try await provider.fetch()
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(first, second)
        XCTAssertEqual(second.asOf, t0, "cached usage keeps its original timestamp")

        clock.set(t0.addingTimeInterval(301))
        let third = try await provider.fetch()
        let calls2 = await counter.value
        XCTAssertEqual(calls2, 2)
        XCTAssertEqual(third.asOf, t0.addingTimeInterval(301))
    }

    func testMissingResetsUseTheNormalCacheAndRecoverOnTheNextFreshSample() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let short = AGYFixtures.isoPlain.string(from: t0.addingTimeInterval(1200))
        let weekly = AGYFixtures.isoPlain.string(from: t0.addingTimeInterval(7200))
        let provider = makeProvider(clock: clock) {
            let complete = await counter.increment() > 1
            return try AGYFixtures.decode(AGYFixtures.payload(groups: [AGYFixtures.group(name: nil, buckets: [
                AGYFixtures.bucket(id: "3p-5h", fraction: "1", reset: complete ? short : nil),
                AGYFixtures.bucket(id: "3p-weekly", fraction: "1", reset: complete ? weekly : nil),
            ])]))
        }
        let first = try await provider.fetch()
        clock.set(t0.addingTimeInterval(299))
        let cached = try await provider.fetch()
        XCTAssertEqual(cached, first)
        let pending = ResetGuidance.assessments(providerID: provider.id, usage: cached, now: clock.now)
        XCTAssertEqual(pending.last?.reason, "missing_reset")
        let cachedCalls = await counter.value
        XCTAssertEqual(cachedCalls, 1)

        clock.set(t0.addingTimeInterval(301))
        let fresh = try await provider.fetch()
        let current = ResetGuidance.assessments(providerID: provider.id, usage: fresh, now: clock.now)
        XCTAssertEqual(fresh.asOf, clock.now)
        XCTAssertEqual(current.last?.limits.count, 2)
        XCTAssertNil(current.last?.reason)
        XCTAssertNil(ResetGuidanceRows.missingResetText(current))
        let freshCalls = await counter.value
        XCTAssertEqual(freshCalls, 2)
    }

    func testConcurrentFetchesCoalesce() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let gate = AGYGate()
        let provider = makeProvider(clock: clock) {
            _ = await counter.increment()
            await gate.wait()
            return AGYFixtures.report(remaining: 0.5)
        }
        let tasks = (0..<6).map { _ in Task { try await provider.fetch() } }
        let started = await waitUntil { await counter.value >= 1 }
        XCTAssertTrue(started)
        try? await Task.sleep(nanoseconds: 100_000_000)
        await gate.open()
        var results: [ProviderUsage] = []
        for task in tasks { results.append(try await task.value) }
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(Set(results.map(\.asOf)).count, 1)
    }

    func testAutomaticRefreshJoinsInFlightForcedRefresh() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let gate = AGYGate()
        let provider = makeProvider(clock: clock) {
            let call = await counter.increment()
            if call == 2 { await gate.wait() }
            return AGYFixtures.report(remaining: call == 1 ? 0.9 : 0.1)
        }
        let stale = try await provider.fetch()
        XCTAssertEqual(stale.windows[0].usedPercent, 10, accuracy: 1e-9)

        let forced = Task { try await provider.fetch(forceRefresh: true) }
        let started = await waitUntil { await counter.value >= 2 }
        XCTAssertTrue(started)
        let automatic = Task { try await provider.fetch() }
        try? await Task.sleep(nanoseconds: 100_000_000)
        await gate.open()

        let forcedUsage = try await forced.value
        let automaticUsage = try await automatic.value
        XCTAssertEqual(forcedUsage, automaticUsage)
        XCTAssertEqual(automaticUsage.windows[0].usedPercent, 90, accuracy: 1e-9, "must not return the stale cache")
        let calls = await counter.value
        XCTAssertEqual(calls, 2)
    }

    func testForceRefreshBypassesSuccessCache() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let provider = makeProvider(clock: clock) {
            let call = await counter.increment()
            return AGYFixtures.report(remaining: call == 1 ? 0.9 : 0.4)
        }
        let first = try await provider.fetch()
        let forced = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(first.windows[0].usedPercent, 10, accuracy: 1e-9)
        XCTAssertEqual(forced.windows[0].usedPercent, 60, accuracy: 1e-9)
        let afterForce = try await provider.fetch()
        XCTAssertEqual(afterForce, forced, "forced result becomes the new cache")
        let calls = await counter.value
        XCTAssertEqual(calls, 2)
    }

    func testFailedRefreshClearsCacheAndEnforcesCooldown() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let provider = makeProvider(clock: clock) {
            let call = await counter.increment()
            if call == 2 { throw AntigravityCLIError.timeout }
            return AGYFixtures.report(remaining: 0.5)
        }
        _ = try await provider.fetch()

        let failureTime = t0.addingTimeInterval(10)
        clock.set(failureTime)
        await assertThrows(.timeout) { try await provider.fetch(forceRefresh: true) }

        // Cached success (10s old) must not be served after the failed manual refresh.
        await assertThrows(.timeout) { try await provider.fetch() }
        clock.set(failureTime.addingTimeInterval(59))
        await assertThrows(.timeout) { try await provider.fetch() }
        await assertThrows(.timeout) { try await provider.fetch(forceRefresh: true) }
        let during = await counter.value
        XCTAssertEqual(during, 2, "cooldown must not invoke the fetcher")

        clock.set(failureTime.addingTimeInterval(61))
        let recovered = try await provider.fetch()
        XCTAssertEqual(recovered.asOf, failureTime.addingTimeInterval(61))
        let after = await counter.value
        XCTAssertEqual(after, 3)
    }

    func testFailureWithoutPriorSuccessAlsoCoolsDown() async {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let provider = makeProvider(clock: clock) {
            _ = await counter.increment()
            throw AntigravityCLIError.notSignedIn
        }
        await assertThrows(.notSignedIn) { try await provider.fetch() }
        await assertThrows(.notSignedIn) { try await provider.fetch() }
        let calls = await counter.value
        XCTAssertEqual(calls, 1)
    }

    func testCancellationKeepsCachedSuccessAndSkipsCooldown() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let provider = makeProvider(clock: clock) {
            let call = await counter.increment()
            if call == 2 { throw CancellationError() }
            return AGYFixtures.report(remaining: call == 1 ? 0.5 : 0.25)
        }
        let first = try await provider.fetch()

        do {
            _ = try await provider.fetch(forceRefresh: true)
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        // Cached success survives and no failure cooldown was recorded.
        let cached = try await provider.fetch()
        XCTAssertEqual(cached, first)
        let calls = await counter.value
        XCTAssertEqual(calls, 2)

        // inFlight was cleared, so a forced refresh runs immediately.
        let forced = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(forced.windows[0].usedPercent, 75, accuracy: 1e-9)
        let finalCalls = await counter.value
        XCTAssertEqual(finalCalls, 3)
    }

    func testCancellationWithoutCacheDoesNotCooldown() async throws {
        let clock = AGYClock(t0)
        let counter = AGYCounter()
        let provider = makeProvider(clock: clock) {
            let call = await counter.increment()
            if call == 1 { throw CancellationError() }
            return AGYFixtures.report(remaining: 0.5)
        }
        do {
            _ = try await provider.fetch()
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        _ = try await provider.fetch()
        let calls = await counter.value
        XCTAssertEqual(calls, 2)
    }

    private func assertThrows(
        _ expected: AntigravityCLIError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> ProviderUsage
    ) async {
        do {
            _ = try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? AntigravityCLIError, expected, file: file, line: line)
        }
    }
}

// MARK: - Executable detection

final class AntigravityExecutableDetectionTests: XCTestCase {
    private let home = "/Users/test"

    func testCandidatePathsPriorityOrderWithoutDuplicates() {
        let paths = AntigravityCLIClient.candidatePaths(
            home: home,
            pathEnv: "/custom/bin::/usr/local/bin: :/opt/x/bin:/custom/bin"
        )
        XCTAssertEqual(paths, [
            "/Users/test/.gemini/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/Users/test/.local/bin/agy",
            "/custom/bin/agy",
            "/opt/x/bin/agy",
            "/Applications/Gemini.app/Contents/Helpers/agy",
            "/Users/test/Applications/Gemini.app/Contents/Helpers/agy",
        ])
    }

    func testCandidatePathsWithoutPathEnvIncludeAllFixedLocations() {
        for pathEnv in [nil, "", "::"] as [String?] {
            XCTAssertEqual(AntigravityCLIClient.candidatePaths(home: home, pathEnv: pathEnv), [
                "/Users/test/.gemini/bin/agy",
                "/opt/homebrew/bin/agy",
                "/usr/local/bin/agy",
                "/Users/test/.local/bin/agy",
                "/Applications/Gemini.app/Contents/Helpers/agy",
                "/Users/test/Applications/Gemini.app/Contents/Helpers/agy",
            ])
        }
    }

    func testDetectRespectsPriorityOrder() {
        let all = Set(AntigravityCLIClient.candidatePaths(home: home, pathEnv: "/custom/bin"))
        let expectedOrder = AntigravityCLIClient.candidatePaths(home: home, pathEnv: "/custom/bin")
        var remaining = all
        for expected in expectedOrder {
            let found = AntigravityCLIClient.detectExecutable(home: home, pathEnv: "/custom/bin") { remaining.contains($0) }
            XCTAssertEqual(found?.path, expected)
            remaining.remove(expected)
        }
        XCTAssertNil(AntigravityCLIClient.detectExecutable(home: home, pathEnv: "/custom/bin") { remaining.contains($0) })
    }

    func testDetectFindsGeminiAppFallbacksAndNilWhenAbsent() {
        let system = "/Applications/Gemini.app/Contents/Helpers/agy"
        let user = "/Users/test/Applications/Gemini.app/Contents/Helpers/agy"
        XCTAssertEqual(
            AntigravityCLIClient.detectExecutable(home: home, pathEnv: "/custom/bin") { $0 == system }?.path, system
        )
        XCTAssertEqual(
            AntigravityCLIClient.detectExecutable(home: home, pathEnv: "/custom/bin") { $0 == user }?.path, user
        )
        XCTAssertEqual(
            AntigravityCLIClient.detectExecutable(home: home, pathEnv: "/custom/bin") { $0 == system || $0 == user }?.path, system
        )
        XCTAssertEqual(
            AntigravityCLIClient.detectExecutable(home: home, pathEnv: "/custom/bin") { $0 == system || $0 == "/custom/bin/agy" }?.path,
            "/custom/bin/agy"
        )
        XCTAssertNil(AntigravityCLIClient.detectExecutable(home: home, pathEnv: "/custom/bin") { _ in false })
    }

    func testConcurrentResolveAndResetIsConsistent() {
        AntigravityCLIClient.resetExecutableCache()
        defer { AntigravityCLIClient.resetExecutableCache() }
        let baseline = AntigravityCLIClient.resolveExecutable()?.path
        let mismatches = AGYMismatchCounter()
        DispatchQueue.concurrentPerform(iterations: 256) { index in
            if index % 16 == 0 {
                AntigravityCLIClient.resetExecutableCache()
            } else if AntigravityCLIClient.resolveExecutable()?.path != baseline {
                mismatches.record()
            }
        }
        XCTAssertEqual(mismatches.value, 0)
    }
}

// MARK: - Subprocess guardrails

final class AntigravityProcessTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("agy-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let scratch { try? FileManager.default.removeItem(at: scratch) }
    }

    private var sh: URL { URL(fileURLWithPath: "/bin/sh") }

    private func environment(pidFile: URL? = nil, cwdFile: URL? = nil) -> [String: String] {
        var env = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        if let pidFile { env["TEST_PID_FILE"] = pidFile.path }
        if let cwdFile { env["TEST_CWD_FILE"] = cwdFile.path }
        return env
    }

    private let groupScript = """
    pwd -P > "$TEST_CWD_FILE"
    sleep 30 </dev/null >/dev/null 2>&1 &
    echo $! > "$TEST_PID_FILE"
    wait
    """

    func testGuardrailEnvironmentShimAndWorkDir() async throws {
        let script = """
        echo "auto=$AGY_CLI_DISABLE_AUTO_UPDATE"
        echo "browser=$BROWSER"
        echo "cwd=$(pwd -P)"
        echo "perm=$(stat -f %Lp .)"
        echo "open=$(command -v open)"
        open
        echo "openstatus=$?"
        """
        let output = try await AntigravityCLIClient.runProcess(
            executable: sh, arguments: ["-c", script], baseEnvironment: environment(), timeout: 10
        )
        XCTAssertEqual(output.exitCode, 0, String(decoding: output.stderr, as: UTF8.self))
        var values: [String: String] = [:]
        for line in String(decoding: output.stdout, as: UTF8.self).split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            values[String(line[..<separator])] = String(line[line.index(after: separator)...])
        }
        XCTAssertEqual(values["auto"], "true")
        XCTAssertEqual(values["browser"], "/usr/bin/false")
        XCTAssertEqual(values["perm"], "700")
        XCTAssertNotEqual(values["openstatus"], "0")
        XCTAssertEqual(values["openstatus"], "1")

        let openPath = try XCTUnwrap(values["open"])
        XCTAssertTrue(openPath.hasSuffix("/bin/open"), openPath)
        XCTAssertTrue(openPath.contains("agentmeter-agy-"), openPath)
        XCTAssertNotEqual(openPath, "/usr/bin/open")

        let cwd = try XCTUnwrap(values["cwd"])
        let tmp = realpath(FileManager.default.temporaryDirectory.path, nil).map { String(cString: $0) } ?? FileManager.default.temporaryDirectory.path
        XCTAssertTrue(cwd.hasPrefix(tmp), "\(cwd) should be inside \(tmp)")
        XCTAssertTrue(URL(fileURLWithPath: cwd).lastPathComponent.hasPrefix("agentmeter-agy-"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd), "work dir must be cleaned up after completion")
    }

    func testNonZeroExitAndOutputAreReturned() async throws {
        let output = try await AntigravityCLIClient.runProcess(
            executable: sh, arguments: ["-c", "echo out; echo err >&2; exit 3"], baseEnvironment: environment(), timeout: 10
        )
        XCTAssertEqual(output.exitCode, 3)
        XCTAssertEqual(String(decoding: output.stdout, as: UTF8.self), "out\n")
        XCTAssertEqual(String(decoding: output.stderr, as: UTF8.self), "err\n")
    }

    func testHardTimeoutKillsProcessGroupAndCleansUp() async throws {
        let pidFile = scratch.appendingPathComponent("pid")
        let cwdFile = scratch.appendingPathComponent("cwd")
        do {
            _ = try await AntigravityCLIClient.runProcess(
                executable: sh, arguments: ["-c", groupScript],
                baseEnvironment: environment(pidFile: pidFile, cwdFile: cwdFile), timeout: 0.6
            )
            XCTFail("expected timeout")
        } catch {
            XCTAssertEqual(error as? AntigravityCLIError, .timeout)
        }
        let pid = try readPID(pidFile)
        assertProcessGone(pid)
        let cwd = try readText(cwdFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd), "work dir must be cleaned up after timeout")
    }

    func testSwiftCancellationKillsProcessGroupAndCleansUp() async throws {
        let pidFile = scratch.appendingPathComponent("pid")
        let cwdFile = scratch.appendingPathComponent("cwd")
        let env = environment(pidFile: pidFile, cwdFile: cwdFile)
        let sh = sh
        let script = groupScript
        let task = Task { try await AntigravityCLIClient.runProcess(executable: sh, arguments: ["-c", script], baseEnvironment: env, timeout: 20) }

        let ready = await waitUntil { (try? self.readPID(pidFile)) != nil }
        XCTAssertTrue(ready, "child never started")
        let pid = try readPID(pidFile)
        task.cancel()

        switch await task.result {
        case .success: XCTFail("expected cancellation")
        case .failure(let error): XCTAssertTrue(error is CancellationError, "\(error)")
        }
        assertProcessGone(pid)
        let cwd = try readText(cwdFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cwd), "work dir must be cleaned up after cancellation")
    }

    func testAlreadyCancelledTaskNeverSpawns() async {
        let pidFile = scratch.appendingPathComponent("pid")
        let env = environment(pidFile: pidFile, cwdFile: scratch.appendingPathComponent("cwd"))
        let sh = sh
        let script = groupScript
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AntigravityCLIClient.runProcess(executable: sh, arguments: ["-c", script], baseEnvironment: env, timeout: 5)
        }
        switch await task.result {
        case .success: XCTFail("expected cancellation")
        case .failure(let error): XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile.path))
    }

    private func readText(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func readPID(_ url: URL) throws -> pid_t {
        let text = try readText(url)
        guard let pid = pid_t(text), pid > 1 else { throw CocoaError(.fileReadCorruptFile) }
        return pid
    }

    private func assertProcessGone(_ pid: pid_t, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let result = kill(pid, 0)
            let code = errno
            if result != 0 && code == ESRCH { return }
            usleep(20_000)
        }
        let result = kill(pid, 0)
        XCTAssertNotEqual(result, 0, "grandchild \(pid) is still alive", file: file, line: line)
        if result == 0 { kill(pid, SIGKILL) }
    }
}

// MARK: - Metadata & localization

final class AntigravityMetadataTests: XCTestCase {
    func testProviderMetadata() {
        let provider = AntigravityProvider(detector: { false }, cache: AntigravityUsageCache())
        XCTAssertEqual(provider.id, "antigravity")
        XCTAssertEqual(provider.displayName, "Antigravity")
        XCTAssertEqual(provider.shortCode, "Ag")
        XCTAssertEqual(provider.dashboardURL, URL(string: "https://antigravity.google"))
        XCTAssertEqual(provider.authKind, .localCredentials)
        XCTAssertFalse(provider.isDetected)
        XCTAssertEqual(AntigravityProvider().id, "antigravity")
    }

    func testBadgeColorIsDistinct() {
        let color = ProviderBadge.color(for: "antigravity")
        XCTAssertNotEqual(color, Color.gray)
        XCTAssertNotEqual(color, ProviderBadge.color(for: "gemini"))
    }

    func testNewStringsExistInCatalogWithEnglishAndSpanish() throws {
        struct StringUnit: Decodable { let value: String }
        struct Localization: Decodable { let stringUnit: StringUnit }
        struct Entry: Decodable { let localizations: [String: Localization]? }
        struct Catalog: Decodable { let strings: [String: Entry] }

        let url = try XCTUnwrap(Bundle.module.url(forResource: "Localizable", withExtension: "xcstrings"))
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
        let keys = [
            "Antigravity CLI (agy) not found",
            "Antigravity CLI is outdated — update agy to 1.1.11 or newer",
            "Not signed in to Antigravity — run 'agy' in Terminal",
            "Antigravity CLI timed out",
            "Unexpected response from Antigravity CLI",
            "Antigravity CLI failed to report usage",
            "Gemini (5h)",
            "Gemini (weekly)",
            "Claude & GPT (5h)",
            "Claude & GPT (weekly)",
            "Gemini reset times unavailable",
            "Claude & GPT reset times unavailable",
            "Gemini, Claude & GPT reset times unavailable",
            "Check /usage in Antigravity, then refresh AgentMeter.",
        ]
        for key in keys {
            let entry = try XCTUnwrap(catalog.strings[key], "Missing catalog entry for \(key)")
            for language in ["en", "es"] {
                let value = try XCTUnwrap(entry.localizations?[language]?.stringUnit.value, "Missing \(language) for \(key)")
                XCTAssertFalse(value.isEmpty, "Empty \(language) for \(key)")
            }
        }
    }

    func testErrorDescriptionsMatchCatalogKeysInEnglish() {
        XCTAssertEqual(AntigravityCLIError.cliNotFound.localizedDescription, "Antigravity CLI (agy) not found")
        XCTAssertEqual(AntigravityCLIError.timeout.localizedDescription, "Antigravity CLI timed out")
        XCTAssertEqual(AntigravityCLIError.unexpectedResponse.localizedDescription, "Unexpected response from Antigravity CLI")
        XCTAssertEqual(AntigravityCLIError.executionFailed.localizedDescription, "Antigravity CLI failed to report usage")
    }
}
