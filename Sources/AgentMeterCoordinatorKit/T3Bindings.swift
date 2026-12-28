import AgentMeterStatusKit
import Foundation

/// Operator attestations. No instance or model can be derived from a quota observation.
struct T3Bindings: Decodable {
    static let maxBytes = 128 * 1024

    struct Binding: Codable {
        let routeId: String
        let providerId: String
        let pool: String
        let instanceId: String
        let model: String

        // These are scope checks, not a catalog of available workers. In particular
        // a shared Claude reading cannot prove Opus capacity, even without an Opus row.
        var hasSupportedScope: Bool {
            let name = model.lowercased()
            guard let leaf = name.split(separator: "/").last,
                  Self.isConcrete(leaf) else { return false }
            switch providerId {
            case "claude":
                return pool == "shared" && name.wholeMatch(
                    of: #/claude-(?:[0-9]+[-.])*(?:sonnet|haiku)(?:[-.][0-9]+)*/#
                ) != nil
            case "antigravity":
                guard !name.contains("/"), !name.hasSuffix("-") else { return false }
                switch pool {
                case "gemini": return name.hasPrefix("gemini-")
                case "thirdParty": return name.hasPrefix("claude-") || name.hasPrefix("gpt-")
                default: return false
                }
            case "openrouter", "deepseek", "moonshot", "venice":
                return pool == "wallet"
            default:
                return QuotaRules.isCodex(providerId) && pool == "shared"
                    && !leaf.hasPrefix("claude-") && !leaf.hasPrefix("gemini-")
            }
        }

        var isValid: Bool {
            WorkloadRequest.validID(routeId) && WorkloadRequest.validID(providerId, qualified: true)
                && WorkloadRequest.validID(pool)
                && Self.validInstanceId(instanceId) && Self.validModelId(model)
                && hasSupportedScope
        }

        static func validInstanceId(_ id: String) -> Bool {
            id.wholeMatch(of: #/[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}/#) != nil
        }

        static func validModelId(_ id: String) -> Bool {
            id.wholeMatch(of: #/(?:[a-zA-Z0-9][a-zA-Z0-9_.-]*\/)?[a-zA-Z0-9][a-zA-Z0-9_.:-]*/#) != nil
        }

        static func isConcrete(_ modelLeaf: Substring) -> Bool {
            !["auto", "default", "unknown"].contains(modelLeaf)
        }
    }

    let bindingsVersion: Int
    let bindings: [Binding]

    static func resolve(_ data: Data, for request: WorkloadRequest) throws -> [String: Binding] {
        guard data.count <= maxBytes else { throw CoordinatorFailure.bindingsTooLarge }
        let file: Self
        do {
            try WorkloadRequest.checkTokens(Array(data), fields: [
                "": ["bindingsVersion", "bindings"],
                "bindings": ["routeId", "providerId", "pool", "instanceId", "model"]
            ])
            file = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw CoordinatorFailure.invalidBindings
        }
        guard file.bindingsVersion == 1 else { throw CoordinatorFailure.unsupportedBindingsVersion }
        guard (1...WorkloadRequest.maxRoutes).contains(file.bindings.count) else {
            throw CoordinatorFailure.invalidBindings
        }

        var routes = [String: Binding]()
        var profiles = [String: String]()
        var pools = [String: [String: String]]()
        for binding in file.bindings {
            guard binding.isValid, routes[binding.routeId] == nil else {
                throw CoordinatorFailure.invalidBindings
            }
            let instance = binding.instanceId
            if let profile = profiles[instance], profile != binding.providerId {
                throw CoordinatorFailure.ambiguousBinding
            }
            if let pool = pools[instance]?[binding.model], pool != binding.pool {
                throw CoordinatorFailure.ambiguousBinding
            }
            routes[binding.routeId] = binding
            profiles[instance] = binding.providerId
            pools[instance, default: [:]][binding.model] = binding.pool
        }
        for route in request.routes {
            guard let binding = routes[route.routeId], binding.providerId == route.providerId,
                  binding.pool == route.pool else { throw CoordinatorFailure.bindingMismatch }
        }
        return routes
    }
}
