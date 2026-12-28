import CryptoKit
import Foundation

package enum T3RouteError: String, Error {
    case catalogUnreadable = "t3_catalog_unreadable"
    case catalogTooLarge = "t3_catalog_too_large"
    case invalidCatalog = "invalid_t3_catalog"
    case ambiguousCatalog = "ambiguous_t3_catalog"
    case verificationUnreadable = "t3_verification_unreadable"
    case verificationTooLarge = "t3_verification_too_large"
    case invalidVerification = "invalid_t3_verification"
    case unsupportedVerificationVersion = "unsupported_t3_verification_version"
    case selectorMismatch = "t3_selector_mismatch"
    case routeUnavailable = "t3_route_unavailable"
    case missingProfile = "t3_profile_unverified"
    case conflictingVerification = "conflicting_t3_verification"
    case fundingMismatch = "t3_funding_mismatch"
    case unknownAlias = "unknown_t3_route_alias"
}

/// The public capability export describes worker availability only.
struct T3CapabilityCatalog: Decodable {
    static let maxBytes = 1_048_576
    static let maxInstances = 256
    static let maxModels = 4_096
    static let maxJSONDepth = 32

    private struct Provider: Decodable {
        struct Model: Decodable { let id: String }

        let canRunChildTask: Bool
        let canRunCrossProviderChildTask: Bool
        let driverKind: String
        let models: [Model]?
        let omittedModels: Int?
        let providerInstanceId: String
    }

    private enum InteractionMode: String, Decodable { case `default`, plan }

    private let inheritedProviderInstanceId: String?
    private let interactionMode: InteractionMode
    private let runtimeMode: String
    private let providers: [Provider]

    private enum CodingKeys: String, CodingKey {
        case inheritedProviderInstanceId, interactionMode, runtimeMode, providers
    }

    struct Inventory: Encodable {
        let coordinatorVersion = 1
        let inventoryVersion = 1
        let partial: Bool
        let instances: [Instance]

        struct Instance: Encodable {
            let instanceId: String?
            let instanceSelector: String?
            let status: Availability
            let partial: Bool
            let omittedModels: Int?
            let models: [Model]
        }

        struct Model: Encodable {
            let model: String?
            let selector: String?
            let status: Availability
        }

