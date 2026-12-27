import XCTest
@testable import AgentMeter

final class CodexProviderTimestampTests: XCTestCase {
    private let measuredAt = Date(timeIntervalSince1970: 1_800_000_000)
    private let reading = CodexAccountReading(
        email: "alex@example.com",
        planType: "pro",
        rateLimits: CodexRateLimits(
            primary: CodexWindow(usedPercent: 42, windowMinutes: 300, resetsAt: nil),
            secondary: nil, limitId: nil, planType: nil, credits: nil
        )
    )

    @MainActor
    func testFreshAndCachedReadingKeepMeasurementTimeInSnapshotForBothProfiles() async throws {
        let root = fixtureRoot()
        let logReader = CodexUsageReader(sessionsRoot: root)
        let cache = CodexAccountCache()
        let extra = CodexAccountConfig(label: "Synthetic", codexHomePath: root.path)
        let providers = [CodexProvider(), CodexProvider(accountConfig: extra)]
        let generatedAt = measuredAt.addingTimeInterval(60)
        var inputs: [StatusSnapshotWriter.ProviderInput] = []

        for provider in providers {
            let fresh = try await provider.fetch(now: measuredAt, cache: cache, logReader: logReader) { _ in
                self.reading
            }
            XCTAssertEqual(fresh.asOf, measuredAt)
            XCTAssertEqual(fresh.codexAccountIdentity?.observedAt, measuredAt)
            let cached = try await provider.fetch(
                now: generatedAt, cache: cache, logReader: logReader, readAccount: unexpectedPoll
            )
            XCTAssertEqual(cached.asOf, measuredAt, provider.id)
            XCTAssertEqual(cached.codexAccountIdentity?.observedAt, measuredAt)
            XCTAssertEqual(cached.windows.first?.usedPercent, 42)
            inputs.append(.init(id: provider.id, displayName: provider.displayName, state: .ready(cached)))
        }

        let snapshot = StatusSnapshotWriter.makeSnapshot(
            providers: inputs, appVersion: "test", generatedAt: generatedAt
        )
        XCTAssertEqual(snapshot.generatedAt, generatedAt)
        XCTAssertEqual(snapshot.providers.map(\.id), providers.map(\.id))
        for row in snapshot.providers {
            XCTAssertEqual(row.asOf, measuredAt, row.id)
        }
    }

    @MainActor
    func testCacheDoesNotReportAFutureMeasurementAfterClockCorrection() async throws {
        let cache = CodexAccountCache()
        let provider = CodexProvider()
        let reader = CodexUsageReader(sessionsRoot: fixtureRoot())
        _ = try await provider.fetch(now: measuredAt, cache: cache, logReader: reader) { _ in self.reading }
        let corrected = measuredAt.addingTimeInterval(-60)
        let usage = try await provider.fetch(now: corrected, cache: cache, logReader: reader) { _ in self.reading }
        XCTAssertEqual(usage.asOf, corrected)
        XCTAssertEqual(usage.codexAccountIdentity?.observedAt, corrected)
    }

    @MainActor
    func testNewerPrimarySessionKeepsItsOwnTimestamp() async throws {
        let root = fixtureRoot()
        let day = root.appendingPathComponent("2027/01/15")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let sessionTime = measuredAt.addingTimeInterval(30)
        let timestamp = ISO8601DateFormatter().string(from: sessionTime)
        let line = #"{"timestamp":"\#(timestamp)","rate_limits":{"primary":{"used_percent":23,"window_minutes":300}}}"#
        try Data(line.utf8).write(to: day.appendingPathComponent("rollout-synthetic.jsonl"))

        let provider = CodexProvider()
        let cache = CodexAccountCache()
        let logReader = CodexUsageReader(sessionsRoot: root)
        let fresh = try await provider.fetch(now: measuredAt, cache: cache, logReader: logReader) { _ in
            self.reading
        }
        XCTAssertEqual(fresh.asOf, sessionTime)
        XCTAssertEqual(fresh.codexAccountIdentity?.observedAt, measuredAt)
        XCTAssertEqual(fresh.windows.first?.usedPercent, 23)

        let generatedAt = measuredAt.addingTimeInterval(60)
        let cached = try await provider.fetch(
            now: generatedAt, cache: cache, logReader: logReader, readAccount: unexpectedPoll
        )
        XCTAssertEqual(cached.asOf, sessionTime)
        XCTAssertEqual(cached.codexAccountIdentity?.observedAt, measuredAt)
        XCTAssertEqual(cached.windows.first?.usedPercent, 23)
        let snapshot = StatusSnapshotWriter.makeSnapshot(
            providers: [.init(id: provider.id, displayName: provider.displayName, state: .ready(cached))],
            appVersion: "test", generatedAt: generatedAt
        )
        XCTAssertEqual(snapshot.generatedAt, generatedAt)
        XCTAssertEqual(snapshot.providers.first?.asOf, sessionTime)

        let nextPoll = measuredAt.addingTimeInterval(300)
        let refreshed = try await provider.fetch(now: nextPoll, cache: cache, logReader: logReader) { _ in
            self.reading
        }
        XCTAssertEqual(refreshed.asOf, nextPoll)
        XCTAssertEqual(refreshed.codexAccountIdentity?.observedAt, nextPoll)
        XCTAssertEqual(refreshed.windows.first?.usedPercent, 42)

        let expired = nextPoll.addingTimeInterval(CodexAppServerClient.pollInterval)
        let fallback = try await provider.fetch(now: expired, cache: cache, logReader: logReader) { _ in
            throw CodexAppServerError.notSignedIn
        }
        XCTAssertEqual(fallback.asOf, sessionTime)
        XCTAssertNil(fallback.codexAccountIdentity)
        XCTAssertNil(cache.lastEmail(for: provider.id))
    }

    private func fixtureRoot() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
        }
        return root
    }

    private func unexpectedPoll(_ home: URL) async throws -> CodexAccountReading {
        XCTFail("Cache hit unexpectedly polled the app-server")
        throw CodexAppServerError.codexNotFound
    }
}
