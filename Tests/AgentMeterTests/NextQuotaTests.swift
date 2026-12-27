import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class NextQuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)
    private let extra = "codex:00000000-0000-0000-0000-000000000001"

    func testRanksByDeadlineWithStableTiesAndKeepsIndependentPools() throws {
        let sources = [
            source("codex", [window(6, reset: 600)], signIn: "fixture@example.test"),
            source("claude", pair(12, 88, reset: 600) + [window(100, .weekly, reset: 300, pool: .opus)]),
            source("antigravity", pair(35, 45, reset: 240, pool: .thirdParty)
                   + pair(25, 10, reset: 300, pool: .gemini)),
        ]
        let ranked = NextQuota.rank(sources, at: now).choices
        XCTAssertEqual(ranked.map(\.id), ["antigravity/thirdParty", "antigravity/gemini", "claude/shared", "codex/shared"])
        XCTAssertEqual(NextQuota.rank(Array(sources.reversed()), at: now).choices.map(\.id), ranked.map(\.id))
        let claude = try XCTUnwrap(ranked.first { $0.reading.providerID == "claude" })
        XCTAssertEqual(claude.name, "Claude · Excluding Opus")
        XCTAssertEqual(claude.reading.first.headroom, "88% left")
        XCTAssertEqual(claude.overlap(), "Weekly limit is tighter, 12% left")
        XCTAssertTrue(claude.spokenValue(at: now).contains("10 minutes"))
        XCTAssertTrue(claude.spokenValue(at: now).contains("5-hour limit"))

        let sameDeadline = source("claude", [window(50, .weekly, reset: 600), window(40, reset: 600)])
        let same = try XCTUnwrap(NextQuota.rank([sameDeadline], at: now).choices.first)
        XCTAssertEqual(same.reading.first.window, .short)
        XCTAssertEqual(same.reading.later?.window, .weekly)
    }

    func testExcludesIneligibleReadingsAndBlocksOnlyTheExhaustedPool() throws {
        let valid = pair(10, 20)
        let short = valid[0]
        let balance = ProviderUsage(planName: nil, windows: [], asOf: now,
                                    balance: BalanceInfo(remaining: 100, used: nil, currencySymbol: "$", kind: .remaining))
        let ready = try XCTUnwrap(source("claude", valid).state.usage)
        let stale = NextQuota.Source(id: "claude", name: "Claude", state: .stale(ready, error: "Fixture", since: now))
        let cases = [
            stale,
            NextQuota.Source(id: "claude", name: "Claude", state: .loading),
            NextQuota.Source(id: "claude", name: "Claude", state: .error("Fixture")),
            NextQuota.Source(id: "codex", name: "Codex", state: .ready(balance)),
            NextQuota.Source(id: "codex", name: "Codex", state: .ready(.init(planName: nil, windows: valid, asOf: nil))),
            source("claude", valid, measured: -300), source("claude", valid, measured: 1),
            source("claude", [short]), source("claude", [short, short]),
            source("claude", pair(10, 100)), source("claude", pair(100, 10)),
            source("claude", pair(10, .nan)), source("claude", pair(10, 101)),
            source("claude", pair(-1, 10)), source("claude", pair(50, 50, reset: 0)),
            source("claude", pair(50, 50, reset: 18_006)),
            source("claude", [short, window(10, .weekly, reset: nil)]),
            source("cursor", valid), source("gemini", valid), source("claude-api", valid),
        ]
        for (index, example) in cases.enumerated() {
            XCTAssertTrue(NextQuota.rank([example], at: now).choices.isEmpty, "Fixture \(index)")
        }
        let antigravity = source("antigravity", pair(10, 100, pool: .gemini) + pair(50, 50, pool: .thirdParty))
        XCTAssertEqual(NextQuota.rank([antigravity], at: now).choices.map(\.reading.pool), [.thirdParty])
    }

    func testGroupsRecentlyVerifiedProfilesBeforeCheckingAllowances() throws {
        let older = source("codex", pair(10, 20, reset: 60), measured: -10, signIn: "Case@example.test")
        let newer = source(extra, pair(40, 80, reset: 900), measured: -5, signIn: "case@EXAMPLE.test")
        let ranked = NextQuota.rank([older, newer], at: now)
        XCTAssertTrue(ranked.groupedCodexProfiles)
        let choice = try XCTUnwrap(ranked.choices.first)
        XCTAssertEqual(ranked.choices.count, 1)
        XCTAssertEqual(choice.reading.providerID, extra)
        XCTAssertEqual(choice.reading.first.headroom, "60% left")
        XCTAssertFalse(choice.pinTitle(at: now).contains("@"))
        XCTAssertFalse(choice.pinAccessibilityDescription(at: now).contains("@"))
        XCTAssertTrue(choice.pinAccessibilityDescription(at: now).contains("15 minutes"))

        for newerWindows in [pair(40, 100), [], [window(40), window(20, .weekly, reset: nil)]] {
            let blocked = source(extra, newerWindows, measured: -5, signIn: "case@example.test")
            let result = NextQuota.rank([older, blocked], at: now)
            XCTAssertTrue(result.groupedCodexProfiles)
            XCTAssertTrue(result.choices.isEmpty)
        }
    }

    func testConflictingSimultaneousReadingsAndIdentityExpiry() {
        let windows = pair(10, 20)
        let primary = source("codex", windows, signIn: "same@example.test")
        let extraSame = source(extra, windows, signIn: "same@example.test")
        let extraConflict = source(extra, pair(30, 40), signIn: "same@example.test")
        XCTAssertEqual(NextQuota.rank([extraSame, primary], at: now).choices.map(\.reading.providerID), ["codex"])
        XCTAssertTrue(NextQuota.rank([extraConflict, primary], at: now).choices.isEmpty)

        let extraExpiring = source(extra, windows, signIn: "same@example.test", identityAge: 290)
        let inputs = [extraExpiring, primary]
        XCTAssertTrue(NextQuota.rank(inputs, at: now).groupedCodexProfiles)
        XCTAssertTrue(NextQuota.updateDates(inputs, at: now).contains(now.addingTimeInterval(10)))
        let afterExpiry = now.addingTimeInterval(10)
        XCTAssertEqual(extraExpiring.readings(at: afterExpiry).count, 1)
        XCTAssertFalse(NextQuota.rank(inputs, at: afterExpiry).groupedCodexProfiles)
        XCTAssertEqual(NextQuota.rank(inputs, at: afterExpiry).choices.map(\.reading.providerID), ["codex"])
        let futureIdentity = source(extra, windows, signIn: "same@example.test", identityAge: -1)
        for unverified in [futureIdentity, source(extra, windows)] {
            XCTAssertFalse(NextQuota.rank([unverified, primary], at: now).groupedCodexProfiles)
            XCTAssertEqual(NextQuota.rank([unverified, primary], at: now).choices.map(\.reading.providerID), ["codex"])
        }
        let distinct = source(extra, windows, signIn: "other@example.test")
        XCTAssertEqual(NextQuota.rank([distinct, primary], at: now).choices.count, 2)
    }

    func testMeterAndRecommendationAgreeAcrossMinuteBoundaries() throws {
        for seconds in [1199.9, 60.1, 60, 59.9, 0.1] {
            let windows = pair(20, 40, reset: seconds)
            let start = windows[0].meterStart(at: now)
            XCTAssertLessThanOrEqual(start, now)
            XCTAssertGreaterThan(start, now.addingTimeInterval(-UsageWindow.meterInterval))
            let ticks = try XCTUnwrap(windows[0].resetsAt).timeIntervalSince(start) / UsageWindow.meterInterval
            XCTAssertEqual(ticks, ticks.rounded(), accuracy: 0.00001)
            let ranked = NextQuota.rank([source("claude", windows)], at: now)
            let choice = try XCTUnwrap(ranked.choices.first)
            let duration = choice.timeToReset(at: now)
            XCTAssertEqual(windows[0].resetDescription(style: .relative, now: now), L("resets in \(duration)"))
            XCTAssertTrue(choice.firstLimit(at: now).contains(duration))
            if seconds < 60 {
                XCTAssertEqual(duration, L("<1m"))
                XCTAssertEqual(choice.timeToReset(at: now, spoken: true), L("less than a minute"))
            }
        }
    }

    func testTimelineSchedulesCountdownAndExactEligibilityBoundaries() throws {
        let early = source("claude", pair(10, 20, reset: 150))
        let later = source("antigravity", pair(20, 30, reset: 302, pool: .gemini), measured: -60)
        let inputs = [early, later]
        let timeline = NextQuota.updateDates(inputs, at: now).map { $0.timeIntervalSince(now) }
        XCTAssertEqual(timeline, [0, 2, 30, 62, 90, 122, 150, 182, 240])
        XCTAssertEqual(NextQuota.rank(inputs, at: now.addingTimeInterval(150)).choices.map(\.reading.providerID), ["antigravity"])
        XCTAssertTrue(NextQuota.rank(inputs, at: now.addingTimeInterval(240)).choices.isEmpty)
        XCTAssertTrue(NextQuota.rank(inputs, at: now.addingTimeInterval(900)).choices.isEmpty)
        XCTAssertTrue(NextQuota.rank(inputs, at: now.addingTimeInterval(-61)).choices.isEmpty)
    }

    @MainActor
    func testClosedTitleOptionDefaultsOffAndPersistsIndependentlyOfStyle() {
        let suite = "NextQuotaTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        XCTAssertFalse(settings.showNextReset)
        settings.showNextReset = true
        settings.menuBarStyle = .icon
        let restored = SettingsStore(defaults: defaults)
        XCTAssertTrue(restored.showNextReset)
        XCTAssertEqual(restored.menuBarStyle, .icon)
    }

    @MainActor
    func testNarrowNativeTextWrapsInEnglishAndSpanish() throws {
        _ = NSApplication.shared
        for language in ["en", "es"] {
            let path = try XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            func localized(_ key: String) -> String {
                bundle.localizedString(forKey: key, value: nil, table: nil)
            }
            if language == "es" { XCTAssertEqual(localized("What to use next"), "Qué usar ahora") }
            let limit = String(format: localized("%@ · %@ · resets in %@"),
                               localized("5h limit"), localized("under 1% left"), "24 min")
            let overlap = String(format: localized("%@ is tighter, %@"),
                                 localized("Weekly limit"), localized("under 1% left"))
            let summary = VStack(alignment: .leading, spacing: 6) {
                Text(localized("What to use next")).font(.headline)
                NextQuotaRow(name: "Codex — \(localized("Profile")) · North America research and development team",
                             limit: limit,
                             overlap: overlap, spokenValue: "\(limit). \(overlap)")
                Text(localized("Codex profiles with the same recent sign-in are grouped."))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
            let menu = NSHostingView(rootView: summary.frame(width: 292, alignment: .leading))
            let details = NSHostingView(rootView: summary.frame(width: 332, alignment: .leading))
            let wide = NSHostingView(rootView: summary.frame(width: 800, alignment: .leading))
            XCTAssertEqual(menu.fittingSize.width, 292, accuracy: 1)
            XCTAssertEqual(details.fittingSize.width, 332, accuracy: 1)
            XCTAssertGreaterThan(menu.fittingSize.height, wide.fittingSize.height)
            XCTAssertLessThan(menu.fittingSize.height, 130)
            XCTAssertLessThanOrEqual(details.fittingSize.height, menu.fittingSize.height)
        }
    }

    @MainActor
    func testResetAndContextPinsShareTheTitleAndRespectVisibility() async throws {
        _ = NSApplication.shared
        let suite = "NextQuotaPins.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let sessions = SessionContextStore(settings: settings, pollInterval: nil)
        defer { sessions.stop() }
        let sources = [source("claude", pair(14, 42, reset: 900)),
                       source("antigravity", pair(21, 23, reset: 240, pool: .gemini))]
        let providers = sources.map { PinReading(source: $0) }
        let store = UsageStore(settings: settings, providers: providers)
        let menu = MenuBarLabel(store: store, settings: settings, sessionStore: sessions)
        for _ in 0..<150 {
            if sources.allSatisfy({ store.state(for: $0.id).usage != nil }) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(menu.nextReset(at: now))
        settings.showNextReset = true
        settings.setShowsInMenuBar(true, for: "antigravity")
        settings.setShowsInMenuBar(true, for: "claude")
        XCTAssertEqual(menu.nextReset(at: now)?.reading.providerID, "antigravity")
        settings.setShowsInMenuBar(false, for: "antigravity")
        let reset = try XCTUnwrap(menu.nextReset(at: now))
        XCTAssertEqual(reset.reading.providerID, "claude")
        let context = menu.sessionPin(now: now)
        let image = menu.image(pin: context, reset: reset, now: now)
        let spoken = try XCTUnwrap(image.accessibilityDescription)
        XCTAssertTrue(spoken.contains(context.accessibilityDescription))
        XCTAssertTrue(spoken.contains(reset.pinAccessibilityDescription(at: now)))
        XCTAssertFalse(spoken.contains("example.test"))
        XCTAssertLessThanOrEqual(image.size.height, 22)
        XCTAssertLessThan(image.size.width, 260)
        XCTAssertNil(menu.nextReset(at: now.addingTimeInterval(300)))
        settings.menuBarStyle = .icon
        XCTAssertNil(menu.nextReset(at: now))
        settings.menuBarStyle = .compact
        settings.setShowsInMenuBar(false, for: "claude")
        XCTAssertNil(menu.nextReset(at: now))
    }

    private struct PinReading: UsageProvider {
        let source: NextQuota.Source
        var id: String { source.id }
        let displayName = "name@example.test"
        let shortCode = "Fx"
        let isDetected = true
        func fetch() async throws -> ProviderUsage { try XCTUnwrap(source.state.usage) }
    }

    private func window(_ used: Double, _ kind: ResetGuidance.Window = .short,
                        reset: TimeInterval? = 1_440, pool: UsageWindow.Pool = .shared) -> UsageWindow {
        UsageWindow(label: "Fixture", usedPercent: used, resetsAt: reset.map(now.addingTimeInterval),
                    windowDuration: TimeInterval(kind.rawValue), pool: pool)
    }

    private func pair(_ short: Double, _ weekly: Double, reset: TimeInterval = 1_440,
                      pool: UsageWindow.Pool = .shared) -> [UsageWindow] {
        [window(short, reset: reset, pool: pool), window(weekly, .weekly, reset: 60_000, pool: pool)]
    }

    private func source(_ id: String, _ windows: [UsageWindow], measured: TimeInterval = 0,
                        signIn: String? = nil, identityAge: TimeInterval = 5) -> NextQuota.Source {
        var usage = ProviderUsage(planName: nil, windows: windows, asOf: now.addingTimeInterval(measured))
        usage.codexAccountIdentity = CodexAccountIdentity(email: signIn, observedAt: now.addingTimeInterval(-identityAge))
        let names = ["claude": "Claude", "codex": "Codex", "antigravity": "Antigravity", extra: "Codex — fixture@example.test"]
        return NextQuota.Source(id: id, name: names[id] ?? id, state: .ready(usage))
    }
}
