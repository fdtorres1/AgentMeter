import AppKit
import SwiftUI
import UserNotifications
import XCTest
@testable import AgentMeter

final class ResetGuidanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let suite = "ResetGuidanceTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private var tracker: ResetAlertTracker { ResetAlertTracker(defaults: defaults) }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func pair(_ short: Double = 30, _ weekly: Double = 90, first: Double = 600,
                      second: Double = 7200, pool: UsageWindow.Pool = .shared) -> [UsageWindow] {
        [
            .init(label: "Short", usedPercent: short, resetsAt: now.addingTimeInterval(first),
                  windowDuration: 18000, pool: pool),
            .init(label: "Week", usedPercent: weekly, resetsAt: now.addingTimeInterval(second),
                  windowDuration: 604800, pool: pool)
        ]
    }

    private func readings(_ windows: [UsageWindow], provider: String = "codex",
                          time: Double = 0, age: Double = 0) -> [ResetGuidance] {
        let check = now.addingTimeInterval(time)
        let usage = ProviderUsage(planName: nil, windows: windows, asOf: check.addingTimeInterval(-age))
        return ResetGuidance.readings(providerID: provider, usage: usage, now: check)
    }

    private func event(_ windows: [UsageWindow], time: Double = 0, age: Double = 0,
                       approaching: Bool = true, recovery: Bool = true) -> ResetAlertTracker.Event? {
        guard let reading = readings(windows, time: time, age: age).first else { return nil }
        return tracker.event(for: reading, now: now.addingTimeInterval(time), approaching: approaching, recovery: recovery)
    }

    func testEarlierResetDoesNotEraseTighterWeeklyLimit() throws {
        let reading = try XCTUnwrap(readings(pair().reversed()).first)
        let message = reading.summary(now: now)
        XCTAssertTrue(message.contains("70% left"))
        XCTAssertTrue(message.contains("Weekly limit stays tighter · 10% left"))
        XCTAssertTrue(message.contains(try XCTUnwrap(reading.later).time(now)))
        let tie = try XCTUnwrap(readings(pair(99.9, 99.9, second: 600)).first)
        XCTAssertFalse(tie.summary(now: now).contains("tighter"))
        XCTAssertEqual(tie.first.headroom, "under 1% left")
        let reverse = try XCTUnwrap(readings(pair(91, 10, second: 300)).first)
        XCTAssertTrue(reverse.summary(now: now).contains("Weekly limit, 90% left"))
        XCTAssertTrue(reverse.summary(now: now).contains("5h limit stays tighter · 9% left"))
    }

    func testSingleCodexWindowsHaveScopedRemindersAndRecovery() throws {
        for duration in [18000.0, 604800, 2592000] {
            func single(_ used: Double, _ offset: Double) -> [UsageWindow] {
                [.init(label: "fixture", usedPercent: used, resetsAt: now.addingTimeInterval(offset),
                       windowDuration: duration)]
            }
            let first = single(20, 900)
            let reading = try XCTUnwrap(readings(first).first)
            XCTAssertNil(reading.later)
            XCTAssertTrue(reading.summary(now: now).contains("80% left"))
            XCTAssertTrue(reading.summary(now: now).hasPrefix("Before"))
            XCTAssertTrue(readings(first, provider: "claude").isEmpty)
            XCTAssertEqual(event(first), .approaching)
            XCTAssertNil(event(first))
            XCTAssertNil(event(single(100, 900)))
            XCTAssertNil(event(single(100, 900), time: 900))
            let new = single(5, duration + 900)
            XCTAssertEqual(event(new, time: 900), .recovered)
            XCTAssertNil(event(new, time: 901))
            XCTAssertTrue(ResetAlertTracker.Event.recovered.title(for: reading).contains(reading.first.window.name))
        }
    }

    func testMissingBlockerAndInvalidCompanionsCannotSignalAccess() {
        XCTAssertNil(event(pair(10, 100, second: 500)))
        XCTAssertNil(event([pair(first: 1000)[0]], time: 500))
        XCTAssertNil(event(pair(first: 1000, second: 500), time: 500))
        XCTAssertEqual(event(pair(first: 1000, second: 604900), time: 500), .recovered)
        XCTAssertTrue(readings([UsageWindow(label: "daily", usedPercent: 30,
            resetsAt: now.addingTimeInterval(200), windowDuration: 86400)]).isEmpty)
        XCTAssertNil(readings(pair(), provider: "claude").first?.poolName)
    }

    func testMissingAntigravityResetCannotTriggerReminderOrConfirmRecovery() throws {
        let exhausted = try XCTUnwrap(readings(pair(100, 20, pool: .thirdParty), provider: "antigravity").first)
        XCTAssertNil(tracker.event(for: exhausted, now: now, approaching: true, recovery: true))
        let partial = [
            UsageWindow(label: "Short", usedPercent: 0, resetsAt: nil, windowDuration: 18_000, pool: .thirdParty),
            pair(pool: .thirdParty)[1],
        ]
        XCTAssertTrue(readings(partial, provider: "antigravity", time: 601).isEmpty)
        let updated = try XCTUnwrap(readings(pair(0, 20, first: 1200, pool: .thirdParty),
                                             provider: "antigravity", time: 602).first)
        let evaluation = now.addingTimeInterval(602)
        XCTAssertEqual(tracker.event(for: updated, now: evaluation, approaching: false, recovery: true), .recovered)
        XCTAssertNil(tracker.event(for: updated, now: evaluation, approaching: false, recovery: true))
    }

    func testBoundedRequestSkewAndCompactSingleWindowGuidance() throws {
        func monthly(_ offset: Double, used: Double = 5) -> [UsageWindow] {
            [.init(label: "30d", usedPercent: used, resetsAt: now.addingTimeInterval(offset),
                   windowDuration: 2592000)]
        }
        let distant = try XCTUnwrap(readings(monthly(2592001)).first)
        XCTAssertFalse(distant.shouldShow(at: now))
        XCTAssertTrue(readings(monthly(2592006)).isEmpty)
        XCTAssertTrue(try XCTUnwrap(readings(monthly(2592001, used: 100)).first).shouldShow(at: now))
        XCTAssertTrue(try XCTUnwrap(readings(monthly(1800)).first).shouldShow(at: now))
    }

    @MainActor
    func testDisabledRemovedAndSignedOutProvidersForgetExhaustion() async throws {
        let settings = SettingsStore(defaults: defaults)
        let id = UUID()
        let extra = try XCTUnwrap(readings(pair(100), provider: "codex:\(id)").first)
        let ready = try XCTUnwrap(readings(pair(first: 18600), provider: extra.providerID, time: 600).first)
        let check = now.addingTimeInterval(600)
        XCTAssertNil(tracker.event(for: extra, now: now, approaching: false, recovery: true))
        settings.removeCodexAccount(id: id)
        XCTAssertNil(tracker.event(for: ready, now: check, approaching: false, recovery: true))
        XCTAssertNil(event(pair(100)))
        settings.setMode(.off, for: "codex")
        XCTAssertNil(event(pair(first: 18600), time: 600))
        let claude = try XCTUnwrap(readings(pair(100), provider: "claude").first)
        XCTAssertNil(tracker.event(for: claude, now: now, approaching: false, recovery: true))
        let store = UsageStore(settings: settings, providers: [ResetFixture(signedOut: true)])
        for _ in 0..<100 where store.state(for: "claude") == .loading {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .error = store.state(for: "claude") else { return XCTFail("Missing sign-out") }
        let next = try XCTUnwrap(readings(pair(first: 18600), provider: "claude", time: 600).first)
        XCTAssertNil(tracker.event(for: next, now: check, approaching: false, recovery: true))
    }

    func testIndependentPoolsAndAccountSlots() throws {
        let windows = pair(100, 30, pool: .gemini) + pair(40, 80, pool: .thirdParty)
        let groups = readings(windows, provider: "antigravity")
        XCTAssertEqual(groups.map(\.exhausted), [true, false])
        XCTAssertEqual(groups.compactMap { tracker.event(for: $0, now: now, approaching: true, recovery: true) },
                       [.approaching])
        XCTAssertEqual(readings(Array(windows.dropFirst()), provider: "antigravity").map(\.pool), [.thirdParty])
        XCTAssertEqual(event(pair()), .approaching)
        let extra = try XCTUnwrap(readings(pair(), provider: "codex:\(UUID())").first)
        XCTAssertEqual(tracker.event(for: extra, now: now, approaching: true, recovery: false), .approaching)
        XCTAssertFalse(ResetAlertTracker.Event.approaching.title(for: extra).contains(extra.providerID))
    }

    func testUnsupportedMissingStaleAndMalformedWindowsAreSilent() {
        for id in ["cursor", "gemini", "claude-api", "codex:sensitive-label", "antigravity"] {
            XCTAssertTrue(readings(pair(), provider: id).isEmpty)
        }
        let short = pair()[0]
        let opus = pair(pool: .opus)[1]
        XCTAssertTrue(readings([short, opus], provider: "claude").isEmpty)
        XCTAssertEqual(readings(pair() + [opus], provider: "claude").first?.poolName, "Excluding Opus")
        for windows in [[], [short, short], pair() + [short], pair(.nan), pair(-1),
                        pair(20, 101), pair(first: 0), pair(second: -1), pair(first: 18006),
                        pair(second: 604806), [short, UsageWindow(label: "?", usedPercent: 42,
                            resetsAt: nil, windowDuration: 604800)]] {
            XCTAssertNil(event(windows))
        }
        let undated = ProviderUsage(planName: nil, windows: pair(), asOf: nil)
        XCTAssertTrue(ResetGuidance.readings(providerID: "codex", usage: undated, now: now).isEmpty)
        XCTAssertNil(event(pair(), age: -1))
        XCTAssertNil(event(pair(), age: 300))
        XCTAssertNil(event(pair(first: 18000), age: 6))
        XCTAssertEqual(event(pair(), age: 299), .approaching)
    }

    func testReminderBoundaryRestartWakeAndPerWindowDeduplication() {
        let windows = pair(first: 1801, second: 3000)
        XCTAssertNil(event(windows))
        XCTAssertEqual(event(windows, time: 1), .approaching)
        XCTAssertNil(event(windows, time: 2, age: 1))
        XCTAssertNil(event(pair(first: 1802, second: 3000), time: 3))
        XCTAssertEqual(event(windows, time: 1200), .approaching)
        XCTAssertNil(event(windows, time: 1200))
        XCTAssertNil(event(windows, time: 1801))
        XCTAssertEqual(event(pair(first: 19801, second: 24000), time: 18001), .approaching)
    }

    func testRecoveryRequiresNewPostResetEvidenceForEveryBlocker() {
        XCTAssertNil(event(pair(100, 100)))
        XCTAssertNil(event(pair(0, 100, first: 18600), time: 600))
        XCTAssertNil(event(pair(0, 100, first: 18600), time: 7200))
        let fresh = pair(0, 5, first: 18600, second: 500000)
        XCTAssertNil(event(fresh, time: 7200, age: 1))
        XCTAssertEqual(event(fresh, time: 7200), .recovered)
        XCTAssertNil(event(fresh, time: 7201))
        XCTAssertNil(event(pair(100, 100)))
        XCTAssertNil(event(fresh, time: 7201))
    }

    func testRecoveryCannotBeInferredFromClockOrSameWindowCorrection() {
        XCTAssertNil(event(pair(100), approaching: false))
        XCTAssertNil(event(pair(90), time: 50, approaching: false))
        XCTAssertNil(event(pair(100), time: 600))
        XCTAssertNil(event(pair(0, 0, first: 18000), time: 900, age: 300))
        XCTAssertEqual(event(pair(0, 0, first: 18000), time: 900), .recovered)
    }

    func testOptionsAreIndependentAndOptOutForgetsPendingRecovery() {
        XCTAssertNil(event(pair(), approaching: false))
        XCTAssertNil(event(pair(100), recovery: false))
        XCTAssertNil(event(pair(first: 18000), time: 600))
        XCTAssertNil(event(pair(100), approaching: false))
        tracker.clearPendingRecovery()
        XCTAssertNil(event(pair(first: 18000), time: 600))
        XCTAssertEqual(event(pair(second: 600), recovery: false), .approaching)
        XCTAssertNil(event(pair(second: 600)))
    }

    @MainActor
    func testPermissionPreferencesAndPrivateNotificationContent() async throws {
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.approachingResetEnabled)
        XCTAssertFalse(settings.quotaRecoveryEnabled)
        XCTAssertTrue(settings.thresholdAlertsEnabled)
        settings.thresholdAlertsEnabled = false
        settings.approachingResetEnabled = true
        var status = UNAuthorizationStatus.notDetermined
        var prompts = 0
        var sent: [UNNotificationRequest] = []
        let manager = NotificationManager(status: { status }, requestPermission: {
            prompts += 1
            return false
        }, sendReset: { sent.append($0) })
        let provider = ResetFixture()
        let usage = try await provider.fetch()
        func refresh() async {
            await manager.notifyIfNeeded(provider: provider, usage: usage, settings: settings) { true }
        }
        await refresh()
        settings.notificationsEnabled = true
        await refresh()
        XCTAssertEqual(prompts, 0)
        _ = await manager.canDeliver(requestIfNeeded: true)
        XCTAssertEqual(prompts, 1)
        status = .denied
        _ = await manager.canDeliver(requestIfNeeded: true)
        await refresh()
        XCTAssertEqual(prompts, 1)
        status = .authorized
        await manager.notifyIfNeeded(provider: provider, usage: usage, settings: settings) { false }
        XCTAssertTrue(sent.isEmpty)
        await refresh()
        await refresh()
        XCTAssertEqual(sent.count, 1)
        let request = try XCTUnwrap(sent.first)
        XCTAssertNil(request.trigger)
        XCTAssertFalse(request.content.title.contains(provider.displayName))
        XCTAssertFalse(request.content.body.contains(provider.displayName))
        XCTAssertFalse(request.identifier.contains(provider.id))
        let restored = SettingsStore(defaults: defaults)
        XCTAssertTrue(restored.approachingResetEnabled)
        XCTAssertFalse(restored.thresholdAlertsEnabled)
        XCTAssertFalse(restored.quotaRecoveryEnabled)
        restored.quotaRecoveryEnabled = true
        XCTAssertNil(event(pair(100)))
        restored.notificationsEnabled = false
        XCTAssertNil(event(pair(first: 18000), time: 600))
    }

    @MainActor
    func testCodexSessionFallbackCannotSendAnAccountReminder() async throws {
        let settings = SettingsStore(defaults: defaults)
        settings.notificationsEnabled = true
        settings.thresholdAlertsEnabled = false
        settings.approachingResetEnabled = true
        var sent: [UNNotificationRequest] = []
        let manager = NotificationManager(status: { .authorized }, sendReset: { sent.append($0) })
        let provider = CodexProvider()
        var usage = try await ResetFixture().fetch()
        await manager.notifyIfNeeded(provider: provider, usage: usage, settings: settings) { true }
        XCTAssertTrue(sent.isEmpty)
        usage.codexAccountIdentity = CodexAccountIdentity(email: "alex@example.com", observedAt: Date())
        await manager.notifyIfNeeded(provider: provider, usage: usage, settings: settings) { true }
        XCTAssertEqual(sent.count, 1)
    }

    @MainActor
    func testCodexRecoveryCannotCrossAnObservedAccountChange() async throws {
        let settings = SettingsStore(defaults: defaults)
        settings.notificationsEnabled = true
        settings.thresholdAlertsEnabled = false
        settings.quotaRecoveryEnabled = true
        var sent: [UNNotificationRequest] = []
        let manager = NotificationManager(status: { .authorized }, sendReset: { sent.append($0) })
        let provider = CodexProvider()
        let earlier = Date().addingTimeInterval(-90)
        let previous = CodexAccountIdentity(email: "alex@example.com", observedAt: earlier)
        let exhausted = ProviderUsage(planName: nil, windows: [
            UsageWindow(label: "Short", usedPercent: 100, resetsAt: earlier.addingTimeInterval(60),
                        windowDuration: 18000)
        ], asOf: earlier)
        let reading = try XCTUnwrap(ResetGuidance.readings(providerID: provider.id, usage: exhausted, now: earlier).first)
        var current = try await ResetFixture().fetch()
        for email in ["other@example.com", "Alex@example.com"] {
            XCTAssertNil(tracker.event(for: reading, now: earlier, approaching: false, recovery: true))
            current.codexAccountIdentity = CodexAccountIdentity(email: email, observedAt: Date())
            await manager.notifyIfNeeded(provider: provider, usage: current, settings: settings,
                                         previousCodexIdentity: previous) { true }
            XCTAssertEqual(sent.count, email == "other@example.com" ? 0 : 1)
        }
    }

    @MainActor
    func testSmallNativeMenuAndAlertSettingsFit() async throws {
        _ = NSApplication.shared
        let settings = SettingsStore(defaults: defaults)
        let store = UsageStore(settings: settings, providers: [ResetFixture()])
        let menu = NSHostingView(rootView: MenuContent(store: store, settings: settings))
        let alerts = NSHostingView(rootView: AlertsSettingsTab(store: store, settings: settings)
            .frame(width: 500, height: 370))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for host in [menu as NSView, alerts as NSView] {
            window.contentView = host
            for _ in 0..<8 {
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertLessThanOrEqual(host.fittingSize.width, host === menu ? 320 : 500)
            XCTAssertLessThan(host.fittingSize.height, 420)
            if let path = ProcessInfo.processInfo.environment["AGENTMETER_RESET_RENDER_DIR"] {
                let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: bitmap)
                let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                try data.write(to: URL(fileURLWithPath: path).appendingPathComponent(host === menu ? "menu.png" : "alerts.png"))
            }
        }
        guard case .ready(let usage) = store.state(for: "claude") else { return XCTFail("Fixture not ready") }
        XCTAssertEqual(ResetGuidance.readings(providerID: "claude", usage: usage, now: Date()).count, 1)
    }
}

private struct ResetFixture: UsageProvider {
    var signedOut = false
    let id = "claude"
    let displayName = "Private fixture"
    let shortCode = "Cl"
    let isDetected = true
    func fetch() async throws -> ProviderUsage {
        if signedOut { throw ClaudeError.notSignedIn }
        let date = Date()
        return ProviderUsage(planName: nil, windows: [
            UsageWindow(label: "5h limit", usedPercent: 50, resetsAt: date.addingTimeInterval(1200), windowDuration: 18000),
            UsageWindow(label: "Weekly limit", usedPercent: 92, resetsAt: date.addingTimeInterval(200000), windowDuration: 604800)
        ], asOf: date)
    }
}
