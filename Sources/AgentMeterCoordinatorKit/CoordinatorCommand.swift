import AgentMeterStatusKit
import Darwin
import Foundation

enum CoordinatorFailure: String, Error {
    case invalidArguments = "invalid_arguments"
    case unreadableBindings = "bindings_unreadable"
    case bindingsTooLarge = "bindings_too_large"
    case invalidBindings = "invalid_bindings"
    case unsupportedBindingsVersion = "unsupported_bindings_version"
    case bindingMismatch = "binding_mismatch"
    case ambiguousBinding = "ambiguous_binding"
}

package enum CoordinatorCommand {
    private static let help = """
    agentmeter-coordinator — preview a queue against a saved AgentMeter snapshot

    Usage:
      agentmeter-coordinator plan --json --bindings FILE --request - < request.json
      agentmeter-coordinator --version
      agentmeter-coordinator --help

    Use a v1 workload request and an operator-verified bindingsVersion 1 file.
    Each binding needs routeId, providerId, pool, instanceId and model.
    Check the exact instance and model in T3 before relying on a target.
    A deferred job has no target. A preview never dispatches work or spends funds.
    """

    package struct Result {
        package let exitCode: Int32
        package let stdout: String?
        package let stderr: String?

        // Codes are exclusively fixed enum values. Never interpolate paths, input or decoder diagnostics.
        fileprivate static func failure(_ code: String, exit: Int32) -> Self {
            Self(exitCode: exit, stdout: nil,
                 stderr: #"{"coordinatorVersion":1,"error":{"code":"\#(code)"}}"#)
        }
    }

    package static func run(
        arguments: [String], input: FileHandle, snapshotURL: URL = StatusPaths.snapshotFileURL,
        now: () -> Date = Date.init
    ) -> Result {
        if arguments == ["--help"] || arguments == ["-h"] {
            return Result(exitCode: 0, stdout: help, stderr: nil)
        }
        if arguments == ["--version"] || arguments == ["-V"] {
            return Result(exitCode: 0, stdout: "agentmeter-coordinator \(CLIInstalledVersion.current ?? "dev")",
                          stderr: nil)
        }
        do {
            let file = try bindingsPath(arguments)
            let data = try read(input, limit: WorkloadPlanner.maxRequestBytes,
                                unreadable: WorkloadValidationError.invalidRequest,
                                oversized: WorkloadValidationError.tooLarge)
            let bindings = try readFile(file, limit: T3Bindings.maxBytes,
                                        unreadable: CoordinatorFailure.unreadableBindings,
                                        oversized: CoordinatorFailure.bindingsTooLarge)
            let evaluation = try CoordinatorPlanning.evaluate(request: data, bindings: bindings, loadSnapshot: {
                let failure = RecommendationCommand.Failure.snapshotUnreadable
                guard snapshotURL.isFileURL else { throw failure }
                let bytes = try readFile(snapshotURL.path, limit: 4 * 1024 * 1024, unreadable: failure,
                                         oversized: failure, missing: RecommendationCommand.Failure.snapshotMissing)
                return try RecommendationCommand.decodeSnapshot(bytes)
            }, now: now)
            let output = try StatusJSON.makeEncoder().encode(evaluation.preview)
            return Result(exitCode: 0, stdout: String(decoding: output, as: UTF8.self), stderr: nil)
        } catch let failure as CoordinatorFailure {
            return .failure(failure.rawValue, exit: failure == .unsupportedBindingsVersion ? 5 : 1)
        } catch let failure as WorkloadValidationError where failure != .invalidReport {
            return .failure(failure.rawValue, exit: failure == .unsupportedVersion ? 5 : 1)
        } catch let failure as RecommendationCommand.Failure {
            return .failure(failure.rawValue, exit: failure.exitCode)
        } catch {
            return .failure(RecommendationCommand.Failure.recommendationUnavailable.rawValue, exit: 2)
        }
    }

    private static func bindingsPath(_ arguments: [String]) throws -> String {
        let invalid = CoordinatorFailure.invalidArguments
        guard arguments.first == "plan" else { throw invalid }
        var args = arguments.dropFirst().makeIterator()
        var path: String?
        var json = false
        var request = false
        while let flag = args.next() {
            switch flag {
            case "--json" where !json: json = true
            case "--bindings" where path == nil:
                guard let file = args.next(), !file.isEmpty, !file.hasPrefix("-") else { throw invalid }
                path = file
            case "--request" where !request:
                guard args.next() == "-" else { throw invalid }
                request = true
            default: throw invalid
            }
        }
        guard let path, json, request else { throw invalid }
        return path
    }

    // Open once, reject special files without waiting for a FIFO writer, and
    // enforce the limit while reading even when the file grows after fstat.
    private static func readFile(
        _ path: String, limit: Int, unreadable: Error, oversized: Error, missing: Error? = nil
    ) throws -> Data {
        let fd = open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? (missing ?? unreadable) : unreadable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw unreadable }
        guard info.st_size <= limit else { throw oversized }
        return try read(handle, limit: limit, unreadable: unreadable, oversized: oversized)
    }

    private static func read(
        _ input: FileHandle, limit: Int, unreadable: Error, oversized: Error
    ) throws -> Data {
        var data = Data()
        do {
            while let chunk = try input.read(upToCount: min(64 * 1024, limit + 1 - data.count)),
                  !chunk.isEmpty {
                data.append(chunk)
                if data.count > limit { break }
            }
        } catch {
            throw unreadable
        }
        guard data.count <= limit else { throw oversized }
        return data
    }
}
