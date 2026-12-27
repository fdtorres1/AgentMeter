import Foundation

/// Claude Code owns authentication. The only source of quota numbers and their
/// timestamp is its account-matched local usage record, including after a CLI update.
struct ClaudeProvider: UsageProvider {
    let id = "claude"
    let displayName = "Claude"
    let shortCode = "Cl"
    let authKind = ProviderAuthKind.localUsage
    let dashboardURL = URL(string: "https://claude.ai/settings/usage")

    static let freshnessInterval: TimeInterval = 5 * 60
    private let configURL: URL?
    private let clock: @Sendable () -> Date
    private let updatesEnabled: @MainActor @Sendable () -> Bool
    private let updater: ClaudeUsageUpdater

    init(
        configURL: URL? = ClaudeUsageRecord.configURL(),
        clock: @escaping @Sendable () -> Date = { Date() },
        updatesEnabled: @escaping @MainActor @Sendable () -> Bool = { false },
        updater: ClaudeUsageUpdater = .shared
    ) {
        self.configURL = configURL
        self.clock = clock
        self.updatesEnabled = updatesEnabled
        self.updater = updater
    }

    var isDetected: Bool {
        guard let configURL else { return false }
        return FileManager.default.fileExists(atPath: configURL.path)
    }

    func fetch() async throws -> ProviderUsage {
        try await readUsage(allowCLIUpdate: true)
    }

    func retryUsage() async throws -> ProviderUsage {
        try await readUsage(allowCLIUpdate: false)
    }

    private func readUsage(allowCLIUpdate: Bool) async throws -> ProviderUsage {
        guard let configURL else { throw ClaudeError.invalidRecord }
        var now = clock()
        var record = try ClaudeUsageRecord.read(from: configURL, now: now)
        if allowCLIUpdate, !Self.isFresh(record.usage, at: now), await updatesEnabled() {
            try Task.checkCancellation()
            await updater.requestUpdate()
            try Task.checkCancellation()
            // A CLI success can be a cache hit. Recheck both IDs and fetchedAtMs,
            // including when the user signed out or switched during the request.
            now = clock()
            record = try ClaudeUsageRecord.read(from: configURL, now: now)
        }

        guard let usage = record.usage, let asOf = usage.asOf else {
            DebugLog.write("claude: no matching saved usage")
            throw ClaudeError.usageUnavailable
        }
        guard Self.isFresh(usage, at: now) else {
            DebugLog.write("claude: stale saved usage")
            throw ClaudeError.staleUsage(usage, since: asOf.addingTimeInterval(Self.freshnessInterval))
        }
        DebugLog.write("claude: current saved usage")
        return usage
    }

    private static func isFresh(_ usage: ProviderUsage?, at now: Date) -> Bool {
        guard let asOf = usage?.asOf else { return false }
        return now.timeIntervalSince(asOf) < freshnessInterval
    }
}

/// The app's timer, wake observer, menu and agent URL can all refresh at once.
/// They share one attempt and the same cooldown, even on failure or forced reads.
actor ClaudeUsageUpdater {
    static let shared = ClaudeUsageUpdater { await ClaudeCLIClient.requestUsageUpdate() }
    private let update: @Sendable () async -> Void
    private var inFlight: Task<Void, Never>?
    private var lastAttempt: ContinuousClock.Instant?

    init(update: @escaping @Sendable () async -> Void) {
        self.update = update
    }

    func requestUpdate(at now: ContinuousClock.Instant = .now) async {
        if let inFlight { return await inFlight.value }
        if let lastAttempt, now - lastAttempt < .seconds(ClaudeProvider.freshnessInterval) { return }
        lastAttempt = now
        DebugLog.write("claude: requesting CLI update")
        let task = Task { await update() }
        inFlight = task
        await task.value
        inFlight = nil
    }
}

enum ClaudeError: LocalizedError, Equatable {
    case notSignedIn
    case invalidRecord
    case usageUnavailable
    case staleUsage(ProviderUsage, since: Date)

    var errorDescription: String? {
        switch self {
        case .notSignedIn: return L("Not signed in to Claude Code")
        case .invalidRecord: return L("Couldn’t read Claude Code’s local usage. Run /usage in Claude Code.")
        case .usageUnavailable: return L("Run /usage in Claude Code to load your limits.")
        case .staleUsage: return L("Run /usage in Claude Code to update these limits.")
        }
    }

    /// Only the current file can vouch for a previous reading's account.
    /// Never carry old usage through sign-out, a missing cache or a profile switch.
    var providerState: ProviderState {
        if case .staleUsage(let usage, let since) = self {
            return .stale(usage, error: localizedDescription, since: since)
        }
        return .error(localizedDescription)
    }
}
