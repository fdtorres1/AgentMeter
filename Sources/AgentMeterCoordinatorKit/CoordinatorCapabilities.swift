import AgentMeterStatusKit
import Foundation

enum CoordinatorCapabilities {
    // The exact v1 command table, effects and diagnostic codes are constants
    // in the embedded schema. Use them directly so there's only one manifest.
    static func render() throws -> String {
        let bytes = Data(CoordinatorSchema.capabilities.document.utf8)
        guard let schema = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let fields = schema["properties"] as? [String: [String: Any]] else {
            throw RecommendationCommand.Failure.recommendationUnavailable
        }
        var output = fields.compactMapValues { $0["const"] }
        output["cliVersion"] = CLIInstalledVersion.current ?? "dev"
        output["snapshotSchemaVersion"] = statusSnapshotSchemaVersion
        output["schemas"] = CoordinatorSchema.allCases.map(\.rawValue)
        output["limits"] = limits
        let workload = try JSONEncoder().encode(CLICapabilities.WorkloadLimits())
        output["workloadLimits"] = try JSONSerialization.jsonObject(with: workload)
        let data = try JSONSerialization.data(withJSONObject: output, options: [.sortedKeys, .prettyPrinted])
        return String(decoding: data, as: UTF8.self)
    }

    private static let limits: [String: Int] = [
        "maxBindingsBytes": T3Bindings.maxBytes,
        "maxPreferencesBytes": RoutingPreferences.maxInputBytes,
        "maxQueueBytes": RoutingPreferences.maxInputBytes,
        "maxCatalogBytes": T3CapabilityCatalog.maxBytes,
        "maxVerificationBytes": T3RouteVerification.maxBytes,
        "maxQuotaPolicyBytes": QuotaPolicy.maxBytes,
        "maxOutcomesBytes": ReservationOutcomes.maxBytes,
        "maxSnapshotBytes": CoordinatorCommand.maxSnapshotBytes,
        "maxLedgerBytes": ReservationStorage.maxBytes,
        "maxBindings": WorkloadRequest.maxRoutes,
        "maxTasks": WorkloadRequest.maxRoutes,
        "maxVerifiedProfiles": WorkloadRequest.maxRoutes,
        "maxCatalogInstances": T3CapabilityCatalog.maxInstances,
        "maxCatalogModels": T3CapabilityCatalog.maxModels,
        "maxCatalogDepth": T3CapabilityCatalog.maxJSONDepth,
        "maxQuotaReserves": WorkloadRequest.maxRoutes,
        "maxActiveReservations": ReservationRecord.maximumCount,
        "maxOutcomes": ReservationRecord.maximumCount,
        "minWaitSeconds": CoordinatorCommand.waitSecondsRange.lowerBound,
        "maxWaitSeconds": CoordinatorCommand.waitSecondsRange.upperBound,
        "minBurnMinutes": QuotaPolicy.burnMinutesRange.lowerBound,
        "maxBurnMinutes": QuotaPolicy.burnMinutesRange.upperBound,
        "lockTimeoutSeconds": ReservationStorage.lockTimeoutSeconds,
        "freshnessSeconds": Int(QuotaRules.freshness)
    ]
}
