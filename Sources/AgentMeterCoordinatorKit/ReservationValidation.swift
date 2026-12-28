import AgentMeterStatusKit
import Foundation

private func validJob(_ id: String) -> Bool {
    func alphanumeric(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte)
    }
    return (1...64).contains(id.utf8.count) && id.utf8.first.map(alphanumeric) == true
        && id.utf8.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 95 }
}

private func validCost(_ value: Decimal) -> Bool {
    guard value.isFinite, value > 0, value <= 1_000_000 else { return false }
    var amount = value
    var cents = Decimal()
    NSDecimalRound(&cents, &amount, 2, .plain)
    return cents == amount
}

private func validBinding(_ provider: String, pool: String, key: String, funding: String) -> Bool {
    if funding == "metered" {
        return ["openrouter", "deepseek", "venice", "moonshot"].contains(provider)
            && pool == "wallet" && key == "\(provider)/wallet"
    }
    guard funding == "included" else { return false }
    if QuotaRules.isCodex(provider) {
        return pool == "shared" && key.hasSuffix("/shared")
            && QuotaRules.isCodex(String(key.dropLast("/shared".count)))
    }
    return key == "\(provider)/\(pool)" && ((provider == "claude" && pool == "shared")
        || (provider == "antigravity" && ["gemini", "thirdParty"].contains(pool)))
}

/// Only cent-denominated bounds are added. Observed balances can have finer precision.
private struct Commitments {
    var jobs = Set<String>()
    var slots = [String: Int]()
    var limits = [String: Int]()
    var costs = [String: Decimal]()
    var total: Decimal = 0
    var ceiling: Decimal?

    mutating func add(job: String, key: String, funding: String, cost: Decimal?,
                      limit: Int? = nil, cap: Decimal? = nil) throws {
        guard validJob(job) else { throw ReservationError.invalid }
        guard jobs.insert(job).inserted else { throw ReservationError.conflict }
        slots[key, default: 0] += 1
        if let limit { limits[key] = min(limits[key] ?? limit, limit) }
        if funding == "included" {
            guard cost == nil, cap == nil else { throw ReservationError.invalid }
        } else {
            guard funding == "metered", let cost, validCost(cost) else { throw ReservationError.invalid }
            costs[key, default: 0] += cost
            total += cost
            if let cap { ceiling = min(ceiling ?? cap, cap) }
        }
    }
}

extension ReservationRecord {
    static let maximumCount = 512

    static func checkStored(_ rows: [Self]) throws {
        guard rows.count <= maximumCount else { throw ReservationError.corrupt }
        var ids = Set<String>()
        var used = Commitments()
        for row in rows {
            guard UUID(uuidString: row.id)?.uuidString == row.id, ids.insert(row.id).inserted,
                  validBinding(row.providerId, pool: row.pool, key: row.poolKey, funding: row.funding),
                  row.reservedAt.timeIntervalSince1970.isFinite, row.validUntil > row.reservedAt,
                  row.validUntil <= row.reservedAt.addingTimeInterval(QuotaRules.freshness),
                  (1...64).contains(row.maxConcurrentPerPool),
                  row.funding != "metered" || row.maxSpendUSD.map(validCost) == true else {
                throw ReservationError.corrupt
            }
            try used.add(job: row.jobId, key: row.poolKey, funding: row.funding, cost: row.maxCostUSD,
                         limit: row.maxConcurrentPerPool, cap: row.maxSpendUSD)
        }
        guard used.limits.allSatisfy({ used.slots[$0.key, default: 0] <= $0.value }),
              used.total <= (used.ceiling ?? 0) else { throw ReservationError.corrupt }
    }
}

