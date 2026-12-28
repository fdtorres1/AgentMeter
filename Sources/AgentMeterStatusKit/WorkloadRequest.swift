import Foundation

/// Local preferences. Paid proposals additionally require explicit per-request consent.
public struct WorkloadPolicy: Codable, Equatable, Sendable {
    package static let maxSupportedConcurrency = 64

    public var preferSubscriptions: Bool
    public var prioritizeExpiringQuota: Bool
    public var minimumRemainingPercent: Double
    public var maxConcurrentPerPool: Int
    /// Settings only. Absence leaves the shared pools independent.
    public var maxConcurrentTotal: Int?
    public var allowMetered: Bool
    public var maxSpendUSD: Decimal

    public init(
        preferSubscriptions: Bool = true,
        prioritizeExpiringQuota: Bool = true,
        minimumRemainingPercent: Double = 10,
        maxConcurrentPerPool: Int = 1,
        maxConcurrentTotal: Int? = nil,
        allowMetered: Bool = false,
        maxSpendUSD: Decimal = 0
    ) {
        self.preferSubscriptions = preferSubscriptions
        self.prioritizeExpiringQuota = prioritizeExpiringQuota
        self.minimumRemainingPercent = minimumRemainingPercent
        self.maxConcurrentPerPool = maxConcurrentPerPool
        self.maxConcurrentTotal = maxConcurrentTotal
        self.allowMetered = allowMetered
        self.maxSpendUSD = maxSpendUSD
    }

    public func validate() throws {
        guard (0...100).contains(minimumRemainingPercent),
              (1...Self.maxSupportedConcurrency).contains(maxConcurrentPerPool),
              maxConcurrentTotal.map({ (1...Self.maxSupportedConcurrency).contains($0) }) ?? true,
              maxSpendUSD == 0 || WorkloadRequest.validCost(maxSpendUSD) else {
            throw WorkloadValidationError.invalidPolicy
        }
    }
}

/// Stable codes only. Never forward Foundation decoding errors or request values to a caller.
public enum WorkloadValidationError: String, Error, LocalizedError, Sendable {
    case tooLarge = "request_too_large"
    case invalidRequest = "invalid_request"
    case unsupportedVersion = "unsupported_request_version"
    case invalidPolicy = "invalid_policy"
    case invalidRoute = "invalid_route"
    case invalidJob = "invalid_job"
    case invalidInFlight = "invalid_in_flight"
    case invalidReport = "invalid_report"

    public var errorDescription: String? { rawValue }
}

