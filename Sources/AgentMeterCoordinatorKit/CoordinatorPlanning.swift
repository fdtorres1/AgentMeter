import AgentMeterStatusKit
import Foundation

package struct CoordinatorTarget: Encodable, Equatable {
    package let jobId: String
    package let routeId: String
    package let instanceId: String
    package let model: String
}

package struct CoordinatorPreview: Encodable {
    let coordinatorVersion = 1
    let dryRun: Bool
    let reservations: [ReservationRecord]?
    package let plan: WorkloadPlan
    package let targets: [CoordinatorTarget]
    package let retryGuidance: RetryGuidance.ByJob
    let quotaPolicy: QuotaPolicyEvidence?

    init(
        reservations: [ReservationRecord]? = nil, plan: WorkloadPlan, targets: [CoordinatorTarget],
        retryGuidance: RetryGuidance.ByJob, quotaPolicy: QuotaPolicyEvidence? = nil
    ) {
        self.dryRun = reservations == nil
        self.reservations = reservations
        self.plan = plan
        self.targets = targets
        self.retryGuidance = retryGuidance
        self.quotaPolicy = quotaPolicy
    }
}

/// Only the preview is a wire type. Keep the input and full report local.
package struct CoordinatorPlanning {
    package let request: WorkloadRequest
    package let policy: WorkloadPolicy
    package let report: RecommendationReport
    package let preview: CoordinatorPreview
    // A hold can depend on a quota that isn't in the queued jobs' evidence.
    package let commitmentDeadline: Date?
    package let commitments: WorkloadCommitments
    private let poolRules: WorkloadPoolRules

    static func resolve(queue: Data, preferences: Data) throws -> (WorkloadRequest, [String: T3Bindings.Binding]) {
        let expanded = try RoutingPreferences.expand(queueData: queue, preferencesData: preferences)
        let request = try WorkloadRequest.decode(expanded.workloadData)
        return (request, try T3Bindings.resolve(expanded.bindingsData, for: request))
    }

    /// The app has no command flags, admission callback or writable storage.
    package static func previewIncluded(
        queue: Data, preferences: Data, snapshot: StatusSnapshot, active: [ReservationRecord], now: () -> Date
    ) throws -> Self {
        let (request, routes) = try resolve(queue: queue, preferences: preferences)
        guard try !request.resolvedPolicy(snapshot.planningPolicy ?? WorkloadPolicy()).allowMetered else {
            throw RoutingPreferencesError.invalidPolicy
        }
        return try evaluate(request: request, routes: routes, active: active, loadSnapshot: { snapshot }, now: now)
    }

    package static func evaluate(
        request data: Data, bindings: Data, active: [ReservationRecord] = [],
        loadSnapshot: () throws -> StatusSnapshot, now: () -> Date = Date.init
    ) throws -> Self {
        let request = try WorkloadRequest.decode(data)
        let routes = try T3Bindings.resolve(bindings, for: request)
        return try evaluate(request: request, routes: routes, active: active, loadSnapshot: loadSnapshot, now: now)
    }

    static func evaluate(
        request: WorkloadRequest, routes: [String: T3Bindings.Binding], active: [ReservationRecord],
        quotaPolicy: QuotaPolicy? = nil, loadSnapshot: () throws -> StatusSnapshot, now: () -> Date
    ) throws -> Self {
        let held = Set(active.map(\.jobId))
        guard request.jobs.allSatisfy({ !held.contains($0.jobId) }),
              request.inFlight.allSatisfy({ !held.contains($0.jobId) }) else { throw ReservationError.conflict }
        guard active.count + request.inFlight.count <= ReservationRecord.maximumCount else {
            throw ReservationError.full
        }
        let snapshot = try loadSnapshot()
        guard snapshot.schemaVersion == statusSnapshotSchemaVersion else {
            throw RecommendationCommand.Failure.snapshotUnsupported
        }
        let defaults = snapshot.planningPolicy ?? WorkloadPolicy()
        guard (try? defaults.validate()) != nil else { throw RecommendationCommand.Failure.snapshotInvalid }
        let report = RecommendationEngine.evaluate(snapshot, at: now())
        let effective = try request.resolvedPolicy(defaults)
        let quota = try quotaPolicy?.resolve(report: report, request: request, policy: effective)
        let rules = quota?.rules ?? WorkloadPoolRules()
        var commitments = WorkloadCommitments()
        var commitmentDeadline: Date?
        if !active.isEmpty {
            // An old hold may be for a profile outside the current route list.
            // Resolve against today's entire report, then seed the planner exactly once.
            let check = ReservationProposal(report: report, policy: effective, claims: [])
            let validated = try check.validate(active: active, at: report.evaluatedAt)
            commitments = validated.commitments
            commitmentDeadline = validated.deadline
        }
        let (plan, policy) = try WorkloadPlanner.plan(
            validated: request, report: report, defaults: defaults, commitments: commitments, poolRules: rules
        )
        let targets = try plan.decisions.compactMap { decision -> CoordinatorTarget? in
            if decision.decision == "defer" { return nil }
            guard decision.decision == "recommend", let id = decision.routeId, let binding = routes[id] else {
                throw RecommendationCommand.Failure.recommendationUnavailable
            }
            return CoordinatorTarget(jobId: decision.jobId, routeId: id,
                                     instanceId: binding.instanceId, model: binding.model)
        }
        let guidance = RetryGuidance.evaluate(plan: plan, report: report, policy: policy, poolRules: rules)
        let preview = CoordinatorPreview(plan: plan, targets: targets, retryGuidance: guidance,
                                         quotaPolicy: quota?.evidence)
        return Self(request: request, policy: policy, report: report, preview: preview,
                    commitmentDeadline: commitmentDeadline, commitments: commitments, poolRules: rules)
    }

    func proposal() throws -> ReservationProposal {
        let routes = Dictionary(uniqueKeysWithValues: request.routes.map { ($0.routeId, $0) })
        let claims = try preview.plan.decisions.compactMap { decision -> ReservationClaim? in
            guard decision.decision == "recommend" else { return nil }
            guard let id = decision.routeId, let route = routes[id] else { throw ReservationError.invalid }
            return ReservationClaim(decision: decision, providerId: route.providerId, pool: route.pool)
        }
        let outside = try request.inFlight.map { work in
            guard let route = routes[work.routeId] else { throw ReservationError.invalid }
            return ReservationInFlight(jobId: work.jobId, providerId: route.providerId, pool: route.pool,
                                       maxCostUSD: work.maxCostUSD)
        }
        var proposal = ReservationProposal(report: report, policy: policy, claims: claims, inFlight: outside)
        proposal.poolRules = poolRules
        return proposal
    }
}
