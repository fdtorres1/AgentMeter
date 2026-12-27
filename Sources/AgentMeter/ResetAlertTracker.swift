import Foundation

/// Stores only validated provider slots, fixed pool codes and reset dates.
/// No localized labels, account names, addresses or usage history.
struct ResetAlertTracker {
    enum Event: Equatable {
        case approaching
        case recovered

        func title(for reading: ResetGuidance) -> String {
            let provider: String
            switch reading.providerID {
            case "antigravity": provider = L("Antigravity")
            case "claude": provider = L("Claude")
            case "codex": provider = L("Codex")
            default: provider = L("Codex (extra account)")
            }
            let scope = reading.poolName.map { L("\(provider) · \($0)") } ?? provider
            switch self {
            case .approaching: return L("\(scope) reset coming up")
            case .recovered:
                if reading.later == nil {
                    return L("\(scope) · \(reading.first.window.name) recovered")
                }
                return L("\(scope) quota available again")
            }
        }
    }

    private let defaults: UserDefaults
    private static let pendingKey = "resetAlerts.pendingExhaustion"
    private static let sentKey = "resetAlerts.sent"

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func clearPendingRecovery() {
        defaults.removeObject(forKey: Self.pendingKey)
    }

    func clearPendingRecovery(for providerID: String) {
        guard let pending = defaults.dictionary(forKey: Self.pendingKey) else { return }
        let retained = pending.filter { !$0.key.hasPrefix(providerID + ".") }
        if retained.count != pending.count { defaults.set(retained, forKey: Self.pendingKey) }
    }

    func event(for reading: ResetGuidance, now: Date, approaching: Bool, recovery: Bool) -> Event? {
        guard approaching || recovery, reading.nextReset > now,
              (0..<ResetGuidance.freshness).contains(now.timeIntervalSince(reading.measured)) else { return nil }
        let prefix = "\(reading.providerID).\(reading.pool.rawValue)."
        func slot(_ limit: ResetGuidance.Limit) -> String { prefix + String(limit.window.rawValue) }
        var sent = defaults.dictionary(forKey: Self.sentKey) as? [String: Date] ?? [:]
        var pending = defaults.dictionary(forKey: Self.pendingKey) as? [String: Date] ?? [:]
        let limits = reading.limits

        // Both limits must have room in the same new reading. A reset date
        // passing, a corrected percentage, or one limit rolling over won't do.
        if reading.exhausted {
            if recovery {
                for limit in limits where limit.exhausted {
                    let key = slot(limit)
                    guard limit.reset > (pending[key] ?? .distantPast),
                          limit.reset > (sent[key + ".recovered"] ?? .distantPast) else { continue }
                    pending[key] = limit.reset
                    defaults.set(pending, forKey: Self.pendingKey)
                }
            }
            return nil
        }

        let blocked = pending.filter { $0.key.hasPrefix(prefix) }
        if recovery, !blocked.isEmpty {
            // A previously blocked window disappearing isn't a recovery.
            let current = Set(limits.map(slot))
            guard blocked.allSatisfy({ current.contains($0.key) && reading.measured >= $0.value }) else { return nil }
            for (key, reset) in blocked {
                pending[key] = nil
                sent[key + ".recovered"] = reset
            }
            defaults.set(pending, forKey: Self.pendingKey)
            defaults.set(sent, forKey: Self.sentKey)
            return .recovered
        }

        guard approaching else { return nil }
        var due = false
        for limit in limits where limit.reset.timeIntervalSince(now) <= ResetGuidance.reminderLead {
            let key = slot(limit)
            // A small adjustment to an upcoming deadline isn't a new window.
            if let previous = sent[key], reading.measured < previous { continue }
            sent[key] = limit.reset
            due = true
        }
        guard due else { return nil }
        defaults.set(sent, forKey: Self.sentKey)
        return .approaching
    }
}
