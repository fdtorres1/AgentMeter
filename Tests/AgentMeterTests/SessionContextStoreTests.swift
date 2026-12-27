import XCTest
import AgentMeterStatusKit
@testable import AgentMeter

final class SessionContextStoreTests: XCTestCase {
    @MainActor
    func testDisabledAndUnenrolledProfilesPerformNoReads() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let calls = ContextReadCounter()
        let store = SessionContextStore(settings: fixture.settings, pollInterval: nil,
            loadCatalog: { source in await calls.catalog(source) })
        XCTAssertEqual(store.availability, .disabled)
        fixture.settings.sessionContext.isEnabled = true
        fixture.settings.sessionContext.sources = [fixture.source]
        await Task.yield()
        XCTAssertEqual(store.availability, .noSource)
        let count = await calls.count
        XCTAssertEqual(count, 0)
        store.stop()
    }

    @MainActor
    func testConfirmationAndSessionSelectionOnlyReadTheSelectedProfileAndTranscript() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let other = SessionContextSource(rootURL: fixture.root.appendingPathComponent("other"), kind: .t3Profile, number: 1)
        let unchecked = SessionContextSource(rootURL: fixture.root.appendingPathComponent("unchecked"), kind: .t3Profile, number: 2)
        let calls = ContextSelectionCalls()
        let store = SessionContextStore(settings: fixture.settings, pollInterval: nil,
            loadCatalog: { await calls.catalog($0) }, makeRead: { _ in { await calls.read($0) } })
        defer { store.stop() }
        let candidates = fixture.settings.sessionContext.profileCandidates(discovered: [fixture.source, other, unchecked])
        await Task.yield()
        let preConsent = await calls.paths
        XCTAssertTrue(preConsent.isEmpty)
        var config = fixture.settings.sessionContext
        config.confirmMonitoring(selected: [fixture.source.id, other.id], candidates: candidates)
        fixture.settings.sessionContext = config
        try await eventually { store.availability == .ready }
        XCTAssertEqual(config.sources.map(\.id), [fixture.source.id, other.id])
        let afterConsent = await calls.paths
        XCTAssertEqual(afterConsent, [fixture.source.id, "latest"])
        store.selectSource(unchecked.id)
        XCTAssertEqual(store.selectedSource?.id, fixture.source.id)
        store.selectSession("pinned")
        try await eventually { store.availability == .ready }
        let afterPin = await calls.paths
        XCTAssertEqual(afterPin, [fixture.source.id, "latest", fixture.source.id, "pinned"])
    }

    @MainActor
    func testLegacyJSONPreservesEnrollmentSelectionPinAndManualEstimates() throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let legacy: [String: Any] = [
            "isEnabled": true, "selectedSourceID": fixture.source.id, "selectedSessionID": "synthetic-pinned-digest",
            "cacheTTL": 840, "contextCapacity": 200_000,
            "sources": [[
                "id": fixture.source.id, "kind": "antigravity", "number": 1, "rootPath": fixture.source.rootPath,
                "isEnabled": true,
            ]],
        ]
        fixture.defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "sessionContext.v1")
        let restored = SettingsStore(defaults: fixture.defaults)
        var config = restored.sessionContext
        XCTAssertTrue(config.isEnabled)
        XCTAssertTrue(config.sources.first?.isEnabled == true)
        XCTAssertNil(config.sources.first?.nickname)
        XCTAssertEqual(config.selectedSourceID, fixture.source.id)
        XCTAssertEqual(config.selectedSessionID, "synthetic-pinned-digest")
        XCTAssertEqual(config.validatedTTL, 840)
        XCTAssertEqual(config.effectiveCapacity(for: config.sources.first), 200_000)
        config.sources[0].nickname = "Example"
        restored.sessionContext = config
        XCTAssertEqual(SettingsStore(defaults: fixture.defaults).sessionContext, config)
    }

    @MainActor
    func testRealSyntheticFileAppendFallbackPromotionAndQuotaIsolation() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let fallback = try fixture.transcript("one", full: false, text: request(input: 10))
        fixture.enable()
        let quotaCalls = QuotaCounter()
        let quota = UsageStore(settings: fixture.settings, providers: [SessionQuotaFixture(counter: quotaCalls)])
        let store = SessionContextStore(settings: fixture.settings, pollInterval: nil)
        defer { store.stop() }
        try await eventually { store.availability == .ready }
        XCTAssertEqual(store.transcript.lastRequest?.contextTokens, 10)
        let initialQuotaCalls = await quotaCalls.count
        let handle = try FileHandle(forWritingTo: fallback)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(request(input: 20).utf8))
        try handle.close()
        try await eventually { store.transcript.lastRequest?.contextTokens == 20 }
        _ = try fixture.transcript("one", full: true, text: request(input: 30))
        try await eventually { store.transcript.lastRequest?.contextTokens == 30 }
        let finalQuotaCalls = await quotaCalls.count
        XCTAssertEqual(initialQuotaCalls, finalQuotaCalls)
        XCTAssertEqual(quota.providers.count, 1)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.transcript.lastRequest?.reuseRatio, 0)
    }

    @MainActor
    func testLateProfileReadCannotOverwriteNewSelectionOrDisabledState() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let other = SessionContextSource(rootURL: fixture.root.appendingPathComponent("second"),
                                        kind: .t3Profile, number: 2, isEnabled: true)
        fixture.enable()
        fixture.settings.sessionContext.sources.append(other)
        let gate = ContextCatalogGate()
        let store = SessionContextStore(settings: fixture.settings, pollInterval: nil,
            loadCatalog: { source in await gate.wait(source.id) }, makeRead: { _ in
                { url in SessionTranscriptReadResult(lines: [Data(request(input: url.lastPathComponent == "new" ? 200 : 100).utf8)],
                    didReset: true, hasMore: false, isAvailable: true, historyTruncated: false) }
            })
        defer { store.stop() }
        try await eventuallyAsync { await gate.contains(fixture.source.id) }
        store.selectSource(other.id)
        try await eventuallyAsync { await gate.contains(other.id) }
        await gate.resume(other.id, file: fixture.root.appendingPathComponent("new"))
        try await eventually { store.transcript.lastRequest?.contextTokens == 200 }
        await gate.resume(fixture.source.id, file: fixture.root.appendingPathComponent("old"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.selectedSource?.id, other.id)
        XCTAssertEqual(store.transcript.lastRequest?.contextTokens, 200)
        fixture.settings.sessionContext.isEnabled = false
        XCTAssertEqual(store.availability, .disabled)
        XCTAssertNil(store.transcript.lastRequest)
        XCTAssertTrue(store.sessions.isEmpty)
    }

    @MainActor
    func testSnapshotAndDiagnosticsDoNotIncludeSessionOptInMetadata() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let marker = "SYNTHETIC_PRIVATE_SENTINEL"
        _ = try fixture.transcript(marker, text: request(input: 10).replacingOccurrences(of: "\"type\"", with: "\"content\":\"\(marker)\",\"type\""))
        fixture.enable()
        let store = SessionContextStore(settings: fixture.settings, pollInterval: nil)
        defer { store.stop() }
        let quotas = UsageStore(settings: fixture.settings, providers: [])
        try await eventually { store.availability == .ready }
        let snapshot = StatusSnapshotWriter.makeSnapshot(providers: [], appVersion: "fixture")
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        let diagnostics = Diagnostics.report(store: quotas, settings: fixture.settings)
        for value in [json, diagnostics, String(describing: store.transcript)] {
            XCTAssertFalse(value.contains(marker))
            XCTAssertFalse(value.contains(fixture.root.path))
            XCTAssertFalse(value.contains(fixture.source.id))
        }
        XCTAssertFalse(json.contains("session"))
    }

    @MainActor
    func testPinnedDeletionAndSourceDisableNeverSwitchToAnotherProfile() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let file = try fixture.transcript("one", text: request(input: 10))
        fixture.enable()
        let store = SessionContextStore(settings: fixture.settings, pollInterval: nil)
        defer { store.stop() }
        try await eventually { store.availability == .ready }
        let pin = try XCTUnwrap(store.selectedSessionID)
        store.selectSession(pin)
        try await eventually { store.availability == .ready }
        try FileManager.default.removeItem(at: file)
        try await eventually { store.availability == .unavailable }
        XCTAssertNil(store.transcript.lastRequest)
        _ = try fixture.transcript("one", text: request(input: 20))
        store.refresh()
        try await eventually { store.transcript.lastRequest?.contextTokens == 20 }
        XCTAssertEqual(store.selectedSessionID, pin)
        var config = fixture.settings.sessionContext
        config.sources[0].isEnabled = false
        config.sources.append(SessionContextSource(rootURL: fixture.root.appendingPathComponent("other"),
                                                  kind: .t3Profile, number: 2, isEnabled: true))
        fixture.settings.sessionContext = config
        XCTAssertNil(store.selectedSource)
        XCTAssertEqual(store.availability, .noSource)
        XCTAssertNil(store.transcript.lastRequest)
    }

    @MainActor
    func testLateTranscriptReadCannotOverwriteNewSessionOrOptOut() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        fixture.enable()
        let gate = ContextReadGate()
        let catalog = SessionSourceDiscovery.Catalog(entries: [
            .init(id: "old", number: 1, modifiedAt: Date()), .init(id: "new", number: 2, modifiedAt: Date())
        ], transcriptURLs: ["old": fixture.root.appendingPathComponent("old"), "new": fixture.root.appendingPathComponent("new")], wasLimited: false)
        let store = SessionContextStore(settings: fixture.settings, pollInterval: nil,
            loadCatalog: { _ in catalog }, makeRead: { _ in { url in await gate.wait(url.lastPathComponent) } })
        defer { store.stop() }
        try await eventuallyAsync { await gate.contains("old") }
        store.selectSession("new")
        try await eventuallyAsync { await gate.contains("new") }
        await gate.resume("new", input: 200)
        try await eventually { store.transcript.lastRequest?.contextTokens == 200 }
        await gate.resume("old", input: 100)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.transcript.lastRequest?.contextTokens, 200)
        store.refresh()
        try await eventuallyAsync { await gate.contains("new") }
        fixture.settings.sessionContext.isEnabled = false
        await gate.resume("new", input: 300)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.availability, .disabled)
        XCTAssertNil(store.transcript.lastRequest)
    }

    @MainActor
    func testPartialRequestSuppressesPredictionAndLimitedHistoryRecoversAfterFreshRequest() async throws {
        let fixture = try ContextFixture()
        defer { fixture.remove() }
        let now = ISO8601DateFormatter().date(from: "2026-12-04T12:00:00Z")!
        let file = try fixture.transcript("one", text: String(repeating: "x", count: SessionTranscriptReader.initialHistoryBytes) + "\n" + request(input: 10))
        fixture.enable()
        let store = SessionContextStore(settings: fixture.settings, clock: { now }, pollInterval: nil)
        defer { store.stop() }
        try await eventually { store.availability == .ready }
        XCTAssertTrue(store.historyLimited)
        XCTAssertEqual(store.prediction(now: now).reason, .partialHistory)
        XCTAssertEqual(store.transcript.lastRequest?.contextTokens, 10)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(request(input: 20).utf8))
        try await eventually { store.transcript.lastRequest?.contextTokens == 20 }
        XCTAssertEqual(store.prediction(now: now).kind, .likelyWarm)
        XCTAssertTrue(store.historyLimited)
        XCTAssertNil(SessionContextPresentation.blocker(store.prediction(now: now), availability: .ready))
        // An additional skipped record invalidates an estimate even while the
        // persistent history caveat is already present.
        try handle.write(contentsOf: Data((String(repeating: "x", count: SessionTranscriptReader.maxLineBytes + 1) + "\n").utf8))
        store.refresh()
        try await eventually { store.availability == .ready && store.prediction(now: now).reason == .partialHistory }
        try handle.write(contentsOf: Data(request(input: 30).utf8))
        store.refresh()
        try await eventually { store.prediction(now: now).kind == .likelyWarm }
        try handle.write(contentsOf: Data("{\"type\":\"PLANNER_RESPONSE\"".utf8))
        store.refresh()
        try await eventually { store.prediction(now: now).reason == .incompleteRequest }
        XCTAssertEqual(store.transcript.lastRequest?.contextTokens, 30)
        try handle.close()
    }

    @MainActor
    private func eventually(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate() {
            if Date() > deadline { XCTFail("Timed out waiting for synthetic session state"); throw ContextTestError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func eventuallyAsync(_ predicate: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !(await predicate()) {
            if Date() > deadline { XCTFail("Timed out waiting for fixture gate"); throw ContextTestError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private enum ContextTestError: Error { case timeout }

private func request(input: Int) -> String {
    "{\"type\":\"PLANNER_RESPONSE\",\"created_at\":\"2026-12-04T12:00:00Z\",\"model\":\"fixture-high\",\"input_tokens\":\(input),\"cache_read_tokens\":0}\n"
}

@MainActor
private struct ContextFixture {
    let root: URL
    let suite: String
    let defaults: UserDefaults
    let settings: SettingsStore
    let source: SessionContextSource

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "SessionContextStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        settings = SettingsStore(defaults: defaults)
        settings.setMode(.off, for: "codex")
        source = SessionContextSource(rootURL: root, kind: .antigravity, number: 1)
    }

    func enable() {
        var enabled = source
        enabled.isEnabled = true
        settings.sessionContext = SessionContextConfiguration(isEnabled: true, sources: [enabled], selectedSourceID: source.id)
    }

    func transcript(_ session: String, full: Bool = true, text: String) throws -> URL {
        let logs = root.appendingPathComponent("brain/\(session)/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let file = logs.appendingPathComponent(full ? "transcript_full.jsonl" : "transcript.jsonl")
        try Data(text.utf8).write(to: file)
        return file
    }

    func remove() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }
}

private actor ContextReadCounter {
    private(set) var count = 0
    func catalog(_ source: SessionContextSource) -> SessionSourceDiscovery.Catalog {
        count += 1
        return .init(entries: [], transcriptURLs: [:], wasLimited: false)
    }
}

private actor ContextSelectionCalls {
    private(set) var paths: [String] = []

    func catalog(_ source: SessionContextSource) -> SessionSourceDiscovery.Catalog {
        paths.append(source.id)
        let now = Date()
        return .init(entries: [
            .init(id: "latest", number: 1, modifiedAt: now),
            .init(id: "pinned", number: 2, modifiedAt: now.addingTimeInterval(-60)),
        ], transcriptURLs: [
            "latest": source.rootURL.appendingPathComponent("latest"),
            "pinned": source.rootURL.appendingPathComponent("pinned"),
        ], wasLimited: false)
    }

    func read(_ url: URL) -> SessionTranscriptReadResult {
        paths.append(url.lastPathComponent)
        return .init(lines: [], didReset: false, hasMore: false, isAvailable: true, historyTruncated: false)
    }
}

private actor ContextCatalogGate {
    var continuations: [String: CheckedContinuation<SessionSourceDiscovery.Catalog, Never>] = [:]
    func wait(_ id: String) async -> SessionSourceDiscovery.Catalog {
        await withCheckedContinuation { continuations[id] = $0 }
    }
    func contains(_ id: String) -> Bool { continuations[id] != nil }
    func resume(_ id: String, file: URL) {
        continuations.removeValue(forKey: id)?.resume(returning: .init(
            entries: [.init(id: id, number: 1, modifiedAt: Date())], transcriptURLs: [id: file], wasLimited: false))
    }
}

private actor ContextReadGate {
    var continuations: [String: CheckedContinuation<SessionTranscriptReadResult, Never>] = [:]
    func wait(_ id: String) async -> SessionTranscriptReadResult {
        await withCheckedContinuation { continuations[id] = $0 }
    }
    func contains(_ id: String) -> Bool { continuations[id] != nil }
    func resume(_ id: String, input: Int) {
        continuations.removeValue(forKey: id)?.resume(returning: .init(lines: [Data(request(input: input).utf8)],
            didReset: true, hasMore: false, isAvailable: true, historyTruncated: false))
    }
}

private actor QuotaCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

private struct SessionQuotaFixture: UsageProvider {
    let counter: QuotaCounter
    let id = "session-quota-fixture"
    let displayName = "Fixture"
    let shortCode = "F"
    var isDetected: Bool { true }
    func fetch() async throws -> ProviderUsage {
        await counter.record()
        return .init(planName: nil, windows: [], asOf: nil)
    }
}
