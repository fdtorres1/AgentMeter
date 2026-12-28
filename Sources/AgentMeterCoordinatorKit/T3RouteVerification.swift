import AgentMeterStatusKit
import Foundation

/// An operator attests to account and funding per instance, a pool per
/// instance/model pair, and task eligibility by local alias.
enum T3RouteVerification {
    static let maxBytes = RoutingPreferences.maxInputBytes

    static func generate(catalog: T3CapabilityCatalog.Inventory, verified: Data) throws -> Data {
        let verification = try decode(verified)
        var instances = Set<String>()
        var pairs: [String: CatalogPair] = [:]
        for instance in catalog.instances {
            guard let instanceId = instance.instanceId, let instanceSelector = instance.instanceSelector else { continue }
            guard instances.insert(instanceSelector).inserted else { throw T3RouteError.ambiguousCatalog }
            for model in instance.models {
                guard let selector = model.selector, let modelId = model.model else { continue }
                let pair = CatalogPair(instanceId: instanceId, instanceSelector: instanceSelector, modelId: modelId,
                                       available: model.status == .candidate)
                guard pairs.updateValue(pair, forKey: selector) == nil else { throw T3RouteError.ambiguousCatalog }
            }
        }

        var profiles: [String: Verification.Profile] = [:]
        for profile in verification.profiles {
            guard instances.contains(profile.instanceSelector) else { throw T3RouteError.selectorMismatch }
            guard profiles.updateValue(profile, forKey: profile.instanceSelector) == nil else {
                throw T3RouteError.conflictingVerification
            }
        }

        var aliases: [String: String] = [:]
        var usedInstances = Set<String>()
        var usedSelectors = Set<String>()
        let routes = try verification.routes.map { route in
            guard WorkloadRequest.validID(route.alias) else { throw T3RouteError.invalidVerification }
            guard let pair = pairs[route.selector] else { throw T3RouteError.selectorMismatch }
            guard pair.available else { throw T3RouteError.routeUnavailable }
            guard let profile = profiles[pair.instanceSelector] else { throw T3RouteError.missingProfile }
            guard (route.pool == "wallet") == (profile.funding == .metered) else { throw T3RouteError.fundingMismatch }
            // Changing the worker or the declared allowance must not redirect an old route ID.
            let routeId = routeID(selector: route.selector, provider: profile.providerId,
                                  funding: profile.funding, pool: route.pool)
            guard aliases.updateValue(routeId, forKey: route.alias) == nil, usedSelectors.insert(route.selector).inserted
            else { throw T3RouteError.conflictingVerification }
            usedInstances.insert(pair.instanceSelector)
            return T3Bindings.Binding(routeId: routeId, providerId: profile.providerId, pool: route.pool,
                                      instanceId: pair.instanceId, model: pair.modelId)
        }
        guard usedInstances.count == profiles.count else { throw T3RouteError.invalidVerification }

        let tasks = try verification.tasks.map { task in
            let eligible = try task.eligibleAliases.map { alias in
                guard let id = aliases[alias] else { throw T3RouteError.unknownAlias }
                return id
            }
            return RoutingPreferences.Preferences.Task(taskType: task.taskType, eligibleRouteIds: eligible)
        }
        let encoder = StatusJSON.makeEncoder()
        encoder.outputFormatting.insert(.withoutEscapingSlashes)
        let output = try encoder.encode(
            RoutingPreferences.Preferences(preferencesVersion: 1, routes: routes, tasks: tasks)
        )
        try RoutingPreferences.validate(output)
        return output
    }

    private static func decode(_ data: Data) throws -> Verification {
        guard data.count <= maxBytes else { throw T3RouteError.verificationTooLarge }
        let verified: Verification
        do {
            try WorkloadRequest.checkTokens(Array(data), fields: Verification.fields)
            verified = try JSONDecoder().decode(Verification.self, from: data)
        } catch {
            throw T3RouteError.invalidVerification
        }
        guard verified.verificationVersion == 1 else { throw T3RouteError.unsupportedVerificationVersion }
        let limit = 1...WorkloadRequest.maxRoutes
        guard limit.contains(verified.profiles.count), limit.contains(verified.routes.count),
              limit.contains(verified.tasks.count) else { throw T3RouteError.invalidVerification }
        return verified
    }

    private struct CatalogPair {
        let instanceId: String
        let instanceSelector: String
        let modelId: String
        let available: Bool
    }

    static func routeID(selector: String, provider: String, funding: Verification.Funding, pool: String) -> String {
        T3CapabilityCatalog.selector(["route-v1", selector, provider, funding.rawValue, pool])
    }

    struct Verification: Codable {
        static let fields: [String: Set<String>] = [
            "": ["verificationVersion", "profiles", "routes", "tasks"],
            "profiles": ["instanceSelector", "providerId", "funding"],
            "routes": ["alias", "selector", "pool"],
            "tasks": ["taskType", "eligibleAliases"]
        ]

        enum Funding: String, Codable { case included, metered }

        struct Profile: Codable, Equatable {
            let instanceSelector: String
            let providerId: String
            let funding: Funding
        }

        struct Route: Codable {
            let alias: String
            let selector: String
            let pool: String
        }

        struct Task: Codable {
            let taskType: String
            let eligibleAliases: [String]
        }

        let verificationVersion: Int
        let profiles: [Profile]
        let routes: [Route]
        let tasks: [Task]
    }
}
