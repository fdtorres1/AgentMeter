import Foundation

/// Ask the installed CLI to update its own usage record. This is an experimental
/// control message. Never fall back to a text prompt or to making OAuth calls.
enum ClaudeCLIClient {
    private static let arguments = [
        "-p", "--safe-mode", "--strict-mcp-config", "--no-session-persistence",
        "--disable-slash-commands", "--no-chrome", "--tools", "", "--setting-sources", "",
        "--permission-mode", "dontAsk", "--input-format", "stream-json",
        "--output-format", "stream-json", "--verbose",
    ]
    private static let request = Data((
        #"{"type":"control_request","request_id":"meter-usage","request":{"subtype":"get_usage","skip_behaviors":true}}"# + "\n"
    ).utf8)

    static func executable(
        home: String,
        path: String?,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        let locations = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
            + (path ?? "").split(separator: ":").map(String.init)
        for directory in locations where directory.hasPrefix("/") {
            let candidate = URL(fileURLWithPath: directory).appendingPathComponent("claude")
            if isExecutable(candidate.path) { return candidate }
        }
        return nil
    }

    static func environment(from source: [String: String]) -> [String: String] {
        // Do not pass shell API keys, custom endpoints or unrelated credentials.
        let keys = [
            "HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL", "CLAUDE_CONFIG_DIR",
            "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
        ]
        var result = source.filter { keys.contains($0.key) }
        result["PATH"] = "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
        // The blanket traffic switch can also prevent a fresh usage reading.
        // Honor an inherited restriction, but set individual opt-outs ourselves.
        for flag in [
            "DISABLE_TELEMETRY", "DO_NOT_TRACK", "DISABLE_ERROR_REPORTING",
            "CLAUDE_CODE_DISABLE_FEEDBACK_SURVEY", "CLAUDE_CODE_DISABLE_FEATURE_FLAGS",
            "DISABLE_AUTOUPDATER", "DISABLE_UPDATES",
        ] {
            result[flag] = "1"
        }
        return result
    }

    /// The result reports process completion only. A new reading still requires
    /// a matching account and a fresh timestamp in the saved file.
    @discardableResult
    static func requestUsageUpdate(
        source: [String: String] = ProcessInfo.processInfo.environment,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) async -> Bool {
        guard let executable = executable(home: home, path: source["PATH"]) else {
            DebugLog.write("claude: CLI not found")
            return false
        }

        // Treat the process as an update request only. Its stdout/stderr can
        // contain account metadata and a success does not prove data freshness.
        let result = try? await IsolatedCLIProcess.run(
            executable: executable, arguments: arguments, environment: environment(from: source),
            name: "claude", standardInput: request, retainOutput: false, timeout: 15
        )
        guard result?.exitCode == 0 else {
            DebugLog.write("claude: CLI update failed")
            return false
        }
        return true
    }
}
