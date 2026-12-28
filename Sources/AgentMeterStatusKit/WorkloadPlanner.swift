import Foundation

/// Optional coordinator constraints keyed by the report's shared pool, never by route.
/// A nil rank table preserves v1 ordering. Equal or absent ranks retain input order.
package struct WorkloadPoolRules: Sendable {
    package var reserves: [String: Double] = [:]
    package var burnRanks: [String: Int]?

    package init() {}

    package func minimum(for key: String, policy: WorkloadPolicy) -> Double {
        max(policy.minimumRemainingPercent, reserves[key] ?? 0)
    }

    package func admissionThreshold(for key: String, policy: WorkloadPolicy) -> Double {
        let floor = minimum(for: key, policy: policy)
        guard reserves[key] != nil else { return floor }
        // The engine computes remaining as 100 - used. Compare against the
        // same round trip so 79.6% used cannot sneak past a 20.4% reserve.
        return max(floor, 100 - (100 - floor))
    }
}

/// Already validated, per-pool commitments supplied by the local coordinator.
/// These are independent of the caller's explicit inFlight rows.
package struct WorkloadCommitments {
    package var slots: [String: Int] = [:]
    package var limits: [String: Int] = [:]
    package var costs: [String: Decimal] = [:]
    package var total: Decimal = 0
    package var ceiling: Decimal?

    package init() {}
}

public enum WorkloadPlanner {
    public static let maxRequestBytes = 512 * 1024

    public static func plan(
        request: Data, report: RecommendationReport, defaults: WorkloadPolicy = WorkloadPolicy()
    ) throws -> WorkloadPlan {
        try plan(validated: WorkloadRequest.decode(request), report: report, defaults: defaults).plan
    }

    /// Only pass the result of WorkloadRequest.decode so route IDs are unique and all bounds hold.
    package static func plan(
        validated input: WorkloadRequest, report: RecommendationReport, defaults: WorkloadPolicy,
        commitments: WorkloadCommitments = .init(), poolRules: WorkloadPoolRules = .init()
    ) throws -> (plan: WorkloadPlan, policy: WorkloadPolicy) {
        let policy = try input.resolvedPolicy(defaults)
        guard report.recommendationVersion == RecommendationReport.currentVersion, report.advisory,
              report.evaluatedAt.timeIntervalSince1970.isFinite else {
            throw WorkloadValidationError.invalidReport
        }
        let bindings = WorkloadBinding.resolve(report, routes: input.routes)
        var matching = try Matching(input: input, bindings: bindings, policy: policy, commitments: commitments,
                                    poolRules: poolRules)
        matching.assign()
        let decisions = input.jobs.indices.map { matching.decision(for: $0) }
        var seen = Set<String>()
        let evidence = input.routes.compactMap { bindings[$0.routeId]?.evidence }
            .filter { seen.insert($0.poolKey).inserted }
        let plan = WorkloadPlan(
            recommendationVersion: WorkloadPlan.currentVersion, evaluatedAt: report.evaluatedAt, advisory: true,
            decisions: decisions, evidence: evidence
        )
        return (plan, policy)
    }
}

private struct Option {
    let route: WorkloadRequest.Route
    let pool: WorkloadEvidence
    let reasons: [String]
    let cost: Decimal?

    var key: String { pool.poolKey }
    var candidate: WorkloadCandidate {
        .init(routeId: route.routeId, poolKey: key, maxCostUSD: cost, reasonCodes: reasons)
    }
}

private struct QueueEntry {
    let job: WorkloadRequest.Job
    let choices: [Option]
    let blocked: [WorkloadCandidate]
    let scarcity: Int

