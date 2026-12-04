import XCTest
@testable import AgentMeter

final class SessionSourceDiscoveryTests: XCTestCase {
    func testExplicitProfileParentDiscoveryUsesDirectoryMetadataAndSafeIdentities() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["fixture-a", "fixture-b"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("\(name)/home/.gemini/antigravity/brain"),
                                                    withIntermediateDirectories: true)
        }
        let roots = SessionSourceDiscovery.roots(in: root, profiles: true)
        XCTAssertEqual(roots.count, 2)
        let first = SessionContextSource(rootURL: roots[0], kind: .t3Profile, number: 1)
        let again = SessionContextSource(rootURL: roots[0], kind: .t3Profile, number: 5)
        XCTAssertEqual(first.id, again.id)
        XCTAssertFalse(first.isEnabled)
        XCTAssertNotEqual(first.id, SessionContextSource(rootURL: roots[1], kind: .t3Profile, number: 2).id)
        XCTAssertEqual(SessionSourceDiscovery.roots(in: roots[0], profiles: false), [roots[0]])
    }

    func testCatalogPrefersFullTranscriptAndKeepsChildSessionsSeparate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = SessionContextSource(rootURL: root, kind: .antigravity, number: 1)
        for name in ["parent", "child"] {
            let logs = root.appendingPathComponent("brain/\(name)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            // Deliberately incompatible text: catalog discovery must never parse file contents.
            try Data("SYNTHETIC_CONTENT_NOT_METADATA".utf8).write(to: logs.appendingPathComponent("transcript.jsonl"))
            try Data().write(to: logs.appendingPathComponent("transcript_full.jsonl"))
        }
        let catalog = SessionSourceDiscovery.sessions(in: source)
        XCTAssertEqual(catalog.entries.count, 2)
        XCTAssertEqual(Set(catalog.entries.map(\.id)).count, 2)
        XCTAssertTrue(catalog.transcriptURLs.values.allSatisfy { $0.lastPathComponent == "transcript_full.jsonl" })
        let other = SessionContextSource(rootURL: root.deletingLastPathComponent(), kind: .t3Profile, number: 2)
        XCTAssertNotEqual(source.id, other.id)
        XCTAssertFalse(String(describing: catalog.entries).contains("parent"))
    }

    func testCatalogRejectsSymlinkEscapesAndBoundsSessionCount() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let source = SessionContextSource(rootURL: root, kind: .antigravity, number: 1)
        let session = root.appendingPathComponent("brain/escape/.system_generated")
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data().write(to: outside.appendingPathComponent("transcript_full.jsonl"))
        try FileManager.default.createSymbolicLink(at: session.appendingPathComponent("logs"), withDestinationURL: outside)
        XCTAssertTrue(SessionSourceDiscovery.sessions(in: source).entries.isEmpty)
        for number in 0...SessionSourceDiscovery.maximumSessions {
            let logs = root.appendingPathComponent("brain/session-\(number)/.system_generated/logs")
            try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
            try Data().write(to: logs.appendingPathComponent("transcript_full.jsonl"))
        }
        let catalog = SessionSourceDiscovery.sessions(in: source)
        XCTAssertLessThanOrEqual(catalog.entries.count, SessionSourceDiscovery.maximumSessions)
        XCTAssertTrue(catalog.wasLimited)
    }

    func testProfileHomeAndBrainSymlinksCannotEnrollOrEnumerateOutsideScope() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }
        let profile = root.appendingPathComponent("fixture-profile")
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent(".gemini/antigravity/brain"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: profile.appendingPathComponent("home"), withDestinationURL: outside)
        XCTAssertTrue(SessionSourceDiscovery.roots(in: root, profiles: true).isEmpty)
        try FileManager.default.createSymbolicLink(at: profile.appendingPathComponent("brain"),
                                                 withDestinationURL: outside.appendingPathComponent(".gemini/antigravity/brain"))
        let source = SessionContextSource(rootURL: profile, kind: .t3Profile, number: 1)
        XCTAssertTrue(SessionSourceDiscovery.sessions(in: source).entries.isEmpty)
    }

    @MainActor
    func testConfigurationDefaultsPersistenceAndCapacityValidation() throws {
        let suite = "SessionSourceDiscoveryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.sessionContext.isEnabled)
        XCTAssertTrue(settings.sessionContext.sources.isEmpty)
        XCTAssertNil(settings.sessionContext.validatedCapacity)
        settings.sessionContext.cacheTTL = .infinity
        XCTAssertEqual(settings.sessionContext.validatedTTL, 300)
        settings.sessionContext.cacheTTL = 600
        settings.sessionContext.contextCapacity = 100_000
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.sessionContext.validatedCapacity, 100_000)
        XCTAssertEqual(reloaded.sessionContext.validatedTTL, 600)
    }
}
