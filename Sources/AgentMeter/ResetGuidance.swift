import Foundation

/// Percentages describe shares of different allowances, never a combined
/// amount of usable work. Known pairs apply to the same activity.
struct ResetGuidance: Equatable {
    static let freshness: TimeInterval = 300
    static let reminderLead: TimeInterval = 30 * 60
    // Some providers timestamp the request just before the server samples usage.
    private static let responseSkew: TimeInterval = 5

    enum Window: Int {
        case short = 18000, weekly = 604800, monthly = 2592000

        var name: String {
            switch self {
            case .short: L("5h limit")
            case .weekly: L("Weekly limit")
            case .monthly: L("30-day limit")
            }
        }
    }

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
        guard let measured = usage.asOf, (0..<freshness).contains(now.timeIntervalSince(measured)),
              usage.apiUsage == nil else { return [] }
        let codex = providerID == "codex" || (providerID.hasPrefix("codex:") &&
            UUID(uuidString: String(providerID.dropFirst(6))) != nil)
        guard codex || providerID == "claude" || providerID == "antigravity" else { return [] }
        let pools: [UsageWindow.Pool] = providerID == "antigravity" ? [.gemini, .thirdParty] : [.shared]
        let excludesOpus = providerID == "claude" && usage.windows.contains { $0.pool == .opus }

        return pools.compactMap { pool in
            let windows = usage.windows.filter { $0.pool == pool }
            let limits = windows.compactMap { window -> Limit? in
                guard let duration = window.windowDuration,
                      let seconds = Int(exactly: duration), let kind = Window(rawValue: seconds),
                      (0...100).contains(window.usedPercent),
                      let reset = window.resetsAt, reset > now,
                      reset.timeIntervalSince(measured) <= duration + responseSkew else { return nil }
                return Limit(window: kind, used: window.usedPercent, reset: reset)
            }.sorted { $0.reset == $1.reset ? $0.window.rawValue < $1.window.rawValue : $0.reset < $1.reset }
            // Never turn an incomplete or invalid pair into single-window advice.
            guard limits.count == windows.count, let first = limits.first else { return nil }
            let pair = limits.count == 2 && Set(limits.map(\.window)) == [.short, .weekly]
            guard pair || (codex && limits.count == 1) else { return nil }
            return Self(pool: pool, providerID: providerID, measured: measured, first: first,
                        later: pair ? limits.last : nil, excludesOpus: excludesOpus)
        }
    }
}