    init(
        job: WorkloadRequest.Job, routes: [String: WorkloadRequest.Route],
        bindings: [String: WorkloadBinding], ledger: Ledger, poolRules: WorkloadPoolRules
    ) {
        self.job = job
        var options = [Option]()
        var rejected = [WorkloadCandidate]()
        for id in job.eligibleRouteIds {
            guard let route = routes[id], let binding = bindings[id] else { continue }
            func reject(_ reason: String) {
                rejected.append(.init(routeId: id, poolKey: binding.key, maxCostUSD: nil, reasonCodes: [reason]))
            }
            guard let pool = binding.evidence else {
                reject(binding.reasons[0])
                continue
            }
            var cost: Decimal?
            if let remaining = pool.remainingPercent {
                guard remaining > poolRules.admissionThreshold(for: pool.poolKey, policy: ledger.policy) else {
                    reject(remaining == 0 ? "exhausted" : "below_reserve")
                    continue
                }
            } else {
                guard ledger.policy.allowMetered else { reject("metered_disabled"); continue }
                // Never let a smaller bound silently replace a larger declared commitment.
                cost = [job.maxCostUSD, route.maxCostUSD].compactMap { $0 }.max()
                guard cost != nil else { reject("missing_cost_bound"); continue }
            }
            let option = Option(route: route, pool: pool, reasons: binding.reasons, cost: cost)
            if let reason = ledger.blocker(for: option) {
                reject(reason)
            } else {
                options.append(option)
            }
        }
        blocked = rejected
        scarcity = Set(options.map(\.key)).count
        var included = options.filter { $0.cost == nil }
        if let ranks = poolRules.burnRanks {
            included.sort { ranks[$0.key, default: .max] < ranks[$1.key, default: .max] }
        } else if ledger.policy.prioritizeExpiringQuota {
            included.sort { ($0.pool.earliestResetAt ?? .distantFuture) < ($1.pool.earliestResetAt ?? .distantFuture) }
        }
        if ledger.policy.preferSubscriptions {
            choices = included + options.filter { $0.cost != nil }
        } else {
            // Preserve the caller's paid positions while sorting only the included subsequence.
            var ordered = included.makeIterator()
            choices = options.map { $0.cost == nil ? (ordered.next() ?? $0) : $0 }
        }
    }
}

/// Only sum cent-denominated bounds. Compare directly with the observation, which
/// may have sub-cent precision. No floating-point conversion or balance rounding.
private struct Ledger {
    let policy: WorkloadPolicy
    private let limits: [String: Int]
    private let selectionLimit: Int?
    private let ceiling: Decimal
    private var active: [String: Int]
    private var committed: [String: Decimal]
    private var total: Decimal
    private(set) var occupants = [String: Set<Int>]()
    private(set) var selected = [Int: Option]()

    init(
        _ policy: WorkloadPolicy, activeWork: [WorkloadRequest.Active], bindings: [String: WorkloadBinding],
        commitments: WorkloadCommitments
    ) throws {
        self.policy = policy
        active = commitments.slots
        committed = commitments.costs
        total = commitments.total
        limits = commitments.limits
        selectionLimit = policy.maxConcurrentTotal.map {
            $0 - commitments.slots.values.reduce(0, +) - activeWork.count
        }
        ceiling = min(policy.maxSpendUSD, commitments.ceiling ?? policy.maxSpendUSD)
        for work in activeWork {
            guard let binding = bindings[work.routeId], let key = binding.key else {
                throw WorkloadValidationError.invalidInFlight
            }
            active[key, default: 0] += 1
            switch binding.funding {
            case "included":
                // An excluded profile might be an unverified alias of any ranked
                // subscription. There is no reliable slot to debit in that case.
                guard binding.evidence != nil, work.maxCostUSD == nil else {
                    throw WorkloadValidationError.invalidInFlight
                }
            case "metered":
                guard let bound = work.maxCostUSD else { throw WorkloadValidationError.invalidInFlight }
                committed[key, default: 0] += bound
                total += bound
            default: throw WorkloadValidationError.invalidInFlight
            }
        }
    }

    // Count jobs, not routes. Removing a winner for reassignment or an
    // alternative returns exactly its own slot, including across funding types.
    var totalFull: Bool { selectionLimit.map { selected.count >= $0 } ?? false }

    func blocker(for option: Option) -> String? {
        if totalFull { return "total_slots_full" }
        let key = option.key
        let limit = min(policy.maxConcurrentPerPool, limits[key] ?? policy.maxConcurrentPerPool)
        if active[key, default: 0] + (occupants[key]?.count ?? 0) >= limit {
            return "pool_slots_full"
        }
        if let cost = option.cost {
            if total + cost > ceiling { return "budget_exceeded" }
            if committed[key, default: 0] + cost > (option.pool.balanceUSD ?? 0) { return "insufficient_balance" }
        }
        return nil
    }

