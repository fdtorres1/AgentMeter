import Foundation

/// Describes the installed CLI using static metadata and its installed version.
package struct CLICapabilities: Encodable {
    package struct WorkloadLimits: Encodable {
        package init() {}

        let maxRequestBytes = WorkloadPlanner.maxRequestBytes
        let maxRoutes = WorkloadRequest.maxRoutes
        let maxJobs = WorkloadRequest.maxJobs
        let maxInFlight = WorkloadRequest.maxInFlight
        let maxEligibilityEntries = WorkloadRequest.maxEligibilityEntries
        let maxEligibleRoutesPerJob = WorkloadRequest.maxRoutes
        let maxConcurrentPerPool = WorkloadPolicy.maxSupportedConcurrency
        let maxConcurrentTotal = WorkloadPolicy.maxSupportedConcurrency
        let maxCostUSD = WorkloadRequest.maxCostUSD
        let maxPriority = WorkloadRequest.maxPriority
        let maxIdentifierBytes = WorkloadRequest.maxIdentifierBytes
        let maxProviderIDBytes = WorkloadRequest.maxProviderIDBytes
        let maxNumericLiteralBytes = WorkloadRequest.maxNumericLiteralBytes
        let maxJSONDepth = WorkloadRequest.maxJSONDepth
    }

    private struct Discovery: Encodable {
        let offline = true
        let readOnly = true
    }

    private struct Recommendations: Encodable {
        let advisory = true
        let readOnly = true
        let executesJobs = false
        let spendsMoney = false
        let reservesCapacity = false
    }

    private let capabilitiesVersion = 1
    private let cliVersion: String
    private let commands: [String: [[String]]] = [
        "capabilities": [[], ["--json"]],
        "schema": [["<name>"]],
        "status": [[], ["--json"]],
        "recommend": [[], ["--json"], ["--json", "--request", "-"], ["--help"]],
        "refresh": [[], ["--wait", "<seconds>"]],
        "doctor": [[]],
        "skill": [[]],
        "--help": [[]],
        "--version": [[]]
    ]
    private let schemas = CLISchemaName.allCases.map(\.rawValue)
    // Coordinators can use each advertised name verbatim for both lookup and export.
    private let schemaVersions = [
        "status": statusSnapshotSchemaVersion,
        CLISchemaName.recommendation.rawValue: RecommendationReport.currentVersion,
        CLISchemaName.workloadRequest.rawValue: WorkloadRequest.currentVersion,
        CLISchemaName.workloadResponse.rawValue: WorkloadPlan.currentVersion
    ]
    private let workloadLimits = WorkloadLimits()
    private let discovery = Discovery()
    private let recommendations = Recommendations()

    package init(cliVersion: String) {
        self.cliVersion = cliVersion
    }

    package func render(json: Bool) throws -> String {
        if json {
            return String(decoding: try StatusJSON.makeEncoder().encode(self), as: UTF8.self)
        }
        return """
        agentmeter \(cliVersion) capabilities
        Offline schemas: \(CLIHelp.schemaNames)
        Plan batches with agentmeter recommend --json --request - and a JSON request on stdin.
        Run agentmeter capabilities --json for supported arguments, schema versions, and workload limits.
        """
    }
}
