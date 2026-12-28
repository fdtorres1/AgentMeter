import Foundation

public enum RecommendationCommand {
    public struct Result: Equatable, Sendable {
        public let exitCode: Int32
        public let stdout: String?
        public let stderr: String?
    }

    public enum Failure: String, Error, Sendable {
        case invalidArguments = "invalid_arguments"
        case snapshotMissing = "snapshot_missing"
        case snapshotUnreadable = "snapshot_unreadable"
        case snapshotInvalid = "snapshot_invalid"
        case snapshotUnsupported = "snapshot_unsupported"
        case recommendationUnavailable = "recommendation_unavailable"

        package var exitCode: Int32 {
            switch self {
            case .invalidArguments: return 1
            case .snapshotUnsupported: return 5
            default: return 2
            }
        }

        fileprivate var message: String {
            switch self {
            case .invalidArguments:
                return "Invalid recommend arguments. Run agentmeter recommend --help."
            case .snapshotMissing:
                return "No saved snapshot. Check Enable agent & CLI access in AgentMeter Settings → General."
            case .snapshotUnreadable:
                return "The saved snapshot could not be read. Check agent access in AgentMeter."
            case .snapshotInvalid:
                return "The saved snapshot is invalid. Check the app and try after it publishes a new snapshot."
            case .snapshotUnsupported:
                return "The saved snapshot version is unsupported. Check that the CLI and app versions match."
            case .recommendationUnavailable:
                return "The recommendation could not be produced."
            }
        }
    }

    public static func run(
        snapshotURL: URL,
        json: Bool,
        now: Date,
        evaluate: (StatusSnapshot, Date) -> RecommendationReport = RecommendationEngine.evaluate
    ) -> Result {
        do {
            let snapshot = try loadSnapshot(at: snapshotURL)
            let report = evaluate(snapshot, now)
            let output = json
                ? String(decoding: try StatusJSON.makeEncoder().encode(report), as: UTF8.self)
                : RecommendationTable.render(report)
            return Result(exitCode: 0, stdout: output, stderr: nil)
        } catch let failure as Failure {
            return renderError(failure, json: json)
        } catch {
            return renderError(.recommendationUnavailable, json: json)
        }
    }

    /// Read a single bounded request. Resolve time and snapshot *after* EOF, since a
    /// slow producer must not extend the life of usage or spending preferences.
    public static func plan(snapshotURL: URL, input: FileHandle, now: () -> Date = Date.init) -> Result {
        do {
            var data = Data()
            let limit = WorkloadPlanner.maxRequestBytes
            do {
                while let chunk = try input.read(upToCount: min(64 * 1024, limit + 1 - data.count)), !chunk.isEmpty {
                    data.append(chunk)
                    if data.count > limit { throw WorkloadValidationError.tooLarge }
                }
            } catch let error as WorkloadValidationError {
                throw error
            } catch {
                throw WorkloadValidationError.invalidRequest
            }
            guard !data.isEmpty else { throw WorkloadValidationError.invalidRequest }
            let snapshot = try loadSnapshot(at: snapshotURL)
            let defaults = snapshot.planningPolicy ?? WorkloadPolicy()
            guard (try? defaults.validate()) != nil else { throw Failure.snapshotInvalid }
            let report = RecommendationEngine.evaluate(snapshot, at: now())
            let plan = try WorkloadPlanner.plan(request: data, report: report, defaults: defaults)
            let json = String(decoding: try StatusJSON.makeEncoder().encode(plan), as: UTF8.self)
            return Result(exitCode: 0, stdout: json, stderr: nil)
        } catch let error as WorkloadValidationError {
            let message: String
            switch error {
            case .invalidReport: return renderError(.recommendationUnavailable, json: true)
            case .tooLarge: message = "The workload request exceeds \(WorkloadPlanner.maxRequestBytes) bytes."
            case .invalidRequest: message = "Expected one valid workload request on standard input."
            case .unsupportedVersion:
                message = "Unsupported workload request version. Use requestVersion \(WorkloadRequest.currentVersion)."
            case .invalidPolicy: message = "Check the quota, concurrency and budget limits in policy."
            case .invalidRoute: message = "Check the route IDs, bindings and cost limits."
            case .invalidJob: message = "Check job IDs, priorities, eligible routes and cost limits."
            case .invalidInFlight: message = "Check active assignments, their pool bindings and paid commitments."
            }
            let envelope = ErrorEnvelope(error: .init(code: error.rawValue, message: message))
            guard let data = try? StatusJSON.makeEncoder().encode(envelope) else {
                return renderError(.recommendationUnavailable, json: true)
            }
            return Result(exitCode: error == .unsupportedVersion ? 5 : 1, stdout: nil,
                          stderr: String(decoding: data, as: UTF8.self))
        } catch let failure as Failure {
            return renderError(failure, json: true)
        } catch {
            return renderError(.recommendationUnavailable, json: true)
        }
    }

    public static func loadSnapshot(at url: URL) throws -> StatusSnapshot {
        guard url.isFileURL else { throw Failure.snapshotUnreadable }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain,
               [NSFileReadNoSuchFileError, NSFileNoSuchFileError].contains(error.code) {
                throw Failure.snapshotMissing
            }
            throw Failure.snapshotUnreadable
        }

        return try decodeSnapshot(data)
    }

    package static func decodeSnapshot(_ data: Data) throws -> StatusSnapshot {
        // Read the version before interpreting the rest of a potentially newer format.
        guard let version = try? JSONDecoder().decode(SnapshotVersion.self, from: data) else {
            throw Failure.snapshotInvalid
        }
        guard version.schemaVersion == statusSnapshotSchemaVersion else {
            throw Failure.snapshotUnsupported
        }
        guard let snapshot = try? StatusJSON.decode(data) else {
            throw Failure.snapshotInvalid
        }
        return snapshot
    }

    public static func renderError(_ failure: Failure, json: Bool) -> Result {
        let message = failure.message
        let envelope = ErrorEnvelope(error: .init(code: failure.rawValue, message: message))
        if json, let data = try? StatusJSON.makeEncoder().encode(envelope) {
            return Result(exitCode: failure.exitCode, stdout: nil, stderr: String(decoding: data, as: UTF8.self))
        }
        return Result(exitCode: failure.exitCode, stdout: nil, stderr: "error: \(message)")
    }

    private struct SnapshotVersion: Decodable {
        let schemaVersion: Int
    }

    private struct ErrorEnvelope: Encodable {
        let recommendationVersion = RecommendationReport.currentVersion
        let error: Detail

        struct Detail: Encodable {
            let code: String
            let message: String
        }
    }
}
