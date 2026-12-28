import Foundation

enum AntigravityCLIError: String, LocalizedError, Equatable, Sendable {
    case cliNotFound
    case cliOutdated
    case notSignedIn
    case timeout
    case unexpectedResponse
    case executionFailed

    var errorDescription: String? {
        switch self {
        case .cliNotFound: return L("Antigravity CLI (agy) not found")
        case .cliOutdated: return L("Antigravity CLI is outdated — update agy to 1.1.11 or newer")
        case .notSignedIn: return L("Not signed in to Antigravity — run 'agy' in Terminal")
        case .timeout: return L("Antigravity CLI timed out")
        case .unexpectedResponse: return L("Unexpected response from Antigravity CLI")
        case .executionFailed: return L("Antigravity CLI failed to report usage")
        }
    }

    nonisolated var debugCategory: String { rawValue }
}

struct AntigravityUsageReport: Decodable, Equatable, Sendable {
    let status: String?
    let errorMessage: String?
    let response: String?
    let numTurns: Int?
    let command: Command?

    private enum CodingKeys: String, CodingKey {
        case status, error, response, command
        case numTurns = "num_turns"
    }

    private struct ErrorBody: Decodable {
        let message: String?
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        errorMessage = (try? values.decode(String.self, forKey: .error))
            ?? (try? values.decode(ErrorBody.self, forKey: .error))?.message
        response = try values.decodeIfPresent(String.self, forKey: .response)
        numTurns = try values.decodeIfPresent(Int.self, forKey: .numTurns)
        command = try values.decodeIfPresent(Command.self, forKey: .command)
    }

    struct Command: Decodable, Equatable, Sendable {
        let name: String?
        let data: UsageData?
    }

    struct UsageData: Decodable, Equatable, Sendable {
        let description: String?
        let groups: [Group]?
    }

    struct Group: Decodable, Equatable, Sendable {
        let name: String?
        let description: String?
        let buckets: [Bucket]?
    }

    struct Bucket: Decodable, Equatable, Sendable {
        let id: String?
        let name: String?
        let description: String?
        let window: String?
        let remainingFraction: Double?
        let resetTime: ResetTime?
        let disabled: Bool?
        let status: String?

        private enum CodingKeys: String, CodingKey {
            case id, name, description, window, disabled, status
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }

    struct ResetTime: Decodable, Equatable, Sendable {
        let value: String?

        init(from decoder: Decoder) throws {
            // A malformed reset field must not invalidate other quota pools.
            value = try? decoder.singleValueContainer().decode(String.self)
        }
    }
}

enum AntigravityCLIClient {
    nonisolated static let defaultPrintTimeoutSeconds: Int = 25
    nonisolated static let defaultHardTimeout: TimeInterval = 30

    private nonisolated static let executableCacheLock = NSLock()
    private nonisolated(unsafe) static var resolvedExecutableCache: URL??
    private nonisolated(unsafe) static var creditsExecutableRevision: ExecutableRevision?

    private struct ExecutableRevision: Equatable {
        let url: URL
        let inode: UInt64
        let modificationDate: Date
        let size: UInt64

        init?(_ executable: URL) {
            url = executable.resolvingSymlinksInPath()
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let inode = attributes[.systemFileNumber] as? NSNumber,
                  let modificationDate = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { return nil }
            self.inode = inode.uint64Value
            self.modificationDate = modificationDate
            self.size = size.uint64Value
        }
    }

    typealias ProcessOutput = IsolatedCLIProcess.Output

    nonisolated static func candidatePaths(home: String, pathEnv: String?) -> [String] {
        var candidates = [
            "\(home)/.gemini/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "\(home)/.local/bin/agy",
        ]
        for entry in (pathEnv ?? "").split(separator: ":") {
            let directory = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            if !directory.isEmpty { candidates.append("\(directory)/agy") }
        }
        candidates += [
            "/Applications/Gemini.app/Contents/Helpers/agy",
            "\(home)/Applications/Gemini.app/Contents/Helpers/agy",
        ]
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    nonisolated static func detectExecutable(
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        pathEnv: String? = ProcessInfo.processInfo.environment["PATH"],
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> URL? {
        candidatePaths(home: home, pathEnv: pathEnv).first(where: isExecutable)
            .map { URL(fileURLWithPath: $0) }
    }

    nonisolated static func isCLIInstalled() -> Bool {
        detectExecutable() != nil
    }

    nonisolated static func resolveExecutable() -> URL? {
        executableCacheLock.withLock {
            if case .some(.some(let url)) = resolvedExecutableCache,
               FileManager.default.isExecutableFile(atPath: url.path) {
                return url
            }
            if let url = detectExecutable() {
                resolvedExecutableCache = .some(url)
                return url
            }
            if case .some(.none) = resolvedExecutableCache { return nil }
            let resolved = resolveViaShell()
            resolvedExecutableCache = .some(resolved)
            return resolved
        }
    }

    nonisolated static func resetExecutableCache() {
        executableCacheLock.withLock {
            resolvedExecutableCache = nil
            creditsExecutableRevision = nil
        }
    }

    /// agy 1.1.11 added native print-mode `/usage` and `/credits` together.
    /// A structured `/usage` response proves this executable supports that path.
    /// Skip credits after replacement until the new revision passes the check.
    nonisolated static func verifiedCreditsExecutable() -> URL? {
        guard let revision = executableCacheLock.withLock({ creditsExecutableRevision }),
              revision == ExecutableRevision(revision.url) else { return nil }
        return revision.url
    }

    private nonisolated static func resolveViaShell() -> URL? {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", "command -v agy"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = try pipe.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard process.terminationStatus == 0,
                  let path = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
                return nil
            }
            return URL(fileURLWithPath: path)
        } catch {
            return nil
        }
    }

