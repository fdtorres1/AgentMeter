import AgentMeterStatusKit
import Foundation

public enum RetryAction: String, Codable, Sendable {
    case waitForSlot = "wait_for_slot"
    case checkUsageAfterReset = "check_usage_after_reset"
    case refreshUsage = "refresh_usage"
    case fixBinding = "fix_binding"
    case chooseSupportedRoute = "choose_supported_route"
    case obtainAuthorization = "obtain_authorization"
    case setCostBound = "set_cost_bound"
    case reviewBudget = "review_budget"
    case verifyFunds = "verify_funds"
    case reviewPolicy = "review_policy"
    case reviewBlocker = "review_blocker"
}

public struct RetryRouteGuidance: Codable, Equatable, Sendable {
    public let actions: [RetryAction]
    /// Earliest time to seek fresh observations for this route, never an execution time.
    public let recheckAfter: Date?
}

public enum RetryGuidance {
    public typealias ByJob = [String: [String: RetryRouteGuidance]]

    /// Pass the report and resolved policy used to compute the supplied plan.
    public static func evaluate(
        plan: WorkloadPlan, report: RecommendationReport, policy: WorkloadPolicy
    ) -> ByJob {
        evaluate(plan: plan, report: report, policy: policy, poolRules: .init())
    }

    static func evaluate(
        plan: WorkloadPlan, report: RecommendationReport, policy: WorkloadPolicy, poolRules: WorkloadPoolRules
    ) -> ByJob {
        let evidence = RetryEvidence(plan: plan, report: report, policy: policy, poolRules: poolRules)
        var jobs: ByJob = [:]
        for job in plan.decisions where job.decision == "defer" {
            var routes: [String: RetryRouteGuidance] = [:]
            for candidate in job.blocked {
                routes[candidate.routeId] = evidence.guidance(for: candidate)
            }
            jobs[job.jobId] = routes
        }
        return jobs
    }
}

private struct RetryEvidence {
    private static let quotaReasons: Set<String> = ["below_reserve", "exhausted", "quota_exhausted"]
    private static let quotaMetadata: Set<String> = ["included_quota", "grouped_profiles", "excludes_opus"]

    let now: Date
    let policy: WorkloadPolicy
    let poolRules: WorkloadPoolRules
    let pools: [String: [RecommendationPool]]
    let excludedKeys: Set<String>

    init(plan: WorkloadPlan, report: RecommendationReport, policy: WorkloadPolicy, poolRules: WorkloadPoolRules) {
        now = plan.evaluatedAt
        self.policy = policy
        self.poolRules = poolRules
        guard plan.recommendationVersion == 1, report.recommendationVersion == 1,
              plan.advisory, report.advisory, now == report.evaluatedAt,
              now.timeIntervalSince1970.isFinite, report.generatedAt.timeIntervalSince1970.isFinite,
              report.generatedAt <= now else {
            pools = [:]
            excludedKeys = []
            return
        }
        pools = Dictionary(grouping: report.ranked + report.metered + report.excluded, by: \.poolKey)
        excludedKeys = Set(report.excluded.map(\.poolKey))
    }

    func guidance(for candidate: WorkloadCandidate) -> RetryRouteGuidance {
        let matches = candidate.poolKey.flatMap { pools[$0] }
        let pool = matches?.count == 1 ? matches?.first : nil
        var reasons = Set(candidate.reasonCodes)
        if let pool {
            let excluded = excludedKeys.contains(pool.poolKey)
            let reportReasons = Set(pool.reasonCodes).subtracting(Self.quotaMetadata)
            if !reasons.isDisjoint(with: Self.quotaReasons) || (excluded && reasons.contains("excluded_pool")) {
                if excluded, !reportReasons.isEmpty { reasons.remove("excluded_pool") }
                reasons.formUnion(reportReasons)
            }
        }

        let quota = reasons.intersection(Self.quotaReasons)
        var actions = Set(reasons.subtracting(quota).map(Self.action))
        if pool?.funding == "metered", !policy.allowMetered || policy.maxSpendUSD <= 0 {
            actions.insert(.obtainAuthorization)
        }
        var recheckAfter: Date?
        if !quota.isEmpty {
            let minimum = poolRules.admissionThreshold(for: candidate.poolKey ?? "", policy: policy)
            if !(0..<100).contains(minimum) {
                // Even a fully reset window cannot pass a strict 100% reserve.
                actions.insert(.reviewPolicy)
            } else if actions.isEmpty, let pool, let reset = latestBlockingReset(in: pool, reasons: quota, minimum: minimum) {
                actions.insert(.checkUsageAfterReset)
                recheckAfter = reset
            } else {
                actions.insert(.refreshUsage)
            }
        }
        if actions.isEmpty { actions.insert(.reviewBlocker) }
        return RetryRouteGuidance(actions: actions.sorted { $0.rawValue < $1.rawValue }, recheckAfter: recheckAfter)
    }

