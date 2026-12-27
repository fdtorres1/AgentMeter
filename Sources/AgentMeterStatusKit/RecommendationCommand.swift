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

        fileprivate var exitCode: Int32 {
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
        let recommendationVersion = 1
        let error: Detail

        struct Detail: Encodable {
            let code: String
            let message: String
        }
    }
}