    nonisolated static func fetchUsageReport(
        timeout: TimeInterval = defaultHardTimeout,
        printTimeoutSeconds: Int = defaultPrintTimeoutSeconds
    ) async throws -> AntigravityUsageReport {
        guard let executable = resolveExecutable() else { throw AntigravityCLIError.cliNotFound }
        return try await fetchUsageReport(executable: executable, timeout: timeout, printTimeoutSeconds: printTimeoutSeconds)
    }

    nonisolated static func fetchUsageReport(
        executable: URL,
        timeout: TimeInterval = defaultHardTimeout,
        printTimeoutSeconds: Int = defaultPrintTimeoutSeconds
    ) async throws -> AntigravityUsageReport {
        let revision = ExecutableRevision(executable)
        let output = try await runProcess(
            executable: executable,
            arguments: ["-p", "/usage", "--output-format", "json", "--print-timeout", "\(printTimeoutSeconds)s"],
            timeout: timeout
        )
        let report = try parseProcessOutput(output)
        // A chat reply, even an older CLI's successful reply, cannot enable credits.
        let nativeUsage = output.exitCode == 0 && report.command?.name == "usage" && (report.numTurns ?? 0) == 0
        executableCacheLock.withLock { creditsExecutableRevision = nativeUsage ? revision : nil }
        return report
    }

    nonisolated static func parseProcessOutput(_ output: ProcessOutput) throws -> AntigravityUsageReport {
        let stdout = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let stderr = String(decoding: output.stderr, as: UTF8.self)
        if !stdout.isEmpty, let report = try? JSONDecoder().decode(AntigravityUsageReport.self, from: Data(stdout.utf8)) {
            if report.status?.uppercased() == "SUCCESS" {
                _ = try usageGroups(in: report)
                return report
            }
            let status = (report.status ?? "").replacingOccurrences(of: "_", with: " ")
            throw classifyFailure("\(status)\n\(report.errorMessage ?? report.response ?? "")\n\(stderr)", exitCode: output.exitCode)
        }
        throw classifyFailure("\(stderr)\n\(stdout)", exitCode: output.exitCode)
    }

    private nonisolated static func classifyFailure(_ text: String, exitCode: Int32) -> AntigravityCLIError {
        let message = text.lowercased()
        let outdated = ["--output-format", "--print-timeout", "flag provided but not defined", "unknown flag",
                        "unknown command", "unrecognized option"]
        let auth = ["not signed in", "not logged in", "unauthenticated", "login required", "authenticate",
                    "authentication required", "auth required", "sign in", "no credentials", "failed to open browser"]
        if outdated.contains(where: { message.contains($0) }) { return .cliOutdated }
        if auth.contains(where: { message.contains($0) }) { return .notSignedIn }
        if ["timed out", "timeout", "deadline exceeded"].contains(where: { message.contains($0) }) { return .timeout }
        return exitCode == 0 ? .unexpectedResponse : .executionFailed
    }

    private nonisolated static func usageGroups(in report: AntigravityUsageReport) throws -> [AntigravityUsageReport.Group] {
        guard report.status?.uppercased() == "SUCCESS" else { throw AntigravityCLIError.unexpectedResponse }
        guard let command = report.command else { throw AntigravityCLIError.cliOutdated }
        guard command.name == nil || command.name == "usage", let groups = command.data?.groups else {
            throw AntigravityCLIError.unexpectedResponse
        }
        return groups
    }

