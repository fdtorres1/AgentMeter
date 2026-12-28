import AgentMeterStatusKit
import Foundation

/// Safe to report verbatim. Never expose input values or decoder errors.
public enum RoutingPreferencesError: String, Error, LocalizedError, Sendable {
    case preferencesTooLarge = "routing_preferences_too_large"
    case queueTooLarge = "routing_queue_too_large"
    case invalidPreferences = "invalid_routing_preferences"
    case invalidQueue = "invalid_routing_queue"
    case unsupportedPreferencesVersion = "unsupported_routing_preferences_version"
    case unsupportedQueueVersion = "unsupported_routing_queue_version"
    case invalidRoute = "invalid_routing_route"
    case conflictingRoute = "conflicting_routing_route"
    case invalidTask = "invalid_routing_task"
    case unknownTaskType = "unknown_task_type"
    case unknownRoute = "unknown_routing_route"
    case routeNotAllowed = "routing_route_not_allowed"
    case noCompatibleRoutes = "no_compatible_routes"
    case invalidPolicy = "invalid_routing_policy"
    case invalidJob = "invalid_routing_job"
    case invalidInFlight = "invalid_routing_in_flight"
    case invalidRouteCost = "invalid_routing_route_cost"
    case expansionTooLarge = "routing_expansion_too_large"

    public var errorDescription: String? { rawValue }
}

public enum RoutingPreferences {
    public static let maxInputBytes = WorkloadPlanner.maxRequestBytes

    public struct Expansion: Sendable {
        public let workloadData: Data
        public let bindingsData: Data
    }

    public static func validate(_ preferencesData: Data) throws {
        _ = try decodePreferences(preferencesData)
    }

