import Foundation

/// Account evidence from the successful app-server check accompanying a reading.
struct CodexAccountIdentity: Equatable, Sendable {
    let email: String
    let observedAt: Date

    var expiresAt: Date { observedAt.addingTimeInterval(CodexAppServerClient.pollInterval) }
    var comparisonEmail: String { email.lowercased() }

    init?(email: String?, observedAt: Date) {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines),
              email.split(separator: "@", omittingEmptySubsequences: false).count == 2,
              !email.hasPrefix("@"), !email.hasSuffix("@"),
              !email.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        self.email = email
        self.observedAt = observedAt
    }

    static func current(in state: ProviderState, at now: Date) -> Self? {
        guard case .ready(let usage) = state, let identity = usage.codexAccountIdentity,
              identity.observedAt <= now, now < identity.expiresAt else { return nil }
        return identity
    }
}

enum CodexDuplicateProfiles {
    struct Profile: Identifiable {
        let id: String
        let title: String
        let homePath: String
        let isVisible: Bool
    }

    struct Match: Identifiable {
        let profiles: [Profile]
        let expirationDates: [Date]

        var id: String { profiles[0].id }
    }

    /// Keep groups and profiles in display order. Email equality suggests a shared
    /// login, but the app-server email does not identify a particular workspace.
    static func matches(
        profiles: [Profile], states: [String: ProviderState], now: Date
    ) -> [Match] {
        let identified = profiles.compactMap { profile -> (profile: Profile, identity: CodexAccountIdentity)? in
            guard profile.isVisible, let state = states[profile.id],
                  let identity = CodexAccountIdentity.current(in: state, at: now) else { return nil }
            return (profile, identity)
        }
        let byEmail = Dictionary(grouping: identified, by: { $0.identity.comparisonEmail })
        return identified.compactMap { profile, identity in
            guard let group = byEmail[identity.comparisonEmail], group.count > 1,
                  group.first?.profile.id == profile.id else { return nil }
            return Match(profiles: group.map(\.profile), expirationDates: group.map(\.identity.expiresAt))
        }
    }
}
