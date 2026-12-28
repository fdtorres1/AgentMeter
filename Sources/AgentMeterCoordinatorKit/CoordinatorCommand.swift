import AgentMeterStatusKit
import Darwin
import Foundation

enum CoordinatorFailure: String, Error {
    case invalidArguments = "invalid_arguments"
    case unreadableBindings = "bindings_unreadable"
    case unreadablePreferences = "routing_preferences_unreadable"
    case bindingsTooLarge = "bindings_too_large"
    case invalidBindings = "invalid_bindings"
    case unsupportedBindingsVersion = "unsupported_bindings_version"
    case bindingMismatch = "binding_mismatch"
    case ambiguousBinding = "ambiguous_binding"
}

package enum CoordinatorCommand {
    static let waitSecondsRange = 1...60
    static let maxSnapshotBytes = 4 * 1024 * 1024

    private static let help = """
    agentmeter-coordinator — preview a queue against a saved AgentMeter snapshot

    Usage:
      agentmeter-coordinator capabilities --json
      agentmeter-coordinator schema NAME
      agentmeter-coordinator mcp [--preferences FILE [--quota-policy FILE]]
      agentmeter-coordinator plan --json --bindings FILE --request - < request.json
      agentmeter-coordinator reserve --json --bindings FILE --request - < request.json
      agentmeter-coordinator routes discover --catalog FILE|- --json
      agentmeter-coordinator preferences generate --catalog FILE|- --verified FILE --json
      agentmeter-coordinator preferences example
      agentmeter-coordinator preferences validate --preferences FILE --json
      agentmeter-coordinator plan --json --preferences FILE --request - < queue.json
      agentmeter-coordinator reserve --json --preferences FILE --request - < queue.json
      agentmeter-coordinator reservations --json
      agentmeter-coordinator release --json --id ID
      agentmeter-coordinator reconcile --json --request - [--apply] < outcomes.json
      agentmeter-coordinator --version | -V
      agentmeter-coordinator --help | -h

    Capabilities and schema exports work offline without stdin, usage or holds.
    Use an exact name from capabilities.schemas. See docs/COORDINATOR_DISCOVERY.md.

    mcp serves read-only MCP over stdio until EOF. Discovery works offline.
    agentmeter_recommend and agentmeter_preview require agent & CLI access.
    Preview also requires verified preferences and inspects local holds.
    Supply file paths only at launch. See docs/MCP.md.

    Use a v1 workload request and an operator-verified bindingsVersion 1 file.
    Each binding needs routeId, providerId, pool, instanceId and model.
    Or use a preferencesVersion 1 file with routes and per-task allowlists.
    Discover candidates from a T3 orchestrator_capabilities structuredContent
    export. Use --catalog - for stdin. Generate preferences only from a
    verificationVersion 1 file confirming profiles, funding, pools and tasks.
    Both commands read offline and print JSON. See docs/T3_ROUTE_DISCOVERY.md.
    With --preferences, supply queueVersion 1, jobs (jobId, taskType, priority)
    and inFlight. Each job can narrow its saved list with eligibleRouteIds.
    Check the exact instance and model in T3 before relying on a target.
    Plan and reserve accept --quota-policy FILE with either routing format.
    Set per-pool reserves and optionally burnBeforeResetMinutes (1–1440)
    to favor usable included headroom. See docs/QUOTA_POLICY.md.
    Plan and reserve accept --wait-for-fresh SECONDS (1–60, default immediate).
    This watches local observations only. It never requests a refresh.
    Deferred jobs have retryGuidance[JOB][ROUTE] and no target. Replan on a
    relevant change or after a suggested reset with fresh evidence.
    No command dispatches work or spends funds.
    Plan is read-only. Reserve holds slots and cost bounds in a local ledger.
    Include only outside work in inFlight. Inspect reservations after interruption.
    Release by ID after confirming completion, cancellation or that work never started.
    Reconcile previews outcomesVersion 1 with outcomes (jobId, reservationId, outcome).
    Only completed or cancelled can release exact pairs with --apply. Keep running,
    interrupted and unknown work. See docs/COORDINATOR_RESERVATIONS.md.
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
        arguments: [String], input: FileHandle, output: FileHandle = .standardOutput, snapshotURL: URL? = nil,
        ledgerDirectory: URL? = nil,
        waitClock: ObservationWaitClock = .init(), now: @escaping () -> Date = Date.init
    ) -> Result {
        if arguments == ["--help"] || arguments == ["-h"] {
            return Result(exitCode: 0, stdout: help, stderr: nil)
        }
        if arguments == ["--version"] || arguments == ["-V"] {
            return Result(exitCode: 0, stdout: "agentmeter-coordinator \(CLIInstalledVersion.current ?? "dev")",
                          stderr: nil)
        }
        do {
            if arguments.first == "mcp" {
                var server = try MCPServer(arguments: arguments.dropFirst(), snapshotURL: snapshotURL,
                                           ledgerDirectory: ledgerDirectory, now: now)
                server.serve(input: input, output: output)
                return Result(exitCode: 0, stdout: nil, stderr: nil)
            }
            if arguments.first == "capabilities" {
                guard arguments == ["capabilities", "--json"] else { throw CoordinatorFailure.invalidArguments }
                return Result(exitCode: 0, stdout: try CoordinatorCapabilities.render(), stderr: nil)
            }
            if arguments.first == "schema" {
                guard arguments.count == 2, let schema = CoordinatorSchema(rawValue: arguments[1]) else {
                    throw CoordinatorFailure.invalidArguments
                }
                // main.swift adds the final LF, as for preferences example.
                return Result(exitCode: 0, stdout: String(schema.document.dropLast()), stderr: nil)
            }
            if arguments.starts(with: ["routes", "discover"]) || arguments.starts(with: ["preferences", "generate"]) {
                return try discoverRoutes(arguments, input: input)
            }
            if arguments == ["preferences", "example"] {
                let example = String(decoding: RoutingPreferences.examplePreferences.dropLast(), as: UTF8.self)
                return Result(exitCode: 0, stdout: example, stderr: nil)
            }
            if arguments.starts(with: ["preferences", "validate"]) {
                guard arguments.count == 5 else { throw CoordinatorFailure.invalidArguments }
                let path: String
                if arguments[2] == "--json", arguments[3] == "--preferences" { path = arguments[4] }
                else if arguments[2] == "--preferences", arguments[4] == "--json" { path = arguments[3] }
                else { throw CoordinatorFailure.invalidArguments }
                guard !path.isEmpty, !path.hasPrefix("-") else { throw CoordinatorFailure.invalidArguments }
                try RoutingPreferences.validate(readPreferences(path))
                return try success(Validation())
            }
            let ledger = ReservationLedger(directory: ledgerDirectory ?? ReservationLedger.defaultDirectory, clock: now)
            if arguments == ["reservations", "--json"] {
                return try success(Inspection(reservations: ledger.reservations()))
            }
            if arguments.first == "reconcile" {
                var args = arguments.dropFirst().makeIterator()
                var json = false, request = false, apply = false
                while let flag = args.next() {
                    switch flag {
                    case "--json" where !json: json = true
                    case "--request" where !request && args.next() == "-": request = true
                    case "--apply" where !apply: apply = true
                    default: throw CoordinatorFailure.invalidArguments
                    }
                }
                guard json, request else { throw CoordinatorFailure.invalidArguments }
                let bytes = try read(input, limit: ReservationOutcomes.maxBytes,
                                     unreadable: OutcomeError.invalid, oversized: OutcomeError.tooLarge)
                return try success(ledger.reconcile(ReservationOutcomes.decode(bytes), apply: apply))
            }
            if arguments.first == "release" {
                guard arguments.count == 4 else { throw CoordinatorFailure.invalidArguments }
                let id: String
                if arguments[1] == "--json", arguments[2] == "--id" { id = arguments[3] }
                else if arguments[1] == "--id", arguments[3] == "--json" { id = arguments[2] }
                else { throw CoordinatorFailure.invalidArguments }
                return try success(Release(released: ledger.release(id: id)))
            }
            let (source, waitSeconds, quotaPath) = try routingSource(arguments)
            let inputData: Data
            switch source {
            case .bindings:
                inputData = try read(input, limit: WorkloadPlanner.maxRequestBytes,
                                     unreadable: WorkloadValidationError.invalidRequest,
                                     oversized: WorkloadValidationError.tooLarge)
            case .preferences:
                inputData = try read(input, limit: RoutingPreferences.maxInputBytes,
                                     unreadable: RoutingPreferencesError.invalidQueue,
                                     oversized: RoutingPreferencesError.queueTooLarge)
            }
            // Finish reading and validating untrusted input before opening a writer lock.
            var (request, routes) = try resolve(source, inputData)
            func loadQuotaPolicy() throws -> QuotaPolicy? {
                guard let quotaPath else { return nil }
                return try QuotaPolicy.decode(readFile(quotaPath, limit: QuotaPolicy.maxBytes,
                                                       unreadable: QuotaPolicyError.unreadable,
                                                       oversized: QuotaPolicyError.tooLarge))
            }
            var quotaPolicy = try loadQuotaPolicy()
            let snapshotURL = snapshotURL ?? StatusPaths.snapshotFileURL
            func snapshotBytes() throws -> Data {
                try readSnapshot(snapshotURL)
            }
            func loadSnapshot() throws -> StatusSnapshot {
                try RecommendationCommand.decodeSnapshot(snapshotBytes())
            }
            let dryRun = arguments.first == "plan"
            if let waitSeconds {
                // Inspection releases its lock before any observation or sleep.
                let active = try ledger.reservations()
                let initial = try snapshotBytes()
                let snapshot = try RecommendationCommand.decodeSnapshot(initial)
                let instant = now()
                let pending: FreshEvidence
                do {
                    let first = try CoordinatorPlanning.evaluate(
                        request: request, routes: routes, active: active, quotaPolicy: quotaPolicy,
                        loadSnapshot: { snapshot }, now: { instant }
                    )
                    let evidence = FreshEvidence(first, snapshot: snapshot, active: active, reserving: !dryRun)
                    if evidence.isEmpty && dryRun { return try success(first.preview) }
                    pending = evidence
                } catch {
                    // Stale active work can prevent the planner from producing
                    // decisions at all. Never remove it to manufacture a preview.
                    guard error as? QuotaPolicyError == .unavailable || error as? ReservationError == .unavailable ||
                            error as? WorkloadValidationError == .invalidInFlight else { throw error }
                    pending = FreshEvidence(request: request, snapshot: snapshot, at: instant, active: active,
                                            quotaPolicy: quotaPolicy)
                    guard !pending.isEmpty else { throw error }
                }
                if !pending.isEmpty {
                    try pending.wait(seconds: waitSeconds, clock: waitClock, initial: initial,
                                     read: snapshotBytes, now: now)
                    let updated = try resolve(source, inputData)
                    // A changed task file cannot redirect work already running.
                    for work in request.inFlight {
                        let old = routes[work.routeId], new = updated.1[work.routeId]
                        guard old?.providerId == new?.providerId, old?.pool == new?.pool else {
                            throw CoordinatorFailure.bindingMismatch
                        }
                    }
                    (request, routes) = updated
                    if dryRun { quotaPolicy = try loadQuotaPolicy() }
                }
            }
            if dryRun {
                let evaluation = try CoordinatorPlanning.evaluate(
                    request: request, routes: routes, active: ledger.reservations(), quotaPolicy: quotaPolicy,
                    loadSnapshot: loadSnapshot, now: now
                )
                return try success(evaluation.preview)
            }
            var selection: CoordinatorPreview?
            let rows = try ledger.reserve { active, instant in
                let evaluation = try CoordinatorPlanning.evaluate(
                    request: request, routes: routes, active: active, quotaPolicy: loadQuotaPolicy(),
                    loadSnapshot: loadSnapshot, now: { instant }
                )
                selection = evaluation.preview
                return try evaluation.proposal()
            }
            guard let preview = selection else { throw ReservationError.commitUnconfirmed }
            return try success(CoordinatorPreview(reservations: rows, plan: preview.plan, targets: preview.targets,
                                                  retryGuidance: preview.retryGuidance, quotaPolicy: preview.quotaPolicy))
        } catch let failure as OutcomeError {
            return .failure(failure.rawValue, exit: failure == .unsupported ? 5 : 1)
        } catch let failure as QuotaPolicyError {
            return .failure(failure.rawValue, exit: failure == .unsupported ? 5 : failure == .unavailable ? 2 : 1)
        } catch let failure as T3RouteError {
            return .failure(failure.rawValue, exit: failure == .unsupportedVerificationVersion ? 5 : 1)
        } catch let failure as RoutingPreferencesError {
            let unsupported = failure == .unsupportedPreferencesVersion || failure == .unsupportedQueueVersion
            return .failure(failure.rawValue, exit: unsupported ? 5 : 1)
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

    private struct Validation: Encodable {
        let coordinatorVersion = 1
        let preferencesVersion = 1
        let valid = true
    }

    package static func readPreferences(_ path: String) throws -> Data {
        try readFile(path, limit: RoutingPreferences.maxInputBytes, unreadable: CoordinatorFailure.unreadablePreferences,
                     oversized: RoutingPreferencesError.preferencesTooLarge)
    }

    package static func readSnapshot(_ url: URL) throws -> Data {
        let failure = RecommendationCommand.Failure.snapshotUnreadable
        guard url.isFileURL else { throw failure }
        return try readFile(url.path, limit: maxSnapshotBytes, unreadable: failure,
                            oversized: failure, missing: RecommendationCommand.Failure.snapshotMissing)
    }

    private static func discoverRoutes(_ arguments: [String], input: FileHandle) throws -> Result {
        let generate = arguments.first == "preferences"
        var args = arguments.dropFirst(2).makeIterator()
        var catalog: String?
        var verified: String?
        var json = false
        let invalid = CoordinatorFailure.invalidArguments
        while let flag = args.next() {
            switch flag {
            case "--catalog" where catalog == nil:
                guard let path = args.next(), !path.isEmpty, path == "-" || !path.hasPrefix("-") else { throw invalid }
                catalog = path
            case "--verified" where generate && verified == nil:
                guard let path = args.next(), !path.isEmpty, !path.hasPrefix("-") else { throw invalid }
                verified = path
            case "--json" where !json:
                json = true
            default:
                throw invalid
            }
        }
        guard let catalog, json, !generate || verified != nil else { throw invalid }
        let limit = T3CapabilityCatalog.maxBytes
        let unreadable = T3RouteError.catalogUnreadable
        let oversized = T3RouteError.catalogTooLarge
        let bytes = try catalog == "-"
            ? read(input, limit: limit, unreadable: unreadable, oversized: oversized)
            : readFile(catalog, limit: limit, unreadable: unreadable, oversized: oversized)
        let inventory = try T3CapabilityCatalog.discover(bytes)
        guard let verified else { return try success(inventory) }
        let confirmations = try readFile(verified, limit: T3RouteVerification.maxBytes,
                                         unreadable: T3RouteError.verificationUnreadable,
                                         oversized: T3RouteError.verificationTooLarge)
        let output = try T3RouteVerification.generate(catalog: inventory, verified: confirmations)
        return Result(exitCode: 0, stdout: String(decoding: output, as: UTF8.self), stderr: nil)
    }

    private enum RoutingSource { case bindings(String), preferences(String) }

    private static func resolve(
        _ source: RoutingSource, _ input: Data
    ) throws -> (WorkloadRequest, [String: T3Bindings.Binding]) {
        switch source {
        case let .bindings(file):
            let bindings = try readFile(file, limit: T3Bindings.maxBytes, unreadable: CoordinatorFailure.unreadableBindings,
                                        oversized: CoordinatorFailure.bindingsTooLarge)
            let request = try WorkloadRequest.decode(input)
            return (request, try T3Bindings.resolve(bindings, for: request))
        case let .preferences(file):
            return try CoordinatorPlanning.resolve(queue: input, preferences: readPreferences(file))
        }
    }

    private static func routingSource(_ arguments: [String]) throws -> (RoutingSource, Int?, String?) {
        let invalid = CoordinatorFailure.invalidArguments
        guard arguments.first == "plan" || arguments.first == "reserve" else { throw invalid }
        var args = arguments.dropFirst().makeIterator()
        var source: RoutingSource?
        var json = false
        var request = false
        var waitSeconds: Int?
        var quotaPath: String?
        while let flag = args.next() {
            switch flag {
            case "--json" where !json: json = true
            case "--quota-policy" where quotaPath == nil:
                guard let file = args.next(), !file.isEmpty, !file.hasPrefix("-") else { throw invalid }
                quotaPath = file
            case "--wait-for-fresh" where waitSeconds == nil:
                guard let value = args.next(), let seconds = Int(value), waitSecondsRange.contains(seconds),
                      String(seconds) == value else { throw invalid }
                waitSeconds = seconds
            case "--bindings", "--preferences":
                guard source == nil, let file = args.next(), !file.isEmpty, !file.hasPrefix("-") else { throw invalid }
                source = flag == "--bindings" ? .bindings(file) : .preferences(file)
            case "--request" where !request:
                guard args.next() == "-" else { throw invalid }
                request = true
            default: throw invalid
            }
        }
        guard let source, json, request else { throw invalid }
        return (source, waitSeconds, quotaPath)
    }

    // Open once, reject special files without waiting for a FIFO writer, and
    // enforce the limit while reading even when the file grows after fstat.
    static func readFile(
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