extension ReservationProposal {
    func validate(active: [ReservationRecord], at now: Date) throws -> (rows: [ReservationRecord], deadline: Date) {
        guard report.recommendationVersion == 1, report.advisory,
              report.evaluatedAt == now, report.generatedAt <= now, now.timeIntervalSince1970.isFinite,
              active.allSatisfy({ $0.reservedAt <= now }) else { throw ReservationError.expired }
        guard (try? policy.validate()) != nil else { throw ReservationError.invalid }
        guard active.count + claims.count <= ReservationRecord.maximumCount,
              active.count + inFlight.count <= ReservationRecord.maximumCount else { throw ReservationError.full }

        var deadline = now.addingTimeInterval(QuotaRules.freshness)
        let pools = report.ranked + report.metered + report.excluded
        let groups = Dictionary(grouping: pools, by: \.poolKey)
        var owners = [String: Set<String>]()
        for pool in pools {
            for id in pool.providerIds + [pool.providerId] {
                owners["\(id)/\(pool.pool)", default: []].insert(pool.poolKey)
            }
        }
        let included = Set(report.ranked.map(\.poolKey))
        let paid = Set(report.metered.map(\.poolKey))
        func resolve(_ provider: String, _ name: String) throws -> RecommendationPool {
            guard let keys = owners["\(provider)/\(name)"], keys.count == 1, let key = keys.first,
                  let matches = groups[key], matches.count == 1, let pool = matches.first, pool.pool == name,
                  (pool.funding == "included" ? included : paid).contains(key),
                  validBinding(provider, pool: name, key: key, funding: pool.funding),
                  (pool.providerIds + [pool.providerId]).allSatisfy({ owners["\($0)/\(name)"] == keys }),
                  owners[key] == keys else { throw ReservationError.unavailable }
            guard let measured = pool.measuredAt, measured <= now,
                  let expiry = pool.validUntil, expiry > now,
                  expiry <= measured.addingTimeInterval(QuotaRules.freshness) else { throw ReservationError.expired }
            deadline = min(deadline, expiry)
            return pool
        }

        var used = Commitments()
        for row in active {
            let pool = try resolve(row.providerId, row.pool)
            // A newly added alias can change the canonical key. Require both
            // the original anchor and the attested profile in the same group.
            guard owners[row.poolKey] == [pool.poolKey], pool.funding == row.funding else {
                throw ReservationError.unavailable
            }
            try used.add(job: row.jobId, key: pool.poolKey, funding: row.funding, cost: row.maxCostUSD,
                         limit: row.maxConcurrentPerPool, cap: row.maxSpendUSD)
        }
        for work in inFlight {
            let pool = try resolve(work.providerId, work.pool)
            try used.add(job: work.jobId, key: pool.poolKey, funding: pool.funding, cost: work.maxCostUSD)
        }

        var rows = [ReservationRecord]()
        for claim in claims {
            let decision = claim.decision
            let pool = try resolve(claim.providerId, claim.pool)
            let key = pool.poolKey
            guard decision.decision == "recommend", decision.routeId != nil,
                  decision.poolKey == key, decision.funding == pool.funding,
                  let measured = decision.measuredAt, measured == pool.measuredAt,
                  let until = decision.validUntil, until > now, let expiry = pool.validUntil, until <= expiry,
                  until <= measured.addingTimeInterval(QuotaRules.freshness) else { throw ReservationError.invalid }
            deadline = min(deadline, until)
            let metered = pool.funding == "metered"
            try used.add(job: decision.jobId, key: key, funding: pool.funding, cost: decision.maxCostUSD,
                         limit: policy.maxConcurrentPerPool, cap: metered ? policy.maxSpendUSD : nil)
            guard used.slots[key, default: 0] <= used.limits[key, default: 0] else { throw ReservationError.full }
            if metered {
                guard policy.allowMetered, used.total <= (used.ceiling ?? 0) else { throw ReservationError.budget }
                let accounts = pool.resources.filter { $0.scope == "account" && $0.kind == "remaining" }
                guard accounts.count == 1, let wallet = accounts.first, wallet.unit == "USD",
                      let balance = wallet.amount, balance.isFinite, used.costs[key, default: 0] <= balance,
                      let asOf = wallet.measuredAt, asOf <= now, let expiry = wallet.validUntil,
                      until <= expiry, until <= asOf.addingTimeInterval(QuotaRules.freshness) else {
                    throw ReservationError.balance
                }
            } else {
                guard !pool.windows.isEmpty, pool.windows.allSatisfy({
                    $0.resetsAt >= until && $0.remainingPercent > policy.minimumRemainingPercent
                        && $0.remainingPercent <= 100
                }) else { throw ReservationError.unavailable }
            }
            rows.append(ReservationRecord(
                id: UUID().uuidString, jobId: decision.jobId, providerId: claim.providerId, pool: claim.pool,
                poolKey: key, funding: pool.funding, reservedAt: now, validUntil: until,
                maxConcurrentPerPool: policy.maxConcurrentPerPool, maxCostUSD: decision.maxCostUSD,
                maxSpendUSD: metered ? policy.maxSpendUSD : nil
            ))
        }
        return (rows, deadline)
    }
}
