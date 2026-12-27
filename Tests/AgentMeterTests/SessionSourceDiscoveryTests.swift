import XCTest
@testable import AgentMeter

final class SessionSourceDiscoveryTests: XCTestCase {
    func testStandardSourcesOnlyKnownLayoutsAndStableDisabledIdentity() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let hashA = String(repeating: "a", count: 64)
        let hashB = String(repeating: "b", count: 64)
        let paths = [".gemini/antigravity/brain", ".gemini/antigravity-cli/brain",
                     ".t3/userdata/providers/antigravity/\(hashA)/antigravity-acp/brain",
                     ".t3/userdata/providers/antigravity/\(hashB)/antigravity-acp/brain",
                     ".t3/userdata/providers/antigravity/not-a-hash/antigravity-acp/brain",
                     ".t3/userdata/providers/antigravity/\(String(repeating: "z", count: 64))/antigravity-acp/brain",
                     ".t3/userdata/providers/antigravity/\(String(repeating: "c", count: 64))/other/brain",
                     ".gemini/other/brain", "nested/.gemini/antigravity/brain"]
        for path in paths {
            try FileManager.default.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let sources = SessionSourceDiscovery.standardSources(home: home)
        XCTAssertEqual(sources.count, 4)
        XCTAssertEqual(sources.map(\.kind), [.antigravity, .antigravityCLI, .t3Profile, .t3Profile])
        XCTAssertEqual(sources.map(\.number), [1, 1, 1, 2])
        XCTAssertTrue(sources.allSatisfy { !$0.isEnabled })
        XCTAssertEqual(sources, SessionSourceDiscovery.standardSources(home: home))
        XCTAssertEqual(Set(sources.map(\.id)).count, 4)
        XCTAssertEqual(sources[0].id, SessionContextSource(rootURL: home.appendingPathComponent(".gemini/antigravity"), kind: .antigravity, number: 99).id)
    }

    func testStandardSourcesRejectsSymlinksRootAndExcessProfiles() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let link = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: home)
            try? FileManager.default.removeItem(at: outside)
            try? FileManager.default.removeItem(at: link)
        }
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".gemini"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("brain"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.appendingPathComponent(".gemini/antigravity"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: home)
        XCTAssertTrue(SessionSourceDiscovery.standardSources(home: home).isEmpty)
        XCTAssertTrue(SessionSourceDiscovery.standardSources(home: link).isEmpty)
        XCTAssertTrue(SessionSourceDiscovery.standardSources(home: URL(fileURLWithPath: "/")).isEmpty)
        let profiles = home.appendingPathComponent(".t3/userdata/providers/antigravity")
        for index in 0..<(SessionSourceDiscovery.maximumProfiles + 10) {
            let name = String(format: "%064x", index)
            try FileManager.default.createDirectory(at: profiles.appendingPathComponent("\(name)/antigravity-acp/brain"), withIntermediateDirectories: true)
        }
        XCTAssertLessThanOrEqual(SessionSourceDiscovery.standardSources(home: home).count, SessionSourceDiscovery.maximumProfiles)
    }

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
        XCTAssertNil(settings.sessionContext.effectiveCapacity(for: nil))
        settings.sessionContext.cacheTTL = .infinity
        XCTAssertEqual(settings.sessionContext.validatedTTL, 300)
        settings.sessionContext.cacheTTL = 600
        let source = SessionContextSource(rootURL: FileManager.default.temporaryDirectory
            .appendingPathComponent(suite), kind: .antigravity, number: 1)
        settings.sessionContext.sources = [source]
        settings.sessionContext.setCapacity(100_000, for: source)
        let reloaded = SettingsStore(defaults: defaults)
        XCTAssertEqual(reloaded.sessionContext.effectiveCapacity(for: source), 100_000)
        XCTAssertEqual(reloaded.sessionContext.validatedTTL, 600)
    }
}
