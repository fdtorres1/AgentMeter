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
      agentmeter-coordinator reserve --json --bindings FILE --request - < request.json
      agentmeter-coordinator reservations --json
      agentmeter-coordinator release --json --id ID
      agentmeter-coordinator --version
      agentmeter-coordinator --help

    Use a v1 workload request and an operator-verified bindingsVersion 1 file.
    Each binding needs routeId, providerId, pool, instanceId and model.
    Check the exact instance and model in T3 before relying on a target.
    A deferred job has no target. No command dispatches work or spends funds.
    Plan is read-only. Reserve holds slots and cost bounds in a local ledger.
    Include only outside work in inFlight. Inspect reservations after interruption.
    Release by ID after confirming completion, cancellation or that work never started.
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
        ledgerDirectory: URL = ReservationLedger.defaultDirectory, now: @escaping () -> Date = Date.init
    ) -> Result {
        if arguments == ["--help"] || arguments == ["-h"] {
            return Result(exitCode: 0, stdout: help, stderr: nil)
        }
        if arguments == ["--version"] || arguments == ["-V"] {
            return Result(exitCode: 0, stdout: "agentmeter-coordinator \(CLIInstalledVersion.current ?? "dev")",
                          stderr: nil)
        }
        do {
            let ledger = ReservationLedger(directory: ledgerDirectory, clock: now)
            if arguments == ["reservations", "--json"] {
                return try success(Inspection(reservations: ledger.reservations()))
            }
            if arguments.first == "release" {
                guard arguments.count == 4 else { throw CoordinatorFailure.invalidArguments }
                let id: String
                if arguments[1] == "--json", arguments[2] == "--id" { id = arguments[3] }
                else if arguments[1] == "--id", arguments[3] == "--json" { id = arguments[2] }
                else { throw CoordinatorFailure.invalidArguments }
                return try success(Release(released: ledger.release(id: id)))
            }
            let file = try bindingsPath(arguments)
            let data = try read(input, limit: WorkloadPlanner.maxRequestBytes,
                                unreadable: WorkloadValidationError.invalidRequest,
                                oversized: WorkloadValidationError.tooLarge)
            let bindings = try readFile(file, limit: T3Bindings.maxBytes,
                                        unreadable: CoordinatorFailure.unreadableBindings,
                                        oversized: CoordinatorFailure.bindingsTooLarge)
            // Finish reading and validating untrusted input before opening a writer lock.
            let request = try WorkloadRequest.decode(data)
            let routes = try T3Bindings.resolve(bindings, for: request)
            func loadSnapshot() throws -> StatusSnapshot {
                let failure = RecommendationCommand.Failure.snapshotUnreadable
                guard snapshotURL.isFileURL else { throw failure }
                let bytes = try readFile(snapshotURL.path, limit: 4 * 1024 * 1024, unreadable: failure,
                                         oversized: failure, missing: RecommendationCommand.Failure.snapshotMissing)
                return try RecommendationCommand.decodeSnapshot(bytes)
            }
            if arguments.first == "plan" {
                let evaluation = try CoordinatorPlanning.evaluate(
                    request: request, routes: routes, active: ledger.reservations(), loadSnapshot: loadSnapshot, now: now
                )
                return try success(evaluation.preview)
            }
            var selection: CoordinatorPreview?
            let rows = try ledger.reserve { active, instant in
                let evaluation = try CoordinatorPlanning.evaluate(
                    request: request, routes: routes, active: active, loadSnapshot: loadSnapshot, now: { instant }
                )
                selection = evaluation.preview
                return try evaluation.proposal()
            }
            guard let preview = selection else { throw ReservationError.commitUnconfirmed }
            return try success(CoordinatorPreview(reservations: rows, plan: preview.plan, targets: preview.targets))
        } catch let failure as ReservationError {
            return .failure(failure.rawValue, exit: failure == .invalid || failure == .conflict ? 1 : 2)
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

    private struct Inspection: Encodable {
        let coordinatorVersion = 1
        let reservations: [ReservationRecord]
    }

    private struct Release: Encodable {
        let coordinatorVersion = 1
        let released: ReservationRecord
    }

    private static func success(_ value: some Encodable) throws -> Result {
        let output = try StatusJSON.makeEncoder().encode(value)
        return Result(exitCode: 0, stdout: String(decoding: output, as: UTF8.self), stderr: nil)
    }

    private static func bindingsPath(_ arguments: [String]) throws -> String {
        let invalid = CoordinatorFailure.invalidArguments
        guard arguments.first == "plan" || arguments.first == "reserve" else { throw invalid }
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
