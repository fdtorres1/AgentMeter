import Foundation

struct AntigravityProvider: CachedQuotaProvider {
    let id = "antigravity"
    let displayName = "Antigravity"
    let shortCode = "Ag"

    private static let sharedCache = AntigravityUsageCache()
    private static let sharedCreditsCache = AntigravityCreditsCache()
    private let detector: @Sendable () -> Bool
    private let clock: @Sendable () -> Date
    private let fetcher: @Sendable () async throws -> AntigravityUsageReport
    private let cache: AntigravityUsageCache
    private let creditsFetcher: @Sendable () async throws -> AntigravityCLIClient.CreditsReading
    private let creditsCache: AntigravityCreditsCache

    init(
        detector: @escaping @Sendable () -> Bool = { AntigravityCLIClient.isCLIInstalled() },
        clock: @escaping @Sendable () -> Date = { Date() },
        fetcher: @escaping @Sendable () async throws -> AntigravityUsageReport = {
            try await AntigravityCLIClient.fetchUsageReport()
        },
        cache: AntigravityUsageCache = AntigravityProvider.sharedCache,
        creditsFetcher: @escaping @Sendable () async throws -> AntigravityCLIClient.CreditsReading = {
            try await AntigravityCLIClient.fetchRemainingCredits()
        },
        creditsCache: AntigravityCreditsCache = AntigravityProvider.sharedCreditsCache
    ) {
        self.detector = detector
        self.clock = clock
        self.fetcher = fetcher
        self.cache = cache
        self.creditsFetcher = creditsFetcher
        self.creditsCache = creditsCache
    }

    var isDetected: Bool { detector() }
    var dashboardURL: URL? { URL(string: "https://antigravity.google") }

    func quotaRefreshDate(for usage: ProviderUsage) -> Date? {
        usage.asOf?.addingTimeInterval(AntigravityUsageCache.successTTL)
    }

    func fetch() async throws -> ProviderUsage {
        try await fetch(forceRefresh: false)
    }

    func fetch(forceRefresh: Bool) async throws -> ProviderUsage {
        let now = clock()
        do {
            var usage = try await cache.fetch(now: now, forceRefresh: forceRefresh) {
                let report = try await fetcher()
                return try AntigravityCLIClient.usage(from: report, now: now)
            }
            if !forceRefresh { usage.antigravityCredits = await creditsCache.current(at: clock()) }
            DebugLog.write("Antigravity: received \(usage.windows.count) usage windows")
            return usage
        } catch is CancellationError {
            DebugLog.write("Antigravity: cancelled")
            throw CancellationError()
        } catch {
            let safe = (error as? AntigravityCLIError) ?? .executionFailed
            // A failed quota check cannot validate a previous credit observation.
            await creditsCache.reset(keepCooldown: safe != .notSignedIn)
            DebugLog.write("Antigravity: \(safe.debugCategory)")
            throw safe
        }
    }

    func refreshCredits(forceRefresh: Bool) async -> AntigravityCredits? {
        await creditsCache.fetch(clock: clock, forceRefresh: forceRefresh, load: creditsFetcher)
    }

    func discardCredits() async {
        await creditsCache.reset(keepCooldown: true)
    }
}

actor AntigravityUsageCache {
    static let successTTL: TimeInterval = 300
    static let failureCooldown: TimeInterval = 60

    private var cached: ProviderUsage?
    private var updatedAt: Date?
    private var inFlight: Task<ProviderUsage, Error>?
    private var lastFailure: AntigravityCLIError?
    private var failedAt: Date?
    private var generation = 0

    func fetch(
        now: Date,
        forceRefresh: Bool = false,
        load: @escaping @Sendable () async throws -> ProviderUsage
    ) async throws -> ProviderUsage {
        try Task.checkCancellation()
        if let inFlight { return try await inFlight.value }
        if let lastFailure, let failedAt, now >= failedAt,
           now.timeIntervalSince(failedAt) < Self.failureCooldown {
            throw lastFailure
        }
        if !forceRefresh, let cached, let updatedAt, now >= updatedAt,
           now.timeIntervalSince(updatedAt) < Self.successTTL {
            return cached
        }

        let currentGeneration = generation
        // Settle the cache from the shared task before releasing any waiter.
        let task = Task {
            defer {
                if generation == currentGeneration { inFlight = nil }
            }
            do {
                let usage = try await load()
                try Task.checkCancellation()
                if generation == currentGeneration {
                    cached = usage
                    updatedAt = now
                    lastFailure = nil
                    failedAt = nil
                }
                return usage
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let safe = (error as? AntigravityCLIError) ?? .executionFailed
                if generation == currentGeneration {
                    cached = nil
                    updatedAt = nil
                    lastFailure = safe
                    failedAt = now
                }
                throw safe
            }
        }
        inFlight = task
        return try await task.value
    }

    func reset() {
        generation += 1
        inFlight?.cancel()
        inFlight = nil
        cached = nil
        updatedAt = nil
        lastFailure = nil
        failedAt = nil
    }
}
