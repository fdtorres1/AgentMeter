import Darwin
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
        let resetTime: String?
        let disabled: Bool?
        let status: String?

        private enum CodingKeys: String, CodingKey {
            case id, name, description, window, disabled, status
            case remainingFraction = "remaining_fraction"
            case resetTime = "reset_time"
        }
    }
}

enum AntigravityCLIClient {
    nonisolated static let defaultPrintTimeoutSeconds: Int = 25
    nonisolated static let defaultHardTimeout: TimeInterval = 30

    private nonisolated static let executableCacheLock = NSLock()
    private nonisolated(unsafe) static var resolvedExecutableCache: URL??

    struct ProcessOutput: Equatable, Sendable {
        let exitCode: Int32
        let stdout: Data
        let stderr: Data
    }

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
        executableCacheLock.withLock { resolvedExecutableCache = nil }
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
        let output = try await runProcess(
            executable: executable,
            arguments: ["-p", "/usage", "--output-format", "json", "--print-timeout", "\(printTimeoutSeconds)s"],
            timeout: timeout
        )
        return try parseProcessOutput(output)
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
                switch id {
                case "gemini-5h": (label, order, duration) = (L("Gemini (5h)"), 0, 5 * 3_600)
                case "gemini-weekly": (label, order, duration) = (L("Gemini (weekly)"), 1, 7 * 86_400)
                case "3p-5h": (label, order, duration) = (L("Claude & GPT (5h)"), 2, 5 * 3_600)
                case "3p-weekly": (label, order, duration) = (L("Claude & GPT (weekly)"), 3, 7 * 86_400)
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
                }
                let reset: Date? = bucket.resetTime.flatMap {
                    ISO8601DateFormatter.flexible.date(from: $0) ?? ISO8601DateFormatter.plain.date(from: $0)
                }.flatMap {
                    $0.timeIntervalSince1970 > 0 ? $0 : nil
                }
                let window = UsageWindow(
                    label: label,
                    usedPercent: max(0, min(100, (1 - fraction) * 100)),
                    resetsAt: reset,
                    windowDuration: reset == nil ? nil : duration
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
                windowDuration: window.windowDuration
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
        try Task.checkCancellation()
        let files = FileManager.default
        let workDir = files.temporaryDirectory.appendingPathComponent("agentmeter-agy-\(UUID().uuidString)", isDirectory: true)
        let shimDir = workDir.appendingPathComponent("bin", isDirectory: true)
        let shim = shimDir.appendingPathComponent("open")
        let privatePermissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        do {
            try files.createDirectory(at: workDir, withIntermediateDirectories: false, attributes: privatePermissions)
        } catch {
            throw AntigravityCLIError.executionFailed
        }
        defer { try? files.removeItem(at: workDir) }
        do {
            guard chmod(workDir.path, 0o700) == 0 else { throw AntigravityCLIError.executionFailed }
            try files.createDirectory(at: shimDir, withIntermediateDirectories: false, attributes: privatePermissions)
            try Data("#!/bin/sh\nexit 1\n".utf8).write(to: shim)
            guard chmod(shimDir.path, 0o700) == 0, chmod(shim.path, 0o700) == 0 else {
                throw AntigravityCLIError.executionFailed
            }
        } catch {
            throw AntigravityCLIError.executionFailed
        }

        var environment = baseEnvironment
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        environment["BROWSER"] = "/usr/bin/false"
        let path = environment["PATH"].flatMap { $0.isEmpty ? nil : $0 } ?? "/usr/bin:/bin"
        environment["PATH"] = "\(shimDir.path):\(path)"

        let stdout = try OutputPipe()
        let stderr: OutputPipe
        do {
            stderr = try OutputPipe()
        } catch {
            close(stdout.reader)
            close(stdout.writer)
            throw error
        }

        let pid: pid_t
        do {
            pid = try spawn(executable: executable.path, arguments: arguments, environment: environment,
                            workDir: workDir.path, stdout: stdout.writer, stderr: stderr.writer)
        } catch {
            close(stdout.reader)
            close(stdout.writer)
            close(stderr.reader)
            close(stderr.writer)
            throw error
        }
        close(stdout.writer)
        close(stderr.writer)

        let child = ChildProcess(pid: pid)
        let queue = DispatchQueue.global(qos: .utility)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let readers = DispatchGroup()
                queue.async(group: readers) { child.drain(stdout.reader, limit: 2 * 1024 * 1024, isStdout: true) }
                queue.async(group: readers) { child.drain(stderr.reader, limit: 64 * 1024, isStdout: false) }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + max(0, timeout.isFinite ? timeout : defaultHardTimeout))
                timer.setEventHandler { child.terminateGroup(isTimeout: true) }
                timer.resume()
                queue.async {
                    let status = child.reap(readers: readers)
                    readers.wait()
                    timer.cancel()
                    continuation.resume(with: child.result(status: status))
                }
            }
        } onCancel: {
            child.terminateGroup(isTimeout: false)
        }
    }

    private struct OutputPipe {
        let reader: Int32
        let writer: Int32

        init() throws {
            var descriptors: [Int32] = [-1, -1]
            guard pipe(&descriptors) == 0 else { throw AntigravityCLIError.executionFailed }
            do {
                for index in descriptors.indices {
                    let descriptor = descriptors[index]
                    // Keep the pipe descriptors distinct from the stdio destinations.
                    if descriptor <= STDERR_FILENO {
                        let duplicate = fcntl(descriptor, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
                        guard duplicate >= 0 else { throw AntigravityCLIError.executionFailed }
                        close(descriptor)
                        descriptors[index] = duplicate
                    } else if fcntl(descriptor, F_SETFD, FD_CLOEXEC) == -1 {
                        throw AntigravityCLIError.executionFailed
                    }
                }
            } catch {
                for descriptor in descriptors { close(descriptor) }
                throw error
            }
            reader = descriptors[0]
            writer = descriptors[1]
        }
    }

    private nonisolated static func spawn(
        executable: String,
        arguments: [String],
        environment: [String: String],
        workDir: String,
        stdout: Int32,
        stderr: Int32
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw AntigravityCLIError.executionFailed }
        defer { posix_spawn_file_actions_destroy(&actions) }

        var attributes: posix_spawnattr_t?
        guard posix_spawnattr_init(&attributes) == 0 else { throw AntigravityCLIError.executionFailed }
        defer { posix_spawnattr_destroy(&attributes) }

        guard posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, stdout, STDOUT_FILENO) == 0,
              posix_spawn_file_actions_adddup2(&actions, stderr, STDERR_FILENO) == 0,
              posix_spawn_file_actions_addchdir_np(&actions, workDir) == 0,
              posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)) == 0,
              posix_spawnattr_setpgroup(&attributes, 0) == 0 else {
            throw AntigravityCLIError.executionFailed
        }

        var argv = ([executable] + arguments).map { strdup($0) }
        var envp = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            for pointer in argv { free(pointer) }
            for pointer in envp { free(pointer) }
        }
        guard !argv.contains(nil), !envp.contains(nil) else { throw AntigravityCLIError.executionFailed }
        argv.append(nil)
        envp.append(nil)

        var pid: pid_t = 0
        guard Darwin.posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp) == 0 else {
            throw AntigravityCLIError.executionFailed
        }
        return pid
    }

    private final class ChildProcess: @unchecked Sendable {
        private let pid: pid_t
        private let lock = NSLock()
        private var exited = false
        private var reaped = false
        private var timedOut = false
        private var cancelled = false
        private var terminationStarted = false
        private var stdout = Data()
        private var stderr = Data()

        init(pid: pid_t) { self.pid = pid }

        func terminateGroup(isTimeout: Bool) {
            lock.withLock {
                guard !reaped else { return }
                if isTimeout {
                    if !exited { timedOut = true }
                } else {
                    cancelled = true
                }
                guard !terminationStarted else { return }
                terminationStarted = true
                Darwin.kill(-pid, SIGTERM)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(250)) {
                    self.lock.withLock {
                        if !self.reaped { Darwin.kill(-self.pid, SIGKILL) }
                    }
                }
            }
        }

        func drain(_ fd: Int32, limit: Int, isStdout: Bool) {
            defer { close(fd) }
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 16 * 1024)
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            // A helper that leaves the process group can still hold a pipe open.
            // Drain any buffered bytes with a zero-timeout poll after reaping, then stop.
            while true {
                let alreadyReaped = lock.withLock { reaped }
                let ready = poll(&descriptor, 1, alreadyReaped ? 0 : 100)
                if ready < 0 && errno == EINTR { continue }
                if ready == 0 {
                    if alreadyReaped { break }
                    continue
                }
                guard ready > 0 else { break }
                let count = read(fd, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                let retained = min(count, limit - output.count)
                if retained > 0 { output.append(contentsOf: buffer.prefix(retained)) }
            }
            lock.withLock {
                if isStdout { stdout = output } else { stderr = output }
            }
        }

        func reap(readers: DispatchGroup) -> Int32? {
            // Keep the leader unreaped so its PID cannot be reused while we
            // signal the group and give the remaining pipe readers time to reach EOF.
            var info = siginfo_t()
            var observed: Int32
            repeat {
                observed = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
            } while observed == -1 && errno == EINTR
            guard observed == 0 else {
                lock.withLock { reaped = true }
                return nil
            }
            lock.withLock { exited = true }

            Darwin.kill(-pid, SIGTERM)
            _ = readers.wait(timeout: .now() + .milliseconds(200))
            Darwin.kill(-pid, SIGKILL)

            return lock.withLock {
                var status: Int32 = 0
                var waited: pid_t
                repeat {
                    waited = waitpid(pid, &status, 0)
                } while waited == -1 && errno == EINTR
                reaped = true
                return waited == pid ? status : nil
            }
        }

        func result(status: Int32?) -> Result<ProcessOutput, Error> {
            lock.withLock {
                if cancelled { return .failure(CancellationError()) }
                if timedOut { return .failure(AntigravityCLIError.timeout) }
                guard let status else { return .failure(AntigravityCLIError.executionFailed) }
                let signal = status & 0x7f
                let exitCode = signal == 0 ? (status >> 8) & 0xff : -signal
                return .success(ProcessOutput(exitCode: exitCode, stdout: stdout, stderr: stderr))
            }
        }
    }
}
