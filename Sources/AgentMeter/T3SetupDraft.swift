import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import Foundation

struct T3SetupProfile: Identifiable, Equatable {
    let id: String
    let name: String

    static func options(_ providers: [any UsageProvider]) -> [Self] {
        providers.compactMap { provider in
            guard QuotaRules.isCodex(provider.id) ||
                    ["claude", "antigravity", "openrouter", "deepseek", "moonshot", "venice"].contains(provider.id)
            else { return nil }
            return Self(id: provider.id, name: provider.displayName)
        }
    }

    // Distinguish identically named local accounts without using sign-in data.
    func title(in profiles: [Self]) -> String {
        profiles.contains { $0.id != id && $0.name == name } ? "\(name) · \(id)" : name
    }
}

/// A draft exists only while the window is open. Confirmations are local to the
/// exact selections and task membership. Reordering doesn't grant new eligibility.
struct T3SetupDraft {
    typealias Choice = T3SetupCatalog.Choice
    typealias Order = T3SetupCatalog.Order
    static let examples = ["coding", "review", "research"]
    private(set) var catalog: T3SetupCatalog?
    private(set) var choices: [Choice] = []
    private(set) var orders = examples.map { Order($0) }
    private(set) var confirmed: Set<String> = []

    var ready: Bool { !choices.isEmpty && confirmed.count == choices.count }
    var full: Bool { choices.count >= WorkloadRequest.maxRoutes }
    var activeOrders: [Order] { orders.filter { !$0.selectors.isEmpty } }

    static func load(_ url: URL) async throws -> Self {
        Self(catalog: try T3SetupCatalog(file: url))
    }

    func reopening(_ url: URL, profiles: [T3SetupProfile]) async throws -> Self {
        guard let catalog else { throw T3RouteError.invalidCatalog }
        let saved = try catalog.reopen(T3PreferencesFile.read(url))
        guard saved.choices.allSatisfy({ choice in profiles.contains { $0.id == choice.provider } })
        else { throw T3RouteError.missingProfile }
        let missing = Self.examples.filter { type in !saved.orders.contains { $0.id == type } }
        return Self(catalog: catalog, choices: saved.choices, orders: saved.orders + missing.map { Order($0) })
    }

    func row(_ id: String) -> T3SetupCatalog.Row? { catalog?.rows.first { $0.id == id } }
    func choice(_ id: String) -> Choice? { choices.first { $0.id == id } }

    mutating func add(_ id: String) {
        guard !full, choice(id) == nil, let entry = row(id), entry.available else { return }
        var next = Choice(id: id)
        if let peer = choices.first(where: { row($0.id)?.instance == entry.instance }) {
            next.provider = peer.provider
            next.funding = peer.funding
        }
        choices.append(next)
    }

    mutating func remove(_ id: String) {
        confirmed.remove(id)
        choices.removeAll { $0.id == id }
        for i in orders.indices { orders[i].selectors.removeAll { $0 == id } }
        pruneUnusedTasks()
    }

    mutating func set(_ key: WritableKeyPath<Choice, String>, _ value: String, for id: String) {
        guard let old = choice(id), old[keyPath: key] != value, let instance = row(id)?.instance else { return }
        for i in choices.indices {
            let other = choices[i].id
            guard other == id || (key != \.pool && row(other)?.instance == instance) else { continue }
            confirmed.remove(other)
            choices[i][keyPath: key] = value
            if key == \.provider { choices[i].funding = "" }
            if key == \.provider || (key == \.funding && !old.funding.isEmpty) { choices[i].pool = "" }
        }
    }

    func canAddTask(_ type: String) -> Bool {
        WorkloadRequest.validID(type) && !orders.contains { $0.id == type } &&
            activeOrders.count < WorkloadRequest.maxRoutes
    }

    mutating func allow(_ type: String, for id: String, enabled: Bool) {
        guard choice(id) != nil else { return }
        if enabled && canAddTask(type) { orders.append(Order(type)) }
        guard let i = orders.firstIndex(where: { $0.id == type }),
              orders[i].selectors.contains(id) != enabled else { return }
        if enabled {
            guard !orders[i].selectors.isEmpty || activeOrders.count < WorkloadRequest.maxRoutes else { return }
            orders[i].selectors.append(id)
        } else {
            orders[i].selectors.removeAll { $0 == id }
            pruneUnusedTasks()
        }
        confirmed.remove(id)
    }

    private mutating func pruneUnusedTasks() {
        orders.removeAll { $0.selectors.isEmpty && !Self.examples.contains($0.id) }
    }

    mutating func move(_ id: String, in type: String, by delta: Int) {
        guard let i = orders.firstIndex(where: { $0.id == type }),
              let index = orders[i].selectors.firstIndex(of: id),
              orders[i].selectors.indices.contains(index + delta) else { return }
        orders[i].selectors.swapAt(index, index + delta)
    }

    func canConfirm(_ id: String) -> Bool {
        guard let choice = choice(id), catalog?.supports(choice) == true else { return false }
        return orders.contains { $0.selectors.contains(id) }
    }

    mutating func confirm(_ id: String, _ enabled: Bool) {
        if enabled && canConfirm(id) { confirmed.insert(id) }
        else { confirmed.remove(id) }
    }

    mutating func invalidate() { confirmed.removeAll() }

    mutating func profilesChanged() {
        invalidate()
        choices = choices.map { Choice(id: $0.id) }
    }

    func preview() async throws -> Data {
        guard ready, let catalog else { throw T3RouteError.invalidVerification }
        return try catalog.generate(choices, orders: activeOrders)
    }
}