    mutating func place(_ job: Int, on option: Option) {
        selected[job] = option
        occupants[option.key, default: []].insert(job)
        if let cost = option.cost {
            total += cost
            committed[option.key, default: 0] += cost
        }
    }

    @discardableResult
    mutating func remove(_ job: Int) -> Option? {
        guard let option = selected.removeValue(forKey: job) else { return nil }
        occupants[option.key]?.remove(job)
        if let cost = option.cost {
            total -= cost
            committed[option.key, default: 0] -= cost
        }
        return option
    }
}

private struct Matching {
    let queue: [QueueEntry]
    var ledger: Ledger

    init(
        input: WorkloadRequest, bindings: [String: WorkloadBinding], policy: WorkloadPolicy,
        commitments: WorkloadCommitments, poolRules: WorkloadPoolRules
    ) throws {
        let routes = Dictionary(uniqueKeysWithValues: input.routes.map { ($0.routeId, $0) })
        let initial = try Ledger(policy, activeWork: input.inFlight, bindings: bindings, commitments: commitments)
        ledger = initial
        queue = input.jobs.map {
            QueueEntry(job: $0, routes: routes, bindings: bindings, ledger: initial, poolRules: poolRules)
        }
    }

    mutating func assign() {
        let order = queue.indices.sorted {
            let a = queue[$0], b = queue[$1]
            if a.job.priority != b.job.priority { return a.job.priority > b.job.priority }
            if a.scarcity != b.scarcity { return a.scarcity < b.scarcity }
            return a.job.jobId < b.job.jobId
        }
        for job in order {
            // No alternating path can increase the total number of slots.
            if ledger.totalFull { break }
            var visited = Set<String>()
            if ledger.policy.preferSubscriptions, augment(job, includedOnly: true, visited: &visited) { continue }
            visited.removeAll()
            _ = augment(job, includedOnly: false, visited: &visited)
        }
    }

    // Find an alternating path to a free slot. Try direct fits before disturbing
    // earlier jobs. A failed path restores every assignment and both USD ledgers.
    // Each search expands each pool at most once, bounding depth by route count.
    private mutating func augment(_ job: Int, includedOnly: Bool, visited: inout Set<String>) -> Bool {
        let options = queue[job].choices
        for option in options where !includedOnly || option.cost == nil {
            if !visited.contains(option.key), ledger.blocker(for: option) == nil {
                ledger.place(job, on: option)
                return true
            }
        }
        for option in options where !includedOnly || option.cost == nil {
            guard visited.insert(option.key).inserted else { continue }
            let occupants = ledger.occupants[option.key]?.sorted() ?? []
            for other in occupants {
                guard let previous = ledger.remove(other) else { continue }
                if ledger.blocker(for: option) == nil {
                    ledger.place(job, on: option)
                    if augment(other, includedOnly: includedOnly, visited: &visited) { return true }
                    ledger.remove(job)
                }
                ledger.place(other, on: previous)
            }
        }
        return false
    }

    func decision(for index: Int) -> WorkloadDecision {
        let entry = queue[index]
        var remaining = ledger
        let winner = remaining.remove(index)
        var alternatives = [WorkloadCandidate]()
        var blocked = entry.blocked
        for other in entry.choices where other.route.routeId != winner?.route.routeId {
            if let reason = remaining.blocker(for: other) {
                blocked.append(.init(routeId: other.route.routeId, poolKey: other.key, maxCostUSD: nil, reasonCodes: [reason]))
            } else {
                alternatives.append(other.candidate)
            }
        }
        return WorkloadDecision(
            jobId: entry.job.jobId, decision: winner == nil ? "defer" : "recommend",
            routeId: winner?.route.routeId, poolKey: winner?.key, funding: winner?.pool.funding,
            measuredAt: winner?.pool.measuredAt, validUntil: winner?.pool.validUntil, maxCostUSD: winner?.cost,
            reasonCodes: winner?.reasons ?? ["no_available_route"], alternatives: alternatives, blocked: blocked
        )
    }
}
