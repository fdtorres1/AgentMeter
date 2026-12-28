import Foundation
import AgentMeterStatusKit

/// Percentages describe shares of different allowances, never a combined
/// amount of usable work. Known pairs apply to the same activity.
struct ResetGuidance: Equatable {
    static let freshness = QuotaRules.freshness
    static let reminderLead: TimeInterval = 30 * 60
    typealias Window = QuotaRules.Window

    struct Limit: Equatable {
        let window: Window
        let used: Double
        let reset: Date

        var exhausted: Bool { used == 100 }
        var headroom: String {
            if used > 99 { return L("under 1% left") }
            return L("\(Int((100 - used).rounded(.down)))% left")
        }

        func time(_ now: Date) -> String {
            Calendar.current.isDate(reset, inSameDayAs: now)
                ? reset.formatted(date: .omitted, time: .shortened)
                : reset.formatted(.dateTime.weekday().day().hour().minute())
        }
    }

    let pool: UsageWindow.Pool
    let providerID: String
    let measured: Date
    let first: Limit
    let later: Limit?
    let excludesOpus: Bool

    var limits: [Limit] { [first, later].compactMap { $0 } }
    var exhausted: Bool { limits.contains(where: \.exhausted) }
    var nextReset: Date { first.reset }

    func shouldShow(at now: Date) -> Bool {
        exhausted || later != nil || nextReset.timeIntervalSince(now) <= Self.reminderLead
    }

    var poolName: String? {
        switch pool {
        case .gemini: L("Gemini")
        case .thirdParty: L("Claude & GPT")
        case .shared, .opus: excludesOpus ? L("Excluding Opus") : nil
        }
    }

    func summary(now: Date) -> String {
        if let blocked = limits.last(where: \.exhausted) {
            if first.exhausted && later?.exhausted == true {
                return L("Both limits reached. Check again after \(blocked.time(now)).")
            }
            return L("\(blocked.window.name) reached. Check again after \(blocked.time(now)).")
        }
        let name = first.window.name
        let time = first.time(now)
        let near = nextReset.timeIntervalSince(now) <= Self.reminderLead
        let next = near
            ? L("Before \(time) · \(name), \(first.headroom)")
            : L("\(name) · \(first.headroom) until \(time)")
        guard let later else { return next }

        if later.reset == first.reset {
            return L("Both reset at \(time) · \(name), \(first.headroom) · \(later.window.name), \(later.headroom)")
        }
        if later.used > first.used {
            let constraint = L("\(later.window.name) stays tighter · \(later.headroom) until \(later.time(now))")
            return "\(next)\n\(constraint)"
        }
        let constraint = L("\(later.window.name) still applies · \(later.headroom)")
        return "\(next)\n\(constraint)"
    }

    static func readings(providerID: String, usage: ProviderUsage, now: Date) -> [Self] {
        assessments(providerID: providerID, usage: usage, now: now).compactMap(Self.init)
    }

    static func assessments(providerID: String, usage: ProviderUsage, now: Date) -> [QuotaRules.Assessment] {
        let status = StatusSnapshotWriter.mapProvider(
            .init(id: providerID, displayName: "", state: .ready(usage)), now: now
        )
        return QuotaRules.readings(status, at: now)
    }

    init?(_ item: QuotaRules.Assessment) {
        guard let pool = UsageWindow.Pool(rawValue: item.pool), let measured = item.provider.asOf,
              let limit = item.limits.first else { return nil }
        self.pool = pool
        self.measured = measured
        providerID = item.provider.id
        first = Limit(window: limit.window, used: limit.used, reset: limit.reset)
        later = item.limits.dropFirst().first.map { Limit(window: $0.window, used: $0.used, reset: $0.reset) }
        excludesOpus = providerID == "claude" && item.provider.windows.contains { $0.pool == "opus" }
    }
}

extension QuotaRules.Window {
    var name: String {
        switch self {
        case .short: L("5h limit")
        case .weekly: L("Weekly limit")
        case .monthly: L("30-day limit")
        }
    }
}
