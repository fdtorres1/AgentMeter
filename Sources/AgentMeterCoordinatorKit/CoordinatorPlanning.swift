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
    let dryRun = true
    package let plan: WorkloadPlan
    package let targets: [CoordinatorTarget]
}

/// Only the preview is a wire type. Keep the input and full report local.
package struct CoordinatorPlanning {
    package let request: WorkloadRequest
    package let policy: WorkloadPolicy
    package let report: RecommendationReport
    package let preview: CoordinatorPreview

    package static func evaluate(
        request data: Data, bindings: Data,
        loadSnapshot: () throws -> StatusSnapshot, now: () -> Date = Date.init
    ) throws -> Self {
        let request = try WorkloadRequest.decode(data)
        let routes = try T3Bindings.resolve(bindings, for: request)
        let snapshot = try loadSnapshot()
        guard snapshot.schemaVersion == statusSnapshotSchemaVersion else {
            throw RecommendationCommand.Failure.snapshotUnsupported
        }
        let defaults = snapshot.planningPolicy ?? WorkloadPolicy()
        guard (try? defaults.validate()) != nil else { throw RecommendationCommand.Failure.snapshotInvalid }
        let report = RecommendationEngine.evaluate(snapshot, at: now())
        let (plan, policy) = try WorkloadPlanner.plan(validated: request, report: report, defaults: defaults)
        let targets = try plan.decisions.compactMap { decision -> CoordinatorTarget? in
            if decision.decision == "defer" { return nil }
            guard decision.decision == "recommend", let id = decision.routeId, let binding = routes[id] else {
                throw RecommendationCommand.Failure.recommendationUnavailable
            }
            return CoordinatorTarget(jobId: decision.jobId, routeId: id,
                                     instanceId: binding.instanceId, model: binding.model)
        }
        return Self(request: request, policy: policy, report: report,
                    preview: CoordinatorPreview(plan: plan, targets: targets))
    }
}
