import Foundation
import XCTest
@testable import AgentMeter

final class ClaudeCLIClientTests: XCTestCase {
    func testLookupUsesInstalledLocationsAndAbsolutePathEntriesOnly() {
        var checked: [String] = []
        let found = ClaudeCLIClient.executable(home: "/home/test", path: ".:relative::/opt/example/bin") {
            checked.append($0)
            return $0 == "/opt/example/bin/claude"
        }
        XCTAssertEqual(found?.path, "/opt/example/bin/claude")
        XCTAssertEqual(checked, [
            "/home/test/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude",
            "/opt/example/bin/claude",
        ])
        XCTAssertNil(ClaudeCLIClient.executable(home: "/home/test", path: nil) { _ in false })
    }

    func testPreservesAnInheritedTrafficRestriction() {
        let key = "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"
        XCTAssertNil(ClaudeCLIClient.environment(from: [:])[key])
        XCTAssertEqual(ClaudeCLIClient.environment(from: [key: "1"])[key], "1")
    }

    func testOptInRequestsOnlyUsageAndRereadsTheSameProfile() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("CLI fixture \(UUID())")
        let bin = home.appendingPathComponent(".local/bin")
        let profile = home.appendingPathComponent("nondefault profile")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: false)
        let config = profile.appendingPathComponent(".claude.json")
        try Data(#"{"oauthAccount":{"accountUuid":"test"}}"#.utf8).write(to: config)

        let stub = bin.appendingPathComponent("claude")
        let script = #"""
        #!/bin/sh
        set -eu
        [ "$BROWSER" = /usr/bin/false ]
        [ "$DISABLE_TELEMETRY" = 1 ]
        [ "$DO_NOT_TRACK" = 1 ]
        [ "$DISABLE_ERROR_REPORTING" = 1 ]
        [ "$CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY" = 1 ]
        [ "$CLAUDE_CODE_DISABLE_FEATURE_FLAGS" = 1 ]
        [ "$DISABLE_AUTOUPDATER" = 1 ]
        [ "$DISABLE_UPDATES" = 1 ]
        [ "$HOME" != "$PWD" ]
        [ "$CLAUDE_CONFIG_DIR" = "$HOME/nondefault profile" ]
        if env | grep -Eq '^(ANTHROPIC_BASE_URL|ANTHROPIC_API_KEY|CLAUDE_CODE_OAUTH_TOKEN|UNRELATED_VAR)='; then exit 3; fi
        printf '%s\n' "$@" > "$HOME/args"
        cat > "$HOME/stdin"
        echo 'synthetic output unrelated to the reading'
        echo 'synthetic warning' >&2
        echo '{"oauthAccount":{"accountUuid":"test"},"cachedUsageUtilization":{"accountUuid":"test","fetchedAtMs":1800000000000,"utilization":{"five_hour":{"utilization":37}}}}' > "$CLAUDE_CONFIG_DIR/.claude.json"
        """#
        try Data(script.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        guard ClaudeCLIClient.executable(home: home.path, path: nil)?.path == stub.path else {
            return XCTFail("Refusing to launch an executable outside the fixture")
        }
        let source = [
            "HOME": home.path, "CLAUDE_CONFIG_DIR": profile.path, "ANTHROPIC_BASE_URL": "https://example.invalid",
            "ANTHROPIC_API_KEY": "fixture", "CLAUDE_CODE_OAUTH_TOKEN": "fixture", "UNRELATED_VAR": "fixture",
        ]
        let provider = ClaudeProvider(
            configURL: config, clock: { Date(timeIntervalSince1970: 1_800_000_001) },
            updatesEnabled: { true },
            updater: ClaudeUsageUpdater { await ClaudeCLIClient.requestUsageUpdate(source: source, home: home.path) }
        )
        let usage = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(usage.windows.map(\.usedPercent), [37])
        XCTAssertEqual(usage.asOf, Date(timeIntervalSince1970: 1_800_000_000))
        let args = try String(contentsOf: home.appendingPathComponent("args"), encoding: .utf8)
        XCTAssertEqual(Array(args.components(separatedBy: "\n").dropLast()), [
            "-p", "--safe-mode", "--strict-mcp-config", "--no-session-persistence",
            "--disable-slash-commands", "--no-chrome", "--tools", "", "--setting-sources", "",
            "--permission-mode", "dontAsk", "--input-format", "stream-json",
            "--output-format", "stream-json", "--verbose",
        ])
        let stdin = try String(contentsOf: home.appendingPathComponent("stdin"), encoding: .utf8)
        XCTAssertEqual(stdin, #"{"type":"control_request","request_id":"meter-usage","request":{"subtype":"get_usage","skip_behaviors":true}}"# + "\n")
    }

    func testLiveCLIUpdateWhenExplicitlyEnabled() async throws {
        guard ProcessInfo.processInfo.environment["CLAUDE_CLI_USAGE_TEST"] == "1" else {
            throw XCTSkip("Set CLAUDE_CLI_USAGE_TEST=1 to ask the installed Claude Code CLI for an update")
        }
        let url = try XCTUnwrap(ClaudeUsageRecord.configURL())
        let now = Date()
        let previous = try ClaudeUsageRecord.read(from: url, now: now).usage?.asOf
        if let previous, now.timeIntervalSince(previous) < ClaudeProvider.freshnessInterval {
            throw XCTSkip("Claude Code already has a current reading")
        }
        let updater = ClaudeUsageUpdater {
            let completed = await ClaudeCLIClient.requestUsageUpdate()
            XCTAssertTrue(completed, "The installed Claude CLI did not complete the request")
        }
        let provider = ClaudeProvider(configURL: url, updatesEnabled: { true }, updater: updater)
        do {
            let usage = try await provider.fetch()
            let updated = try XCTUnwrap(usage.asOf)
            XCTAssertTrue(updated > (previous ?? .distantPast))
        } catch {
            // An error can carry the user's stale reading. Keep it out of the test log.
            XCTFail("The installed CLI did not save a fresh, matching reading")
        }
    }
}
