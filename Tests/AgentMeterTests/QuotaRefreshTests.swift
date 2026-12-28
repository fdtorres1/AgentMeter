import XCTest
@testable import AgentMeter

final class QuotaRefreshTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @MainActor
    private func settings() throws -> SettingsStore {
        let suite = "QuotaRefreshTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return SettingsStore(defaults: defaults)
    }

    @MainActor
    private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            await Task.yield()
        }
    }

    @MainActor
    func testFifthTickJustBeforeExpiryThenCoalescedDueCheck() async throws {
        let settings = try settings()
        settings.agentAccessEnabled = true
        var now = start
        let sample = now.addingTimeInterval(0.125)
        let codex = SyntheticQuota("codex")
        let alias = SyntheticQuota("codex:\(UUID())")
        let agy = SyntheticQuota("antigravity")
        let providers = [codex, alias, agy]
        var writes = 0
        let store = UsageStore(settings: settings, providers: providers, clock: { now }) { _, _ in
            writes += 1
            return true
        }
        try await until { providers.allSatisfy { $0.calls == [false] } }
        now = sample
        for provider in providers { provider.complete(sample) }
        try await until { writes == 1 }
        let deadline = sample.addingTimeInterval(300)
        XCTAssertEqual(store.nextQuotaCheck, deadline)
        now = start.addingTimeInterval(300)
        store.refreshOnTimer()
        try await until { providers.allSatisfy { $0.calls.count == 2 } }
        for provider in providers { provider.complete(sample) }
        try await until { writes == 2 }
        store.refreshDueQuotas()
        XCTAssertEqual(store.nextQuotaCheck, deadline)
        XCTAssertFalse(store.isRefreshing(alias.id))
        now = deadline
        store.refreshDueQuotas()
        store.refreshDueQuotas()
        store.refreshOnTimer()
        store.refreshAfterWake()
        try await until { providers.allSatisfy { $0.calls.count == 3 } }
        XCTAssertNil(store.nextQuotaCheck)
        let measured = now
        now.addTimeInterval(12)
        for provider in providers { provider.complete(measured) }
        try await until { writes == 3 }
        XCTAssertEqual(store.nextQuotaCheck, measured.addingTimeInterval(300))
        for provider in providers {
            XCTAssertEqual(provider.calls, [false, false, false])
            XCTAssertEqual(store.state(for: provider.id).usage?.asOf, measured)
        }
    }

    @MainActor
    func testPauseSleepAndFailureDoNotRearmOldDeadlines() async throws {
        let settings = try settings()
        var now = start
        let alias = SyntheticQuota("codex:\(UUID())")
        let agy = SyntheticQuota("antigravity")
        let store = UsageStore(settings: settings, providers: [alias, agy], clock: { now }) { _, _ in
            XCTFail("Agent access is off")
            return false
        }
        try await until { alias.calls.count == 1 && agy.calls.count == 1 }
        alias.complete(now)
        agy.complete(now)
        try await until { !store.isRefreshing(alias.id) && !store.isRefreshing(agy.id) }
        store.setProviderMode(.off, for: alias.id)
        store.prepareForSleep()
        now.addTimeInterval(310)
        store.refreshDueQuotas()
        store.refreshOnTimer()
        XCTAssertNil(store.nextQuotaCheck)
        XCTAssertFalse(store.isRefreshing(agy.id))
        store.refreshAfterWake()
        try await until { agy.calls.count == 2 }
        agy.complete(now)
        try await until { !store.isRefreshing(agy.id) }
        now.addTimeInterval(300)
        store.refreshDueQuotas()
        try await until { agy.calls.count == 3 }
        agy.complete(nil)
        try await until { !store.isRefreshing(agy.id) }
        XCTAssertNil(store.nextQuotaCheck)
        store.refreshDueQuotas()
        XCTAssertFalse(store.isRefreshing(agy.id))
        XCTAssertEqual(alias.calls, [false])
        XCTAssertEqual(agy.calls, [false, false, false])
    }

    @MainActor
    func testExpiryDuringCheckCatchesUpOnceAndIgnoresLatePausedResult() async throws {
        var now = start
        let provider = SyntheticQuota("codex")
        let store = UsageStore(settings: try settings(), providers: [provider], clock: { now })
        try await until { provider.calls.count == 1 }
        now.addTimeInterval(301)
        provider.complete(start)
        try await until { !store.isRefreshing(provider.id) || provider.calls.count == 2 }
        store.refreshDueQuotas()
        try await until { provider.calls.count == 2 }
        provider.complete(start)
        try await until { !store.isRefreshing(provider.id) }
        XCTAssertNil(store.nextQuotaCheck)
        store.refreshOnTimer()
        try await until { provider.calls.count == 3 }
        store.setProviderMode(.off, for: provider.id)
        provider.complete(now)
        store.setProviderMode(.on, for: provider.id)
        try await until { provider.calls.count == 4 }
        XCTAssertNil(store.nextQuotaCheck)
        XCTAssertEqual(store.state(for: provider.id), .loading)
        provider.complete(now)
        try await until { !store.isRefreshing(provider.id) }
        XCTAssertEqual(store.nextQuotaCheck, now.addingTimeInterval(300))
    }

    @MainActor
    func testProductionCacheDeadlinesUseQuotaAndSignInClocks() throws {
        let account = CodexAccountConfig(label: "Synthetic", codexHomePath: "/synthetic")
        let provider = CodexProvider(accountConfig: account)
        let cache = CodexAccountCache.shared
        defer { cache.clear(providerID: provider.id) }
        let reading = CodexAccountReading(email: nil, planType: nil, rateLimits: nil)
        cache.finishRead(reading, for: provider.id, id: cache.beginRead(for: provider.id), at: start)
        let newer = ProviderUsage(planName: nil, windows: [], asOf: start.addingTimeInterval(250))
        XCTAssertEqual(provider.quotaRefreshDate(for: newer), start.addingTimeInterval(300))
        let agy = AntigravityProvider(detector: { false })
        XCTAssertEqual(agy.quotaRefreshDate(for: newer), start.addingTimeInterval(550))
        cache.clear(providerID: provider.id)
        XCTAssertNil(provider.quotaRefreshDate(for: newer))
    }

    @MainActor
    func testCodexOverlapFailureCooldownAndRemoval() async throws {
        let cache = CodexAccountCache()
        let id = "codex:\(UUID())"
        let reading = CodexAccountReading(email: "test@example.test", planType: nil, rateLimits: nil)
        var resume: CheckedContinuation<CodexAccountReading, Never>?
        let first = Task {
            try await cache.read(for: id, now: start) { await withCheckedContinuation { resume = $0 } }
        }
        try await until { resume != nil }
        let joined = Task {
            try await cache.read(for: id, now: start.addingTimeInterval(1)) {
                XCTFail("Overlapping checks must share the original sample")
                return reading
            }
        }
        await Task.yield()
        resume?.resume(returning: reading)
        let (a, b) = try await (first.value, joined.value)
        XCTAssertEqual(a.timestamp, b.timestamp)
        XCTAssertEqual(cache.nextPoll(for: id), start.addingTimeInterval(300))
        var failures = 0
        for seconds in [300.0, 300.1, 599.99, 600] {
            do {
                _ = try await cache.read(for: id, now: start.addingTimeInterval(seconds)) {
                    failures += 1
                    throw CodexAppServerError.timeout
                }
                XCTFail("A failed check must invalidate the old reading")
            } catch CodexAppServerError.timeout {}
            XCTAssertNil(cache.lastEmail(for: id))
        }
        XCTAssertEqual(failures, 2)
        resume = nil
        let removed = Task {
            try await cache.read(for: id, now: start.addingTimeInterval(900)) {
                await withCheckedContinuation { resume = $0 }
            }
        }
        try await until { resume != nil }
        cache.clear(providerID: id)
        resume?.resume(returning: reading)
        do { _ = try await removed.value; XCTFail("Removed profile survived") } catch is CancellationError {}
        XCTAssertNil(cache.nextPoll(for: id))
    }
}

private final class SyntheticQuota: CachedQuotaProvider {
    let id: String
    let displayName = "Synthetic"
    let shortCode = "Test"
    let isDetected = true
    @MainActor var calls: [Bool] = []
    @MainActor private var response: CheckedContinuation<ProviderUsage, Error>?

    init(_ id: String) { self.id = id }
    func fetch() async throws -> ProviderUsage { try await fetch(forceRefresh: false) }

    @MainActor
    func fetch(forceRefresh: Bool) async throws -> ProviderUsage {
        XCTAssertNil(response)
        calls.append(forceRefresh)
        return try await withCheckedThrowingContinuation { response = $0 }
    }

    @MainActor
    func complete(_ date: Date?) {
        defer { response = nil }
        if let date { response?.resume(returning: .init(planName: nil, windows: [], asOf: date)) }
        else { response?.resume(throwing: CocoaError(.fileReadUnknown)) }
    }

    func quotaRefreshDate(for usage: ProviderUsage) -> Date? { usage.asOf?.addingTimeInterval(300) }
}
