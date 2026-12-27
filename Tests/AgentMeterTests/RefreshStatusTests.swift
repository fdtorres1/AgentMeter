import AgentMeterStatusKit
import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class RefreshStatusTests: XCTestCase {
    @MainActor
    func testNativeFooterAndCompiledStatusStrings() async throws {
        _ = NSApplication.shared
        let now = Date()
        let statuses: [RefreshStatus] = [.empty, .checking, .checked(now), .targeted(now), .partial(now), .failed(now)]
        let keys = ["No providers to check", "Checking usage…", "Last checked %@",
                    "Provider checked %@", "Some checks failed · %@", "All checks failed · %@",
                    "Refresh status", "Last successful check %@"]
        for language in ["en", "es"] {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "Localizable", withExtension: "strings",
                                                       subdirectory: nil, localization: language))
            let strings = try XCTUnwrap(try PropertyListSerialization.propertyList(
                from: Data(contentsOf: url), format: nil) as? [String: String])
            let button = language == "en" ? "Refresh" : try XCTUnwrap(strings["Refresh"])
            for key in keys {
                let value = try XCTUnwrap(strings[key])
                XCTAssertFalse(value.isEmpty)
                XCTAssertEqual(value.contains("%@"), key.contains("%@"))
                if language == "es" { XCTAssertNotEqual(value, key) }
                guard key != "Last successful check %@", key != "Refresh status" else { continue }
                let message = value.replacingOccurrences(of: "%@", with: "11:59 PM")
                let row = NSHostingView(rootView: HStack {
                    if key == "Checking usage…" { ProgressView().controlSize(.mini) }
                    Text(message)
                    Spacer()
                    Label(button, systemImage: "arrow.clockwise")
                }.font(.caption).fixedSize())
                XCTAssertLessThanOrEqual(row.fittingSize.width, 320 - 28, message)
            }
        }
        XCTAssertEqual(Set(statuses.map(\.message)).count, statuses.count)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 24),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        for status in statuses {
            let view = NSHostingView(rootView: RefreshStatusView(status: status)
                .environment(\.accessibilityEnabled, true))
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            try await waitUntil { view.accessibilityChildren()?.isEmpty == false }
            let size = view.fittingSize
            XCTAssertGreaterThan(size.height, 0)
            XCTAssertLessThanOrEqual(size.width, 200)
            XCTAssertLessThanOrEqual(size.height, 24)
            let elements = try XCTUnwrap(view.accessibilityChildren() as? [NSObject])
            XCTAssertEqual(elements.count, 1)
            let element = try XCTUnwrap(elements.first)
            // SwiftUI exposes the AppKit getters without conforming to the
            // complete NSAccessibilityProtocol on every macOS version.
            func read(_ attribute: String) -> Any? {
                guard element.responds(to: NSSelectorFromString(attribute)) else { return nil }
                return element.value(forKey: attribute)
            }
            XCTAssertEqual(read("accessibilityRole") as? String, NSAccessibility.Role.staticText.rawValue)
            XCTAssertEqual(read("accessibilityLabel") as? String, L("Refresh status"))
            XCTAssertEqual(read("accessibilityValue") as? String, status.message)
        }
    }

    @MainActor
    func testDelayedCachedPartialAndFailedChecksKeepMeasurementAndSuccessTimesSeparate() async throws {
        let first = ControlledProvider(id: "first")
        let second = ControlledProvider(id: "second")
        let measured = Date(timeIntervalSince1970: 1_700_000_000)
        var now = measured.addingTimeInterval(100)
        var snapshots: [StatusSnapshot] = []
        let store = UsageStore(settings: settings(access: true), providers: [first, second], clock: { now }) { store, _ in
            snapshots.append(StatusSnapshotWriter.makeSnapshot(providers: store.visibleProviders.map {
                .init(id: $0.id, displayName: $0.displayName, state: store.state(for: $0.id))
            }, appVersion: "test", generatedAt: now))
            return true
        }
        XCTAssertEqual(store.refreshStatus, .checking)
        try await waitUntil { first.calls.count == 1 && second.calls.count == 1 }
        now.addTimeInterval(5)
        let firstSuccess = now
        first.succeed(0, measured: measured)
        try await waitUntil { store.lastSuccessfulChecks[first.id] == firstSuccess }
        XCTAssertEqual(store.refreshStatus, .checking)
        XCTAssertTrue(snapshots.isEmpty)
        now.addTimeInterval(10)
        second.succeed(0, measured: measured)
        try await waitUntil { store.refreshStatus == .checked(now) }
        XCTAssertEqual(snapshots.map(\.generatedAt), [now])
        XCTAssertEqual(snapshots.first?.providers.map(\.asOf), [measured, measured])
        XCTAssertEqual(store.refreshStatus.message, L("Last checked \(RefreshStatus.time(now))"))

        store.refreshOnTimer()
        try await waitUntil { first.calls.count == 2 && second.calls.count == 2 }
        now.addTimeInterval(35)
        first.fail(1)
        second.succeed(1, measured: measured)
        try await waitUntil { store.refreshStatus == .partial(now) }
        XCTAssertEqual(store.refreshStatus.message, L("Some checks failed · \(RefreshStatus.time(now))"))
        XCTAssertEqual(store.lastSuccessfulChecks, [first.id: firstSuccess, second.id: now])
        XCTAssertEqual(snapshots.last?.providers.map(\.state), ["stale", "ready"])
        XCTAssertEqual(snapshots.last?.providers.map(\.asOf), [measured, measured])

        let priorChecks = store.lastSuccessfulChecks
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await waitUntil { first.calls.count == 3 && second.calls.count == 3 }
        XCTAssertEqual(store.refreshStatus, .checking)
        now.addTimeInterval(15)
        first.fail(2)
        second.fail(2)
        try await waitUntil { store.refreshStatus == .failed(now) }
        XCTAssertEqual(store.lastSuccessfulChecks, priorChecks)
        XCTAssertEqual(snapshots.count, 3)
        XCTAssertEqual(snapshots.last?.providers.map(\.state), ["stale", "stale"])
        XCTAssertEqual(first.calls, [false, false, false])
    }

    @MainActor
    func testOlderCompletionCannotFinishManualCheckAndTimerCannotStarveIt() async throws {
        let provider = ControlledProvider(id: "slow")
        var writes = 0
        var now = Date()
        let store = UsageStore(settings: settings(access: true), providers: [provider], clock: { now }) { _, _ in
            writes += 1
            return true
        }
        try await waitUntil { provider.calls == [false] }
        store.refresh(forceRefresh: true)
        try await waitUntil { provider.calls == [false, true] }
        now.addTimeInterval(30)
        store.refreshOnTimer()
        provider.succeed(0, measured: now)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(provider.calls, [false, true])
        XCTAssertEqual(store.refreshStatus, .checking)
        XCTAssertEqual(store.state(for: provider.id), .loading)
        XCTAssertNil(store.lastSuccessfulChecks[provider.id])
        XCTAssertEqual(writes, 0)
        now.addTimeInterval(5)
        provider.fail(1)
        try await waitUntil { store.refreshStatus == .failed(now) }
        XCTAssertEqual(writes, 1)
        XCTAssertNil(store.lastSuccessfulChecks[provider.id])
        guard case .error = store.state(for: provider.id) else { return XCTFail("Expected failure") }
    }

    @MainActor
    func testTargetedReplacementWaitsForOtherProvidersAndIgnoresLateSuccess() async throws {
        let a = ControlledProvider(id: "a")
        let b = ControlledProvider(id: "b")
        let now = Date()
        var writes = 0
        let store = UsageStore(settings: settings(access: true), providers: [a, b], clock: { now }) { _, _ in
            writes += 1
            return true
        }
        try await waitUntil { a.calls.count == 1 && b.calls.count == 1 }
        store.refreshSingleProvider(a, forceRefresh: true)
        try await waitUntil { a.calls.count == 2 }
        a.fail(1)
        try await waitUntil { store.state(for: a.id) != .loading }
        XCTAssertEqual(store.refreshStatus, .checking)
        XCTAssertEqual(writes, 0)
        b.succeed(0, measured: now)
        try await waitUntil { store.refreshStatus == .partial(now) }
        a.succeed(0, measured: now)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(writes, 1)
        XCTAssertNil(store.lastSuccessfulChecks[a.id])
        XCTAssertNil(store.state(for: a.id).usage)
        XCTAssertEqual(store.refreshStatus, .partial(now))
        store.refreshSingleProvider(a, forceRefresh: true)
        try await waitUntil { a.calls.count == 3 }
        a.succeed(2, measured: now)
        try await waitUntil { store.refreshStatus == .targeted(now) }
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(b.calls, [false])
    }

    @MainActor
    func testEmptyRefreshInvalidatesOldWorkAndDisabledAccessNeverWrites() async throws {
        let provider = ControlledProvider(id: "hidden")
        let settings = settings(access: false)
        let store = UsageStore(settings: settings, providers: [provider], writeSnapshot: { _, _ in
            XCTFail("Agent access is disabled")
            return false
        })
        try await waitUntil { provider.calls.count == 1 }
        let request = try XCTUnwrap(URL(string: RefreshReceipt().urlString))
        XCTAssertTrue(AgentMeterURLRouter.handle(request, settings: settings))
        settings.setMode(.off, for: provider.id)
        store.refresh()
        XCTAssertEqual(store.refreshStatus, .empty)
        provider.succeed(0, measured: Date())
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(provider.calls, [false])
        XCTAssertEqual(store.refreshStatus, .empty)
        XCTAssertTrue(store.lastSuccessfulChecks.isEmpty)
    }

    @MainActor
    func testEmptySnapshotAcknowledgesOnlySuccessfulWrites() {
        let settings = settings(access: true)
        var writes = 0
        var writable = false
        let store = UsageStore(settings: settings, providers: [], writeSnapshot: { _, _ in
            writes += 1
            return writable
        })
        XCTAssertEqual(store.refreshStatus, .empty)
        func send(_ url: String) {
            XCTAssertTrue(AgentMeterURLRouter.handle(URL(string: url)!, settings: settings))
        }
        XCTAssertFalse(RefreshReceipt().requestAndWait(timeout: 0.05, send: send))
        writable = true
        XCTAssertTrue(RefreshReceipt().requestAndWait(timeout: 2, send: send))
        XCTAssertEqual(writes, 3)
        XCTAssertEqual(store.refreshStatus, .empty)
    }

    @MainActor
    func testCLIWaitsForItsOwnWriteWhenEarlierCheckFinishesFirst() async throws {
        let provider = ControlledProvider(id: "fixture")
        let settings = settings(access: true)
        var writes = 0
        let store = UsageStore(settings: settings, providers: [provider], writeSnapshot: { _, _ in
            writes += 1
            return true
        })
        try await waitUntil { provider.calls.count == 1 }
        let waiter = Task.detached {
            RefreshReceipt().requestAndWait(timeout: 4) { url in
                DispatchQueue.main.async {
                    XCTAssertTrue(AgentMeterURLRouter.handle(URL(string: url)!, settings: settings))
                }
            }
        }
        try await waitUntil { provider.calls == [false, true] }
        provider.succeed(0, measured: Date())
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(store.refreshStatus, .checking)
        XCTAssertEqual(writes, 0)
        provider.fail(1)
        let acknowledged = await waiter.value
        XCTAssertTrue(acknowledged, "A written error snapshot still completes the request")
        XCTAssertEqual(writes, 1)
        guard case .failed = store.refreshStatus else { return XCTFail("Expected failed check") }
    }

    @MainActor
    func testPausingOneOfTwoProvidersWritesWithoutSendingReceipt() async throws {
        let a = ControlledProvider(id: "a")
        let b = ControlledProvider(id: "b")
        let settings = settings(access: true)
        var writes = 0
        let store = UsageStore(settings: settings, providers: [a, b], writeSnapshot: { _, _ in
            writes += 1
            return true
        })
        // Both requests are reserved, but no asynchronous work can finish
        // during this synchronous part of the main actor turn.
        let early = RefreshReceipt().requestAndWait(timeout: 0.05) { url in
            XCTAssertTrue(AgentMeterURLRouter.handle(URL(string: url)!, settings: settings))
            store.setProviderMode(.off, for: a.id)
        }
        XCTAssertFalse(early)
        XCTAssertEqual(writes, 1)
        try await waitUntil { b.calls == [true] }
        XCTAssertTrue(a.calls.isEmpty)
        b.succeed(0, measured: Date())
        try await waitUntil { !store.isRefreshing(b.id) }
        XCTAssertEqual(writes, 2)
    }

    @MainActor
    func testPauseAndResumeDuringCLIRefreshCannotAcknowledgeAnIntermediateWrite() async throws {
        let a = ControlledProvider(id: "pause")
        let b = ControlledProvider(id: "slow")
        let settings = settings(access: true)
        let now = Date()
        var writes: [[String]] = []
        let store = UsageStore(settings: settings, providers: [a, b], clock: { now }) { store, _ in
            writes.append(store.visibleProviders.map(\.id))
            return true
        }
        try await waitUntil { a.calls == [false] && b.calls == [false] }
        let waiter = Task.detached {
            RefreshReceipt().requestAndWait(timeout: 5) { url in
                DispatchQueue.main.async {
                    XCTAssertTrue(AgentMeterURLRouter.handle(URL(string: url)!, settings: settings))
                }
            }
        }
        try await waitUntil { a.calls == [false, true] && b.calls == [false, true] }
        store.setProviderMode(.off, for: a.id)
        XCTAssertEqual(writes, [[b.id]])
        XCTAssertEqual(store.refreshStatus, .checking)
        store.setProviderMode(.on, for: a.id)
        a.succeed(1, measured: .distantPast)
        b.fail(0)
        b.succeed(1, measured: now)
        try await waitUntil { !store.isRefreshing(b.id) }
        XCTAssertEqual(a.calls, [false, true], "The older pre-pause request is still running")
        XCTAssertEqual(store.state(for: a.id), .loading)
        XCTAssertNil(store.lastSuccessfulChecks[a.id])
        XCTAssertEqual(store.refreshStatus, .checking)
        a.succeed(0, measured: .distantPast)
        try await waitUntil { a.calls == [false, true, true] }
        XCTAssertEqual(writes.count, 1)
        XCTAssertNil(store.state(for: a.id).usage)
        a.succeed(2, measured: now)
        let acknowledged = await waiter.value
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(writes, [[b.id], [a.id, b.id]])
        XCTAssertEqual(store.refreshStatus, .checked(now))
        XCTAssertEqual(store.state(for: a.id).usage?.asOf, now)
    }

    @MainActor
    private func settings(access: Bool) -> SettingsStore {
        let suite = "RefreshStatusTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        if access { settings.agentAccessEnabled = true }
        return settings
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            guard Date() < deadline else { throw CocoaError(.fileReadUnknown) }
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

private final class ControlledProvider: UsageProvider {
    let id: String
    let displayName = "Example"
    let shortCode = "Ex"
    let isDetected = true
    @MainActor private(set) var calls: [Bool] = []
    @MainActor private var pending: [Int: CheckedContinuation<ProviderUsage, Error>] = [:]

    init(id: String) { self.id = id }
    func fetch() async throws -> ProviderUsage { try await fetch(forceRefresh: false) }

    @MainActor
    func fetch(forceRefresh: Bool) async throws -> ProviderUsage {
        try await withCheckedThrowingContinuation { continuation in
            pending[calls.count] = continuation
            calls.append(forceRefresh)
        }
    }

    @MainActor
    func succeed(_ index: Int, measured: Date) {
        pending.removeValue(forKey: index)?.resume(returning: .init(planName: nil, windows: [], asOf: measured))
    }

    @MainActor
    func fail(_ index: Int) {
        pending.removeValue(forKey: index)?.resume(throwing: CocoaError(.fileReadUnknown))
    }
}
