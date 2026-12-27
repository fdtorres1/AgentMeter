import AppKit
import Combine
import SwiftUI
import XCTest
import AgentMeterStatusKit
@testable import AgentMeter

final class AntigravityCreditsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testParsesZeroPositiveAndFractionalCredits() throws {
        for (number, expected) in [("0", 0.0), ("-0", 0), ("92", 92), ("2.75", 2.75), ("1e-9", 1e-9)] {
            XCTAssertEqual(try AntigravityCLIClient.parseRemainingCredits(creditsOutput(number)).remaining, expected)
        }
    }

    func testAllowsOnlyTheExactUpgradeDestinationWithoutDroppingCredits() throws {
        let valid = "https://antigravity.google/g1-upgrade"
        for destination in [valid, "https://antigravity.google/g1-credits"] {
            let trusted = try AntigravityCLIClient.parseRemainingCredits(creditsOutput("0", upgrade: "\"\(destination)\""))
            XCTAssertEqual(trusted.upgrade?.url.absoluteString, destination)
        }
        for unsafe in ["\"\(valid)?a=b\"", "\"\(valid)#fragment\"", "\"\(valid)/\"", "\"\(valid).example\"",
                       #""https://antigravity.google@evil.example/g1-upgrade""#,
                       #""http://antigravity.google/g1-upgrade""#, #""not a URL""#, "null", "{}", "42"] {
            let result = try AntigravityCLIClient.parseRemainingCredits(creditsOutput("2.75", upgrade: unsafe))
            XCTAssertEqual(result.remaining, 2.75)
            XCTAssertNil(result.upgrade, unsafe)
        }
    }

    func testRejectsMalformedErrorAndChatResponses() {
        for number in ["null", "-1", "1e309", "true", "\"12\"", "{}"] {
            XCTAssertThrowsError(try AntigravityCLIClient.parseRemainingCredits(creditsOutput(number)), number)
        }
        let wrongResponses = [
            #"{"status":"SUCCESS","command":{"name":"credits","data":{}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"remaining_credits":0}}}"#,
            #"{"status":"ERROR","command":{"name":"credits","data":{"remaining_credits":0}}}"#,
            #"{"status":"SUCCESS","num_turns":1,"command":{"name":"credits","data":{"remaining_credits":0}}}"#,
            #"{"status":"SUCCESS","response":"0 remaining"}"#,
        ]
        for response in wrongResponses {
            XCTAssertThrowsError(try AntigravityCLIClient.parseRemainingCredits(output(response)), response)
        }
        XCTAssertThrowsError(try AntigravityCLIClient.parseRemainingCredits(creditsOutput("0", exitCode: 1)))
    }

    func testInvokesOnlyTheIsolatedCreditsCommandAndTimesOut() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agy-credits-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("mock-agy")
        try writeScript("""
        [ "$#" -eq 6 ] && [ "$1" = '-p' ] && [ "$2" = '/credits' ] &&
        [ "$3" = '--output-format' ] && [ "$4" = 'json' ] &&
        [ "$5" = '--print-timeout' ] && [ "$6" = '25s' ] || exit 7
        [ "$AGY_CLI_DISABLE_AUTO_UPDATE" = 'true' ] && [ "$BROWSER" = '/usr/bin/false' ] || exit 8
        if read -r line || open; then exit 9; fi
        printf '%s\\n' '{"status":"SUCCESS","command":{"name":"credits","data":{"remaining_credits":2.75}}}'
        """, to: script)
        let amount = try await AntigravityCLIClient.fetchRemainingCredits(executable: script, timeout: 3)
        XCTAssertEqual(amount.remaining, 2.75)

        try writeScript("exec /bin/sleep 15", to: script)
        let started = ContinuousClock.now
        do {
            _ = try await AntigravityCLIClient.fetchRemainingCredits(executable: script, timeout: 0.25)
            XCTFail("Expected hard timeout")
        } catch {
            XCTAssertEqual(error as? AntigravityCLIError, .timeout)
        }
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
    }

    func testCreditsRequiresNativeUsageFromTheSameExecutableRevision() async throws {
        AntigravityCLIClient.resetExecutableCache()
        defer { AntigravityCLIClient.resetExecutableCache() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agy-credits-proof-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("mock-agy")
        let nativeReport = #"{"status":"SUCCESS","num_turns":0,"command":{"name":"usage","data":{"groups":[]}}}"#
        let chatReport = #"{"status":"SUCCESS","num_turns":1,"command":{"name":"usage","data":{"groups":[]}}}"#
        let creditsReport = #"{"status":"SUCCESS","command":{"name":"credits","data":{"remaining_credits":12}}}"#
        let output = """
        case "$2" in
          /usage) printf '%s\\n' '\(nativeReport)' ;;
          /credits) printf '%s\\n' '\(creditsReport)' ;;
          *) exit 1 ;;
        esac
        """
        try writeScript(output, to: script)
        XCTAssertNil(AntigravityCLIClient.verifiedCreditsExecutable())
        _ = try await AntigravityCLIClient.fetchUsageReport(executable: script, timeout: 3)
        XCTAssertEqual(AntigravityCLIClient.verifiedCreditsExecutable(), script.resolvingSymlinksInPath())
        let credits = try await AntigravityCLIClient.fetchRemainingCredits()
        XCTAssertEqual(credits.remaining, 12)

        try writeScript(output.replacingOccurrences(of: nativeReport, with: chatReport), to: script)
        XCTAssertNil(AntigravityCLIClient.verifiedCreditsExecutable())
        _ = try await AntigravityCLIClient.fetchUsageReport(executable: script, timeout: 3)
        XCTAssertNil(AntigravityCLIClient.verifiedCreditsExecutable())
        do {
            _ = try await AntigravityCLIClient.fetchRemainingCredits()
            XCTFail("Credits ran without a native quota response")
        } catch {
            XCTAssertEqual(error as? AntigravityCLIError, .cliOutdated)
        }
    }

    func testAutomaticCacheManualRefreshFailureCooldownAndExpiry() async throws {
        let clock = CreditsTestClock(now: t0)
        let load = CreditsTestLoader([.success(10.25), .failure(.timeout), .success(0), .success(12)])
        let provider = try makeProvider(clock: clock) { try await load.fetch() }

        let first = await provider.refreshCredits(forceRefresh: false)
        XCTAssertEqual(first, AntigravityCredits(remaining: 10.25, asOf: t0))
        clock.set(t0.addingTimeInterval(10))
        let cached = await provider.refreshCredits(forceRefresh: false)
        XCTAssertEqual(cached, first)
        let forced = await provider.refreshCredits(forceRefresh: true)
        XCTAssertNil(forced)
        let quotaAfterFailure = try await provider.fetch(forceRefresh: true)
        XCTAssertEqual(quotaAfterFailure.windows.first?.usedPercent, 25)
        XCTAssertNil(quotaAfterFailure.antigravityCredits)

        clock.set(t0.addingTimeInterval(69))
        let duringCooldown = await provider.refreshCredits(forceRefresh: true)
        XCTAssertNil(duringCooldown)
        let callsDuringCooldown = await load.calls
        XCTAssertEqual(callsDuringCooldown, 2)

        let zeroDate = t0.addingTimeInterval(70)
        clock.set(zeroDate)
        let zero = await provider.refreshCredits(forceRefresh: false)
        XCTAssertEqual(zero, AntigravityCredits(remaining: 0, asOf: zeroDate))
        let quotaWithZero = try await provider.fetch()
        XCTAssertEqual(quotaWithZero.antigravityCredits, zero)
        XCTAssertEqual(quotaWithZero.asOf, quotaAfterFailure.asOf)

        let afterExpiry = zeroDate.addingTimeInterval(300)
        clock.set(afterExpiry)
        let expiredQuota = try await provider.fetch()
        XCTAssertNil(expiredQuota.antigravityCredits)
        let renewed = await provider.refreshCredits(forceRefresh: false)
        XCTAssertEqual(renewed, AntigravityCredits(remaining: 12, asOf: afterExpiry))
    }

    func testQuotaFailureAlsoInvalidatesPreviouslyCachedCredits() async throws {
        let cache = AntigravityCreditsCache()
        let clock = CreditsTestClock(now: t0)
        let provider = AntigravityProvider(
            detector: { true }, clock: { clock.now }, fetcher: { throw AntigravityCLIError.timeout },
            cache: AntigravityUsageCache(), creditsFetcher: { .init(remaining: 18) }, creditsCache: cache
        )
        let first = await provider.refreshCredits(forceRefresh: false)
        XCTAssertEqual(first?.remaining, 18)
        do {
            _ = try await provider.fetch(forceRefresh: true)
            XCTFail("Expected the quota request to time out")
        } catch {
            XCTAssertEqual(error as? AntigravityCLIError, .timeout)
        }
        let cached = await cache.current(at: t0)
        XCTAssertNil(cached)
    }

    func testConcurrentAutomaticCreditsRequestsCoalesce() async throws {
        let gate = CreditsTestGate()
        let entered = expectation(description: "credits loader entered")
        let clock = CreditsTestClock(now: t0)
        let load = CreditsTestLoader([.success(13)])
        let provider = try makeProvider(clock: clock) {
            let amount = try await load.fetch()
            entered.fulfill()
            await gate.wait()
            return amount
        }
        let batch = Task {
            await withTaskGroup(of: AntigravityCredits?.self) { group in
                for _ in 0..<12 {
                    group.addTask { await provider.refreshCredits(forceRefresh: false) }
                }
                var results: [AntigravityCredits?] = []
                for await result in group { results.append(result) }
                return results
            }
        }
        await fulfillment(of: [entered], timeout: 3)
        clock.set(t0.addingTimeInterval(8))
        await gate.release()
        let results = await batch.value
        XCTAssertEqual(results, Array(repeating: AntigravityCredits(remaining: 13, asOf: t0.addingTimeInterval(8)), count: 12))
        let calls = await load.calls
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testStorePublishesQuotaWhileCreditsAreBlockedAndOnFailure() async throws {
        let gate = CreditsTestGate()
        let started = expectation(description: "credits started after quota published")
        let clock = CreditsTestClock(now: t0)
        let provider = try makeProvider(clock: clock) {
            started.fulfill()
            await gate.wait()
            throw AntigravityCLIError.timeout
        }
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: "CreditsTests.\(UUID())")))
        let store = UsageStore(settings: settings, providers: [provider])
        await fulfillment(of: [started], timeout: 3)
        let readyWhileBlocked = store.state(for: provider.id)
        await gate.release()
        let credits = await provider.refreshCredits(forceRefresh: false)
        XCTAssertNil(credits)
        guard case .ready(let quota) = readyWhileBlocked else { return XCTFail("Quota was blocked by credits") }
        XCTAssertEqual(quota.windows.first?.usedPercent, 25)
        XCTAssertNil(quota.antigravityCredits)
        XCTAssertEqual(store.state(for: provider.id), readyWhileBlocked)
    }

    @MainActor
    func testStorePublishesCreditsWithoutChangingQuotaTimestamp() async throws {
        let requested = expectation(description: "credits requested")
        let gate = CreditsTestGate()
        let clock = CreditsTestClock(now: t0)
        let provider = try makeProvider(clock: clock) {
            requested.fulfill()
            await gate.wait()
            return 0
        }
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: "CreditsTests.\(UUID())")))
        settings.agentAccessEnabled = true
        var snapshots: [Double?] = []
        let store = UsageStore(settings: settings, providers: [provider], clock: { clock.now }) { current, _ in
            snapshots.append(current.state(for: provider.id).usage?.antigravityCredits?.remaining)
            return true
        }
        await fulfillment(of: [requested], timeout: 3)
        XCTAssertEqual(store.refreshStatus, .checked(t0))
        XCTAssertFalse(store.isRefreshing(provider.id))
        XCTAssertEqual(snapshots, [nil])
        let published = expectation(description: "credits published")
        let observation = store.$states.dropFirst().first(where: {
            $0[provider.id]?.usage?.antigravityCredits != nil
        }).sink { _ in published.fulfill() }
        defer { observation.cancel() }
        clock.set(t0.addingTimeInterval(12))
        await gate.release()
        await fulfillment(of: [published], timeout: 3)
        let usage = try XCTUnwrap(store.state(for: provider.id).usage)
        XCTAssertEqual(usage.asOf, t0)
        XCTAssertEqual(usage.windows.first?.usedPercent, 25)
        XCTAssertEqual(usage.antigravityCredits, AntigravityCredits(remaining: 0, asOf: t0.addingTimeInterval(12)))
        XCTAssertEqual(snapshots, [nil, 0])
        XCTAssertEqual(store.refreshStatus, .checked(t0))
        XCTAssertEqual(store.lastSuccessfulChecks[provider.id], t0)
    }

    @MainActor
    func testWaitingCLIFinishesWhileCreditsAreStillBlocked() async throws {
        let requested = expectation(description: "credits requested")
        let gate = CreditsTestGate()
        let clock = CreditsTestClock(now: t0)
        let provider = try makeProvider(clock: clock) {
            requested.fulfill()
            await gate.wait()
            return 5
        }
        let suite = "CreditsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.agentAccessEnabled = true
        var writes = 0
        let store = UsageStore(settings: settings, providers: [provider], clock: { clock.now }) { _, _ in
            writes += 1
            return true
        }
        await fulfillment(of: [requested], timeout: 3)
        clock.set(t0.addingTimeInterval(2))
        let waiter = Task.detached {
            RefreshReceipt().requestAndWait(timeout: 3) { url in
                DispatchQueue.main.async {
                    XCTAssertTrue(AgentMeterURLRouter.handle(URL(string: url)!, settings: settings))
                }
            }
        }
        let acknowledged = await waiter.value
        XCTAssertTrue(acknowledged)
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(store.refreshStatus, .checked(clock.now))
        XCTAssertNil(store.state(for: provider.id).usage?.antigravityCredits)
        let published = expectation(description: "supplemental credits write")
        let observation = store.$states.dropFirst().first(where: {
            $0[provider.id]?.usage?.antigravityCredits?.remaining == 5
        }).sink { _ in published.fulfill() }
        defer { observation.cancel() }
        await gate.release()
        await fulfillment(of: [published], timeout: 3)
        XCTAssertEqual(writes, 3)
    }

    @MainActor
    func testResumeDoesNotReuseInFlightCreditsFromBeforePause() async throws {
        let first = expectation(description: "first credits request")
        let gate = CreditsTestGate()
        let clock = CreditsTestClock(now: t0)
        let load = CreditsTestLoader([.success(100), .success(7)])
        let provider = try makeProvider(clock: clock) {
            let amount = try await load.fetch()
            if amount == 100 {
                first.fulfill()
                await gate.wait()
            }
            return amount
        }
        let suite = "CreditsTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.agentAccessEnabled = true
        var snapshots: [Double?] = []
        let store = UsageStore(settings: settings, providers: [provider], clock: { clock.now }) { current, _ in
            snapshots.append(current.state(for: provider.id).usage?.antigravityCredits?.remaining)
            return true
        }
        await fulfillment(of: [first], timeout: 3)
        store.setProviderMode(.off, for: provider.id)
        XCTAssertEqual(store.refreshStatus, .empty)
        let resumed = expectation(description: "new credits arrived before old command finished")
        let observation = store.$states.dropFirst().first(where: {
            $0[provider.id]?.usage?.antigravityCredits?.remaining == 7
        }).sink { _ in resumed.fulfill() }
        defer { observation.cancel() }
        clock.set(t0.addingTimeInterval(3))
        store.setProviderMode(.on, for: provider.id)
        await fulfillment(of: [resumed], timeout: 3)
        await gate.release()
        for _ in 0..<20 { await Task.yield() }
        let cached = await provider.refreshCredits(forceRefresh: false)
        XCTAssertEqual(cached?.remaining, 7)
        XCTAssertEqual(snapshots, [nil, nil, nil, 7])
        XCTAssertEqual(store.state(for: provider.id).usage?.antigravityCredits?.remaining, 7)
        XCTAssertEqual(store.refreshStatus, .checked(t0.addingTimeInterval(3)))
    }

    func testMenuBarSpeechAndSnapshotDistinguishZeroPositiveAndUnavailable() throws {
        var usage = ProviderUsage(planName: nil, windows: [UsageWindow(label: "5h", usedPercent: 25, resetsAt: nil)], asOf: t0)
        let creditDate = t0.addingTimeInterval(12)
        let counts: [Double?] = [nil, 0, 2.75, 1e-9]
        for count in counts {
            usage.antigravityCredits = count.map { AntigravityCredits(remaining: $0, asOf: creditDate, upgrade: .googleOne) }
            let state = ProviderState.ready(usage)
            let spoken = MenuBarAccessibilitySummary.providerSegment(
                displayName: "Antigravity", state: state, countDirection: .used, balanceThreshold: 15
            )
            let snapshot = StatusSnapshotWriter.makeSnapshot(
                providers: [.init(id: "antigravity", displayName: "Antigravity", state: state)],
                appVersion: "test", generatedAt: creditDate
            )
            let status = try XCTUnwrap(snapshot.providers.first)
            XCTAssertEqual(status.asOf, t0)
            XCTAssertEqual(status.antigravityCredits?.remainingCredits, count)
            XCTAssertEqual(status.antigravityCredits?.asOf, count.map { _ in creditDate })
            XCTAssertNil(status.balance)
            XCTAssertFalse(try StatusJSON.encodeString(snapshot).contains("g1-upgrade"))
            XCTAssertTrue(spoken.contains(L("25% used")))
            if let credits = usage.antigravityCredits {
                XCTAssertTrue(spoken.contains(AntigravityCreditsRow.spokenSummary(credits)))
            } else {
                XCTAssertFalse(spoken.contains(AntigravityCreditsRow.label))
            }
        }

        let locale = Locale(identifier: "en_US_POSIX")
        XCTAssertEqual(AntigravityCreditsRow.value(nil, locale: locale), L("Unavailable"))
        XCTAssertEqual(AntigravityCreditsRow.value(.init(remaining: 0, asOf: creditDate), locale: locale), "0 remaining")
        XCTAssertEqual(AntigravityCreditsRow.value(.init(remaining: 2.75, asOf: creditDate), locale: locale), "2.75 remaining")
        XCTAssertNotEqual(AntigravityCreditsRow.value(.init(remaining: 1e-9, asOf: creditDate), locale: locale), "0 remaining")
    }

    @MainActor
    func testNativeProviderSectionFitsSharedMenuAndDetailsWidths() throws {
        _ = NSApplication.shared
        let settings = SettingsStore(defaults: try XCTUnwrap(UserDefaults(suiteName: "CreditsLayout.\(UUID())")))
        let provider = try makeProvider(clock: CreditsTestClock(now: t0)) { 0 }
        let counts: [Double?] = [nil, 0, 12_345.25]
        for width in [CGFloat(280), CGFloat(332)] {
            for count in counts {
                var usage = ProviderUsage(planName: nil, windows: [UsageWindow(label: "Gemini (5h)", usedPercent: 25, resetsAt: nil)], asOf: t0)
                usage.antigravityCredits = count.map { AntigravityCredits(remaining: $0, asOf: t0, upgrade: .googleOne) }
                let section = ProviderSection(
                    provider: provider, state: .ready(usage), lastSuccessfulCheck: t0, settings: settings,
                    isRefreshing: false, review: {}, retry: { false }, pause: {}
                )
                let host = NSHostingView(rootView: section.frame(width: width))
                host.setFrameSize(host.fittingSize)
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(host.fittingSize.width, width, accuracy: 1)
                XCTAssertGreaterThan(host.fittingSize.height, 45)
                XCTAssertLessThan(host.fittingSize.height, 200)
            }
        }
    }

    private func makeProvider(
        clock: CreditsTestClock, credits: @escaping @Sendable () async throws -> Double
    ) throws -> AntigravityProvider {
        let report = try AntigravityCLIClient.parseProcessOutput(output("""
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"buckets":[{"id":"gemini-5h","remaining_fraction":0.75}]}
        ]}}}
        """))
        return AntigravityProvider(
            detector: { true }, clock: { clock.now }, fetcher: { report }, cache: AntigravityUsageCache(),
            creditsFetcher: { AntigravityCLIClient.CreditsReading(remaining: try await credits()) },
            creditsCache: AntigravityCreditsCache()
        )
    }

    private func creditsOutput(_ number: String, upgrade: String = "null", exitCode: Int32 = 0) -> AntigravityCLIClient.ProcessOutput {
        output("""
        {"status":"SUCCESS","command":{"name":"credits","data":{
          "remaining_credits":\(number),"upgrade_uri":\(upgrade)
        }}}
        """, exitCode: exitCode)
    }

    private func output(_ value: String, exitCode: Int32 = 0) -> AntigravityCLIClient.ProcessOutput {
        .init(exitCode: exitCode, stdout: Data(value.utf8), stderr: Data())
    }

    private func writeScript(_ script: String, to url: URL) throws {
        try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
}

private final class CreditsTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: Date

    init(now: Date) { time = now }
    var now: Date { lock.withLock { time } }
    func set(_ now: Date) { lock.withLock { time = now } }
}

private actor CreditsTestLoader {
    private var results: [Result<Double, AntigravityCLIError>]
    private(set) var calls = 0

    init(_ results: [Result<Double, AntigravityCLIError>]) { self.results = results }

    func fetch() throws -> Double {
        calls += 1
        guard !results.isEmpty else { throw AntigravityCLIError.executionFailed }
        return try results.removeFirst().get()
    }
}

private actor CreditsTestGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}
