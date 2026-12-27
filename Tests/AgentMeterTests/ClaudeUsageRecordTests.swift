import Darwin
import XCTest
@testable import AgentMeter

final class ClaudeUsageRecordTests: XCTestCase {
    // 2026-01-01T00:00:00Z
    private let now = Date(timeIntervalSince1970: 1_767_225_600)
    private let accountID = "synthetic-private-account"

    func testMapsKnownWindowsInOrderAndPreservesSourceTime() throws {
        let record = try decode(windows: #"""
        {
          "five_hour": {"utilization": 42, "utilization_precise": 41.7, "resets_at": "2026-01-01T01:00:00.250Z"},
          "seven_day": {"utilization_precise": 3.75, "resets_at": "2026-01-03T00:00:00Z"},
          "seven_day_opus": {"utilization": 100, "resets_at": null},
          "unknown": {"utilization": 99}
        }
        """#, fetchedAtMs: "1767225579123")
        let usage = try XCTUnwrap(record.usage)

        XCTAssertFalse(String(reflecting: record).contains(accountID))
        XCTAssertEqual(try XCTUnwrap(usage.asOf).timeIntervalSince(now), -20.877, accuracy: 0.001)
        XCTAssertEqual(usage.windows.map(\.label), [L("5h limit"), L("Weekly limit"), L("Weekly (Opus)")])
        XCTAssertEqual(usage.windows.map(\.windowDuration), [18_000, 604_800, 604_800])
        XCTAssertEqual(usage.windows.map(\.pool), [.shared, .shared, .opus])
        XCTAssertEqual(usage.windows.map(\.usedPercent), [42, 3.75, 100])
        XCTAssertEqual(usage.windows.map(\.resetsAt), [now.addingTimeInterval(3_600.25), now.addingTimeInterval(172_800), nil])
        XCTAssertNil(usage.planName)
        XCTAssertNil(usage.balance)
        XCTAssertNil(usage.apiUsage)
        XCTAssertFalse(String(reflecting: usage).contains(accountID))
        XCTAssertFalse(String(reflecting: usage).contains("synthetic-private-email"))
    }

    func testRequiresAnActiveAccountEvenWhenCacheExists() throws {
        for account in ["null", "{}", #"{"accountUuid": null}"#, #"{"accountUuid": ""}"#, #"{"accountUuid": " \t\n "}"#] {
            let json = #"{"oauthAccount":\#(account),"cachedUsageUtilization":{"accountUuid":"private-old-account"}}"#
            assertDecodeError(json, equals: .notSignedIn)
        }
        assertDecodeError("{}", equals: .notSignedIn)
    }

    func testSignedInProfileSkipsAbsentInvalidAndMismatchedCaches() throws {
        for cache in ["null", "{}", "[]", #"{"accountUuid": "", "fetchedAtMs": 1767225600000, "utilization": {}}"#] {
            let record = try decodeJSON(#"{"oauthAccount":{"accountUuid":"\#(accountID)"},"cachedUsageUtilization":\#(cache)}"#)
            XCTAssertNil(record.usage)
        }
        let absent = try decodeJSON(#"{"oauthAccount":{"accountUuid":"\#(accountID)"}}"#)
        XCTAssertNil(absent.usage)

        for id in ["older-account", accountID.uppercased(), " \(accountID)", "\(accountID) "] {
            let record = try decode(cachedID: id)
            XCTAssertNil(record.usage)
        }
    }

    func testTimestampAgeAndSkewBoundaries() throws {
        for seconds in [-86_400.001, 60.001] {
            let record = try decode(fetchedAtMs: String((now.timeIntervalSince1970 + seconds) * 1_000))
            XCTAssertNil(record.usage)
        }
        for seconds in [-86_400.0, 60.0] {
            let fetchedAt = now.addingTimeInterval(seconds)
            let record = try decode(fetchedAtMs: String(fetchedAt.timeIntervalSince1970 * 1_000))
            XCTAssertEqual(record.usage?.asOf, fetchedAt)
        }
    }

    func testSkipsMalformedTimestampsWithoutLosingAccount() throws {
        for timestamp in ["null", "0", "-1", "1767225600", "1e400", "true", #""1767225600000""#, "{}"] {
            let record = try decode(fetchedAtMs: timestamp)
            XCTAssertNil(record.usage)
        }
    }

    func testSkipsMalformedAndElapsedResetsButToleratesNullOrOmittedReset() throws {
        for reset in [#""2025-12-31T23:59:59.999Z""#, #""2026-01-01T00:00:00Z""#, #""invalid-reset""#, "42"] {
            let record = try decode(windows: #"""
            {
              "five_hour": {"utilization": 25, "resets_at": \#(reset)},
              "seven_day": {"utilization": 0},
              "seven_day_opus": null
            }
            """#)
            let usage = try XCTUnwrap(record.usage)
            XCTAssertEqual(usage.windows.map(\.usedPercent), [0])
            XCTAssertNil(usage.windows.first?.resetsAt)
        }
        let usage = try XCTUnwrap(try decode(windows: #"{"five_hour":{"utilization":12,"resets_at":null}}"#).usage)
        XCTAssertEqual(usage.windows.first?.usedPercent, 12)
        XCTAssertNil(usage.windows.first?.resetsAt)
    }

    func testRejectsInvalidPercentagesAndNeverInventsZero() throws {
        for percent in ["-0.1", "100.1", "1e400", "null", "true", #""25""#, #""NaN""#] {
            let record = try decode(windows: #"{"five_hour":{"utilization":\#(percent),"utilization_precise":25}}"#)
            XCTAssertNil(record.usage)
        }
        for windows in ["null", "{}", #"{"five_hour":{},"seven_day":false}"#, #"{"five_hour":{"utilization_precise":101}}"#] {
            XCTAssertNil(try decode(windows: windows).usage)
        }
        let validPrimary = try decode(windows: #"{"five_hour":{"utilization":13,"utilization_precise":"ignored"}}"#)
        XCTAssertEqual(validPrimary.usage?.windows.first?.usedPercent, 13)
    }

    func testGlobalDecodingErrorsExposeNoPayload() {
        assertDecodeError(#"{"oauthAccount":{"accountUuid":"\#(accountID)"},"raw-private-text":}"#, equals: .invalidRecord)
        assertDecodeError("[]", equals: .invalidRecord)
        assertDecodeError(#"{"oauthAccount":"\#(accountID)"}"#, equals: .invalidRecord)
    }

    func testConfigURLDefaultsAndRejectsInvalidOverrideWithoutFallback() {
        let home = URL(fileURLWithPath: "/synthetic-home", isDirectory: true)
        XCTAssertEqual(ClaudeUsageRecord.configURL(home: home, environment: [:])?.path, "/synthetic-home/.claude.json")
        XCTAssertEqual(ClaudeUsageRecord.configURL(home: home, environment: ["CLAUDE_CONFIG_DIR": ""])?.path, "/synthetic-home/.claude.json")
        XCTAssertEqual(ClaudeUsageRecord.configURL(home: home, environment: ["CLAUDE_CONFIG_DIR": "/synthetic/profile space/"])?.path, "/synthetic/profile space/.claude.json")
        for override in ["relative/profile", "~/profile", " ", "file:///profile", "/root/../profile", "/path\u{0}/profile"] {
            XCTAssertNil(ClaudeUsageRecord.configURL(home: home, environment: ["CLAUDE_CONFIG_DIR": override]))
        }
    }

    func testReadBoundariesAndRejectsNonregularFiles() throws {
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: dir) }

        let config = dir.appendingPathComponent(".claude.json")
        assertReadError(config)

        let fileLimit = 8 * 1024 * 1024
        let payload = Data(#"{"oauthAccount":{"accountUuid":"\#(accountID)"}}"#.utf8)
        var padded = payload
        padded.append(Data(repeating: 0x20, count: fileLimit - payload.count))
        try padded.write(to: config)
        XCTAssertNil(try ClaudeUsageRecord.read(from: config, now: now).usage)
        padded.append(0x20)
        try padded.write(to: config)
        assertReadError(config)

        try payload.write(to: config)
        let link = dir.appendingPathComponent("config-link")
        try manager.createSymbolicLink(at: link, withDestinationURL: config)
        assertReadError(link)
        assertReadError(dir)

        let fifo = dir.appendingPathComponent("config-fifo")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        assertReadError(fifo)
    }

    func testLocalSavedUsageWhenExplicitlyEnabled() throws {
        guard ProcessInfo.processInfo.environment["CLAUDE_LOCAL_USAGE_TEST"] == "1" else {
            throw XCTSkip("Set CLAUDE_LOCAL_USAGE_TEST=1 to check Claude Code’s saved usage")
        }
        let url = try XCTUnwrap(ClaudeUsageRecord.configURL())
        let record = try ClaudeUsageRecord.read(from: url, now: Date())
        let usage = try XCTUnwrap(record.usage, "No matching saved usage. Run /usage in Claude Code.")
        XCTAssertNotNil(usage.asOf)
        XCTAssertFalse(usage.windows.isEmpty)
        XCTAssertTrue(usage.windows.allSatisfy { (0...100).contains($0.usedPercent) })
    }

    private func decode(
        windows: String = #"{"five_hour":{"utilization":25}}"#,
        fetchedAtMs: String = "1767225600000",
        cachedID: String? = nil
    ) throws -> ClaudeUsageRecord {
        try decodeJSON(#"""
        {
          "oauthAccount": {"accountUuid":"\#(accountID)", "emailAddress":"synthetic-private-email", "planType":"Max"},
          "cachedUsageUtilization": {"accountUuid":"\#(cachedID ?? accountID)", "fetchedAtMs":\#(fetchedAtMs), "utilization":\#(windows)},
          "unknownField": {"profileDetails": "synthetic-private-value"}
        }
        """#)
    }

    private func decodeJSON(_ json: String) throws -> ClaudeUsageRecord {
        try ClaudeUsageRecord.decode(Data(json.utf8), now: now)
    }

    private func assertDecodeError(_ json: String, equals expected: ClaudeError, line: UInt = #line) {
        XCTAssertThrowsError(try decodeJSON(json), line: line) { error in
            XCTAssertEqual(error as? ClaudeError, expected, line: line)
            for privateText in [accountID, "private-old-account", "raw-private-text"] {
                XCTAssertFalse(error.localizedDescription.contains(privateText), line: line)
            }
        }
    }

    private func assertReadError(_ url: URL, line: UInt = #line) {
        XCTAssertThrowsError(try ClaudeUsageRecord.read(from: url, now: now), line: line) { error in
            XCTAssertEqual(error as? ClaudeError, .invalidRecord, line: line)
            XCTAssertFalse(error.localizedDescription.contains(url.path), line: line)
        }
    }
}