        typealias Availability = T3Availability
    }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        inheritedProviderInstanceId = try fields.decode(String?.self, forKey: .inheritedProviderInstanceId)
        interactionMode = try fields.decode(InteractionMode.self, forKey: .interactionMode)
        runtimeMode = try fields.decode(String.self, forKey: .runtimeMode)
        providers = try fields.decode([Provider].self, forKey: .providers)
    }

    static func discover(_ data: Data) throws -> Inventory {
        guard data.count <= maxBytes else { throw T3RouteError.catalogTooLarge }
        let catalog: Self
        do {
            try JSONFrameGuard.check(data, maxDepth: maxJSONDepth)
            catalog = try JSONDecoder().decode(Self.self, from: data)
        } catch {
            throw T3RouteError.invalidCatalog
        }
        return try catalog.inventory()
    }

    private func inventory() throws -> Inventory {
        guard providers.count <= Self.maxInstances, !runtimeMode.isEmpty,
              inheritedProviderInstanceId != "" else { throw T3RouteError.invalidCatalog }
        let context = Self.selector(["context-v1", inheritedProviderInstanceId ?? "", interactionMode.rawValue,
                                     runtimeMode])
        var seenInstances = Set<Data>()
        var modelCount = 0
        let instances = try providers.sorted { $0.providerInstanceId < $1.providerInstanceId }.map { provider in
            let id = provider.providerInstanceId
            let models = provider.models ?? []
            modelCount += models.count
            guard !provider.driverKind.isEmpty, !id.isEmpty, modelCount <= Self.maxModels,
                  (provider.omittedModels ?? 0) >= 0 else { throw T3RouteError.invalidCatalog }
            guard seenInstances.insert(Data(id.utf8)).inserted else { throw T3RouteError.ambiguousCatalog }

            let safeID = id.utf8.allSatisfy { $0 < 128 } && T3Bindings.Binding.validInstanceId(id)
            let instance = safeID ? Self.selector(["instance-v1", provider.driverKind, id]) : nil
            let availability = instanceAvailability(provider, safeID: safeID)
            var seenModels = Set<Data>()
            let pairs: [Inventory.Model] = try models.sorted { $0.id < $1.id }.map { model in
                guard !model.id.isEmpty else { throw T3RouteError.invalidCatalog }
                guard seenModels.insert(Data(model.id.utf8)).inserted else { throw T3RouteError.ambiguousCatalog }
                let validModelId = model.id.utf8.count <= 128 && model.id.utf8.allSatisfy { $0 < 128 }
                    && !model.id.contains("..")
                    && T3Bindings.Binding.validModelId(model.id)
                let modelId = validModelId ? model.id : nil
                let leaf = model.id.lowercased().split(separator: "/").last
                let supported = validModelId && leaf.map(T3Bindings.Binding.isConcrete) == true
                let selector: String?
                if let instance, let modelId {
                    selector = Self.selector(["model-v1", instance, modelId, context])
                } else {
                    selector = nil
                }
                return Inventory.Model(model: modelId, selector: selector,
                                       status: supported ? availability : .unsupportedModelId)
            }
            return Inventory.Instance(instanceId: safeID ? id : nil, instanceSelector: instance, status: availability,
                                      partial: models.isEmpty || (provider.omittedModels ?? 0) > 0,
                                      omittedModels: provider.omittedModels, models: pairs)
        }
        return Inventory(partial: instances.isEmpty || instances.contains(where: \.partial), instances: instances)
    }

    private func instanceAvailability(_ provider: Provider, safeID: Bool) -> Inventory.Availability {
        guard safeID else { return .unsupportedInstanceId }
        guard provider.canRunChildTask else { return .childTaskUnavailable }
        if provider.canRunCrossProviderChildTask { return .candidate }
        guard let inheritedProviderInstanceId else { return .inheritedInstanceUnknown }
        return inheritedProviderInstanceId.utf8.elementsEqual(provider.providerInstanceId.utf8)
            ? .candidate : .crossProviderUnavailable
    }

    // Length prefixes preserve field boundaries. A full digest fits the v1 route ID limit.
    static func selector(_ fields: [String]) -> String {
        let input = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(input.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

package enum T3Availability: String, Encodable, Sendable {
    case candidate
    case unsupportedInstanceId = "unsupported_instance_id"
    case unsupportedModelId = "unsupported_model_id"
    case childTaskUnavailable = "child_task_unavailable"
    case crossProviderUnavailable = "cross_provider_unavailable"
    case inheritedInstanceUnknown = "inherited_instance_unknown"
}

/// JSONDecoder ignores repeated keys. Check them before decoding the small set
/// of fields we use, while allowing ordinary JSON in ignored metadata.
enum JSONFrameGuard {
    private enum Failure: Error { case invalid }
    // Capture an original object slice when a nested document has its own
    // lexical rules (literal IDs, decimal precision and byte limit).
    @discardableResult
    static func check(_ data: Data, maxDepth: Int, capture: [String]? = nil) throws -> Data? {
        let invalid = Failure.invalid
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { throw invalid }
        let bytes = Array(data)
        var stack: [Set<String>?] = []
        var path: [String] = []
        var startObject: Int?
        var captured: Data?
        var index = 0
        var previous: UInt8?
        let decoder = JSONDecoder()
        func skipWhitespace() {
            while index < bytes.count, [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
        }
        while index < bytes.count {
            skipWhitespace()
            guard index < bytes.count else { break }
            let byte = bytes[index]
            index += 1
            switch byte {
            case 123, 91: // { [
                guard stack.count < maxDepth else { throw invalid }
                if byte == 123, path == capture { startObject = index - 1 }
                path.append("")
                stack.append(byte == 123 ? [] : nil)
            case 125, 93: // } ]
                guard previous != 44, !stack.isEmpty else { throw invalid }
                stack.removeLast()
                path.removeLast()
                if let startObject, path == capture {
                    captured = Data(bytes[startObject..<index])
                }
            case 34: // string
                let start = index - 1
                while index < bytes.count, bytes[index] != 34 {
                    guard bytes[index] >= 32 else { throw invalid }
                    index += bytes[index] == 92 ? 2 : 1
                }
                guard index < bytes.count else { throw invalid }
                index += 1
                let end = index
                skipWhitespace()
                if index < bytes.count, bytes[index] == 58 {
                    let key = try decoder.decode(String.self, from: Data(bytes[start..<end]))
                    guard !stack.isEmpty, stack[stack.count - 1]?.insert(key).inserted == true
                    else { throw invalid }
                    path[path.count - 1] = key
                }
            default:
                break // JSONDecoder checks the grammar and field types.
            }
            previous = byte
        }
        guard stack.isEmpty else { throw invalid }
        return captured
    }
}