    public static func expand(queueData: Data, preferencesData: Data) throws -> Expansion {
        let preferences = try decodePreferences(preferencesData)
        let queue = try RoutingJSON.decode(
            Queue.self, data: queueData, fields: Queue.fields, tooLarge: .queueTooLarge, invalid: .invalidQueue
        )
        guard queue.queueVersion == 1 else { throw RoutingPreferencesError.unsupportedQueueVersion }
        guard (1...512).contains(queue.jobs.count), queue.inFlight.count <= 512 else {
            throw RoutingPreferencesError.invalidQueue
        }
        try queue.policy?.validate()

        let routeIds = Set(preferences.routes.map(\.routeId))
        let allowlists = Dictionary(uniqueKeysWithValues: preferences.tasks.map { ($0.taskType, $0.eligibleRouteIds) })
        var costs: [String: Decimal] = [:]
        let routeCosts = queue.routeCosts ?? []
        guard routeCosts.count <= routeIds.count else { throw RoutingPreferencesError.invalidRouteCost }
        for cost in routeCosts {
            guard routeIds.contains(cost.routeId) else { throw RoutingPreferencesError.unknownRoute }
            guard costs[cost.routeId] == nil, validCost(cost.maxCostUSD) else {
                throw RoutingPreferencesError.invalidRouteCost
            }
            costs[cost.routeId] = cost.maxCostUSD
        }

        var jobIds = Set<String>()
        var eligibilityCount = 0
        let jobs = try queue.jobs.map { job in
            guard validID(job.jobId), validID(job.taskType), jobIds.insert(job.jobId).inserted,
                  (-1_000_000...1_000_000).contains(job.priority), job.maxCostUSD.map(validCost) ?? true else {
                throw RoutingPreferencesError.invalidJob
            }
            guard let saved = allowlists[job.taskType] else { throw RoutingPreferencesError.unknownTaskType }
            var eligible = saved
            if let requested = job.eligibleRouteIds {
                let restriction = Set(requested)
                guard restriction.count == requested.count else { throw RoutingPreferencesError.invalidJob }
                guard restriction.isSubset(of: routeIds) else { throw RoutingPreferencesError.unknownRoute }
                guard restriction.isSubset(of: Set(saved)) else { throw RoutingPreferencesError.routeNotAllowed }
                eligible = saved.filter(restriction.contains)
            }
            guard !eligible.isEmpty else { throw RoutingPreferencesError.noCompatibleRoutes }
            eligibilityCount += eligible.count
            guard eligibilityCount <= 8_192 else { throw RoutingPreferencesError.expansionTooLarge }
            return Workload.Job(
                jobId: job.jobId, eligibleRouteIds: eligible, priority: job.priority, maxCostUSD: job.maxCostUSD
            )
        }

        for active in queue.inFlight {
            guard validID(active.jobId), jobIds.insert(active.jobId).inserted,
                  active.maxCostUSD.map(validCost) ?? true else { throw RoutingPreferencesError.invalidInFlight }
            guard routeIds.contains(active.routeId) else { throw RoutingPreferencesError.unknownRoute }
        }
        let workload = Workload(
            routes: preferences.routes.map {
                Workload.Route(routeId: $0.routeId, providerId: $0.providerId, pool: $0.pool, maxCostUSD: costs[$0.routeId])
            },
            jobs: jobs, inFlight: queue.inFlight, policy: queue.policy
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let workloadData = try encoder.encode(workload)
        guard workloadData.count <= WorkloadPlanner.maxRequestBytes else {
            throw RoutingPreferencesError.expansionTooLarge
        }
        return try Expansion(workloadData: workloadData, bindingsData: encoder.encode(Bindings(bindings: preferences.routes)))
    }

    public static let examplePreferences = Data(("""
    {
      "preferencesVersion": 1,
      "routes": [
        {
          "routeId": "build",
          "providerId": "codex",
          "pool": "shared",
          "instanceId": "demo-codex",
          "model": "demo-coding-model"
        },
        {
          "routeId": "research",
          "providerId": "antigravity",
          "pool": "gemini",
          "instanceId": "demo-antigravity",
          "model": "gemini-demo-research-model"
        }
      ],
      "tasks": [
        { "taskType": "coding", "eligibleRouteIds": ["build"] },
        { "taskType": "review", "eligibleRouteIds": ["build"] },
        { "taskType": "research", "eligibleRouteIds": ["research", "build"] },
        { "taskType": "summarize", "eligibleRouteIds": ["research"] }
      ]
    }
    """ + "\n").utf8)

    private static func decodePreferences(_ data: Data) throws -> Preferences {
        let preferences = try RoutingJSON.decode(
            Preferences.self, data: data, fields: Preferences.fields, tooLarge: .preferencesTooLarge,
            invalid: .invalidPreferences
        )
        guard preferences.preferencesVersion == 1 else { throw RoutingPreferencesError.unsupportedPreferencesVersion }
        guard (1...128).contains(preferences.routes.count), (1...128).contains(preferences.tasks.count) else {
            throw RoutingPreferencesError.invalidPreferences
        }
        var routeIds = Set<String>()
        var profilesByInstance: [String: String] = [:]
        var workers = Set<Worker>()
        for route in preferences.routes {
            guard validID(route.routeId), validID(route.providerId, extra: [58], limit: 128), validID(route.pool),
                  validID(route.instanceId), validID(route.model, extra: [46, 47, 58], limit: 128),
                  !route.model.contains(".."), !route.model.contains("//"), !route.model.hasSuffix("/") else {
                throw RoutingPreferencesError.invalidRoute
            }
            let worker = Worker(instanceId: route.instanceId, model: route.model)
            guard routeIds.insert(route.routeId).inserted, workers.insert(worker).inserted,
                  profilesByInstance[route.instanceId, default: route.providerId] == route.providerId else {
                throw RoutingPreferencesError.conflictingRoute
            }
            profilesByInstance[route.instanceId] = route.providerId
        }
        var taskTypes = Set<String>()
        for task in preferences.tasks {
            let eligible = Set(task.eligibleRouteIds)
            guard validID(task.taskType), taskTypes.insert(task.taskType).inserted, !eligible.isEmpty,
                  eligible.count == task.eligibleRouteIds.count else { throw RoutingPreferencesError.invalidTask }
            guard eligible.isSubset(of: routeIds) else { throw RoutingPreferencesError.unknownRoute }
        }
        return preferences
    }

    private static func validID(_ id: String, extra: Set<UInt8> = [], limit: Int = 64) -> Bool {
        func alphanumeric(_ byte: UInt8) -> Bool {
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
        }
        return id.utf8.count <= limit && id.utf8.first.map(alphanumeric) == true
            && id.utf8.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 95 || extra.contains($0) }
    }

