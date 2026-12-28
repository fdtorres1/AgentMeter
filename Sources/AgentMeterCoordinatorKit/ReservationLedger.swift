import AgentMeterStatusKit
import Foundation

public enum ReservationError: String, Error, LocalizedError, Sendable {
    case busy = "reservation_busy"
    case unsafeStorage = "reservation_unsafe_storage"
    case storageFailure = "reservation_storage_failure"
    case commitUnconfirmed = "reservation_commit_unconfirmed"
    case corrupt = "reservation_corrupt"
    case invalid = "reservation_invalid"
    case conflict = "reservation_job_conflict"
    case unavailable = "reservation_pool_unavailable"
    case expired = "reservation_stale_evidence"
    case full = "reservation_capacity_exceeded"
    case budget = "reservation_budget_exceeded"
    case balance = "reservation_insufficient_balance"
    case notFound = "reservation_not_found"

    public var errorDescription: String? { rawValue }
}

/// Every row is active. validUntil bounds the original advice, never the lifetime of the hold.
public struct ReservationRecord: Codable, Equatable, Sendable {
    public let id: String
    public let jobId: String
    public let providerId: String
    public let pool: String
    public let poolKey: String
    public let funding: String
    public let reservedAt: Date
    public let validUntil: Date
    public let maxConcurrentPerPool: Int
    public let maxCostUSD: Decimal?
    public let maxSpendUSD: Decimal?
}

/// Pair a selected decision with the attested profile on that route, which can
/// differ from both the representative and the profile named in poolKey.
public struct ReservationClaim: Sendable {
    let decision: WorkloadDecision
    let providerId: String
    let pool: String

    public init(decision: WorkloadDecision, providerId: String, pool: String) {
        self.decision = decision
        self.providerId = providerId
        self.pool = pool
    }
}

/// Additional active work declared by the caller, excluding ledger rows.
public struct ReservationInFlight: Sendable {
    let jobId: String
    let providerId: String
    let pool: String
    let maxCostUSD: Decimal?

    public init(jobId: String, providerId: String, pool: String, maxCostUSD: Decimal? = nil) {
        self.jobId = jobId
        self.providerId = providerId
        self.pool = pool
        self.maxCostUSD = maxCostUSD
    }
}

public struct ReservationProposal: Sendable {
    let report: RecommendationReport
    let policy: WorkloadPolicy
    var poolRules = WorkloadPoolRules()
    let claims: [ReservationClaim]
    let inFlight: [ReservationInFlight]

    /// Supply the effective policy, including the intersection of both metered authorizations.
    public init(report: RecommendationReport, policy: WorkloadPolicy, claims: [ReservationClaim],
                inFlight: [ReservationInFlight] = []) {
        self.report = report
        self.policy = policy
        self.claims = claims
        self.inFlight = inFlight
    }
}

/// Only these aggregates cross into the details view.
package struct ReservationTotals: Equatable, Sendable {
    package var slots = 0
    package var expiredAdvice = 0
    package var maxCostUSD: Decimal = 0

    package init() {}
}

public struct ReservationLedger {
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AgentMeterCoordinator", isDirectory: true)
    }

    private let storage: ReservationStorage
    private let clock: () -> Date

    public init(directory: URL = Self.defaultDirectory, clock: @escaping () -> Date = Date.init) {
        storage = ReservationStorage(directory: directory)
        self.clock = clock
    }

    /// Reads never initialize a directory or lock file.
    public func reservations() throws -> [ReservationRecord] {
        try storage.withLock(.inspect) { try $0.read() } ?? []
    }

    /// A periodic observer can skip a busy ledger instead of queuing behind writers.
    package func totals() throws -> ReservationTotals {
        let rows = try storage.withLock(.observe) { try $0.read() } ?? []
        let now = clock()
        return rows.reduce(into: ReservationTotals()) { totals, row in
            totals.slots += 1
            if row.validUntil <= now { totals.expiredAdvice += 1 }
            totals.maxCostUSD += row.maxCostUSD ?? 0
        }
    }

    func reconcile(_ batch: ReservationOutcomes, apply: Bool) throws -> Reconciliation {
        try storage.withLock(apply ? .release : .inspect) { file in
            let active = try file.read()
            let (result, ids) = batch.evaluate(active, apply: apply)
            if apply, !ids.isEmpty {
                try file.replace(active.filter { !ids.contains($0.id) }) {}
            }
            return result
        } ?? batch.evaluate([], apply: apply).0
    }

    /// The synchronous callback must reload the snapshot and plan at the supplied time.
    /// It runs exactly once under the writer lock. Throw to abort the whole batch.
    public func reserve(
        _ evaluate: ([ReservationRecord], Date) throws -> ReservationProposal
    ) throws -> [ReservationRecord] {
        guard let result = try storage.withLock(.reserve, { file in
            let active = try file.read()
            let now = clock()
            let proposal = try evaluate(active, now)
            guard !proposal.claims.isEmpty else { return [ReservationRecord]() }
            let batch = try proposal.validate(active: active, at: now)
            try file.replace(active + batch.rows) {
                // Including time spent staging and syncing the replacement.
                let commit = clock()
                guard commit >= now, commit < batch.deadline else { throw ReservationError.expired }
            }
            return batch.rows
        }) else { throw ReservationError.storageFailure }
        return result
    }

    @discardableResult
    public func release(id: String) throws -> ReservationRecord {
        guard UUID(uuidString: id)?.uuidString == id else { throw ReservationError.invalid }
        guard let result = try storage.withLock(.release, { file in
            var active = try file.read()
            guard let index = active.firstIndex(where: { $0.id == id }) else { throw ReservationError.notFound }
            let removed = active.remove(at: index)
            try file.replace(active) {}
            return removed
        }) else { throw ReservationError.notFound }
        return result
    }
}
