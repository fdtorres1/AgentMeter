import Foundation

public struct WorkloadPlan: Codable, Equatable, Sendable {
    static let currentVersion = 1

    public let recommendationVersion: Int
    public let evaluatedAt: Date
    public let advisory: Bool
    public let decisions: [WorkloadDecision]
    public let evidence: [WorkloadEvidence]
}

public struct WorkloadDecision: Codable, Equatable, Sendable {
    public let jobId: String
    public let decision: String
    public let routeId: String?
    public let poolKey: String?
    public let funding: String?
    public let measuredAt: Date?
    public let validUntil: Date?
    public let maxCostUSD: Decimal?
    public let reasonCodes: [String]
    public let alternatives: [WorkloadCandidate]
    public let blocked: [WorkloadCandidate]
}

public struct WorkloadCandidate: Codable, Equatable, Sendable {
    public let routeId: String
    public let poolKey: String?
    public let maxCostUSD: Decimal?
    public let reasonCodes: [String]
}

/// Shared once per pool. Deliberately omit profile identifiers and raw resource metadata.
public struct WorkloadEvidence: Codable, Equatable, Sendable {
    public struct Window: Codable, Equatable, Sendable {
        public let window: String
        public let remainingPercent: Double
        public let resetsAt: Date
    }

    public let poolKey: String
    public let funding: String
    public let measuredAt: Date
    public let validUntil: Date
    public let earliestResetAt: Date?
    public let limitingWindow: String?
    public let remainingPercent: Double?
    public let windows: [Window]
    public let balanceUSD: Decimal?
}

struct WorkloadBinding {
    let key: String?
    let funding: String?
    let evidence: WorkloadEvidence?
    let reasons: [String]

    init(blocked reason: String, pool: RecommendationPool? = nil) {
        key = pool?.poolKey
        funding = pool?.funding
        evidence = nil
        reasons = [reason]
    }

    private init(evidence: WorkloadEvidence, reasons: [String]) {
        self.evidence = evidence
        self.reasons = reasons
        key = evidence.poolKey
        funding = evidence.funding
    }

    private struct Address: Hashable {
        let provider: String
        let pool: String
    }

    // Reject both groups when even one alias is claimed by two pools. Checking just
    // the requested profile would miss a collision involving a third, unused alias.
    static func resolve(_ report: RecommendationReport, routes: [WorkloadRequest.Route]) -> [String: Self] {
        let pools = report.ranked + report.metered + report.excluded
        let byKey = Dictionary(grouping: pools, by: \.poolKey)
        var owners = [Address: Int]()
        var ambiguous = Set<Int>()
        for (index, pool) in pools.enumerated() {
            for provider in Set(pool.providerIds + [pool.providerId]) {
                let address = Address(provider: provider, pool: pool.pool)
                if let other = owners.updateValue(index, forKey: address) {
                    ambiguous.insert(other)
                    ambiguous.insert(index)
                }
            }
        }
        var bindings = [String: Self]()
        for route in routes {
            let address = Address(provider: route.providerId, pool: route.pool)
            guard let index = owners[address] else {
                bindings[route.routeId] = Self(blocked: "unknown_pool")
                continue
            }
            let pool = pools[index]
            // The stable key can name an older alias even when a newer reading
            // supplies the group's representative. Never accept an arbitrary path.
            let canonical = (pool.providerIds + [pool.providerId]).contains {
                WorkloadRequest.validID($0, qualified: true) && pool.poolKey == "\($0)/\(pool.pool)"
            }
            guard !ambiguous.contains(index), byKey[pool.poolKey]?.count == 1,
                  canonical || WorkloadRequest.validID(pool.poolKey, qualified: true) else {
                bindings[route.routeId] = Self(blocked: "ambiguous_pool")
                continue
            }
            if report.excluded.contains(where: { $0.poolKey == pool.poolKey }) {
                let known: Set<String> = [
                    "stale_observation", "expired_reset", "expired_identity", "identity_unverified",
                    "unknown_identity", "ambiguous_identity", "incomplete_windows", "exhausted",
                    "quota_exhausted", "window_expired", "missing_observation", "unsupported_pool",
                    "unverified_identity", "reset_passed", "excludes_opus", "not_ready",
                    "invalid_window", QuotaRules.missingReset, "unsupported_usage", "conflicting_observations", "future_observation",
                    "key_cap", "spend_only", "empty_balance", "unsupported_balance",
                    "future_snapshot", "unsupported_schema", "unsupported_provider", "duplicate_provider"
                ]
                let reason = pool.reasonCodes.first(where: known.contains) ?? "excluded_pool"
                bindings[route.routeId] = Self(blocked: reason, pool: pool)
            } else {
                let paid = report.metered.contains { $0.poolKey == pool.poolKey }
                bindings[route.routeId] = assess(pool, at: report.evaluatedAt, paid: paid)
            }
        }
        return bindings
    }

    private static func assess(_ pool: RecommendationPool, at now: Date, paid: Bool) -> Self {
        guard pool.funding == (paid ? "metered" : "included") else {
            return Self(blocked: "unknown_funding")
        }
        guard let measured = pool.measuredAt, measured <= now, now.timeIntervalSince(measured) < 300,
              let expiry = pool.validUntil, expiry > now else {
            return Self(blocked: "stale_observation", pool: pool)
        }
        let until = min(expiry, measured.addingTimeInterval(300))
        if paid {
            let accounts = pool.resources.filter { $0.kind == "remaining" && $0.scope == "account" }
            guard accounts.count == 1, let account = accounts.first, account.unit == "USD",
                  let balance = account.amount, balance.isFinite, balance >= 0,
                  let asOf = account.measuredAt, asOf <= now, now.timeIntervalSince(asOf) < 300,
                  let valid = account.validUntil, valid > now else {
                return Self(blocked: "unknown_balance", pool: pool)
            }
            let evidence = WorkloadEvidence(
                poolKey: pool.poolKey, funding: pool.funding, measuredAt: min(measured, asOf),
                validUntil: min(until, valid, asOf.addingTimeInterval(300)),
                earliestResetAt: nil, limitingWindow: nil, remainingPercent: nil,
                windows: [], balanceUSD: balance
            )
            return Self(evidence: evidence, reasons: ["metered_authorized", "within_budget"])
        }

        let windows = pool.windows
        guard let limiting = windows.min(by: { $0.remainingPercent < $1.remainingPercent }),
              let reset = windows.map(\.resetsAt).min(), reset > now,
              Set(windows.map(\.window)).count == windows.count,
              windows.allSatisfy({ WorkloadRequest.validID($0.window) && (0...100).contains($0.remainingPercent)
                  && $0.resetsAt.timeIntervalSince1970.isFinite }),
              pool.remainingPercent == nil || pool.remainingPercent == limiting.remainingPercent else {
            return Self(blocked: "invalid_windows", pool: pool)
        }
        let evidence = WorkloadEvidence(
            poolKey: pool.poolKey, funding: pool.funding, measuredAt: measured,
            validUntil: min(until, reset), earliestResetAt: reset, limitingWindow: limiting.window,
            remainingPercent: limiting.remainingPercent,
            windows: windows.map { .init(window: $0.window, remainingPercent: $0.remainingPercent, resetsAt: $0.resetsAt) },
            balanceUSD: nil
        )
        var reasons = ["included_quota", "above_reserve"]
        if Set(pool.providerIds + [pool.providerId]).count > 1 { reasons.append("grouped_profiles") }
        if pool.reasonCodes.contains("excludes_opus") { reasons.append("excludes_opus") }
        return Self(evidence: evidence, reasons: reasons)
    }
}
