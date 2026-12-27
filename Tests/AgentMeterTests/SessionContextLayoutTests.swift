import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class SessionContextLayoutTests: XCTestCase {
    @MainActor
    func testSyntheticSessionFitsMenuDetailsAndSettings() async throws {
        _ = NSApplication.shared
        if ProcessInfo.processInfo.environment["AGENTMETER_SESSION_RENDER_LANGUAGE"] == "es" {
            XCTAssertEqual(L("Context remaining"), "Contexto restante")
        }
        let suite = "SessionContextLayoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let logs = root.appendingPathComponent("brain/fixture/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let now = Date()
        var checkedAt = now
        let file = logs.appendingPathComponent("transcript_full.jsonl")
        try Data((String(repeating: "x", count: SessionTranscriptReader.initialHistoryBytes) + "\n"
                  + request(at: now.addingTimeInterval(-240), newTokens: 2400)).utf8).write(to: file)
        let settings = SettingsStore(defaults: defaults)
        var source = SessionContextSource(rootURL: root, kind: .t3Profile, number: 1, isEnabled: true)
        source.nickname = "Example profile"
        let other = SessionContextSource(rootURL: root.appendingPathComponent("second"), kind: .t3Profile, number: 2)
        settings.sessionContext = .init(isEnabled: true, sources: [source], selectedSourceID: source.id)
        settings.sessionContext.setCapacity(200_000, for: source)
        let sessions = SessionContextStore(settings: settings, clock: { checkedAt }, pollInterval: nil)
        defer { sessions.stop() }
        try await waitFor { sessions.availability == .ready }
        XCTAssertEqual(sessions.prediction(now: now).reason, .partialHistory)
        let quota = UsageStore(settings: settings, providers: [
            SessionLayoutQuota(id: "fixture-one", displayName: "Example subscription", shortCode: "Ex"),
            SessionLayoutQuota(id: "fixture-two", displayName: "Example team", shortCode: "Tm"),
            SessionLayoutQuota(id: "fixture-three", displayName: "Example coding plan", shortCode: "Cp"),
        ])
        // Native footer metrics vary across macOS versions. Bound the whole
        // menu by the same visible display height supplied to MenuContent.
        let screenHeight: CGFloat = 520
        let menuSize = NSSize(width: 320, height: screenHeight)
        let detailsSize = NSSize(width: 360, height: 640)
        let settingsSize = NSSize(width: 500, height: 420)
        func checkMenu(_ name: String) async throws {
            let menu = NSHostingView(rootView: MenuContent(store: quota, settings: settings, sessionStore: sessions,
                                                           screenVisibleHeight: screenHeight))
            try await check(menu, size: menuSize, name: name, fitsContent: true)
        }
        try await checkMenu("session-menu-used-partial-history")

        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(request(at: now.addingTimeInterval(-110), newTokens: 3600).utf8))
        sessions.refresh()
        try await waitFor { sessions.transcript.lastRequest?.newInputTokens == 3600 }
        XCTAssertEqual(sessions.prediction(now: now).kind, .likelyWarm)
        XCTAssertTrue(sessions.historyLimited)
        let details = NSHostingView(rootView: UsageDetailsView(store: quota, settings: settings, sessionStore: sessions))
        settings.countDirection = .remaining
        try await checkMenu("session-menu-remaining")
        try await check(details, size: detailsSize, name: "session-details-recovered")

        settings.sessionContext.setCapacity(100_000, for: source)
        try await checkMenu("session-menu-over-capacity")

        settings.sessionContext.setCapacity(nil, for: source)
        try await checkMenu("session-menu-unknown-capacity")

        settings.sessionContext.cacheTTL = 60
        checkedAt = now.addingTimeInterval(-90)
        sessions.refresh()
        try await waitFor { sessions.prediction(now: now).reason == .sourceStale }
        try await checkMenu("session-menu-stale")

        settings.sessionContext.selectedSessionID = "missing-fixture-pin"
        try await waitFor { sessions.availability == .unavailable }
        XCTAssertNil(sessions.transcript.lastRequest)
        try await checkMenu("session-menu-missing-pin")

        settings.sessionContext = .init()
        let detected = source
        let preferences = NSHostingView(rootView: SessionContextSettings(settings: settings, discover: { [detected, other] })
            .frame(width: settingsSize.width, height: settingsSize.height))
        try await check(preferences, size: settingsSize, name: "session-settings-unchecked")
        XCTAssertEqual(settings.sessionContext, .init())
        XCTAssertEqual(sessions.availability, .disabled)
    }

    @MainActor
    private func check<V: View>(_ host: NSHostingView<V>, size: NSSize, name: String, fitsContent: Bool = false) async throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.setFrameSize(fitsContent ? host.fittingSize : size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertLessThanOrEqual(host.frame.width, size.width + 1)
        XCTAssertLessThanOrEqual(host.frame.height, size.height + 1)
        if fitsContent {
            let scroll = try XCTUnwrap(findScrollView(in: host))
            XCTAssertGreaterThan(scroll.contentView.bounds.height, 250)
            XCTAssertGreaterThan(host.bounds.height - scroll.bounds.height, 50)
        } else if name == "session-details-recovered" {
            let scroll = try XCTUnwrap(findScrollView(in: host))
            let document = try XCTUnwrap(scroll.documentView)
            XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        }
        guard let directory = ProcessInfo.processInfo.environment["AGENTMETER_SESSION_RENDER_DIR"] else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url.appendingPathComponent(name + ".png"))
    }

    @MainActor
    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !predicate() {
            guard Date() < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.findScrollView(in: $0) }.first
    }

    private func request(at date: Date, newTokens: Int) -> String {
        let time = ISO8601DateFormatter().string(from: date)
        return "{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"created_at\":\"\(time)\",\"model\":\"example-model-high\",\"input_tokens\":\(newTokens),\"cache_read_tokens\":117600,\"output_tokens\":256}\n"
    }
}

private struct SessionLayoutQuota: UsageProvider {
    let id: String
    let displayName: String
    let shortCode: String
    let isDetected = true

    func fetch() async throws -> ProviderUsage {
        ProviderUsage(planName: "Example", windows: [
            UsageWindow(label: "5-hour limit", usedPercent: 26, resetsAt: Date().addingTimeInterval(3600)),
            UsageWindow(label: "Weekly limit", usedPercent: 42, resetsAt: Date().addingTimeInterval(6 * 86400)),
        ], asOf: Date())
    }
}
