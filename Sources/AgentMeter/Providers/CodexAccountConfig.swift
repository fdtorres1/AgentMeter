import Foundation

struct CodexAccountConfig: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var label: String
    var codexHomePath: String

    init(id: UUID = UUID(), label: String, codexHomePath: String) {
        self.id = id
        self.label = label
        self.codexHomePath = codexHomePath
    }

    /// Suggests `~/.codex-<slug>` from a human label.
    nonisolated static func suggestedHomePath(for label: String) -> String {
        let slug = label
            .lowercased()
            .map { character -> Character in
                if character.isLetter || character.isNumber { return character }
                return "-"
            }
            .reduce(into: "") { result, character in
                if character == "-", result.last == "-" { return }
                result.append(character)
            }
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let suffix = slug.isEmpty ? "account" : slug
        return "~/.codex-\(suffix)"
    }

    /// Terminal command that signs in a separate Codex account. Codex refuses
    /// a CODEX_HOME that does not exist yet, so the directory is created first.
    /// `~` is left unquoted so the shell expands it; other paths are quoted.
    nonisolated static func loginCommand(homePath: String) -> String {
        let path: String
        if homePath.hasPrefix("~/"), !homePath.contains(where: { $0.isWhitespace || $0 == "'" || $0 == "\"" }) {
            path = homePath
        } else {
            path = "'" + homePath.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        return "mkdir -p \(path) && CODEX_HOME=\(path) codex login"
    }

    nonisolated func expandedHomeURL() -> URL {
        CodexPath.expand(codexHomePath)
    }
}

/// Finds `~/.codex-*` homes that already contain a Codex login but are not
/// configured in AgentMeter yet, so Settings can offer one-click adds.
enum CodexAccountDiscovery {
    struct Candidate: Equatable, Identifiable {
        var id: String { homePath }
        let homePath: String      // tilde-abbreviated, e.g. "~/.codex-me-com"
        let suggestedLabel: String
    }

    nonisolated static func discover(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        configured: [CodexAccountConfig],
        fileManager: FileManager = .default
    ) -> [Candidate] {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: homeDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants]
        ) else { return [] }
        let configuredPaths = Set(configured.map { $0.expandedHomeURL().standardizedFileURL.path })
        return candidates(
            from: entries.map(\.lastPathComponent),
            homeDirectory: homeDirectory,
            configuredPaths: configuredPaths,
            hasAuth: { fileManager.fileExists(atPath: $0.appendingPathComponent("auth.json").path) }
        )
    }

    nonisolated static func candidates(
        from names: [String],
        homeDirectory: URL,
        configuredPaths: Set<String>,
        hasAuth: (URL) -> Bool
    ) -> [Candidate] {
        names
            .filter { $0.hasPrefix(".codex-") && $0.count > ".codex-".count }
            .sorted()
            .compactMap { name in
                let url = homeDirectory.appendingPathComponent(name, isDirectory: true)
                guard !configuredPaths.contains(url.standardizedFileURL.path), hasAuth(url) else {
                    return nil
                }
                return Candidate(
                    homePath: "~/\(name)",
                    suggestedLabel: String(name.dropFirst(".codex-".count))
                )
            }
    }
}

enum CodexPath {
    nonisolated static func expand(_ path: String) -> URL {
        let expanded: String
        if path.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            expanded = home + path.dropFirst()
        } else if path == "~" {
            expanded = FileManager.default.homeDirectoryForCurrentUser.path
        } else {
            expanded = path
        }
        return URL(fileURLWithPath: expanded, isDirectory: true)
    }

    nonisolated static var defaultHome: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
    }
}

@MainActor
final class CodexAccountCache {
    static let shared = CodexAccountCache()

    private struct Entry {
        let reading: CodexAccountReading
        let timestamp: Date
    }

    private var entries: [String: Entry] = [:]
    private var pendingReads: [String: UUID] = [:]
    private var flights: [String: Task<Entry, Error>] = [:]
    private var failures: [String: (Date, CodexAppServerError)] = [:]

    func nextPoll(for providerID: String) -> Date? {
        entries[providerID]?.timestamp.addingTimeInterval(CodexAppServerClient.pollInterval)
    }

    /// Claim the cache miss on the same actor as the lookup. A watcher, wake
    /// and an explicit check can all overlap the automatic check at expiry.
    func read(
        for providerID: String, now: Date, load: @escaping @MainActor () async throws -> CodexAccountReading
    ) async throws -> (reading: CodexAccountReading, timestamp: Date) {
        let interval = CodexAppServerClient.pollInterval
        let task: Task<Entry, Error>
        if let flight = flights[providerID] {
            task = flight
        } else if let cached = cachedReading(for: providerID, maxAge: interval, now: now) {
            return cached
        } else if let (failedAt, error) = failures[providerID], failedAt <= now,
                  now.timeIntervalSince(failedAt) < interval {
            throw error
        } else {
            let id = beginRead(for: providerID)
            task = Task {
                do {
                    try Task.checkCancellation()
                    let reading = try await load()
                    guard self.finishRead(reading, for: providerID, id: id, at: now) else {
                        throw CancellationError()
                    }
                    return Entry(reading: reading, timestamp: now)
                } catch {
                    guard self.finishRead(nil, for: providerID, id: id, at: now) else {
                        throw CancellationError()
                    }
                    // Retain only the recovery category during the cooldown.
                    let failure: CodexAppServerError
                    switch error {
                    case CodexAppServerError.notSignedIn: failure = .notSignedIn
                    case CodexAppServerError.codexNotFound: failure = .codexNotFound
                    case CodexAppServerError.timeout: failure = .timeout
                    default: failure = .protocolError(ProviderProblem.temporary.message)
                    }
                    self.failures[providerID] = (now, failure)
                    throw error
                }
            }
            flights[providerID] = task
        }
        let entry = try await task.value
        return (entry.reading, entry.timestamp)
    }

    func cachedReading(
        for providerID: String,
        maxAge: TimeInterval,
        now: Date
    ) -> (reading: CodexAccountReading, timestamp: Date)? {
        guard let entry = entries[providerID],
              entry.timestamp <= now,
              now.timeIntervalSince(entry.timestamp) < maxAge else {
            return nil
        }
        return (entry.reading, entry.timestamp)
    }

    func beginRead(for providerID: String) -> UUID {
        let readID = UUID()
        pendingReads[providerID] = readID
        return readID
    }

    /// A late response must not replace a newer observation or restore a removed profile.
    @discardableResult
    func finishRead(_ reading: CodexAccountReading?, for providerID: String, id: UUID, at timestamp: Date) -> Bool {
        guard pendingReads[providerID] == id else { return false }
        pendingReads.removeValue(forKey: providerID)
        flights[providerID] = nil
        failures[providerID] = nil
        entries[providerID] = reading.map { Entry(reading: $0, timestamp: timestamp) }
        return true
    }

    func lastEmail(for providerID: String) -> String? {
        entries[providerID]?.reading.email
    }

    func lastPlanType(for providerID: String) -> String? {
        let reading = entries[providerID]?.reading
        return reading?.planType ?? reading?.rateLimits?.planType
    }

    func clear(providerID: String) {
        entries.removeValue(forKey: providerID)
        pendingReads.removeValue(forKey: providerID)
        flights.removeValue(forKey: providerID)?.cancel()
        failures[providerID] = nil
    }
}
