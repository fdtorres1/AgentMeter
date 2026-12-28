import AgentMeterStatusKit
import Foundation

/// A deliberately narrow projection. Never encode a snapshot, report, target,
/// reservation or caller-controlled identifier into a tool response.
struct MCPTools {
    typealias Object = MCPServer.Object
    static let recommend = "agentmeter_recommend"
    static let preview = "agentmeter_preview"
    static let names = [recommend, preview]
    let preferences: String?
    let policy: String?
    let snapshotURL: URL?
    let ledgerDirectory: URL?
    let now: () -> Date

    static func list() throws -> [Object] {
        let annotations = ["readOnlyHint": true, "destructiveHint": false,
                           "idempotentHint": true, "openWorldHint": false]
        let empty: Object = ["type": "object", "properties": Object(), "additionalProperties": false]
        let queue = try JSONSerialization.jsonObject(with: Data(CoordinatorSchema.routingQueue.document.utf8))
        return [
            ["name": recommend, "annotations": annotations, "inputSchema": empty,
             "description": "Rank included quota from the local snapshot before slot and reserve checks. No arguments."],
            ["name": preview, "annotations": annotations, "inputSchema": queue,
             "description": """
             Preview a routing queue against verified operator preferences and held slots. \
             Send only opaque IDs and known task types, never prompts or paths. \
             Job and route indexes start at zero in jobs and saved routes. \
             For deferred jobs, use retryGuidance to decide when to replan. No reservation or spending.
             """]
        ]
    }

    func call(_ name: String, arguments: Data) throws -> Object {
        let payload: Object
        do {
            if name == Self.recommend {
                guard let fields = try JSONSerialization.jsonObject(with: arguments) as? Object, fields.isEmpty else {
                    throw CoordinatorFailure.invalidArguments
                }
                let report = RecommendationEngine.evaluate(try snapshot(), at: now())
                payload = try ranking(report)
            } else {
                guard let preferences else {
                    return try Self.result(["error": ["code": "preferences_required",
                        "message": "Restart with --preferences FILE containing verified routes and task allowlists."]])
                }
                // Gate even task and route validation on access. Check again after
                // any ledger wait so a slow read cannot prolong old evidence.
                _ = try snapshot()
                let (request, routes) = try CoordinatorPlanning.resolve(
                    queue: arguments, preferences: CoordinatorCommand.readPreferences(preferences)
                )
                let quota = try policy.map {
                    try QuotaPolicy.decode(CoordinatorCommand.readFile(
                        $0, limit: QuotaPolicy.maxBytes, unreadable: QuotaPolicyError.unreadable,
                        oversized: QuotaPolicyError.tooLarge
                    ))
                }
                let ledger = ReservationLedger(directory: ledgerDirectory ?? ReservationLedger.defaultDirectory)
                let active = try ledger.reservations()
                let current = try snapshot()
                let evaluation = try CoordinatorPlanning.evaluate(
                    request: request, routes: routes, active: active,
                    quotaPolicy: quota, loadSnapshot: { current }, now: now
                )
                payload = decisions(evaluation)
            }
        } catch {
            return try Self.result(["error": Self.diagnostic(error)])
        }
        return try Self.result(payload)
    }

    private func snapshot() throws -> StatusSnapshot {
        try RecommendationCommand.decodeSnapshot(CoordinatorCommand.readSnapshot(snapshotURL ?? StatusPaths.snapshotFileURL))
    }

    private static func result(_ payload: Object) throws -> Object {
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        let text = String(decoding: bytes, as: UTF8.self)
        return ["structuredContent": payload, "content": [["type": "text", "text": text]], "isError": payload["error"] != nil]
    }

