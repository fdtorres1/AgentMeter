import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class CodexSessionSourceTests: XCTestCase {
    private let root = URL(fileURLWithPath: SessionContextSource.canonicalPath(
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)), isDirectory: true)

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    @discardableResult
    private func rollout(_ home: URL, _ name: String, day: String = "2026/01/02",
                         contents: String = "", modified: TimeInterval = 100) throws -> URL {
        let folder = home.appendingPathComponent("sessions/" + day)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("rollout-\(name).jsonl")
        try Data(contents.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: modified)], ofItemAtPath: file.path)
        return file
    }

    func testPreferenceOnlyCandidatesCatalogAndScopedReaderRejectEscapes() async throws {
        let primary = root.appendingPathComponent(".codex")
        let extra = root.appendingPathComponent(".codex-second")
        let candidates = SessionSourceDiscovery.codexSources(home: root, accounts: [
            .init(label: "Second", codexHomePath: "~/.codex-second"),
            .init(label: "Duplicate", codexHomePath: extra.path),
            .init(label: "Invalid", codexHomePath: "../other"),
            .init(label: "Root", codexHomePath: "/"),
        ])
        XCTAssertEqual(candidates.map(\.rootPath), [primary.path, extra.path])
        XCTAssertTrue(candidates.allSatisfy { !$0.isEnabled })
        XCTAssertNotEqual(candidates[0].id, SessionContextSource(rootURL: primary, kind: .antigravity, number: 1).id)
        let valid = try rollout(primary, "SENTINEL")
        let other = try rollout(extra, "SENTINEL")
        try rollout(primary, "different", day: "2025/12/30", modified: 200)
        try rollout(primary, "wrong", day: "2026/13/20")
        try rollout(primary, "wrong", day: "2026/01/02/subdirectory")
        try Data().write(to: valid.deletingLastPathComponent().appendingPathComponent("other.jsonl"))
        try FileManager.default.createSymbolicLink(at: primary.appendingPathComponent("sessions/2027"),
                                                 withDestinationURL: extra.appendingPathComponent("sessions/2026"))
        let link = valid.deletingLastPathComponent().appendingPathComponent("rollout-link.jsonl")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        let catalog = SessionSourceDiscovery.sessions(in: candidates[0])
        XCTAssertEqual(catalog.entries.count, 2)
        XCTAssertEqual(catalog.entries.first?.modifiedAt, Date(timeIntervalSince1970: 200))
        XCTAssertFalse(String(describing: catalog.entries).contains("SENTINEL"))
        let second = SessionSourceDiscovery.sessions(in: candidates[1])
        XCTAssertEqual(second.entries.count, 1)
        XCTAssertTrue(Set(second.entries.map(\.id)).isDisjoint(with: catalog.entries.map(\.id)))
        let reader = SessionTranscriptReader(scopeRoot: primary)
        let escaped = await reader.read(url: link)
        XCTAssertFalse(escaped.isAvailable)
        let crossProfile = await reader.read(url: other)
        XCTAssertFalse(crossProfile.isAvailable)
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: primary)
        let aliased = SessionContextSource(rootURL: alias, kind: .codex, number: 3)
        XCTAssertTrue(SessionSourceDiscovery.sessions(in: aliased).entries.isEmpty)
        try FileManager.default.removeItem(at: valid.deletingLastPathComponent())
        try FileManager.default.createSymbolicLink(at: valid.deletingLastPathComponent(),
                                                 withDestinationURL: other.deletingLastPathComponent())
        let replaced = await reader.read(url: valid)
        XCTAssertFalse(replaced.isAvailable)
    }

    func testCatalogKeepsNewestActivityWithinOneBoundedScan() throws {
        let source = SessionContextSource(rootURL: root, kind: .codex, number: 1)
        for index in 0...SessionSourceDiscovery.maximumSessions {
            try rollout(root, "id-\(index)", modified: TimeInterval(index + 1))
        }
        let catalog = SessionSourceDiscovery.sessions(in: source)
        XCTAssertTrue(catalog.wasLimited)
        XCTAssertEqual(catalog.entries.count, SessionSourceDiscovery.maximumSessions)
        XCTAssertEqual(catalog.entries.first?.modifiedAt, Date(timeIntervalSince1970: 257))
        XCTAssertEqual(catalog.entries.last?.modifiedAt, Date(timeIntervalSince1970: 2))
    }

    @MainActor
    func testOptInFollowPinProfileSwitchRevocationAndPrivatePresentation() async throws {
        let suite = "CodexSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        settings.codexExtraAccounts = [.init(label: "A", codexHomePath: first.path), .init(label: "B", codexHomePath: second.path)]
        settings.setMode(.on, for: "codex")
        settings.setMode(.on, for: "codex:\(settings.codexExtraAccounts[0].id.uuidString)")
        let candidates = SessionSourceDiscovery.codexSources(accounts: settings.codexExtraAccounts)
        let marker = "SENTINEL"
        let header = """
        {"type":"session_meta","payload":{"id":"SENTINEL","cwd":"SENTINEL"}}
        {"type":"turn_context","payload":{"model":"invalid/SENTINEL"}}
        {"type":"response_item","payload":{"type":"reasoning","text":"SENTINEL","output":"SENTINEL","arguments":"SENTINEL"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"SENTINEL"}}

        """
        let old = try rollout(first, marker, contents: header + codexUsageLine() + "\n")
        try rollout(second, marker, contents: codexUsageLine(input: 3000) + "\n")
        let store = SessionContextStore(settings: settings, pollInterval: nil)
        defer { store.stop() }
        XCTAssertEqual(store.availability, .disabled)
        XCTAssertTrue(store.sessions.isEmpty)
        let unconfigured = SessionContextSource(rootURL: root.appendingPathComponent("unconfigured"),
                                                kind: .codex, number: 4, isEnabled: true)
        settings.sessionContext = .init(isEnabled: true, sources: [unconfigured], selectedSourceID: unconfigured.id)
        XCTAssertEqual(store.availability, .noSource)
        XCTAssertNil(store.selectedSource)
        settings.sessionContext = .init()
        var config = settings.sessionContext
        config.confirmMonitoring(selected: [candidates[1].id, candidates[2].id], candidates: candidates)
        settings.sessionContext = config
        try await waitFor { store.availability == .ready }
        let pin = try XCTUnwrap(store.selectedSessionID)
        XCTAssertEqual(store.transcript.lastRequest?.contextTokens, 1050)
        XCTAssertEqual(SettingsStore(defaults: defaults).sessionContext, config)
        XCTAssertNil(store.transcript.lastRequest?.model)
        XCTAssertEqual(store.effectiveCapacity, 200000)
        XCTAssertEqual(store.prediction(now: Date()).reason, .unsupported)
        let quotas = UsageStore(settings: settings, providers: [])
        let label = MenuBarLabel(store: quotas, settings: settings, sessionStore: store)
        let checked = try XCTUnwrap(store.lastCheckedAt)
        settings.countDirection = .remaining
        settings.sessionContext.cacheTTL = 60
        XCTAssertEqual(label.sessionPin(now: checked.addingTimeInterval(61)).status, .measured)
        XCTAssertEqual(label.sessionPin(now: checked.addingTimeInterval(301)).status, .stale)
        settings.sessionContext.setCapacity(1234, for: candidates[1])
        XCTAssertEqual(store.effectiveCapacity, 1234)
        settings.sessionContext.setCapacity(1000, for: candidates[1])
        XCTAssertEqual(label.sessionPin(now: checked).status, .overCapacity)
        settings.sessionContext.setCapacity(nil, for: candidates[1])
        XCTAssertEqual(store.effectiveCapacity, 200000)
        XCTAssertEqual(label.sessionPin(now: checked).status, .measured)
        let snapshot = StatusSnapshotWriter.makeSnapshot(providers: [], appVersion: "fixture")
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        for value in [String(describing: store.transcript), String(describing: store.sessions),
                      Diagnostics.report(store: quotas, settings: settings), json] {
            XCTAssertFalse(value.contains(marker))
            XCTAssertFalse(value.contains(root.path))
        }
        XCTAssertFalse(json.contains(pin))
        try checkLayout(store, settings: settings)

        try rollout(first, "new", day: "2026/01/03", contents: codexUsageLine(input: 2000) + "\n", modified: 300)
        store.refresh()
        try await waitFor { store.transcript.lastRequest?.contextTokens == 2050 }
        store.selectSession(pin)
        try await waitFor { store.transcript.lastRequest?.contextTokens == 1050 }
        try FileManager.default.removeItem(at: old)
        store.refresh()
        try await waitFor { store.availability == .unavailable }
        XCTAssertNil(store.transcript.lastRequest)
        settings.sessionContext.setCapacity(1000, for: candidates[1])
        store.selectSource(candidates[2].id)
        try await waitFor { store.transcript.lastRequest?.contextTokens == 3050 }
        XCTAssertEqual(store.effectiveCapacity, 200000)
        XCTAssertNil(store.configuration.selectedSessionID)
        store.selectSession(pin)
        XCTAssertNil(store.configuration.selectedSessionID)
        settings.codexExtraAccounts.removeLast()
        XCTAssertTrue(quotas.providers.isEmpty, "A session edit must not replace injected providers")
        XCTAssertNil(store.transcript.lastRequest)
        XCTAssertNil(store.selectedSource)
        XCTAssertEqual(store.availability, .noSource)
        XCTAssertFalse(settings.sessionContext.sources.contains { $0.id == candidates[2].id })
        store.selectSource(candidates[1].id)
        try await waitFor { store.transcript.lastRequest?.contextTokens == 2050 }
        settings.sessionContext.isEnabled = false
        XCTAssertNil(store.transcript.lastRequest)
        XCTAssertTrue(store.sessions.isEmpty)
    }

    @MainActor
    func testBoundedHistoryPartialWritesGapAndReplacement() async throws {
        let suite = "CodexSessionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.codexExtraAccounts = [.init(label: "Fixture", codexHomePath: root.path)]
        var source = try XCTUnwrap(SessionSourceDiscovery.codexSources(accounts: settings.codexExtraAccounts).last)
        source.isEnabled = true
        let large = String(repeating: "x", count: SessionTranscriptReader.initialHistoryBytes + 100)
        let file = try rollout(root, "large", contents: large + "\n" + codexUsageLine() + "\n" + codexUsageLine(input: 1200))
        settings.sessionContext = .init(isEnabled: true, sources: [source], selectedSourceID: source.id)
        let store = SessionContextStore(settings: settings, pollInterval: nil)
        defer { store.stop() }
        try await waitFor { store.availability == .ready }
        XCTAssertTrue(store.historyLimited)
        XCTAssertTrue(store.hasIncompleteRecord)
        XCTAssertEqual(store.transcript.lastRequest?.contextTokens, 1050)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("\n".utf8))
        store.refresh()
        try await waitFor { store.transcript.lastRequest?.contextTokens == 1250 }
        XCTAssertFalse(store.hasIncompleteRecord)
        let oversized = String(repeating: "x", count: SessionTranscriptReader.maxLineBytes + 20)
        try handle.write(contentsOf: Data((oversized + "\n").utf8))
        try handle.close()
        store.refresh()
        try await waitFor { store.availability == .ready && store.transcript.lastRequest == nil }
        let replay = try FileHandle(forWritingTo: file)
        try replay.seekToEnd()
        try replay.write(contentsOf: Data((codexUsageLine(input: 1200) + "\n").utf8))
        try replay.close()
        let previousCheck = store.lastCheckedAt
        store.refresh()
        try await waitFor { store.lastCheckedAt != previousCheck }
        XCTAssertNil(store.transcript.lastRequest)
        try Data((codexUsageLine(input: 1500) + "\n").utf8).write(to: file, options: .atomic)
        store.refresh()
        try await waitFor { store.transcript.lastRequest?.contextTokens == 1550 }
        XCTAssertFalse(store.historyLimited)
    }

    @MainActor
    private func checkLayout(_ store: SessionContextStore, settings: SettingsStore) throws {
        _ = NSApplication.shared
        let summary = NSHostingView(rootView: SessionContextSummary(store: store, settings: settings, openDetails: {})
            .frame(width: 296))
        let details = NSHostingView(rootView: SessionContextDetails(store: store, settings: settings).frame(width: 328))
        for host: NSView in [summary, details] {
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.frame.height, 40)
            XCTAssertLessThanOrEqual(host.frame.width, host === summary ? 296 : 328)
            XCTAssertLessThan(host.frame.height, host === summary ? 220 : 700)
        }
    }

    @MainActor
    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while !predicate() {
            guard Date() < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