    private nonisolated static func resetDate(_ value: String) -> Date? {
        // ISO8601DateFormatter accepts trailing text and normalizes invalid days.
        // Only complete timestamps can establish a deadline for a recommendation.
        let pattern = #/([0-9]{4})-([0-9]{2})-([0-9]{2})T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]{1,9})?(?:Z|[+-](?:[01][0-9]|2[0-3]):?[0-5][0-9])/#
        guard let match = value.wholeMatch(of: pattern),
              let year = Int(match.1), let month = Int(match.2), let day = Int(match.3) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard DateComponents(year: year, month: month, day: day).isValidDate(in: calendar) else { return nil }
        return ISO8601DateFormatter.flexible.date(from: value) ?? ISO8601DateFormatter.plain.date(from: value)
    }

    nonisolated static func usage(from report: AntigravityUsageReport, now: Date) throws -> ProviderUsage {
        let groups = try usageGroups(in: report)
        var buckets: [(order: Int, index: Int, id: String?, window: UsageWindow)] = []
        for group in groups {
            for bucket in group.buckets ?? [] {
                guard bucket.disabled != true, bucket.status?.lowercased() != "disabled",
                      let fraction = bucket.remainingFraction, fraction.isFinite else { continue }
                let id = cleanLabel(bucket.id)
                let label: String
                let order: Int
                let duration: TimeInterval?
                let pool: UsageWindow.Pool
                switch id {
                case "gemini-5h": (label, order, duration, pool) = (L("Gemini (5h)"), 0, 5 * 3_600, .gemini)
                case "gemini-weekly": (label, order, duration, pool) = (L("Gemini (weekly)"), 1, 7 * 86_400, .gemini)
                case "3p-5h": (label, order, duration, pool) = (L("Claude & GPT (5h)"), 2, 5 * 3_600, .thirdParty)
                case "3p-weekly": (label, order, duration, pool) = (L("Claude & GPT (weekly)"), 3, 7 * 86_400, .thirdParty)
                default:
                    let groupName = cleanLabel(group.name)
                    let detail = cleanLabel(bucket.window) ?? cleanLabel(bucket.name) ?? id
                    if let groupName, let detail {
                        label = "\(groupName) (\(detail))"
                    } else if let fallback = groupName ?? detail ?? cleanLabel(bucket.description) ?? cleanLabel(group.description) {
                        label = fallback
                    } else {
                        continue
                    }
                    order = 100 + buckets.count
                    duration = nil
                    pool = .shared
                }
                let parsedReset = bucket.resetTime?.value.flatMap(resetDate)
                let reset = parsedReset.flatMap {
                    $0.timeIntervalSince1970 > 0 ? $0 : nil
                }
                // A known duration is independent of an omitted or nonpositive reset.
                // Omit it for a malformed reset so that the window fails validation.
                let malformedReset = bucket.resetTime != nil && parsedReset == nil
                let window = UsageWindow(
                    label: label,
                    usedPercent: max(0, min(100, (1 - fraction) * 100)),
                    resetsAt: reset,
                    windowDuration: malformedReset ? nil : duration,
                    pool: (0...1).contains(fraction) ? pool : .shared
                )
                buckets.append((order, buckets.count, id, window))
            }
        }

        let sorted = buckets.sorted { ($0.order, $0.index) < ($1.order, $1.index) }
        let originalLabels = Set(sorted.map(\.window.label))
        var labels = Set<String>()
        let windows = sorted.map { entry in
            let window = entry.window
            guard !labels.insert(window.label).inserted else { return window }
            let qualifier = entry.id.map { "\(window.label) (\($0))" }
            var suffix = 2
            var label = qualifier ?? "\(window.label) (\(suffix))"
            while originalLabels.contains(label) || labels.contains(label) {
                label = "\(window.label) (\(suffix))"
                suffix += 1
            }
            labels.insert(label)
            return UsageWindow(
                label: label,
                usedPercent: window.usedPercent,
                resetsAt: window.resetsAt,
                windowDuration: window.windowDuration,
                pool: window.pool
            )
        }
        return ProviderUsage(planName: nil, windows: windows, asOf: now)
    }

    private nonisolated static func cleanLabel(_ value: String?) -> String? {
        guard let value else { return nil }
        let label = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return label.isEmpty ? nil : label
    }
}

extension AntigravityCLIClient {
    nonisolated static func runProcess(
        executable: URL,
        arguments: [String],
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        timeout: TimeInterval = defaultHardTimeout
    ) async throws -> ProcessOutput {
        var environment = baseEnvironment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        do {
            return try await IsolatedCLIProcess.run(
                executable: executable,
                arguments: arguments,
                environment: environment,
                name: "agy",
                timeout: timeout
            )
        } catch IsolatedCLIProcess.Failure.timeout {
            throw AntigravityCLIError.timeout
        } catch IsolatedCLIProcess.Failure.executionFailed {
            throw AntigravityCLIError.executionFailed
        }
    }
}