    private static func diagnostic(_ error: Error) -> [String: String] {
        let code: String
        let message: String
        switch error {
        case let failure as RecommendationCommand.Failure:
            code = failure.rawValue
            message = "Check Enable agent & CLI access in Settings → General, app version and snapshot availability."
        case let failure as RoutingPreferencesError:
            code = failure.rawValue
            message = "Check the v1 queue schema and validated preferences, including task and route allowlists."
        case let failure as QuotaPolicyError:
            code = failure.rawValue
            message = "Check the operator's v1 quota policy and fresh measurements for protected pools."
        case let failure as CoordinatorFailure:
            code = failure.rawValue
            message = "Check tool arguments and the operator's verified preferences file."
        case let failure as ReservationError:
            code = failure.rawValue
            message = "Check local holds, job conflicts and current evidence before retrying."
        case let failure as WorkloadValidationError:
            code = failure.rawValue
            message = "Check queue limits, policy and outside work against current measurements."
        default:
            code = "recommendation_unavailable"
            message = "Check local usage and routing setup."
        }
        return ["code": code, "message": message]
    }

    private func ranking(_ report: RecommendationReport) throws -> Object {
        guard report.ranked.count + report.excluded.count <= 512 else {
            throw RecommendationCommand.Failure.recommendationUnavailable
        }
        let date = ISO8601DateFormatter()
        func row(_ pool: RecommendationPool) -> Object {
            var fields: Object = ["provider": Self.family(pool.providerId), "pool": pool.pool,
                                  "reasonCodes": pool.reasonCodes]
            fields["remainingPercent"] = pool.remainingPercent
            fields["limitingWindow"] = pool.limitingWindow
            fields["earliestResetAt"] = pool.earliestResetAt.map(date.string)
            fields["validUntil"] = pool.validUntil.map(date.string)
            return fields
        }
        return ["advisory": true, "evaluatedAt": date.string(from: report.evaluatedAt),
                "decision": report.decision, "ranked": report.ranked.map(row),
                "excluded": report.excluded.filter { $0.pool != "wallet" }.map(row)]
    }

    private static func family(_ id: String) -> String {
        QuotaRules.isCodex(id) ? "codex" : id
    }

    private func decisions(_ evaluation: CoordinatorPlanning) -> Object {
        let date = ISO8601DateFormatter()
        let plan = evaluation.preview.plan
        let routes = evaluation.request.routes
        // Preserve per-route timing without exposing IDs or repeating the same
        // instruction for every equivalent route in a large queue.
        struct Hint: Hashable {
            let actions: [RetryAction]
            let recheckAfter: Date?
        }
        func guidance(_ byRoute: [String: RetryRouteGuidance]) -> [Object] {
            var groups: [Hint: [Int]] = [:]
            for (index, route) in routes.enumerated() {
                guard let retry = byRoute[route.routeId] else { continue }
                let hint = Hint(actions: retry.actions, recheckAfter: retry.recheckAfter)
                groups[hint, default: []].append(index)
            }
            return groups.sorted { $0.value[0] < $1.value[0] }.map { hint, indexes in
                var entry: Object = ["routeIndexes": indexes, "actions": hint.actions.map(\.rawValue)]
                entry["recheckAfter"] = hint.recheckAfter.map(date.string)
                return entry
            }
        }

        let rows = plan.decisions.enumerated().map { index, decision -> Object in
            var fields: Object = ["jobIndex": index, "decision": decision.decision, "reasonCodes": decision.reasonCodes,
                                  "blockedReasonCodes": Set(decision.blocked.flatMap(\.reasonCodes)).sorted()]
            if let route = routes.firstIndex(where: { $0.routeId == decision.routeId }) {
                fields["routeIndex"] = route
                fields["provider"] = Self.family(routes[route].providerId)
                fields["pool"] = routes[route].pool
                fields["funding"] = decision.funding
                fields["maxCostUSD"] = decision.maxCostUSD
                fields["validUntil"] = decision.validUntil.map(date.string)
            } else if let byRoute = evaluation.preview.retryGuidance[decision.jobId] {
                fields["retryGuidance"] = guidance(byRoute)
            }
            return fields
        }
        return ["advisory": true, "dryRun": true, "evaluatedAt": date.string(from: plan.evaluatedAt), "decisions": rows]
    }
}
