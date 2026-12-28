import Foundation

/// Only the discovery inventory crosses into setup. Raw export metadata stays out of the draft.
package struct T3SetupCatalog {
    private typealias Verification = T3RouteVerification.Verification
    private let inventory: T3CapabilityCatalog.Inventory

    package struct Row: Identifiable {
        package let id: String
        package let instance: String?
        package let model: String?
        package let status: T3Availability
        package let omitted: Int?
        package var available: Bool { status == .candidate && model != nil }
    }

    package struct Choice: Identifiable {
        package let id: String
        package var provider = ""
        package var funding = ""
        package var pool = ""

        package init(id: String) { self.id = id }
    }

    package struct Order: Identifiable {
        package let id: String
        package var selectors: [String]
        package init(_ task: String, selectors: [String] = []) {
            id = task
            self.selectors = selectors
        }
    }

    package let rows: [Row]
    package var partial: Bool { inventory.partial }

    package init(file: URL) throws {
        guard file.isFileURL else { throw T3RouteError.catalogUnreadable }
        let bytes = try CoordinatorCommand.readFile(file.path, limit: T3CapabilityCatalog.maxBytes,
                                                    unreadable: T3RouteError.catalogUnreadable,
                                                    oversized: T3RouteError.catalogTooLarge)
        inventory = try T3CapabilityCatalog.discover(bytes)
        var rows: [Row] = []
        for instance in inventory.instances {
            for pair in instance.models {
                rows.append(Row(id: pair.selector ?? "unsupported-\(rows.count)", instance: instance.instanceId,
                                model: pair.model, status: pair.status, omitted: nil))
            }
            if instance.partial {
                rows.append(Row(id: "partial-\(rows.count)", instance: instance.instanceId, model: nil,
                                status: instance.status, omitted: instance.omittedModels ?? 0))
            }
        }
        self.rows = rows
    }

    package func supports(_ choice: Choice) -> Bool {
        guard let row = rows.first(where: { $0.id == choice.id }), row.available,
              let instance = row.instance, let model = row.model,
              let funding = Verification.Funding(rawValue: choice.funding),
              (choice.pool == "wallet") == (funding == .metered) else { return false }
        return T3Bindings.Binding(routeId: choice.id, providerId: choice.provider, pool: choice.pool,
                                  instanceId: instance, model: model).isValid
    }

    package func generate(_ choices: [Choice], orders: [Order]) throws -> Data {
        var profiles: [String: Verification.Profile] = [:]
        var routes: [Verification.Route] = []
        for choice in choices {
            guard let instance = inventory.instances.first(where: { instance in
                instance.models.contains { $0.selector == choice.id }
            })?.instanceSelector else { throw T3RouteError.selectorMismatch }
            guard let funding = Verification.Funding(rawValue: choice.funding) else { throw T3RouteError.missingProfile }
            let profile = Verification.Profile(instanceSelector: instance, providerId: choice.provider, funding: funding)
            if let prior = profiles[instance], prior != profile { throw T3RouteError.conflictingVerification }
            profiles[instance] = profile
            // The model selector is already a unique, legal local alias.
            routes.append(.init(alias: choice.id, selector: choice.id, pool: choice.pool))
        }
        let verification = Verification(verificationVersion: 1, profiles: Array(profiles.values), routes: routes,
                                        tasks: orders.map { .init(taskType: $0.id, eligibleAliases: $0.selectors) })
        return try T3RouteVerification.generate(catalog: inventory, verified: JSONEncoder().encode(verification))
    }

    /// Only restore generated routes that still match this exact environment. A matching
    /// identifier proves neither the current login nor funding. Leave funding unselected.
    package func reopen(_ data: Data) throws -> (choices: [Choice], orders: [Order]) {
        let preferences = try RoutingPreferences.decodePreferences(data)
        var selectors: [String: String] = [:]
        let choices = try preferences.routes.map { route in
            guard let row = rows.first(where: { $0.instance == route.instanceId && $0.model == route.model }),
                  row.available,
                  T3RouteVerification.routeID(selector: row.id, provider: route.providerId,
                                              funding: route.pool == "wallet" ? .metered : .included,
                                              pool: route.pool) == route.routeId else {
                throw T3RouteError.selectorMismatch
            }
            selectors[route.routeId] = row.id
            var choice = Choice(id: row.id)
            choice.provider = route.providerId
            choice.pool = route.pool
            return choice
        }
        let orders = preferences.tasks.map { Order($0.taskType, selectors: $0.eligibleRouteIds.compactMap { selectors[$0] }) }
        return (choices, orders)
    }
}
