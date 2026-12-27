import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class CodexDuplicateProfilesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testMatchesOnlyEmailAndKeepsGroupsInProfileOrder() {
        let states = [
            "codex": ready("Alex@example.com"),
            "codex:studio": ready("studio@example.com"),
            "codex:work": ready(" alex@EXAMPLE.COM "),
            "codex:second-studio": ready("studio@example.com"),
            "codex:alias": ready("alex+work@example.com"),
            "codex:other": ready("other@example.com"),
            "codex:third-alex": ready("alex@example.com"),
        ]
        let ids = ["codex", "codex:studio", "codex:work", "codex:second-studio", "codex:alias", "codex:other", "codex:third-alex"]
        let matches = CodexDuplicateProfiles.matches(profiles: ids.map { profile($0) }, states: states, now: now)
        XCTAssertEqual(matches.map { $0.profiles.map(\.id) }, [
            ["codex", "codex:work", "codex:third-alex"], ["codex:studio", "codex:second-studio"],
        ])
    }

    func testWarningClearsOnMissingIdentitySignOutOrAccountSwitch() {
        let signedIn = ready("alex@example.com")
        let signOut = ProviderState.nextState(after: signedIn, failure: "Not signed in", at: now)
        XCTAssertEqual(matchPair(signedIn, signedIn).count, 1)

        for primary in [ready(nil), ready(""), ready("alex"), ready("alex @example.com"),
                        .loading, .error("Not signed in"), signOut, ready("other@example.com")] {
            XCTAssertTrue(matchPair(primary, signedIn).isEmpty)
        }
    }

    func testIdentityExpiryIsIndependentOfUsageTimestamp() {
        let signedIn = ready("alex@example.com")
        let cached = ready("alex@example.com", observedAgo: 299, measuredAgo: 350)
        XCTAssertEqual(matchPair(cached, signedIn).count, 1)
        XCTAssertEqual(cached.usage?.asOf, now.addingTimeInterval(-350))
        XCTAssertEqual(matchPair(cached, signedIn).first?.expirationDates.first, now.addingTimeInterval(1))

        let newerSessionReading = ready("alex@example.com", observedAgo: 299, measuredAgo: 1)
        XCTAssertEqual(matchPair(newerSessionReading, signedIn).count, 1)
        XCTAssertTrue(matchPair(ready("alex@example.com", observedAgo: 300), signedIn).isEmpty)
        XCTAssertTrue(matchPair(ready("alex@example.com", observedAgo: -1), signedIn).isEmpty)
    }

    func testHidingOneProfileLeavesRemainingMatchesInDisplayOrder() {
        let profiles = [profile("codex"), profile("codex:work", isVisible: false), profile("codex:backup")]
        let states = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, ready("alex@example.com")) })
        let matches = CodexDuplicateProfiles.matches(profiles: profiles, states: states, now: now)
        XCTAssertEqual(matches.map { $0.profiles.map(\.id) }, [["codex", "codex:backup"]])
        XCTAssertTrue(CodexDuplicateProfiles.matches(profiles: Array(profiles.prefix(2)), states: states, now: now).isEmpty)
    }

    @MainActor
    func testLateAppServerResponseCannotRestoreIdentityAfterSignOutOrRemoval() {
        let cache = CodexAccountCache()
        let signedIn = CodexAccountReading(email: "alex@example.com", planType: "pro", rateLimits: nil)
        let first = cache.beginRead(for: "codex")
        XCTAssertTrue(cache.finishRead(signedIn, for: "codex", id: first, at: now))

        let late = cache.beginRead(for: "codex")
        let signOut = cache.beginRead(for: "codex")
        XCTAssertTrue(cache.finishRead(nil, for: "codex", id: signOut, at: now))
        XCTAssertFalse(cache.finishRead(signedIn, for: "codex", id: late, at: now))
        XCTAssertNil(cache.lastEmail(for: "codex"))

        let removed = cache.beginRead(for: "codex:work")
        cache.clear(providerID: "codex:work")
        XCTAssertFalse(cache.finishRead(signedIn, for: "codex:work", id: removed, at: now))
        XCTAssertNil(cache.lastEmail(for: "codex:work"))
    }

    @MainActor
    func testAddingAndRemovingAProfileUpdatesTheStoreImmediately() {
        let suite = "CodexDuplicateProfilesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let account = CodexAccountConfig(label: "Work", codexHomePath: "/synthetic/.codex-work")
        let providerID = CodexProvider(accountConfig: account).id
        for provider in UsageStore.defaultProviders(extraAccounts: [account]) {
            settings.setMode(.off, for: provider.id)
        }
        // Exercise the dynamic provider list with every provider explicitly
        // off. Injected arrays are fixed and never discover other providers.
        let store = UsageStore(settings: settings)
        XCTAssertTrue(store.visibleProviders.isEmpty)

        settings.addCodexAccount(account)
        XCTAssertTrue(store.visibleProviders.isEmpty)
        XCTAssertTrue(store.providers.contains { $0.id == providerID })
        XCTAssertEqual(store.states[providerID], .loading)

        settings.removeCodexAccount(id: account.id)
        XCTAssertFalse(store.providers.contains { $0.id == providerID })
        XCTAssertNil(store.states[providerID])
    }

    @MainActor
    func testExpandedReviewFitsNativeSettingsWidth() throws {
        _ = NSApplication.shared
        let matches = matchPair(ready("alex@example.com"), ready("alex@example.com"))
        let review = CodexDuplicateReview(matches: matches, isExpanded: true) { _ in
            Picker(L("Mode"), selection: .constant(ProviderMode.auto)) {
                ForEach(ProviderMode.allCases) { mode in Text(mode.label).tag(mode) }
            }
        }
        let host = NSHostingView(rootView: review.frame(width: 440))
        let size = host.fittingSize
        XCTAssertEqual(size.width, 440, accuracy: 1)
        XCTAssertGreaterThan(size.height, 75)
        XCTAssertLessThan(size.height, 240)
        host.setFrameSize(size)
        host.layoutSubtreeIfNeeded()
        let rendered = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rendered)
        XCTAssertGreaterThan(rendered.pixelsHigh, 75)
    }

    private func matchPair(_ primary: ProviderState, _ extra: ProviderState) -> [CodexDuplicateProfiles.Match] {
        CodexDuplicateProfiles.matches(
            profiles: [profile("codex"), profile("codex:work")], states: ["codex": primary, "codex:work": extra], now: now
        )
    }

    private func profile(_ id: String, isVisible: Bool = true) -> CodexDuplicateProfiles.Profile {
        let label = id == "codex" ? "Default" : String(id.dropFirst("codex:".count))
        let homePath = id == "codex" ? "~/.codex" : "~/.codex-\(label)"
        return .init(id: id, title: label, homePath: homePath, isVisible: isVisible)
    }

    private func ready(_ email: String?, observedAgo: TimeInterval = 0, measuredAgo: TimeInterval = 10) -> ProviderState {
        let windows = [UsageWindow(label: "Weekly limit", usedPercent: 25, resetsAt: nil)]
        var usage = ProviderUsage(planName: "Pro", windows: windows, asOf: now.addingTimeInterval(-measuredAgo))
        usage.codexAccountIdentity = CodexAccountIdentity(email: email, observedAt: now.addingTimeInterval(-observedAgo))
        return .ready(usage)
    }
}
