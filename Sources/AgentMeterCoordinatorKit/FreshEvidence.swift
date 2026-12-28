import AgentMeterStatusKit
import Foundation

/// Keep the wait budget independent of wall-clock corrections and snapshot time.
package struct ObservationWaitClock {
    var instant: () -> ContinuousClock.Instant = { .now }
    var sleep: (Duration) throws -> Void = { duration in
        let parts = duration.components
        Thread.sleep(forTimeInterval: Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
    }

    package init() {}
}

/// Watch the specific observations blocking this queue. Never retain an
/// assignment across a wait or combine rows from different publications.
struct FreshEvidence {
    private struct Observation {
        let providerId: String
        let measured: Date?
        let identity: Date?
        let needsIdentity: Bool
    }
    private var needed: [String: Observation] = [:]
    var isEmpty: Bool { needed.isEmpty }

    init(_ first: CoordinatorPlanning, snapshot: StatusSnapshot, active: [ReservationRecord], reserving: Bool) {
        let request = first.request, policy = first.policy
        // New readings cannot free slots held by existing work. Queued
        // selections can still change if a higher-priority route becomes fresh.
        if let limit = policy.maxConcurrentTotal, active.count + request.inFlight.count >= limit { return }
        let routes = Dictionary(uniqueKeysWithValues: request.routes.map { ($0.routeId, $0) })
        let spent = (active.compactMap(\.maxCostUSD) + request.inFlight.compactMap(\.maxCostUSD)).reduce(0, +)
        let cap = min(policy.maxSpendUSD, active.compactMap(\.maxSpendUSD).min() ?? policy.maxSpendUSD)
        var keys = Set<String>()
        // Planning can debit an outside wallet's declared cost without using
        // its balance. Admission additionally requires a fresh wallet reading.
        if reserving && !first.preview.targets.isEmpty {
            for work in request.inFlight {
                if let route = routes[work.routeId], route.pool == "wallet" {
                    keys.insert("\(route.providerId)/wallet")
                }
            }
        }
        for (job, decision) in zip(request.jobs, first.preview.plan.decisions) {
            guard decision.decision == "defer" || decision.funding == "metered" else { continue }
            for blocked in decision.blocked {
                guard let route = routes[blocked.routeId], let key = blocked.poolKey else { continue }
                if route.pool == "wallet" {
                    guard decision.decision == "defer", policy.allowMetered,
                          let cost = [job.maxCostUSD, route.maxCostUSD].compactMap({ $0 }).max(),
                          spent + cost <= cap else { continue }
                } else {
                    guard policy.minimumRemainingPercent < 100 else { continue }
                    if !policy.preferSubscriptions, let paid = decision.routeId,
                       !job.eligibleRouteIds.prefix(while: { $0 != paid }).contains(route.routeId) { continue }
                }
                keys.insert(key)
            }
        }
        collect(keys, from: first.report, snapshot: snapshot)
    }

    /// No plan was possible. Look for stale required evidence, including
    /// the original canonical profile of a held alias outside today's queue.
    init(request: WorkloadRequest, snapshot: StatusSnapshot, at now: Date, active: [ReservationRecord],
         quotaPolicy: QuotaPolicy? = nil) {
        let routes = Dictionary(uniqueKeysWithValues: request.routes.map { ($0.routeId, $0) })
        var required = Set(active.flatMap { [$0.poolKey, "\($0.providerId)/\($0.pool)"] })
        // A protected alias can be outside both the route list and the active ledger.
        if let quotaPolicy { required.formUnion(quotaPolicy.reserves.map(\.address)) }
        for work in request.inFlight {
            guard let route = routes[work.routeId], (route.pool == "wallet") == (work.maxCostUSD != nil) else { return }
            required.insert("\(route.providerId)/\(route.pool)")
        }
        let report = RecommendationEngine.evaluate(snapshot, at: now)
        collect(required, from: report, snapshot: snapshot)
        guard !isEmpty else { return }
        // A partial publication may restore active work before it restores
        // the queue's subscriptions. Don't fall through to paid work then.
        let eligible = Set(request.jobs.flatMap(\.eligibleRouteIds))
        let subscriptions = request.routes.filter { eligible.contains($0.routeId) && $0.pool != "wallet" }
        collect(Set(subscriptions.map { "\($0.providerId)/\($0.pool)" }), from: report, snapshot: snapshot)
    }

    private mutating func collect(_ keys: Set<String>, from report: RecommendationReport, snapshot: StatusSnapshot) {
        let providers = Dictionary(grouping: snapshot.providers, by: \.id)
        for pool in report.excluded where keys.contains(pool.poolKey) {
            guard let row = providers[pool.providerId]?.first else { continue }
            if pool.pool == "wallet", let balance = row.balance,
               balance.scope != "account" || balance.unit != "USD" || balance.kind != "remaining" {
                continue
            }
            let identity = pool.reasonCodes.contains("unverified_identity")
            guard identity || pool.reasonCodes.contains("stale_observation") ||
                    pool.reasonCodes.contains("reset_passed") ||
                    (pool.reasonCodes.contains("not_ready") && row.state == "loading") else { continue }
            needed[pool.poolKey] = Observation(providerId: row.id, measured: row.asOf,
                                               identity: row.codexIdentity?.observedAt,
                                               needsIdentity: identity)
        }
    }

    private func hasUpdates(_ snapshot: StatusSnapshot, at now: Date) -> Bool {
        guard snapshot.generatedAt <= now else { return false }
        let providers = Dictionary(grouping: snapshot.providers, by: \.id)
        for old in needed.values {
            guard let row = providers[old.providerId]?.first, row.state == "ready", row.staleSince == nil,
                  let measured = row.asOf, measured <= now, now.timeIntervalSince(measured) < QuotaRules.freshness
            else { return false }
            if old.needsIdentity {
                guard let identity = row.codexIdentity, identity.observedAt > (old.identity ?? .distantPast),
                      measured >= (old.measured ?? .distantPast) else { return false }
            } else if measured <= (old.measured ?? .distantPast) { return false }
        }
        // Check whole pools and verified aliases only after the timestamps
        // advance. A fresh measurement of exhaustion is a real answer too.
        let report = RecommendationEngine.evaluate(snapshot, at: now)
        let measured = report.ranked + report.metered + report.excluded.filter {
            $0.reasonCodes.contains("exhausted") || $0.reasonCodes.contains("empty_balance")
        }
        let complete = Set(measured.flatMap { pool in pool.providerIds.map { "\($0)/\(pool.pool)" } })
        return needed.keys.allSatisfy(complete.contains)
    }

    func wait(
        seconds: Int, clock: ObservationWaitClock, initial: Data, read: () throws -> Data, now: () -> Date
    ) throws {
        let deadline = clock.instant() + .seconds(seconds)
        var previous = initial
        while true {
            let remaining = clock.instant().duration(to: deadline)
            guard remaining > .zero else { return }
            try clock.sleep(min(.milliseconds(250), remaining))
            guard clock.instant() < deadline else { return } // final evaluation reads again
            let bytes = try read()
            guard bytes != previous else { continue }
            previous = bytes
            if hasUpdates(try RecommendationCommand.decodeSnapshot(bytes), at: now()) { return }
        }
    }
}
