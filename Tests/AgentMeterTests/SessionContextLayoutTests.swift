import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class SessionContextLayoutTests: XCTestCase {
    @MainActor
    func testSyntheticSessionFitsMenuDetailsAndSettings() async throws {
        _ = NSApplication.shared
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
        let time = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
        let record = "{\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"created_at\":\"\(time)\",\"model\":\"example-model-high\",\"input_tokens\":200,\"cache_read_tokens\":9800,\"output_tokens\":256}\n"
        try Data(record.utf8).write(to: logs.appendingPathComponent("transcript_full.jsonl"))
        let settings = SettingsStore(defaults: defaults)
        let source = SessionContextSource(rootURL: root, kind: .t3Profile, number: 1, isEnabled: true)
        settings.sessionContext = .init(isEnabled: true, sources: [source], selectedSourceID: source.id,
                                        contextCapacity: 100_000)
        let sessions = SessionContextStore(settings: settings, clock: { now }, pollInterval: nil)
        defer { sessions.stop() }
        let deadline = Date().addingTimeInterval(5)
        while sessions.availability != .ready {
            guard Date() < deadline else { XCTFail("Synthetic view fixture unavailable"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(sessions.prediction(now: now).kind, .likelyWarm)
        let quota = UsageStore(settings: settings, providers: [])
        let menu = NSHostingView(rootView: MenuContent(store: quota, settings: settings, sessionStore: sessions))
        let details = NSHostingView(rootView: UsageDetailsView(store: quota, settings: settings, sessionStore: sessions))
        let preferences = NSHostingView(rootView: SessionContextSettings(settings: settings).frame(width: 500, height: 420))
        try await check(menu, size: NSSize(width: 320, height: 700), name: "session-menu")
        try await check(details, size: NSSize(width: 360, height: 600), name: "session-details")
        try await check(preferences, size: NSSize(width: 500, height: 420), name: "session-settings")
    }

    @MainActor
    private func check<V: View>(_ host: NSHostingView<V>, size: NSSize, name: String) async throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<8 {
            host.setFrameSize(size)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertLessThanOrEqual(host.frame.width, size.width + 1)
        XCTAssertLessThanOrEqual(host.fittingSize.height, 820)
        guard let directory = ProcessInfo.processInfo.environment["AGENTMETER_SESSION_RENDER_DIR"] else { return }
        let url = URL(fileURLWithPath: directory, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: url.appendingPathComponent(name + ".png"))
    }
}
