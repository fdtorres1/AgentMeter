import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class SessionContextMenuBarPinTests: XCTestCase {
    private let checkedAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let english = Locale(identifier: "en_US")

    func testCompactMeasuredCountCapacityDirectionsAndOverage() {
        XCTAssertEqual(pin().text, "Ctx 84K")
        XCTAssertTrue(pin().accessibilityDescription.contains("84,000 context tokens"))
        XCTAssertEqual(pin(capacity: 200_000).text, "Ctx 42% used")
        let remaining = pin(capacity: 200_000, direction: .remaining)
        XCTAssertEqual(remaining.text, "Ctx 58% left")
        XCTAssertTrue(remaining.accessibilityDescription.contains("Context remaining"))

        XCTAssertEqual(pin(capacity: 84_000).text, "Ctx 100% used")
        let overage = pin(capacity: 80_000)
        XCTAssertEqual(overage.text, "Ctx 100%+ used")
        XCTAssertEqual(overage.status, .overCapacity)
        XCTAssertTrue(overage.accessibilityDescription.contains("4,000 tokens over capacity"))
        let remainingOverage = pin(capacity: 80_000, direction: .remaining)
        XCTAssertEqual(remainingOverage.text, "Ctx 0% left (over)")
        XCTAssertTrue(remainingOverage.accessibilityDescription.contains("Context remaining"))
    }

    func testOneTokenEitherSideOfALimitPreservesDirection() {
        XCTAssertEqual(pin(count: 1, capacity: 200_000).text, "Ctx <1% used")
        XCTAssertEqual(pin(count: 199_999, capacity: 200_000).text, "Ctx >99% used")
        XCTAssertEqual(pin(count: 199_999, capacity: 200_000, direction: .remaining).text, "Ctx <1% left")
        XCTAssertEqual(pin(count: 200_000, capacity: 200_000, direction: .remaining).text, "Ctx 0% left")
    }

    func testMissingPausedAndSourceClockStatesNeverShowAReadingAsCurrent() {
        XCTAssertEqual(pin(count: nil).text, "Ctx —")
        XCTAssertEqual(pin(availability: .unavailable).status, .unavailable)
        XCTAssertEqual(pin(availability: .loading).text, "Ctx …")
        XCTAssertEqual(pin(availability: .disabled).text, "Ctx paused")
        XCTAssertEqual(pin(availability: .disabled, approved: false).text, "Ctx Off")
        XCTAssertEqual(pin(offset: 60).status, .measured)
        XCTAssertEqual(pin(offset: 61).text, "Ctx stale")
        XCTAssertEqual(pin(offset: -1).status, .invalidClock)
        XCTAssertEqual(pin(observedOffset: 1).status, .invalidClock)
        XCTAssertEqual(pin(invalidationReason: .clockInvalid).status, .invalidClock)
        XCTAssertEqual(pin(invalidationReason: .incompleteRequest).status, .measured)
    }

    @MainActor
    func testLegacyCapacityMigrationAndPersistenceKeepProfilesIndependent() throws {
        let (defaults, suite) = defaultsFixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = source("first", number: 1)
        let second = source("second", number: 2)
        let third = source("third", number: 3)
        let legacy = SessionContextConfiguration(isEnabled: false, sources: [first, second],
            selectedSourceID: second.id, selectedSessionID: "fixture-pin", cacheTTL: 840)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        json.removeValue(forKey: "pinsContextInMenuBar")
        json["contextCapacity"] = 200_000
        defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: "sessionContext.v1")

        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.sessionContext.pinsContextInMenuBar)
        XCTAssertFalse(settings.sessionContext.isEnabled)
        XCTAssertEqual(settings.sessionContext.selectedSourceID, second.id)
        XCTAssertEqual(settings.sessionContext.selectedSessionID, "fixture-pin")
        XCTAssertEqual(settings.sessionContext.cacheTTL, 840)
        XCTAssertEqual(settings.sessionContext.effectiveCapacity(for: first), 200_000)
        XCTAssertEqual(settings.sessionContext.effectiveCapacity(for: second), 200_000)
        XCTAssertNil(settings.sessionContext.effectiveCapacity(for: third))
        settings.sessionContext.setCapacity(300_000, for: first)
        settings.sessionContext.setCapacity(nil, for: second)
        settings.sessionContext.setCapacity(1_000_000_001, for: first)
        settings.sessionContext.setCapacity(10_000, for: third)
        settings.sessionContext.pinsContextInMenuBar = true

        let reloaded = SettingsStore(defaults: defaults).sessionContext
        XCTAssertTrue(reloaded.pinsContextInMenuBar)
        XCTAssertFalse(reloaded.isEnabled)
        XCTAssertEqual(reloaded.effectiveCapacity(for: first), 300_000)
        XCTAssertNil(reloaded.effectiveCapacity(for: second))
        XCTAssertNil(reloaded.effectiveCapacity(for: third))

        json["sources"] = []
        var unassigned = try JSONDecoder().decode(SessionContextConfiguration.self,
            from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(unassigned.unassignedLegacyCapacity, 200_000)
        unassigned.confirmMonitoring(selected: [third.id], candidates: [third])
        XCTAssertEqual(unassigned.effectiveCapacity(for: third), 200_000)
        XCTAssertNil(unassigned.unassignedLegacyCapacity)
    }

    @MainActor
    func testPinObservesExplicitProfileSwitchAndPauseWithoutTriggeringReads() async throws {
        let (defaults, suite) = defaultsFixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let first = source("first", number: 1)
        let second = source("second", number: 2)
        let fixture = PinReadFixture(now: checkedAt)
        let sessions = SessionContextStore(settings: settings, clock: { self.checkedAt }, pollInterval: nil,
            loadCatalog: { await fixture.catalog($0) }, makeRead: { source in { _ in await fixture.read(source) } })
        defer { sessions.stop() }
        let quota = UsageStore(settings: settings, providers: [])
        let label = MenuBarLabel(store: quota, settings: settings, sessionStore: sessions)
        settings.sessionContext.pinsContextInMenuBar = true
        await Task.yield()
        let beforeConsent = await fixture.readIDs
        XCTAssertEqual(beforeConsent, [])
        XCTAssertEqual(label.sessionPin(now: checkedAt).text, "Ctx Off")

        settings.sessionContext.confirmMonitoring(selected: [first.id, second.id], candidates: [first, second])
        settings.sessionContext.setCapacity(200_000, for: first)
        settings.sessionContext.setCapacity(500_000, for: second)
        settings.countDirection = .remaining
        try await waitForReady(sessions)
        XCTAssertEqual(label.sessionPin(now: checkedAt).text, "Ctx 58% left")
        sessions.selectSource(second.id)
        XCTAssertEqual(sessions.availability, .loading)
        XCTAssertEqual(label.sessionPin(now: checkedAt).text, "Ctx …")
        try await waitForReady(sessions)
        XCTAssertEqual(label.sessionPin(now: checkedAt).text, "Ctx 76% left")

        settings.sessionContext.setCapacity(nil, for: second)
        XCTAssertEqual(label.sessionPin(now: checkedAt).text, "Ctx 120K")
        settings.sessionContext.pinsContextInMenuBar = false
        settings.sessionContext.pinsContextInMenuBar = true
        await Task.yield()
        let afterPin = await fixture.readIDs
        XCTAssertEqual(afterPin, [first.id, second.id])
        settings.sessionContext.isEnabled = false
        XCTAssertEqual(label.sessionPin(now: checkedAt).text, "Ctx paused")
        XCTAssertNil(sessions.transcript.lastRequest)
    }

    @MainActor
    func testNativeMenuBarImagesFitInFullCompactAndIconModes() throws {
        _ = NSApplication.shared
        let (defaults, suite) = defaultsFixture()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let sessions = SessionContextStore(settings: settings, pollInterval: nil)
        defer { sessions.stop() }
        let quota = UsageStore(settings: settings, providers: [PinQuota(id: "one"), PinQuota(id: "two")])
        let label = MenuBarLabel(store: quota, settings: settings, sessionStore: sessions)
        let context = pin(capacity: 80_000, direction: .remaining)
        let full = label.image(pin: context)
        XCTAssertGreaterThan(full.size.width, label.image(pin: nil).size.width)
        XCTAssertTrue(try XCTUnwrap(full.accessibilityDescription).contains(context.accessibilityDescription))

        settings.setShowsInMenuBar(false, for: "one")
        settings.setShowsInMenuBar(false, for: "two")
        let contextOnly = MenuBarTitleRenderer.image(entries: [(context.text, context.severity)],
            accessibilityDescription: context.accessibilityDescription)
        XCTAssertEqual(label.image(pin: context).size, contextOnly.size)
        settings.menuBarStyle = .compact
        XCTAssertEqual(label.image(pin: context).size, contextOnly.size)

        settings.menuBarStyle = .icon
        let icon = label.image(pin: context)
        XCTAssertEqual(icon.size, label.image(pin: nil).size)
        XCTAssertTrue(try XCTUnwrap(icon.accessibilityDescription).contains(context.accessibilityDescription))

        for language in ["en", "es"] {
            let path = try XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"))
            let strings = try XCTUnwrap(Bundle(path: path))
            func local(_ key: String) -> String { strings.localizedString(forKey: key, value: nil, table: nil) }
            let phrase = local("%@ left (over)")
            XCTAssertEqual(phrase, language == "es" ? "%@ libre (exceso)" : "%@ left (over)")
            let text = String(format: local("Ctx %@"), String(format: phrase, "0%"))
            let rendered = MenuBarTitleRenderer.image(entries: [(text, .warning)], accessibilityDescription: text)
            let host = NSHostingView(rootView: Image(nsImage: rendered))
            XCTAssertLessThanOrEqual(host.fittingSize.width, 150)
            XCTAssertLessThanOrEqual(host.fittingSize.height, 22)
        }
    }

    private func pin(
        count: Int? = 84_000,
        capacity: Int? = nil,
        direction: CountDirection = .used,
        availability: SessionContextAvailability = .ready,
        approved: Bool = true,
        offset: TimeInterval = 0,
        observedOffset: TimeInterval = -120,
        invalidationReason: SessionPredictionReason? = nil
    ) -> SessionContextMenuBarPin {
        let request = SessionRequestMeasurement(contextTokens: count, newInputTokens: count, cacheReadTokens: nil,
            outputTokens: nil, reuseRatio: nil, observedAt: checkedAt.addingTimeInterval(observedOffset),
            model: nil, effort: nil, phase: .unknown)
        return SessionContextMenuBarPin(availability: availability, hasApprovedProfiles: approved,
            transcript: SessionTranscriptState(lastRequest: request, invalidationReason: invalidationReason),
            capacity: capacity, direction: direction, checkedAt: checkedAt,
            now: checkedAt.addingTimeInterval(offset), ttl: 60, locale: english)
    }

    private func defaultsFixture() -> (UserDefaults, String) {
        let suite = "SessionContextMenuBarPinTests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private func source(_ name: String, number: Int) -> SessionContextSource {
        SessionContextSource(rootURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("pin-fixtures/\(name)"), kind: .t3Profile, number: number, isEnabled: true)
    }

    @MainActor
    private func waitForReady(_ store: SessionContextStore) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(3))
        while store.availability != .ready {
            guard clock.now < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private actor PinReadFixture {
    let now: Date
    private(set) var readIDs: [String] = []

    init(now: Date) { self.now = now }

    func catalog(_ source: SessionContextSource) -> SessionSourceDiscovery.Catalog {
        .init(entries: [.init(id: "fixture", number: 1, modifiedAt: now)],
              transcriptURLs: ["fixture": source.sessionsURL.appendingPathComponent("fixture.jsonl")], wasLimited: false)
    }

    func read(_ source: SessionContextSource) -> SessionTranscriptReadResult {
        readIDs.append(source.id)
        let count = source.number == 1 ? 84_000 : 120_000
        let time = ISO8601DateFormatter().string(from: now.addingTimeInterval(-5))
        let record = """
            {"type":"PLANNER_RESPONSE","status":"DONE","created_at":"\(time)","model":"fixture","input_tokens":\(count),"cache_read_tokens":0,"output_tokens":1}
            """
        return .init(lines: [Data(record.utf8)], didReset: false, hasMore: false, isAvailable: true, historyTruncated: false)
    }
}

private struct PinQuota: UsageProvider {
    let id: String
    var displayName: String { id }
    var shortCode: String { id }
    let isDetected = true

    func fetch() async throws -> ProviderUsage {
        ProviderUsage(planName: nil, windows: [], asOf: nil)
    }
}
