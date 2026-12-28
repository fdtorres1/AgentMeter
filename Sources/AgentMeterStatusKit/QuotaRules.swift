import Foundation

/// The app uses individual readings for reminders (including exhaustion),
/// and the same grouped, ranked observations as the agent for Next Quota.
package enum QuotaRules {
    package static let freshness: TimeInterval = 300
    package static let missingReset = "missing_reset"

    package enum Window: Int {
        case short = 18000, weekly = 604800, monthly = 2592000

        var code: String {
            switch self {
            case .short: "5h"
            case .weekly: "weekly"
            case .monthly: "30d"
            }
        }
    }

    package struct Limit {
        package let window: Window
        package let reset: Date
        let source: WindowStatus
        package var used: Double { source.usedPercent }
    }

    package struct Assessment {
        package let provider: ProviderStatus
        package let pool: String
        package var limits: [Limit] = []
        package var reason: String?
        package var grouped = false
        var aliases: [String] = []
        var validUntil: Date?

        var key: String { "\(provider.id)/\(pool)" }

        mutating func reject(_ code: String) {
            reason = code
            limits = []
            validUntil = nil
        }
    }

    package static func isCodex(_ id: String) -> Bool {
        id == "codex" || (id.hasPrefix("codex:") && id.utf8.count == 42
            && UUID(uuidString: String(id.dropFirst(6))) != nil)
    }

    static func observationProblem(_ provider: ProviderStatus, at now: Date) -> String? {
        guard provider.state == "ready", provider.staleSince == nil else {
            return provider.state == "stale" || provider.staleSince != nil ? "stale_observation" : "not_ready"
        }
        guard let measured = provider.asOf else { return "missing_observation" }
        guard measured <= now else { return "future_observation" }
        return now.timeIntervalSince(measured) < freshness ? nil : "stale_observation"
    }

    package static func readings(_ provider: ProviderStatus, at now: Date) -> [Assessment] {
        let codex = isCodex(provider.id)
        let antigravity = provider.id == "antigravity"
        guard codex || provider.id == "claude" || antigravity else { return [] }
        let pools = antigravity ? ["gemini", "thirdParty"] : ["shared"]
        return pools.map { pool in
            var result = Assessment(provider: provider, pool: pool)
            if let problem = observationProblem(provider, at: now) {
                result.reject(problem)
                return result
            }
            guard let measured = provider.asOf, provider.apiUsage == nil else {
                result.reject("unsupported_usage")
                return result
            }
            // Unscoped companions cannot be attributed safely. The app puts
            // unrelated Antigravity buckets in shared, outside either pair.
            guard provider.windows.allSatisfy({ window in
                guard let code = window.pool else { return false }
                return pools.contains(code) || (provider.id == "claude" && code == "opus")
                    || (antigravity && code == "shared")
            }) else {
                result.reject("unsupported_pool")
                return result
            }
            var kinds: [Window] = []
            for window in provider.windows where window.pool == pool {
                guard let duration = window.windowDurationSeconds, let seconds = Int(exactly: duration),
                      let kind = Window(rawValue: seconds), (0...100).contains(window.usedPercent) else {
                    result.reject("invalid_window")
                    return result
                }
                kinds.append(kind)
                if antigravity, window.resetsAt == nil { continue }
                guard let reset = window.resetsAt, reset.timeIntervalSince1970.isFinite,
                      !antigravity || reset.timeIntervalSince1970 > 0,
                      // Allow up to five seconds between request and server sample.
                      reset.timeIntervalSince(measured) <= duration + 5 else {
                    result.reject("invalid_window")
                    return result
                }
                if !antigravity, reset <= now {
                    result.reject("reset_passed")
                    return result
                }
                result.limits.append(Limit(window: kind, reset: reset, source: window))
            }
            let pair = kinds.count == 2 && Set(kinds) == [.short, .weekly]
            let resetPassed = result.limits.contains { $0.reset <= now }
            guard pair || (codex && kinds.count == 1) else {
                result.reject(resetPassed ? "reset_passed" : "incomplete_windows")
                return result
            }
            guard result.limits.count == kinds.count else {
                result.reject(missingReset)
                return result
            }
            if resetPassed {
                result.reject("reset_passed")
                return result
            }
            result.limits.sort {
                $0.reset == $1.reset ? $0.window.rawValue < $1.window.rawValue : $0.reset < $1.reset
            }
            result.validUntil = result.limits.first.map { min($0.reset, measured.addingTimeInterval(freshness)) }
            if result.limits.contains(where: { $0.used == 100 }) { result.reason = "exhausted" }
            return result
        }
    }

    package static func ranked(_ providers: [ProviderStatus], at now: Date) -> [Assessment] {
        var results: [Assessment] = []
        var groups: [String: [Assessment]] = [:]
        let anchors = Set(providers.compactMap { $0.codexIdentity?.groupId == $0.id ? $0.id : nil })
        for provider in providers {
            let observations = readings(provider, at: now)
            guard isCodex(provider.id), var item = observations.first else {
                results += observations
                continue
            }
            guard provider.state == "ready", let identity = provider.codexIdentity,
                  isCodex(identity.groupId), anchors.contains(identity.groupId),
                  identity.observedAt <= now, identity.expiresAt > now,
                  identity.expiresAt <= identity.observedAt.addingTimeInterval(freshness) else {
                if observationProblem(provider, at: now) == nil { item.reject("unverified_identity") }
                results.append(item)
                continue
            }
            item.validUntil = item.validUntil.map { min($0, identity.expiresAt) }
            groups[identity.groupId, default: []].append(item)
        }

        for group in groups.values {
            // Choose the newest *whole* observation before deciding whether
            // it is usable. Tied readings must agree on all actual limits.
            var fresh: [Assessment] = []
            for var item in group {
                item.grouped = group.count > 1
                if observationProblem(item.provider, at: now) == nil { fresh.append(item) }
                else { results.append(item) }
            }
            let ordered = fresh.sorted {
                if $0.provider.asOf == $1.provider.asOf { return $0.provider.id < $1.provider.id }
                return ($0.provider.asOf ?? .distantPast) > ($1.provider.asOf ?? .distantPast)
            }
            guard var winner = ordered.first else { continue }
            for other in ordered.dropFirst() {
                if other.provider.asOf == winner.provider.asOf,
                   !other.limits.elementsEqual(winner.limits, by: {
                       $0.window == $1.window && $0.used == $1.used && $0.reset == $1.reset
                   }) {
                    winner.reject("conflicting_observations")
                }
                guard let expiry = other.validUntil else {
                    results.append(other)
                    continue
                }
                winner.aliases.append(other.provider.id)
                winner.validUntil = winner.validUntil.map { min($0, expiry) }
            }
            results.append(winner)
        }
        return results.sorted {
            let lhs = $0.limits.first?.reset ?? .distantFuture
            let rhs = $1.limits.first?.reset ?? .distantFuture
            return lhs == rhs ? $0.key < $1.key : lhs < rhs
        }
    }
}
