import Foundation

/// Versioned, locale-independent observations. No account labels, email,
/// sign-in details, session data or provider error messages belong here.
public struct RecommendationReport: Codable, Equatable, Sendable {
    static let currentVersion = 1

    public var recommendationVersion: Int = RecommendationReport.currentVersion
    public var evaluatedAt: Date
    public var generatedAt: Date
    public var advisory: Bool = true
    /// "recommend" if at least one included pool is usable, otherwise "defer".
    public var decision: String
    public var ranked: [RecommendationPool]
    /// Observed wallets only. These do not authorize spending.
    public var metered: [RecommendationPool]
    public var excluded: [RecommendationPool]
}

public struct RecommendationPool: Codable, Equatable, Sendable {
    public var poolKey: String
    /// Representative profile, then all profile aliases for this allowance.
    public var providerId: String
    public var providerIds: [String]
    public var pool: String
    public var funding: String
    public var measuredAt: Date?
    public var validUntil: Date?
    public var earliestResetAt: Date? = nil
    public var limitingWindow: String? = nil
    public var remainingPercent: Double? = nil
    public var windows: [RecommendationWindow] = []
    public var resources: [RecommendationResource] = []
    public var reasonCodes: [String] = []
}

public struct RecommendationWindow: Codable, Equatable, Sendable {
    public var window: String
    public var remainingPercent: Double
    public var resetsAt: Date
    public var pace: String? = nil
    public var projectedLimitAt: Date? = nil
    public var projectedEndPercent: Double? = nil
}

public struct RecommendationResource: Codable, Equatable, Sendable {
    /// Monetary amounts use ISO currency codes. Provider credits have dedicated units.
    public var kind: String
    public var unit: String
    public var scope: String
    public var amount: Decimal?
    public var measuredAt: Date?
    public var validUntil: Date?
}