    private func latestBlockingReset(in pool: RecommendationPool, reasons: Set<String>, minimum: Double) -> Date? {
        guard pool.funding == "included", let measured = pool.measuredAt, measured <= now,
              now.timeIntervalSince(measured) < QuotaRules.freshness,
              let expiry = pool.validUntil, expiry.timeIntervalSince1970.isFinite, expiry > now else { return nil }

        let windows = pool.windows
        let kinds = Set(windows.map(\.window))
        // A verified Codex allowance can report a single window. The other
        // included allowances use a short and a weekly limit together.
        guard kinds.count == windows.count,
              kinds == ["5h", "weekly"] || (windows.count == 1 && QuotaRules.isCodex(pool.providerId)),
              windows.allSatisfy({ Self.valid($0, measured: measured, now: now) }),
              let lowest = windows.map(\.remainingPercent).min(),
              pool.remainingPercent == nil || pool.remainingPercent == lowest else { return nil }

        let blocked = windows.filter { $0.remainingPercent <= minimum }
        if reasons.contains("below_reserve"), !blocked.contains(where: { $0.remainingPercent > 0 }) { return nil }
        if reasons.contains("exhausted") || reasons.contains("quota_exhausted") {
            guard lowest == 0 else { return nil }
        }
        guard let latest = blocked.map(\.resetsAt).max() else { return nil }
        // The coordinator's ISO 8601 encoder emits whole seconds. Round up
        // so an encoded time never precedes a fractional reset time.
        return Date(timeIntervalSince1970: latest.timeIntervalSince1970.rounded(.up))
    }

    private static func valid(_ window: RecommendationWindow, measured: Date, now: Date) -> Bool {
        let kind: QuotaRules.Window
        switch window.window {
        case "5h": kind = .short
        case "weekly": kind = .weekly
        case "30d": kind = .monthly
        default: return false
        }
        return (0...100).contains(window.remainingPercent) && window.resetsAt > now
            && window.resetsAt.timeIntervalSince(measured) <= TimeInterval(kind.rawValue) + 5
    }

    private static func action(for reason: String) -> RetryAction {
        switch reason {
        case "pool_slots_full", "total_slots_full":
            return .waitForSlot
        case "stale_observation", "missing_observation", "future_observation", "future_snapshot", "not_ready",
             "unverified_identity", "identity_unverified", "expired_identity", "unknown_identity",
             "ambiguous_identity", "conflicting_observations", "reset_passed", "expired_reset", "window_expired",
             "missing_reset", "invalid_window", "invalid_windows", "incomplete_windows":
            return .refreshUsage
        case "unknown_pool", "ambiguous_pool", "unsupported_pool", "unknown_funding", "duplicate_provider",
             "missing_binding", "binding_mismatch":
            return .fixBinding
        case "unsupported_provider", "unsupported_usage", "excludes_opus", "unsupported_model", "excluded_model",
             "model_excluded":
            return .chooseSupportedRoute
        case "metered_disabled":
            return .obtainAuthorization
        case "missing_cost_bound":
            return .setCostBound
        case "budget_exceeded":
            return .reviewBudget
        case "insufficient_balance", "empty_balance", "unknown_balance", "key_cap", "spend_only", "unsupported_balance":
            return .verifyFunds
        default:
            return .reviewBlocker
        }
    }
}
