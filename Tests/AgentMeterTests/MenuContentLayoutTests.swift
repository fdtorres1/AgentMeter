import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class MenuContentLayoutTests: XCTestCase {
    @MainActor
    func testMissingAntigravityResetNoticeFitsMenuAndDetailsWidths() async throws {
        _ = NSApplication.shared
        let now = Date()
        let windows: [UsageWindow] = [UsageWindow.Pool.gemini, .thirdParty].flatMap { pool in
            [18_000.0, 604_800].map { duration in
                UsageWindow(label: "Fixture", usedPercent: 0, resetsAt: nil, windowDuration: duration, pool: pool)
            }
        }
        let usage = ProviderUsage(planName: nil, windows: windows, asOf: now)
        let assessments = ResetGuidance.assessments(providerID: "antigravity", usage: usage, now: now)
        XCTAssertEqual(ResetGuidanceRows.missingResetText(assessments), L("Gemini, Claude & GPT reset times unavailable"))

        // The shared guidance view has the horizontal insets used by both surfaces.
        for width in [CGFloat(292), 332] {
            let root = ResetGuidanceRows(providerID: "antigravity", usage: usage).frame(width: width, alignment: .leading)
            let host = NSHostingView(rootView: root)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            for _ in 0..<8 {
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
            XCTAssertGreaterThan(host.fittingSize.height, 20)
            XCTAssertLessThan(host.fittingSize.height, 110)
            if let path = ProcessInfo.processInfo.environment["AGENTMETER_120_RENDER_DIR"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: path)
                    .appendingPathComponent("antigravity-reset-\(Int(width)).png"))
            }
        }
    }

    @MainActor
    func testShortMenuStaysCompactAndLongMenuScrolls() async throws {
        let short = await makeMenu(providerCount: 1)
        let long = await makeMenu(providerCount: 16)
        defer {
            short.window.close()
            long.window.close()
        }

        XCTAssertLessThan(short.host.fittingSize.height, 350)
        XCTAssertLessThan(long.host.fittingSize.height, 800)
        XCTAssertGreaterThan(long.host.fittingSize.height, short.host.fittingSize.height)

        let scroll = try XCTUnwrap(findScrollView(in: long.host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(document.frame.height, scroll.contentView.bounds.height)
        let viewport = long.host.convert(scroll.bounds, from: scroll)
        // Space outside the scroll viewport keeps the footer reachable.
        XCTAssertGreaterThan(long.host.bounds.height - viewport.height, 50)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: document.frame.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertGreaterThan(scroll.contentView.bounds.origin.y, 0)
        XCTAssertEqual(long.host.convert(scroll.bounds, from: scroll), viewport)
    }

    @MainActor
    private func makeMenu(providerCount: Int) async -> (host: NSHostingView<MenuContent>, window: NSWindow) {
        _ = NSApplication.shared
        let suite = "MenuContentLayoutTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = SettingsStore(defaults: defaults)
        settings.resetTimeStyle = .absolute
        settings.setMode(.off, for: "codex")
        let providers = (0..<providerCount).map { LayoutProvider(id: "layout-\($0)") }
        let store = UsageStore(settings: settings, providers: providers)
        let host = NSHostingView(rootView: MenuContent(store: store, settings: settings))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 750),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        // Allow provider completion and SwiftUI preferences to settle without
        // showing a window or using the user's settings, credentials, or APIs.
        for _ in 0..<8 {
            host.setFrameSize(host.fittingSize)
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        defaults.removePersistentDomain(forName: suite)
        return (host, window)
    }

    @MainActor
    private func findScrollView(in view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        return view.subviews.lazy.compactMap { self.findScrollView(in: $0) }.first
    }
}

private struct LayoutProvider: UsageProvider {
    let id: String
    var displayName: String { "Test provider" }
    var shortCode: String { "T" }
    var isDetected: Bool { true }
    func fetch() async throws -> ProviderUsage {
        ProviderUsage(planName: "Test", windows: [
            UsageWindow(label: "Weekly limit", usedPercent: 25,
                        resetsAt: Date().addingTimeInterval(6 * 86400 + 11 * 3600))
        ], asOf: Date())
    }
}