package struct WorkloadRequest: Decodable {
    static let currentVersion = 1
    package static let maxRoutes = 128
    static let maxJobs = 512
    static let maxInFlight = 512
    static let maxEligibilityEntries = 8_192
    static let maxPriority = 1_000_000
    static let maxCostUSD = 1_000_000
    static let maxIdentifierBytes = 64
    static let maxProviderIDBytes = 128
    static let maxNumericLiteralBytes = 16
    static let maxJSONDepth = 4

    struct Overrides: Decodable {
        let preferSubscriptions: Bool?
        let prioritizeExpiringQuota: Bool?
        let minimumRemainingPercent: Double?
        let maxConcurrentPerPool: Int?
        let allowMetered: Bool?
        let maxSpendUSD: Decimal?
    }

    package struct Route: Decodable {
        package let routeId: String
        package let providerId: String
        package let pool: String
        package let maxCostUSD: Decimal?
    }

    package struct Job: Decodable {
        package let jobId: String
        package let eligibleRouteIds: [String]
        package let priority: Int
        package let maxCostUSD: Decimal?
    }

    package struct Active: Decodable {
        package let jobId: String
        package let routeId: String
        package let maxCostUSD: Decimal?
    }

    let requestVersion: Int
    let policy: Overrides?
    package let routes: [Route]
    package let jobs: [Job]
    package let inFlight: [Active]

    package func resolvedPolicy(_ defaults: WorkloadPolicy) throws -> WorkloadPolicy {
        try defaults.validate()
        let requested = WorkloadPolicy(
            preferSubscriptions: policy?.preferSubscriptions ?? defaults.preferSubscriptions,
            prioritizeExpiringQuota: policy?.prioritizeExpiringQuota ?? defaults.prioritizeExpiringQuota,
            minimumRemainingPercent: policy?.minimumRemainingPercent ?? defaults.minimumRemainingPercent,
            maxConcurrentPerPool: policy?.maxConcurrentPerPool ?? defaults.maxConcurrentPerPool,
            maxConcurrentTotal: defaults.maxConcurrentTotal,
            allowMetered: policy?.allowMetered == true && defaults.allowMetered,
            maxSpendUSD: policy?.maxSpendUSD ?? 0
        )
        try requested.validate()
        var effective = requested
        effective.maxSpendUSD = min(defaults.maxSpendUSD, requested.maxSpendUSD)
        effective.allowMetered = requested.allowMetered && effective.maxSpendUSD > 0
        return effective
    }

    package static func validCost(_ value: Decimal) -> Bool {
        guard value.isFinite, value > 0, value <= Decimal(maxCostUSD) else { return false }
        var input = value
        var cents = Decimal()
        NSDecimalRound(&cents, &input, 2, .plain)
        return cents == value
    }

    package static func decode(_ data: Data) throws -> Self {
        guard data.count <= WorkloadPlanner.maxRequestBytes else { throw WorkloadValidationError.tooLarge }
        try checkTokens(Array(data), fields: fields)
        guard let request = try? JSONDecoder().decode(Self.self, from: data) else {
            throw WorkloadValidationError.invalidRequest
        }
        guard request.requestVersion == currentVersion else { throw WorkloadValidationError.unsupportedVersion }
        guard (1...maxRoutes).contains(request.routes.count), (1...maxJobs).contains(request.jobs.count),
              request.inFlight.count <= maxInFlight,
              request.jobs.reduce(0, { $0 + $1.eligibleRouteIds.count }) <= maxEligibilityEntries else {
            throw WorkloadValidationError.invalidRequest
        }

        var routes = Set<String>()
        var jobs = Set<String>()
        for route in request.routes {
            guard validID(route.routeId), validID(route.providerId, qualified: true),
                  validID(route.pool), routes.insert(route.routeId).inserted,
                  route.maxCostUSD.map(validCost) ?? true else { throw WorkloadValidationError.invalidRoute }
        }
        for job in request.jobs {
            let eligible = Set(job.eligibleRouteIds)
            guard validID(job.jobId), jobs.insert(job.jobId).inserted,
                  (-maxPriority...maxPriority).contains(job.priority), !eligible.isEmpty,
                  eligible.count == job.eligibleRouteIds.count, eligible.isSubset(of: routes),
                  job.maxCostUSD.map(validCost) ?? true else { throw WorkloadValidationError.invalidJob }
        }
        for active in request.inFlight {
            guard validID(active.jobId), jobs.insert(active.jobId).inserted,
                  routes.contains(active.routeId), active.maxCostUSD.map(validCost) ?? true else {
                throw WorkloadValidationError.invalidInFlight
            }
        }
        return request
    }

    package static func validID(_ value: String, qualified: Bool = false) -> Bool {
        func alphanumeric(_ b: UInt8) -> Bool {
            (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b)
        }
        return (1...(qualified ? maxProviderIDBytes : maxIdentifierBytes)).contains(value.utf8.count)
            && value.utf8.first.map(alphanumeric) == true
            && value.utf8.allSatisfy { alphanumeric($0) || $0 == 45 || $0 == 95 || (qualified && $0 == 58) }
    }

    // JSONDecoder ignores unknown keys, accepts repeated names and can round oversized
    // decimal literals. Check the narrow v1 wire vocabulary before typed decoding.
    private static let fields: [String: Set<String>] = [
        "": ["requestVersion", "policy", "jobs", "routes", "inFlight"],
        "policy": ["preferSubscriptions", "prioritizeExpiringQuota", "minimumRemainingPercent",
                   "maxConcurrentPerPool", "allowMetered", "maxSpendUSD"],
        "jobs": ["jobId", "eligibleRouteIds", "priority", "maxCostUSD"],
        "routes": ["routeId", "providerId", "pool", "maxCostUSD"],
        "inFlight": ["jobId", "routeId", "maxCostUSD"]
    ]

    package static func checkTokens(_ bytes: [UInt8], fields: [String: Set<String>]) throws {
        let invalid = WorkloadValidationError.invalidRequest
        var objects: [Set<String>] = []
        var section = ""
        var depth = 0
        var i = 0
        var comma = false
        while i < bytes.count {
            let byte = bytes[i]
            i += 1
            if [9, 10, 13, 32].contains(byte) { continue }
            switch byte {
            case 123, 91: // { [
                depth += 1
                guard depth <= maxJSONDepth else { throw invalid }
                if byte == 123 { objects.append([]) }
            case 125, 93: // } ]
                guard !comma else { throw invalid }
                depth -= 1
                if byte == 125, objects.popLast() == nil { throw invalid }
            case 34: // v1 uses literal ASCII keys and identifiers, without escape sequences.
                let start = i
                while i < bytes.count, bytes[i] != 34 {
                    guard bytes[i] != 92, bytes[i] < 128, i - start < maxProviderIDBytes else { throw invalid }
                    i += 1
                }
                guard i < bytes.count else { throw invalid }
                let name = String(decoding: bytes[start..<i], as: UTF8.self)
                i += 1
                while i < bytes.count, [9, 10, 13, 32].contains(bytes[i]) { i += 1 }
                if i < bytes.count, bytes[i] == 58 {
                    let index = objects.count - 1
                    guard index >= 0, fields[index == 0 ? "" : section]?.contains(name) == true,
                          objects[index].insert(name).inserted else { throw invalid }
                    if index == 0 { section = name }
                }
            case 45, 48...57:
                let start = i - 1
                while i < bytes.count, (48...57).contains(bytes[i]) || bytes[i] == 46 { i += 1 }
                guard i - start <= maxNumericLiteralBytes else { throw invalid }
            case 110, 69, 101: // null or exponent notation (the e in true/false is consumed below)
                throw invalid
            case 116, 102:
                let literal = byte == 116 ? "true" : "false"
                guard bytes[(i - 1)...].starts(with: literal.utf8) else { throw invalid }
                i += literal.utf8.count - 1
            default:
                guard byte == 44 || byte == 58 else { throw invalid }
            }
            comma = byte == 44
        }
    }
}
