import Foundation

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
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = [.day, .hour, .minute]
            formatter.maximumUnitCount = 2
            formatter.zeroFormattingBehavior = .dropAll
            formatter.unitsStyle = spoken ? .full : .abbreviated
            let minutes = ceil(reading.nextReset.timeIntervalSince(now) / 60)
            return formatter.string(from: max(1, minutes) * 60) ?? L("resets soon")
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
        var byEmail: [String: [Source]] = [:]
        var choices: [Choice] = []
        for source in sources {
            if source.isCodex {
                guard let identity = CodexAccountIdentity.current(in: source.state, at: now) else { continue }
                byEmail[identity.comparisonEmail, default: []].append(source)
            } else {
                choices += source.readings(at: now).map { Choice(sourceName: source.name, reading: $0) }
            }
        }

        for profiles in byEmail.values {
            // Select the newest whole observation before testing eligibility. An
            // older usable reading must not override a newer exhausted or incomplete one.
            let dated = profiles.compactMap { source -> (source: Source, date: Date)? in
                guard let date = source.state.usage?.asOf,
                      (0..<ResetGuidance.freshness).contains(now.timeIntervalSince(date)) else { return nil }
                return (source, date)
            }
            guard let newest = dated.map(\.date).max() else { continue }
            let newestProfiles = dated.filter { $0.date == newest }.map(\.source).sorted { $0.id < $1.id }
            guard let source = newestProfiles.first, let reading = source.readings(at: now).first else { continue }
            // A timestamp tie gives us no basis for resolving conflicting limits.
            guard newestProfiles.dropFirst().allSatisfy({ $0.readings(at: now).first?.limits == reading.limits })
            else { continue }
            choices.append(Choice(sourceName: source.name, reading: reading))
        }

        choices.sort { first, second in
            if first.reading.nextReset != second.reading.nextReset {
                return first.reading.nextReset < second.reading.nextReset
            }
            return first.id < second.id
        }
        return Ranking(choices: choices, groupedCodexProfiles: byEmail.values.contains { $0.count > 1 })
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
