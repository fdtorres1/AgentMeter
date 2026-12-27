import AgentMeterStatusKit
import AppKit
import XCTest
@testable import AgentMeter

final class ClaudeProviderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testExplicitModesSkipDetection() {
        var probes = 0
        func detected() -> Bool { probes += 1; return true }
        XCTAssertFalse(ProviderMode.off.isVisible(detected: detected()))
        XCTAssertTrue(ProviderMode.on.isVisible(detected: detected()))
        XCTAssertEqual(probes, 0)
        XCTAssertTrue(ProviderMode.auto.isVisible(detected: detected()))
        XCTAssertEqual(probes, 1)
    }

    func testDetectionOnlyChecksForGlobalConfig() throws {
        let url = try fixture()
        let provider = ClaudeProvider(configURL: url)
        XCTAssertEqual(provider.authKind, .localUsage)
        XCTAssertEqual(provider.id, "claude")
        XCTAssertEqual(provider.shortCode, "Cl")
        XCTAssertEqual(provider.dashboardURL?.absoluteString, "https://claude.ai/settings/usage")
        XCTAssertFalse(provider.isDetected)
        try Data("malformed".utf8).write(to: url)
        XCTAssertTrue(provider.isDetected)
        XCTAssertFalse(ClaudeProvider(configURL: nil).isDetected)
    }

    func testDefaultRoutineAndForcedRefreshReadTheLocalRecordOnly() async throws {
        let url = try fixture()
        let clock = now
        let updater = ClaudeUsageUpdater { XCTFail("Default refresh must not launch Claude Code") }
        let provider: any UsageProvider = ClaudeProvider(configURL: url, clock: { clock }, updater: updater)
        await assertError(.invalidRecord, provider)
        try Data("{}".utf8).write(to: url)
        await assertError(.notSignedIn, provider)
        try Data(#"{"oauthAccount":{"accountUuid":"synthetic-a"}}"#.utf8).write(to: url)
        await assertError(.usageUnavailable, provider, force: true)
        try write(url, fetched: now.addingTimeInterval(-299))
        let first = try await provider.fetch()
        XCTAssertEqual(first.asOf, now.addingTimeInterval(-299))
        XCTAssertEqual(first.worstWindow?.usedPercent, 42)
        try write(url, fetched: now, percent: 53)
        let next = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(next.windows.map(\.usedPercent), [53])
        XCTAssertEqual(next.asOf, now)
        try write(url, fetched: now.addingTimeInterval(-300))
        for force in [false, true] {
            let stale = try await staleState(provider, force: force)
            XCTAssertEqual(stale.usage?.asOf, now.addingTimeInterval(-300))
        }
    }

    func testOptInSkipsFreshReportsEvenOnForcedRefresh() async throws {
        let url = try fixture()
        try write(url, fetched: now.addingTimeInterval(-299))
        let provider = enabledProvider(url) { XCTFail("A current record needs no subprocess") }
        _ = try await provider.fetch()
        _ = try await provider.fetch(forceRefresh: true)
    }

    func testOptInDoesNotStartClientWithoutAnIdentifiableAccount() async throws {
        let url = try fixture()
        let provider = enabledProvider(url) { XCTFail("Missing account must not launch a CLI") }
        await assertError(.invalidRecord, provider)
        try Data("not JSON".utf8).write(to: url)
        await assertError(.invalidRecord, provider, force: true)
        try Data(#"{"oauthAccount":null}"#.utf8).write(to: url)
        await assertError(.notSignedIn, provider, force: true)
    }

    func testOptInRereadsTheFileAfterUpdateInsteadOfAssumingSuccess() async throws {
        let url = try fixture()
        let old = now.addingTimeInterval(-300)
        try write(url, fetched: old)
        let replacement = Self.data(fetched: now.addingTimeInterval(-1), percent: 66)
        let counter = ClaudeCalls()
        let provider = enabledProvider(url) {
            await counter.record()
            do { try replacement.write(to: url, options: .atomic) }
            catch { XCTFail("Fixture update failed") }
        }
        let updated = try await provider.fetch()
        XCTAssertEqual(updated.windows.first?.usedPercent, 66)
        XCTAssertEqual(updated.asOf, now.addingTimeInterval(-1))
        let reread = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(reread, updated)
        let calls = await counter.count
        XCTAssertEqual(calls, 1)
    }

    func testMissingReportForSignedInUserCanBePopulatedOnOptIn() async throws {
        let url = try fixture()
        try Data(#"{"oauthAccount":{"accountUuid":"synthetic-a"}}"#.utf8).write(to: url)
        let replacement = Self.data(fetched: now)
        let provider = enabledProvider(url) {
            do { try replacement.write(to: url, options: .atomic) }
            catch { XCTFail("Fixture update failed") }
        }
        let usage = try await provider.fetch()
        XCTAssertEqual(usage.windows.first?.usedPercent, 42)
    }

    func testStaleOnColdStartKeepsSourceTimeAndNoPrivateFieldsInSnapshot() async throws {
        let url = try fixture()
        let measured = now.addingTimeInterval(-3_600)
        try write(url, fetched: measured)
        let counter = ClaudeCalls()
        let provider = enabledProvider(url) { await counter.record() }
        let state = try await staleState(provider)
        let second = try await staleState(provider, force: true)
        XCTAssertEqual(second, state)
        let calls = await counter.count
        XCTAssertEqual(calls, 1, "An unsuccessful update also starts the cooldown")

        let snapshot = StatusSnapshotWriter.makeSnapshot(providers: [
            .init(id: provider.id, displayName: provider.displayName, state: state)
        ], appVersion: "test", generatedAt: now)
        let row = try XCTUnwrap(snapshot.providers.first)
        XCTAssertEqual(row.state, "stale")
        XCTAssertEqual(row.asOf, measured)
        XCTAssertEqual(row.staleSince, measured.addingTimeInterval(300))
        XCTAssertTrue(row.error?.contains("/usage") == true)
        XCTAssertNil(row.accountEmail)
        XCTAssertNil(row.planType)
        let printed = try StatusJSON.encodeString(snapshot)
        for field in ["synthetic-a", "private-fixture", url.path] {
            XCTAssertFalse(printed.contains(field))
        }
    }

    func testSwitchDuringUpdateNeverRestoresPreviousUsage() async throws {
        let url = try fixture()
        try write(url, fetched: now.addingTimeInterval(-301))
        let switched = Self.data(fetched: now, active: "synthetic-b", cached: "synthetic-a")
        let provider = enabledProvider(url) {
            do { try switched.write(to: url, options: .atomic) }
            catch { XCTFail("Fixture update failed") }
        }
        await assertError(.usageUnavailable, provider, force: true)
        try Self.data(fetched: now, active: "synthetic-b", cached: "synthetic-b", percent: 11)
            .write(to: url, options: .atomic)
        let usage = try await provider.fetch()
        XCTAssertEqual(usage.windows.first?.usedPercent, 11)
    }

    func testSimultaneousRequestsShareOneAttemptAndRespectFiveMinuteBoundary() async throws {
        let calls = ClaudeCalls()
        let gate = ClaudeGate()
        let updater = ClaudeUsageUpdater {
            await calls.record()
            await gate.wait()
        }
        let time = ContinuousClock.now
        let tasks = (0..<8).map { _ in Task { await updater.requestUpdate(at: time) } }
        try await waitUntil { await calls.count == 1 }
        await gate.release()
        for task in tasks { await task.value }
        await updater.requestUpdate(at: time - .seconds(1))
        await updater.requestUpdate(at: time + .seconds(299.99))
        let first = await calls.count
        XCTAssertEqual(first, 1)
        await updater.requestUpdate(at: time + .seconds(300))
        let afterCooldown = await calls.count
        XCTAssertEqual(afterCooldown, 2)
    }

    @MainActor
    func testOptInDefaultsOffAndPersistsIndependentlyOfVisibility() {
        let suite = "ClaudeProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.claudeCLIUpdatesEnabled)
        settings.setMode(.on, for: "claude")
        XCTAssertFalse(SettingsStore(defaults: defaults).claudeCLIUpdatesEnabled)
        settings.claudeCLIUpdatesEnabled = true
        XCTAssertTrue(SettingsStore(defaults: defaults).claudeCLIUpdatesEnabled)
        settings.claudeCLIUpdatesEnabled = false
        XCTAssertFalse(SettingsStore(defaults: defaults).claudeCLIUpdatesEnabled)
    }

    @MainActor
    func testLaunchWakeAndAgentRefreshObeyOptInAndClearOldAccount() async throws {
        let url = try fixture()
        let clock = now
        try write(url, fetched: clock)
        let suite = "ClaudeProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let calls = ClaudeCalls()
        let provider = ClaudeProvider(
            configURL: url, clock: { clock },
            updatesEnabled: { settings.claudeCLIUpdatesEnabled },
            updater: ClaudeUsageUpdater { await calls.record() }
        )
        let store = UsageStore(settings: settings, providers: [provider])
        try await waitUntil { store.state(for: "claude").usage?.asOf == clock }
        try write(url, fetched: clock.addingTimeInterval(-400))
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil {
            if case .stale = store.state(for: "claude") { return true }
            return false
        }
        try Self.data(fetched: clock, active: "synthetic-b", cached: "synthetic-a").write(to: url)
        NotificationCenter.default.post(name: .agentMeterRefreshRequested, object: nil)
        try await waitUntil {
            if case .error = store.state(for: "claude") { return true }
            return false
        }
        XCTAssertNil(store.state(for: "claude").usage)
        let attempts = await calls.count
        XCTAssertEqual(attempts, 0)
        settings.claudeCLIUpdatesEnabled = true
        try await waitUntil { await calls.count == 1 }
    }

    @MainActor
    func testUpdateSwitchIsScopedAndTurningOffClaudeIgnoresLateResults() async throws {
        let url = try fixture()
        let clock = now
        try write(url, fetched: clock.addingTimeInterval(-600))
        let suite = "ClaudeProviderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let calls = ClaudeCalls()
        let gate = ClaudeGate()
        let other = OtherProvider()
        let updater = ClaudeUsageUpdater {
            await calls.record()
            await gate.wait()
        }
        let provider = ClaudeProvider(configURL: url, clock: { clock },
                                      updatesEnabled: { settings.claudeCLIUpdatesEnabled }, updater: updater)
        let store = UsageStore(settings: settings, providers: [provider, other])
        try await waitUntil {
            if case .stale = store.state(for: "claude") { return await other.calls.count == 1 }
            return false
        }
        settings.claudeCLIUpdatesEnabled = true
        try await waitUntil { await calls.count == 1 }
        let otherCalls = await other.calls.count
        XCTAssertEqual(otherCalls, 1)
        settings.setMode(.off, for: "claude")
        store.refresh(forceRefresh: true)
        XCTAssertNil(store.state(for: "claude").usage)
        try write(url, fetched: clock)
        await gate.release()
        await updater.requestUpdate()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertNil(store.state(for: "claude").usage)
        XCTAssertFalse(store.visibleProviders.contains { $0.id == "claude" })
        XCTAssertFalse(Diagnostics.report(store: store, settings: settings).contains("42%"))

        settings.setMode(.auto, for: "claude")
        store.refresh()
        try await waitUntil { store.state(for: "claude").usage?.asOf == clock }
        try FileManager.default.removeItem(at: url)
        store.refresh()
        XCTAssertNil(store.state(for: "claude").usage)
        let attempts = await calls.count
        XCTAssertEqual(attempts, 1)
    }

    // MARK: - Synthetic record helpers

    private func fixture() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent(".claude.json")
    }

    private static func data(
        fetched: Date, active: String = "synthetic-a", cached: String = "synthetic-a", percent: Int = 42
    ) -> Data {
        Data(#"""
        {
          "oauthAccount":{"accountUuid":"\#(active)","emailAddress":"private-fixture"},
          "cachedUsageUtilization":{
            "accountUuid":"\#(cached)", "fetchedAtMs":\#(Int64(fetched.timeIntervalSince1970 * 1000)),
            "utilization":{"five_hour":{"utilization":\#(percent),"resets_at":null}}
          },
          "unrelated":{"secret":"private-fixture"}
        }
        """#.utf8)
    }

    private func write(_ url: URL, fetched: Date, percent: Int = 42) throws {
        try Self.data(fetched: fetched, percent: percent).write(to: url, options: .atomic)
    }

    private func enabledProvider(_ url: URL, update: @escaping @Sendable () async -> Void) -> ClaudeProvider {
        let time = now
        return ClaudeProvider(configURL: url, clock: { time }, updatesEnabled: { true },
                              updater: ClaudeUsageUpdater(update: update))
    }

    private func assertError(
        _ expected: ClaudeError, _ provider: any UsageProvider, force: Bool = false,
        file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            _ = try await provider.fetch(forceRefresh: force)
            XCTFail("Expected failure", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ClaudeError, expected, file: file, line: line)
        }
    }

    private func staleState(_ provider: any UsageProvider, force: Bool = false) async throws -> ProviderState {
        do {
            _ = try await provider.fetch(forceRefresh: force)
            XCTFail("Old usage cannot become fresh by reading it again")
        } catch let error as ClaudeError {
            if case .staleUsage = error { return error.providerState }
            throw error
        }
        throw TestError.unexpectedSuccess
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !(await condition()) {
            guard Date() < deadline else { throw TestError.timeout }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private enum TestError: Error { case timeout, unexpectedSuccess }
}

private actor ClaudeCalls {
    private(set) var count = 0
    func record() { count += 1 }
}

private struct OtherProvider: UsageProvider {
    let id = "unrelated"
    let displayName = "Unrelated"
    let shortCode = "U"
    let isDetected = true
    let calls = ClaudeCalls()

    func fetch() async throws -> ProviderUsage {
        await calls.record()
        return ProviderUsage(planName: nil, windows: [], asOf: nil)
    }
}

private actor ClaudeGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if !released { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        released = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}
