import AgentMeterStatusKit
import Foundation

enum QuotaPolicyError: String, Error {
    case unreadable = "quota_policy_unreadable"
    case tooLarge = "quota_policy_too_large"
    case invalid = "invalid_quota_policy"
    case unsupported = "unsupported_quota_policy_version"
    case unavailable = "quota_policy_pool_unavailable"
}

/// Operator-supplied controls for included pools only. No funding or route declarations.
struct QuotaPolicy: Decodable {
    static let maxBytes = 32 * 1024
    static let burnMinutesRange = 1...1440

    struct Reserve: Decodable {
        let providerId: String
        let pool: String
        let minimumRemainingPercent: Double

        var address: String { "\(providerId)/\(pool)" }
    }

    let quotaPolicyVersion: Int
    let burnBeforeResetMinutes: Int?
    let reserves: [Reserve]

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw QuotaPolicyError.tooLarge }
        let file: Self
        do {
            try WorkloadRequest.checkTokens(Array(data), fields: [
                "": ["quotaPolicyVersion", "burnBeforeResetMinutes", "reserves"],
                "reserves": ["providerId", "pool", "minimumRemainingPercent"]
            ])
            file = try JSONDecoder().decode(Self.self, from: data)
        } catch { throw QuotaPolicyError.invalid }
        guard file.quotaPolicyVersion == 1 else { throw QuotaPolicyError.unsupported }
        guard file.reserves.count <= WorkloadRequest.maxRoutes,
              file.burnBeforeResetMinutes.map({ burnMinutesRange.contains($0) }) ?? !file.reserves.isEmpty else {
            throw QuotaPolicyError.invalid
        }
        var seen = Set<String>()
        for row in file.reserves {
            guard validBinding(row.providerId, pool: row.pool, key: row.address, funding: "included"),
                  (0...100).contains(row.minimumRemainingPercent), seen.insert(row.address).inserted else {
                throw QuotaPolicyError.invalid
            }
        }
        return file
    }

    func resolve(
        report: RecommendationReport, request: WorkloadRequest, policy: WorkloadPolicy
    ) throws -> (rules: WorkloadPoolRules, evidence: QuotaPolicyEvidence) {
        // Only the engine's fresh, whole observations can establish a protected
        // group. A stale Codex row can appear separately from its usable aliases.
        let measured = report.ranked + report.excluded.filter { $0.reasonCodes.contains("exhausted") }
        let routed = Set(request.routes.map { "\($0.providerId)/\($0.pool)" })
        let protected = Dictionary(uniqueKeysWithValues: reserves.map { ($0.address, $0.minimumRemainingPercent) })
        var resolved = Set<String>()
        var rules = WorkloadPoolRules()
        var rows = [QuotaPolicyEvidence.Pool]()
        let horizon = burnBeforeResetMinutes.map { report.evaluatedAt.addingTimeInterval(Double($0 * 60)) }
        for pool in measured {
            let aliases = Set(pool.providerIds.map { "\($0)/\(pool.pool)" })
            let matches = aliases.filter { protected[$0] != nil }
            guard resolved.isDisjoint(with: matches) else { throw QuotaPolicyError.unavailable }
            resolved.formUnion(matches)
            let reserve = matches.compactMap { protected[$0] }.max()
            if let reserve { rules.reserves[pool.poolKey] = reserve }
            guard !aliases.isDisjoint(with: routed), let remaining = pool.windows.map(\.remainingPercent).min(),
                  let reset = pool.windows.filter({ $0.remainingPercent == remaining }).map(\.resetsAt).max()
            else { continue }
            let minimum = rules.minimum(for: pool.poolKey, policy: policy)
            let threshold = rules.admissionThreshold(for: pool.poolKey, policy: policy)
            let usable = remaining > threshold ? remaining - minimum : 0
            var reasons = [String]()
            if reserve != nil { reasons.append("pool_reserve") }
            if usable == 0 {
                reasons.append(remaining == 0 ? "exhausted" : "below_reserve")
            } else if let horizon {
                reasons.append(reset <= horizon ? "within_horizon" : "outside_horizon")
            } else {
                reasons.append("above_reserve")
            }
            rows.append(.init(poolKey: pool.poolKey, reservePercent: reserve, minimumRemainingPercent: minimum,
                              usableHeadroomPercent: usable, limitingResetAt: reset, reasonCodes: reasons))
        }
        guard resolved.count == protected.count else { throw QuotaPolicyError.unavailable }
        if let horizon { rules.burnRanks = Self.rank(&rows, through: horizon) }
        return (rules, QuotaPolicyEvidence(burnBeforeResetMinutes: burnBeforeResetMinutes, pools: rows))
    }

    private static func rank(_ rows: inout [QuotaPolicyEvidence.Pool], through horizon: Date) -> [String: Int] {
        let candidates = rows.indices.filter {
            rows[$0].usableHeadroomPercent > 0 && rows[$0].limitingResetAt <= horizon
        }.sorted {
            rows[$0].sortKey < rows[$1].sortKey
        }
        var ranks = [String: Int]()
        var previous: QuotaPolicyEvidence.Pool?
        var rank = 1
        for index in candidates {
            let row = rows[index]
            // Equal ranks preserve each job's own allowlist order during matching.
            if let last = previous, last.sortKey != row.sortKey { rank += 1 }
            ranks[row.poolKey] = rank
            rows[index].burnRank = rank
            previous = row
        }
        return ranks
    }
}

/// Once per measured route pool. Rank describes preference before job and slot constraints.
struct QuotaPolicyEvidence: Encodable {
    struct Pool: Encodable {
        let poolKey: String
        let reservePercent: Double?
        let minimumRemainingPercent: Double
        let usableHeadroomPercent: Double
        let limitingResetAt: Date
        let reasonCodes: [String]
        var burnRank: Int?

        var sortKey: (Double, Date) { (-usableHeadroomPercent, limitingResetAt) }
    }

    let quotaPolicyVersion = 1
    let burnBeforeResetMinutes: Int?
    let pools: [Pool]
}
