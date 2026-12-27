import Foundation
import AgentMeterStatusKit

/// Ranks reset deadlines without comparing or combining allowances across pools.
enum NextQuota {
    struct Source {
        let id: String
        let name: String
        let state: ProviderState

        var isCodex: Bool { id == "codex" || id.hasPrefix("codex:") }

        func readings(at now: Date) -> [ResetGuidance] {
            guard case .ready(let usage) = state else { return [] }
            return ResetGuidance.readings(providerID: id, usage: usage, now: now)
                .filter { !$0.exhausted }
        }
    }

    struct Choice: Identifiable {
        let sourceName: String
        let reading: ResetGuidance

        var id: String { "\(reading.providerID)/\(reading.pool.rawValue)" }

        var name: String {
            guard let pool = reading.poolName else { return sourceName }
            return L("\(sourceName) · \(pool)")
        }

        func timeToReset(at now: Date, spoken: Bool = false) -> String {
            UsageWindow.countdown(until: reading.nextReset, now: now, spoken: spoken) ?? L("resets soon")
        }

        func firstLimit(at now: Date, spoken: Bool = false) -> String {
            let first = reading.first
            let window = windowName(first.window, spoken: spoken)
            let time = timeToReset(at: now, spoken: spoken)
            return spoken
                ? L("\(window), \(first.headroom), resets in \(time)")
                : L("\(window) · \(first.headroom) · resets in \(time)")
        }

        func overlap(spoken: Bool = false) -> String? {
            guard let later = reading.later else { return nil }
            let window = windowName(later.window, spoken: spoken)
            if later.used > reading.first.used {
                return L("\(window) is tighter, \(later.headroom)")
            }
            return L("\(window) also applies, \(later.headroom)")
        }

        func spokenValue(at now: Date) -> String {
            [firstLimit(at: now, spoken: true), overlap(spoken: true)].compactMap { $0 }.joined(separator: ". ")
        }

        var pinName: String {
            // A custom profile label can contain an email address.
            switch reading.pool {
            case .gemini, .thirdParty: L("Antigravity")
            case .shared, .opus: reading.providerID == "claude" ? L("Claude") : L("Codex")
            }
        }

        func pinTitle(at now: Date) -> String {
            L("\(pinName) ↻ \(timeToReset(at: now))")
        }

        func pinAccessibilityDescription(at now: Date) -> String {
            [pinName, reading.poolName, spokenValue(at: now)].compactMap { $0 }.joined(separator: ". ")
        }

        private func windowName(_ window: ResetGuidance.Window, spoken: Bool) -> String {
            spoken && window == .short ? L("5-hour limit") : window.name
        }
    }

    struct Ranking {
        let choices: [Choice]
        let groupedCodexProfiles: Bool
    }

    static func rank(_ sources: [Source], at now: Date) -> Ranking {
        let inputs = sources.compactMap { source -> StatusSnapshotWriter.ProviderInput? in
            guard case .ready = source.state,
                  source.isCodex || source.id == "claude" || source.id == "antigravity" else { return nil }
            return .init(id: source.id, displayName: source.name, state: source.state)
        }
        let ranked = QuotaRules.ranked(StatusSnapshotWriter.mapProviders(inputs, at: now), at: now)
        let choices = ranked.compactMap { item -> Choice? in
            guard item.reason == nil, let reading = ResetGuidance(item) else { return nil }
            return Choice(sourceName: item.provider.displayName, reading: reading)
        }
        return Ranking(choices: choices, groupedCodexProfiles: ranked.contains(where: \.grouped))
    }

    /// Only presentation changes on these dates. No readings are requested.
    static func updateDates(_ sources: [Source], at now: Date) -> [Date] {
        var dates: Set<Date> = [now]
        for source in sources {
            if source.isCodex {
                guard let identity = CodexAccountIdentity.current(in: source.state, at: now) else { continue }
                dates.insert(identity.expiresAt)
            }
            for reading in source.readings(at: now) {
                let expiry = min(reading.nextReset, reading.measured.addingTimeInterval(ResetGuidance.freshness))
                dates.insert(expiry)
                let seconds = reading.nextReset.timeIntervalSince(now)
                let previousMinute = (ceil(seconds / 60) - 1) * 60
                var tick = reading.nextReset.addingTimeInterval(-previousMinute)
                while tick < expiry {
                    dates.insert(tick)
                    tick = tick.addingTimeInterval(60)
                }
            }
        }
        return dates.sorted()
    }
}

extension UsageStore {
    var nextQuotaSources: [NextQuota.Source] {
        visibleProviders.map { NextQuota.Source(id: $0.id, name: $0.displayName, state: state(for: $0.id)) }
    }
}
