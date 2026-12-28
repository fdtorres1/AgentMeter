import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class RoutingDashboardTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_767_268_800)
    private let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/coordinator")
    private var directory: URL!
    private var file: URL { directory.appendingPathComponent("routes.json") }
    private var snapshot: URL { directory.appendingPathComponent("status.json") }
    private var ledger: URL { directory.appendingPathComponent("ledger") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try RoutingPreferences.examplePreferences.write(to: file)
        try Data(contentsOf: fixtures.appendingPathComponent("status.json")).write(to: snapshot)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    private func check(_ session: RoutingSession, enabled: Bool = true, policy: WorkloadPolicy = .init(),
                       offset: TimeInterval = 0) async -> RoutingSession {
        await session.checked(enabled: enabled, policy: policy, snapshotURL: snapshot, ledgerDirectory: ledger,
                              now: { self.now.addingTimeInterval(offset) })
    }

    private func start(enabled: Bool = true, policy: WorkloadPolicy = .init()) async -> RoutingSession {
        var session = RoutingSession()
        session.choose(file)
        return await check(session, enabled: enabled, policy: policy)
    }

    func testExpiryAndNewEvidenceWithoutChangingInputs() async throws {
        let original = try Data(contentsOf: snapshot)
        var session = await start()
        let deadline = now.addingTimeInterval(240)
        XCTAssertEqual(session.advice?.expires, deadline)
        XCTAssertEqual(session.advice?.rows.first?.suggested?.limiting?.remainingPercent, 60)
        session.expire(at: deadline.addingTimeInterval(-0.001))
        let late = session
        XCTAssertNotNil(session.advice)
        session.expire(at: deadline)
        session.accept(late, at: deadline)
        XCTAssertNil(session.advice)
        XCTAssertEqual(session.problem, .expired)
        session = await check(session, offset: 240)
        XCTAssertNil(session.advice?.rows.first?.suggested)
        XCTAssertEqual(session.advice?.rows.first?.blocked.first?.blocker, "unverified_identity")
        session = await check(session, offset: 300)
        XCTAssertEqual(session.advice?.rows.first?.blocked.first?.blocker, "stale_observation")
        XCTAssertEqual(try Data(contentsOf: snapshot), original)
        XCTAssertEqual(try Data(contentsOf: file), RoutingPreferences.examplePreferences)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted(), ["routes.json", "status.json"])
        var next = try StatusJSON.decode(original)
        let later = now.addingTimeInterval(300)
        next.generatedAt = later
        next.providers[0].asOf = later
        next.providers[0].codexIdentity = .init(groupId: "codex", observedAt: later, expiresAt: later.addingTimeInterval(150))
        next.providers[0].windows[0].usedPercent = 93
        try StatusJSON.encode(next).write(to: snapshot)
        session = await check(session, offset: 300)
        let blocked = try XCTUnwrap(session.advice?.rows.first?.blocked.first)
        XCTAssertEqual(blocked.blocker, "below_reserve")
        XCTAssertEqual(blocked.retry?.recheckAfter, next.providers[0].windows[0].resetsAt)
        next.providers[0].windows[0].usedPercent = 20
        try StatusJSON.encode(next).write(to: snapshot)
        session = await check(session, offset: 300)
        XCTAssertEqual(session.advice?.rows.first?.suggested?.limiting?.remainingPercent, 80)
    }

    func testFileSwitchEditsAndChangedFileSuppressAdvice() async throws {
        let original = await start()
        var session = original
        let custom = String(decoding: RoutingPreferences.examplePreferences, as: UTF8.self)
            .replacingOccurrences(of: "coding", with: "custom-1")
        let other = directory.appendingPathComponent("other.json")
        try Data(custom.utf8).write(to: other)
        session.choose(other)
        session.accept(original, at: now)
        XCTAssertNil(session.menu)
        XCTAssertNil(session.advice)
        session = await check(session)
        XCTAssertEqual(session.jobs.first?.task, "custom-1")
        let beforeEdit = session
        session.edit([RoutingJob(task: "custom-1"), RoutingJob(task: "review", priority: 5)])
        session.accept(beforeEdit, at: now)
        XCTAssertNil(session.advice)
        session = await check(session)
        XCTAssertEqual(session.advice?.rows.last?.suggested?.id, "build")
        XCTAssertNil(session.advice?.rows.first?.suggested)
        session.edit(Array(repeating: RoutingJob(task: "research"), count: 9))
        XCTAssertEqual(session.jobs.count, 2)
        try RoutingPreferences.examplePreferences.write(to: other, options: .atomic)
        session = await check(session)
        XCTAssertEqual(session.problem, .changed)
        XCTAssertNil(session.advice)
        session.choose(other)
        session = await check(session)
        XCTAssertEqual(session.jobs.map(\.task), ["coding"])
        try FileManager.default.removeItem(at: other)
        session = await check(session)
        XCTAssertEqual(session.problem, .preferences)
        XCTAssertNil(session.advice)
        for contents in [Data("{}".utf8), Data(repeating: 32, count: RoutingPreferences.maxInputBytes + 1)] {
            try contents.write(to: other)
            session.choose(other)
            session = await check(session)
            XCTAssertEqual(session.problem, .preferences)
            XCTAssertNil(session.menu)
        }
    }

    func testMissingDisabledInvalidAndInaccessibleStates() async throws {
        var session = RoutingSession()
        session = await check(session)
        XCTAssertNil(session.file)
        XCTAssertNil(session.advice)
        try FileManager.default.removeItem(at: snapshot)
        session = await start(enabled: false)
        XCTAssertEqual(session.problem, .disabled)
        XCTAssertNotNil(session.menu)
        session = await check(session)
        XCTAssertEqual(session.problem, .missingSnapshot)
        try Data("{}".utf8).write(to: snapshot)
        session = await check(session)
        XCTAssertEqual(session.problem, .invalidSnapshot)
        try Data(contentsOf: fixtures.appendingPathComponent("status.json")).write(to: snapshot)
        try Data().write(to: ledger)
        session = await check(session)
        XCTAssertEqual(session.problem, .reservations)
        XCTAssertNil(session.advice)
        try FileManager.default.removeItem(at: ledger)
        session = await check(session)
        XCTAssertNotNil(session.advice)
        session = await check(session, enabled: false)
        XCTAssertNil(session.advice)
        XCTAssertEqual(session.problem, .disabled)
    }

    func testTotalCapWeeklyLimitAndPreferredAlternatives() async throws {
        var status = try StatusJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("status-total-limit.json")))
        try StatusJSON.encode(status).write(to: snapshot)
        var session = await start()
        XCTAssertEqual(session.problem, .policyChanged)
        let policy = try XCTUnwrap(status.planningPolicy)
        session.edit([RoutingJob(task: "coding", priority: 1), RoutingJob(task: "research", priority: 2)])
        session = await check(session, policy: policy)
        let advice = try XCTUnwrap(session.advice)
        XCTAssertEqual(advice.policy.maxConcurrentTotal, 1)
        XCTAssertEqual(advice.rows[0].blocked.first?.blocker, "total_slots_full")
        XCTAssertEqual(advice.rows[0].blocked.first?.retry?.actions, [.waitForSlot])
        XCTAssertEqual(advice.rows[1].suggested?.id, "research")
        XCTAssertEqual(advice.rows[1].suggested?.limiting?.window, "weekly")
        XCTAssertEqual(advice.rows[1].suggested?.limiting?.resetsAt, now.addingTimeInterval(259_200))
        XCTAssertEqual(advice.rows[1].alternatives.map(\.id), ["build"])
        let replacement = try XCTUnwrap(advice.rows[1].alternatives.first)
        XCTAssertTrue(RoutingCopy().details(replacement, policy: policy, alternative: true).contains("replace"))
        status.providers[0].windows[0].resetsAt = now.addingTimeInterval(180)
        try StatusJSON.encode(status).write(to: snapshot)
        session = await check(session, policy: policy)
        XCTAssertEqual(session.advice?.rows[1].suggested?.id, "build")
        XCTAssertEqual(session.advice?.expires, now.addingTimeInterval(180))
        status.planningPolicy?.prioritizeExpiringQuota = false
        try StatusJSON.encode(status).write(to: snapshot)
        session = await check(session, policy: try XCTUnwrap(status.planningPolicy))
        XCTAssertEqual(session.advice?.rows[1].suggested?.id, "research")
    }

    func testSharedAliasHoldCountsOnceAndStaysReadOnly() async throws {
        var status = try StatusJSON.decode(Data(contentsOf: snapshot))
        var alias = status.providers[0]
        alias.id = "codex:11111111-1111-4111-8111-111111111111"
        status.providers.append(alias)
        try StatusJSON.encode(status).write(to: snapshot)
        let prefs = String(decoding: RoutingPreferences.examplePreferences, as: UTF8.self)
            .replacingOccurrences(of: "\"codex\"", with: "\"\(alias.id)\"")
        try Data(prefs.utf8).write(to: file)
        // Seed one synthetic hold on the primary, then preview through the alias.
        let store = ReservationLedger(directory: ledger, clock: { self.now })
        let report = RecommendationEngine.evaluate(status, at: now)
        let plan = try WorkloadPlanner.plan(request: Data(contentsOf: fixtures.appendingPathComponent("request.json")),
                                            report: report)
        let decision = try XCTUnwrap(plan.decisions.first { $0.decision == "recommend" })
        let claim = ReservationClaim(decision: decision, providerId: "codex", pool: "shared")
        let holds = try store.reserve { _, _ in ReservationProposal(report: report, policy: .init(), claims: [claim]) }
        XCTAssertEqual(holds.count, 1)
        let data = ledger.appendingPathComponent("reservations.json")
        let before = try Data(contentsOf: data)
        var session = await start()
        XCTAssertEqual(session.advice?.reserved, 1)
        let blocked = try XCTUnwrap(session.advice?.rows.first?.blocked.first)
        XCTAssertTrue(blocked.shared)
        XCTAssertEqual(blocked.held, 1)
        XCTAssertEqual(blocked.blocker, "pool_slots_full")
        session = await check(session, offset: 250)
        XCTAssertNil(session.advice)
        XCTAssertEqual(session.problem, .heldEvidence)
        XCTAssertEqual(try Data(contentsOf: data), before)
        XCTAssertEqual(try store.reservations(), holds)
    }

    func testPaidHoldOutsideRouteListLimitsAdviceAndCountsAgainstTotal() throws {
        var status = try StatusJSON.decode(Data(contentsOf: snapshot))
        status.planningPolicy = WorkloadPolicy(maxConcurrentTotal: 1)
        status.providers.append(ProviderStatus(
            id: "openrouter", displayName: "private", state: "ready",
            balance: .init(amount: 25, currency: "$", kind: "remaining", unit: "USD", scope: "account"),
            asOf: now.addingTimeInterval(-290)
        ))
        let hold = try StatusJSON.makeDecoder().decode(ReservationRecord.self, from: Data("""
        {"id":"11111111-1111-4111-8111-111111111111","jobId":"held","providerId":"openrouter",
         "pool":"wallet","poolKey":"openrouter/wallet","funding":"metered",
         "reservedAt":"2026-01-01T11:55:00Z","validUntil":"2026-01-01T11:58:00Z",
         "maxConcurrentPerPool":1,"maxCostUSD":1.25,"maxSpendUSD":2}
        """.utf8))
        let preferences = try T3PreferencesFile.read(file)
        let evaluation = try CoordinatorPlanning.previewIncluded(
            queue: RoutingJob.encode([RoutingJob(task: "coding")], prefix: "j"), preferences: preferences,
            snapshot: status, active: [hold], now: { now }
        )
        let advice = try RoutingAdvice(evaluation, menu: RoutingPreferences.Menu(preferences))
        XCTAssertEqual(advice.expires, now.addingTimeInterval(10))
        XCTAssertEqual(advice.reserved, 1)
        XCTAssertEqual(advice.committedUSD, 1.25)
        XCTAssertEqual(advice.rows.first?.blocked.first?.blocker, "total_slots_full")
        XCTAssertFalse(advice.policy.allowMetered)
    }

    func testWalletStaysBlockedEvenWithLocalPaidOptIn() async throws {
        let policy = WorkloadPolicy(allowMetered: true, maxSpendUSD: 10)
        let wallet = ProviderStatus(id: "openrouter", displayName: "private", state: "ready",
                                    balance: .init(amount: 25, currency: "$", kind: "remaining", unit: "USD",
                                                   scope: "account"), asOf: now)
        let status = StatusSnapshot(generatedAt: now, appVersion: "test", providers: [wallet], planningPolicy: policy)
        try StatusJSON.encode(status).write(to: snapshot)
        let prefs = Data("""
        {"preferencesVersion":1,"routes":[{"routeId":"paid","providerId":"openrouter","pool":"wallet",
        "instanceId":"worker","model":"vendor/model"}],"tasks":[{"taskType":"classify","eligibleRouteIds":["paid"]}]}
        """.utf8)
        try prefs.write(to: file)
        let session = await start(policy: policy)
        let advice = try XCTUnwrap(session.advice)
        XCTAssertFalse(advice.policy.allowMetered)
        XCTAssertNil(advice.rows[0].suggested)
        let option = try XCTUnwrap(advice.rows[0].blocked.first)
        XCTAssertEqual(option.blocker, "metered_disabled")
        XCTAssertTrue(RoutingCopy().details(option, policy: policy).contains("Wallet"))
        let request = Data("""
        {"queueVersion":1,"policy":{"allowMetered":true,"maxSpendUSD":5},"jobs":[
        {"jobId":"j1","taskType":"classify","priority":1,"maxCostUSD":1}],"inFlight":[]}
        """.utf8)
        XCTAssertThrowsError(try CoordinatorPlanning.previewIncluded(queue: request, preferences: prefs,
                                                                     snapshot: status, active: [], now: { now }))
    }

    @MainActor
    private func accessibleText(_ element: NSObject, depth: Int = 0) -> [String] {
        guard depth < 22 else { return [] }
        func read(_ key: String) -> Any? {
            element.responds(to: NSSelectorFromString(key)) ? element.value(forKey: key) : nil
        }
        let labels = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityValueDescription"]
            .compactMap { key -> String? in
                let value = read(key)
                return value as? String ?? (value as? NSAttributedString)?.string
            }
        let children = read("accessibilityChildren") as? [NSObject] ?? []
        return labels + children.flatMap { accessibleText($0, depth: depth + 1) }
    }

    @MainActor
    func testNativeLocalizedLayoutsAndAccessibility() async throws {
        _ = NSApplication.shared
        var status = try StatusJSON.decode(Data(contentsOf: fixtures.appendingPathComponent("status-total-limit.json")))
        status.providers[0].displayName = "private-profile"
        status.providers[0].accountEmail = "private@example.invalid"
        status.providers[0].error = "private-error"
        try StatusJSON.encode(status).write(to: snapshot)
        let policy = try XCTUnwrap(status.planningPolicy)
        var session = await start(policy: policy)
        session.edit([RoutingJob(task: "research", priority: 3), RoutingJob(task: "coding")])
        session = await check(session, policy: policy)
        for language in ["en", "es"] {
            let bundle = try XCTUnwrap(Bundle(path: XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"))))
            let locale = Locale(identifier: language == "en" ? "en_US" : "es_ES")
            let copy = RoutingCopy(localize: { String(localized: $0, bundle: bundle) }, locale: locale)
            for (name, state, width) in [("setup", RoutingSession(), 360), ("queue", session, 640), ("narrow", session, 360)] {
                let panel = RoutingPanel(session: .constant(state), enabled: name != "setup", copy: copy)
                // Host the entire scroll document to inspect controls below the fold too.
                let host = NSHostingView(rootView: panel.content.frame(width: CGFloat(width))
                    .background(Color(nsColor: .windowBackgroundColor))
                    .environment(\.locale, locale).environment(\.accessibilityEnabled, true))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                                      styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.contentView = host
                defer { window.close() }
                for _ in 0..<5 {
                    host.setFrameSize(host.fittingSize)
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(25))
                }
                XCTAssertEqual(host.frame.width, CGFloat(width), accuracy: 1)
                XCTAssertLessThan(host.frame.height, name == "setup" ? 430 : 950)
                let labels = accessibleText(host)
                XCTAssertTrue(labels.contains(copy.localize("Open Preferences…")), "\(labels)")
                XCTAssertTrue(labels.contains(copy.localize("Set Up T3 Routing…")), "\(labels)")
                XCTAssertFalse(labels.joined().contains("private"))
                if name != "setup" {
                    XCTAssertTrue(labels.contains(copy.localize("Suggested") + " · demo-antigravity · gemini-demo-research-model"), "\(labels)")
                    XCTAssertTrue(labels.contains(copy.localize("Deferred") + " · demo-codex · demo-coding-model"), "\(labels)")
                    XCTAssertTrue(labels.contains(String(format: copy.localize("Remove task %d"), 2)), "\(labels)")
                    for (index, job) in state.jobs.enumerated() {
                        let title = String(format: copy.localize("Priority for task %d"), index + 1)
                        XCTAssertTrue(labels.contains(title), "\(labels)")
                        XCTAssertTrue(labels.contains(String(job.priority)), "\(labels)")
                    }
                    XCTAssertTrue(labels.joined().contains(copy.localize("Weekly limit")), "\(labels)")
                }
                if let path = ProcessInfo.processInfo.environment["AGENTMETER_122_RENDER_DIR"], path.hasPrefix("/") {
                    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                    let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    try png.write(to: URL(fileURLWithPath: path).appendingPathComponent("routing-\(language)-\(name).png"))
                }
            }
        }
    }
}
