import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class ProviderActionTests: XCTestCase {
    @MainActor
    func testKeyChecksStayManualDuringReviewAndWhenPaused() {
        let settings = SettingsStore(defaults: makeDefaults())
        let id = "reporting-fixture"
        XCTAssertTrue(settings.automaticallyAssessCredentials(for: id))
        settings.providerReviewRequest = .init(providerID: id)
        XCTAssertFalse(settings.automaticallyAssessCredentials(for: id))
        XCTAssertFalse(settings.automaticallyAssessCredentials(for: "another-fixture"))
        settings.setMode(.off, for: id)
        settings.providerReviewRequest = nil
        XCTAssertFalse(settings.automaticallyAssessCredentials(for: id))
        XCTAssertTrue(settings.automaticallyAssessCredentials(for: "another-fixture"))
        settings.setMode(.on, for: id)
        XCTAssertTrue(settings.automaticallyAssessCredentials(for: id))
    }

    @MainActor
    func testClaudeAuthorizationAndRetryRespectReportingCooldown() async throws {
        let now = Date(timeIntervalSince1970: 1_784_800_000)
        let cases: [(Int, ProviderProblem)] = [(401, .claudeAPIKeyRejected), (403, .claudeAPIReportingDenied)]
        for (status, expected) in cases {
            let defaults = makeDefaults()
            let reports = ReportingFixture(status: status)
            let clock = ReportingClock(now)
            let reporting = ClaudeAPIProvider(
                keyReader: { "synthetic-report-key" },
                clock: { clock.now },
                transport: { try await reports.respond(to: $0) },
                cache: ClaudeAPIReportCache()
            )
            let provider = ActionFixture(id: reporting.id) { try await reporting.fetch(forceRefresh: $0) }
            let store = UsageStore(settings: SettingsStore(defaults: defaults), providers: [provider])
            try await waitUntil { !store.isRefreshing(provider.id) }
            XCTAssertEqual(store.problems[provider.id], expected)
            XCTAssertEqual(store.state(for: provider.id), .error(expected.message))
            XCTAssertFalse(Diagnostics.report(store: store, settings: store.settings).contains("fixture-private"))

            await reports.allowReports()
            clock.advance(by: 59)
            XCTAssertTrue(store.retryProvider(provider.id))
            try await waitUntil { !store.isRefreshing(provider.id) }
            let coolingDownCount = await reports.requests
            XCTAssertEqual(coolingDownCount, 1)
            XCTAssertEqual(store.problems[provider.id], expected)

            clock.advance(by: 1)
            XCTAssertTrue(store.retryProvider(provider.id))
            try await waitUntil { !store.isRefreshing(provider.id) }
            let recoveredCount = await reports.requests
            XCTAssertEqual(recoveredCount, 3)
            XCTAssertEqual(store.state(for: provider.id).usage?.asOf, now.addingTimeInterval(60))
            XCTAssertNil(store.problems[provider.id])
        }
    }

    func testZaiPlanEligibilityIsDistinctFromServiceFailure() throws {
        let json = #"{"code":500,"msg":"当前用户不存在coding plan"}"#
        let response = try JSONDecoder().decode(ZaiProvider.QuotaResponse.self, from: Data(json.utf8))
        let error = try XCTUnwrap(ZaiProvider.responseError(response))
        let problem = ProviderProblem(error)
        XCTAssertEqual(problem, .zaiCodingPlanRequired)
        XCTAssertFalse(problem.retainsPreviousUsage)

        let outage = #"{"code":503,"msg":"Coding Plan service temporarily unavailable"}"#
        let outageResponse = try JSONDecoder().decode(ZaiProvider.QuotaResponse.self, from: Data(outage.utf8))
        XCTAssertEqual(ProviderProblem(try XCTUnwrap(ZaiProvider.responseError(outageResponse))), .temporary)
    }

    @MainActor
    func testTargetedRetryPreservesMeasurementAndCoalescesWithGlobalWork() async throws {
        let requests = PendingUsage()
        let unrelated = PendingUsage()
        let provider = ActionFixture(id: "target") { try await requests.fetch($0) }
        let other = ActionFixture(id: "unrelated") { try await unrelated.fetch($0) }
        let store = UsageStore(settings: SettingsStore(defaults: makeDefaults()), providers: [provider, other])
        let oldReading = usage(measuredAt: Date(timeIntervalSince1970: 1_600_000_000))
        try await waitUntil { await requests.count == 1 }
        try await waitUntil { await unrelated.count == 1 }
        await requests.complete(0, with: .success(oldReading))
        await unrelated.complete(0, with: .success(oldReading))
        try await waitUntil { !store.isRefreshing(provider.id) && !store.isRefreshing(other.id) }
        guard case .checked = store.refreshStatus else { return XCTFail("Expected a complete check") }
        let lastSuccess = try XCTUnwrap(store.lastSuccessfulChecks[provider.id])

        XCTAssertTrue(store.retryProvider(provider.id))
        try await waitUntil { await requests.count == 2 }
        XCTAssertTrue(store.isRefreshing(provider.id))
        XCTAssertFalse(store.retryProvider(provider.id))
        let originalUnrelatedCount = await unrelated.count
        XCTAssertEqual(originalUnrelatedCount, 1)
        XCTAssertEqual(store.refreshStatus, .checking)
        XCTAssertEqual(store.lastSuccessfulChecks[provider.id], lastSuccess)

        store.refresh()
        try await waitUntil { await unrelated.count == 2 }
        let inFlightFlags = await requests.forced
        XCTAssertEqual(inFlightFlags, [false, true])
        await unrelated.complete(1, with: .success(oldReading))
        await requests.complete(1, with: .failure(FixtureFailure()))
        try await waitUntil { !store.isRefreshing(provider.id) && !store.isRefreshing(other.id) }
        guard case .stale(let saved, let message, let staleSince) = store.state(for: provider.id) else {
            return XCTFail("Expected a stale reading after the outage")
        }
        XCTAssertEqual(saved.asOf, oldReading.asOf)
        XCTAssertNotEqual(saved.asOf, staleSince)
        XCTAssertEqual(message, ProviderProblem.temporary.message)
        XCTAssertFalse(message.contains("fixture-private"))
        guard case .partial = store.refreshStatus else { return XCTFail("Expected a partial failure") }
        XCTAssertEqual(store.lastSuccessfulChecks[provider.id], lastSuccess)

        let recovered = usage(measuredAt: Date())
        XCTAssertTrue(store.retryProvider(provider.id))
        try await waitUntil { await requests.count == 3 }
        await requests.complete(2, with: .success(recovered))
        try await waitUntil { !store.isRefreshing(provider.id) }
        XCTAssertEqual(store.state(for: provider.id), .ready(recovered))
        XCTAssertNil(store.problems[provider.id])
        guard case .targeted = store.refreshStatus else { return XCTFail("Only the failed provider was retried") }
    }

    @MainActor
    func testPausePersistsAndQuickResumeCannotPublishAnOldResult() async throws {
        let defaults = makeDefaults()
        let requests = PendingUsage()
        let provider = ActionFixture(id: "paused-target") { try await requests.fetch($0) }
        let settings = SettingsStore(defaults: defaults)
        let store = UsageStore(settings: settings, providers: [provider])
        try await waitUntil { await requests.count == 1 }
        await requests.complete(0, with: .failure(FixtureFailure()))
        try await waitUntil { !store.isRefreshing(provider.id) }

        XCTAssertTrue(store.retryProvider(provider.id))
        try await waitUntil { await requests.count == 2 }
        store.setProviderMode(.off, for: provider.id)
        XCTAssertEqual(SettingsStore(defaults: defaults).mode(for: provider.id), .off)
        XCTAssertTrue(store.visibleProviders.isEmpty)
        XCTAssertFalse(store.retryProvider(provider.id))
        XCTAssertNil(store.problems[provider.id])
        let reopened = UsageStore(settings: SettingsStore(defaults: defaults), providers: [provider])
        XCTAssertTrue(reopened.visibleProviders.isEmpty)
        XCTAssertFalse(reopened.isRefreshing(provider.id))

        store.setProviderMode(.on, for: provider.id)
        XCTAssertTrue(store.isRefreshing(provider.id))
        XCTAssertFalse(store.retryProvider(provider.id))
        await requests.complete(1, with: .success(usage(measuredAt: .distantPast)))
        try await waitUntil { await requests.count == 3 }
        XCTAssertEqual(store.state(for: provider.id), .loading)
        let attempts = await requests.forced
        XCTAssertEqual(attempts, [false, true, true])

        let recovered = usage(measuredAt: Date())
        await requests.complete(2, with: .success(recovered))
        try await waitUntil { !store.isRefreshing(provider.id) }
        XCTAssertEqual(store.state(for: provider.id), .ready(recovered))
        XCTAssertEqual(SettingsStore(defaults: defaults).mode(for: provider.id), .on)

        XCTAssertTrue(store.retryProvider(provider.id))
        try await waitUntil { await requests.count == 4 }
        store.setProviderMode(.off, for: provider.id)
        await requests.complete(3, with: .failure(FixtureFailure()))
        try await waitUntil { !store.isRefreshing(provider.id) }
        XCTAssertEqual(store.state(for: provider.id), .loading)
        XCTAssertNil(store.problems[provider.id])
    }

    func testClaudeCodeRetryDoesNotInvokeItsOptionalCLIUpdater() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"oauthAccount":{"accountUuid":"synthetic"}}"#.utf8).write(to: url)
        let provider = ClaudeProvider(configURL: url, updatesEnabled: { true }, updater: ClaudeUsageUpdater {
            XCTFail("Provider Retry must only reread Claude Code's saved usage")
        })
        do {
            _ = try await provider.retryUsage()
            XCTFail("Expected missing usage in the synthetic Claude Code profile")
        } catch ClaudeError.usageUnavailable {}
    }

    @MainActor
    func testProblemRowFitsAndLabelsActionsInEnglishAndSpanish() throws {
        _ = NSApplication.shared
        let messageKey = "Claude API reporting requires an eligible Claude Console organization and key with reporting access."
        for (language, expectedLabels) in [
            ("en", ["Review Claude API settings", "Retry Claude API", "Pause Claude API", "Retrying Claude API…"]),
            ("es", ["Revisar la configuración de Claude API", "Reintentar con Claude API", "Pausar Claude API", "Reintentando con Claude API…"]),
        ] {
            let path = try XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            let message = bundle.localizedString(forKey: messageKey, value: nil, table: nil)
            if language == "es" { XCTAssertNotEqual(message, messageKey) }
            for isRefreshing in [false, true] {
                let row = ProviderProblemRow(
                    providerName: "Claude API", message: message, isRefreshing: isRefreshing,
                    review: {}, retry: {}, pause: {}, localize: { String(localized: $0, bundle: bundle) }
                )
                XCTAssertEqual(row.reviewLabel, expectedLabels[0])
                XCTAssertEqual(row.retryLabel, expectedLabels[isRefreshing ? 3 : 1])
                XCTAssertEqual(row.pauseLabel, expectedLabels[2])
                for width: CGFloat in [292, 332] {
                    let host = NSHostingView(rootView: row.frame(width: width, alignment: .leading))
                    let size = host.fittingSize
                    host.setFrameSize(size)
                    host.layoutSubtreeIfNeeded()
                    XCTAssertEqual(size.width, width, accuracy: 1)
                    XCTAssertGreaterThan(size.height, 30)
                    XCTAssertLessThan(size.height, 100)
                }
            }
        }
    }

    private func usage(measuredAt date: Date) -> ProviderUsage {
        ProviderUsage(planName: nil, windows: [UsageWindow(label: "Test quota", usedPercent: 42, resetsAt: nil)], asOf: date)
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "ProviderActionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    private func waitUntil(_ predicate: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !(await predicate()) {
            guard ContinuousClock.now < deadline else { throw FixtureFailure() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private struct ActionFixture: UsageProvider {
    let id: String
    let load: @Sendable (Bool) async throws -> ProviderUsage
    let displayName = "Fixture"
    let shortCode = "F"
    let isDetected = true

    func fetch() async throws -> ProviderUsage { try await load(false) }
    func fetch(forceRefresh: Bool) async throws -> ProviderUsage { try await load(forceRefresh) }
}

private struct FixtureFailure: LocalizedError {
    var errorDescription: String? { "fixture-private" }
}

private actor PendingUsage {
    private(set) var forced: [Bool] = []
    var count: Int { forced.count }
    private var pending: [Int: CheckedContinuation<ProviderUsage, Error>] = [:]

    func fetch(_ forceRefresh: Bool) async throws -> ProviderUsage {
        try await withCheckedThrowingContinuation { continuation in
            pending[forced.count] = continuation
            forced.append(forceRefresh)
        }
    }

    func complete(_ index: Int, with result: Result<ProviderUsage, Error>) {
        pending.removeValue(forKey: index)?.resume(with: result)
    }
}

private actor ReportingFixture {
    private var status: Int
    private(set) var requests = 0

    init(status: Int) { self.status = status }

    func allowReports() { status = 200 }

    func respond(to request: URLRequest) throws -> (Data, URLResponse) {
        requests += 1
        let body = status == 200 ? #"{"data":[],"has_more":false}"# : #"{"error":"fixture-private"}"#
        let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                                    httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), response)
    }
}

private final class ReportingClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date

    init(_ date: Date) { self.date = date }

    var now: Date { lock.withLock { date } }
    func advance(by interval: TimeInterval) { lock.withLock { date.addTimeInterval(interval) } }
}