    private static func validCost(_ value: Decimal) -> Bool {
        guard value.isFinite, value > 0, value <= 1_000_000 else { return false }
        var value = value
        var cents = Decimal()
        NSDecimalRound(&cents, &value, 2, .plain)
        return value == cents
    }

    private struct Preferences: Decodable {
        static let fields: [String: Set<String>] = [
            "": ["preferencesVersion", "routes", "tasks"],
            "routes": ["routeId", "providerId", "pool", "instanceId", "model"],
            "tasks": ["taskType", "eligibleRouteIds"]
        ]

        struct Task: Decodable {
            let taskType: String
            let eligibleRouteIds: [String]
        }

        let preferencesVersion: Int
        let routes: [Binding]
        let tasks: [Task]
    }

    private struct Worker: Hashable {
        let instanceId: String
        let model: String
    }

    private struct Binding: Codable {
        let routeId: String
        let providerId: String
        let pool: String
        let instanceId: String
        let model: String
    }

    private struct Bindings: Encodable {
        let bindingsVersion = 1
        let bindings: [Binding]
    }

    private struct Queue: Decodable {
        static let fields: [String: Set<String>] = [
            "": ["queueVersion", "policy", "jobs", "inFlight", "routeCosts"],
            "policy": ["preferSubscriptions", "prioritizeExpiringQuota", "minimumRemainingPercent",
                       "maxConcurrentPerPool", "allowMetered", "maxSpendUSD"],
            "jobs": ["jobId", "taskType", "eligibleRouteIds", "priority", "maxCostUSD"],
            "inFlight": ["jobId", "routeId", "maxCostUSD"],
            "routeCosts": ["routeId", "maxCostUSD"]
        ]

        struct Job: Decodable {
            let jobId: String
            let taskType: String
            let eligibleRouteIds: [String]?
            let priority: Int
            let maxCostUSD: Decimal?
        }

        struct RouteCost: Decodable {
            let routeId: String
            let maxCostUSD: Decimal
        }

        let queueVersion: Int
        let policy: Policy?
        let jobs: [Job]
        let inFlight: [Active]
        let routeCosts: [RouteCost]?
    }

    private struct Policy: Codable {
        let preferSubscriptions: Bool?
        let prioritizeExpiringQuota: Bool?
        let minimumRemainingPercent: Decimal?
        let maxConcurrentPerPool: Int?
        let allowMetered: Bool?
        let maxSpendUSD: Decimal?

        func validate() throws {
            guard minimumRemainingPercent.map({ (0...100).contains($0) }) ?? true,
                  maxConcurrentPerPool.map({ (1...64).contains($0) }) ?? true,
                  maxSpendUSD.map({ $0 == 0 || RoutingPreferences.validCost($0) }) ?? true else {
                throw RoutingPreferencesError.invalidPolicy
            }
        }
    }

    private struct Active: Codable {
        let jobId: String
        let routeId: String
        let maxCostUSD: Decimal?
    }

    private struct Workload: Encodable {
        struct Route: Encodable {
            let routeId: String
            let providerId: String
            let pool: String
            let maxCostUSD: Decimal?
        }

        struct Job: Encodable {
            let jobId: String
            let eligibleRouteIds: [String]
            let priority: Int
            let maxCostUSD: Decimal?
        }

        let requestVersion = 1
        let routes: [Route]
        let jobs: [Job]
        let inFlight: [Active]
        let policy: Policy?
    }
}
