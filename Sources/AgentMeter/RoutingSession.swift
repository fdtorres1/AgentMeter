import AgentMeterCoordinatorKit
import AgentMeterStatusKit
import Foundation

/// The queue has no place for a prompt, cost, policy override or execution request.
struct RoutingJob: Identifiable, Equatable, Sendable {
    let id = UUID()
    var task: String
    var priority = 1

    static func encode(_ jobs: [Self], prefix: String) throws -> Data {
        struct Job: Encodable {
            let jobId: String
            let taskType: String
            let priority: Int
        }
        struct Queue: Encodable {
            let queueVersion = 1
            let jobs: [Job]
            let inFlight: [String] = []
        }
        // A common random prefix avoids collisions with live holds. The suffix
        // preserves the coordinator's lexical tie break in queue order (1…8).
        let rows = jobs.enumerated().map {
            Job(jobId: "\(prefix)\($0.offset + 1)", taskType: $0.element.task, priority: $0.element.priority)
        }
        return try JSONEncoder().encode(Queue(jobs: rows))
    }
}

/// A projection of a single evaluation. Never retain the snapshot, wallet
/// balances, account names, provider errors or individual reservations in UI state.
struct RoutingAdvice: Equatable, Sendable {
    struct Option: Equatable, Sendable, Identifiable {
        let id: String
        let worker: RoutingPreferences.Menu.Worker
        let limiting: RecommendationWindow?
        let shared: Bool
        let held: Int
        let limit: Int
        let blocker: String?
        let retry: RetryRouteGuidance?
    }

    struct Row: Equatable, Sendable {
        let suggested: Option?
        let alternatives: [Option]
        let blocked: [Option]
    }

    let rows: [Row]
    let policy: WorkloadPolicy
    let reserved: Int
    let committedUSD: Decimal
    let expires: Date?

    init(_ evaluation: CoordinatorPlanning, menu: RoutingPreferences.Menu) throws {
        let preview = evaluation.preview
        let commitments = evaluation.commitments
        let report = evaluation.report
        let pools = Dictionary(grouping: report.ranked + report.excluded, by: \.poolKey)
        var deadline = evaluation.commitmentDeadline
        func option(_ id: String, key: String?, blocker: String? = nil,
                    retry: RetryRouteGuidance? = nil) throws -> Option {
            guard let worker = menu.workers[id] else { throw RoutingPreferencesError.unknownRoute }
            let matches = key.flatMap { pools[$0] }
            let pool = matches?.count == 1 ? matches?.first : nil
            if let until = pool?.validUntil, until > report.evaluatedAt {
                deadline = min(deadline ?? until, until)
            }
            // For tied windows show the last reset of the limiting set. Retry
            // timing can be later still if other windows are below the floor.
            let limiting = pool?.windows.filter { $0.remainingPercent == pool?.remainingPercent }
                .max { $0.resetsAt < $1.resetsAt }
            let cap = evaluation.policy.maxConcurrentPerPool
            return Option(id: id, worker: worker, limiting: limiting,
                          shared: pool?.reasonCodes.contains("grouped_profiles") == true,
                          held: key.flatMap { commitments.slots[$0] } ?? 0,
                          limit: min(cap, key.flatMap { commitments.limits[$0] } ?? cap),
                          blocker: blocker, retry: retry)
        }
        let orders = Dictionary(uniqueKeysWithValues: evaluation.request.jobs.map { ($0.jobId, $0.eligibleRouteIds) })
        rows = try preview.plan.decisions.map { decision in
            let suggested = try decision.routeId.map { id in
                let choice = try option(id, key: decision.poolKey)
                guard let target = preview.targets.first(where: { $0.jobId == decision.jobId && $0.routeId == id }),
                      target.instanceId == choice.worker.instance, target.model == choice.worker.model,
                      decision.funding == "included", let until = decision.validUntil else {
                    throw RecommendationCommand.Failure.recommendationUnavailable
                }
                deadline = min(deadline ?? until, until)
                return choice
            }
            let alternatives = try decision.alternatives.map { try option($0.routeId, key: $0.poolKey) }
            // The planner appends capacity blockers after preflight failures.
            // Present deferrals in the operator's saved order across both stages.
            let rejected = Dictionary(uniqueKeysWithValues: decision.blocked.map { ($0.routeId, $0) })
            let blocked = try (orders[decision.jobId] ?? []).compactMap { rejected[$0] }.map {
                try option($0.routeId, key: $0.poolKey, blocker: $0.reasonCodes.first ?? "unknown",
                           retry: preview.retryGuidance[decision.jobId]?[$0.routeId])
            }
            return Row(suggested: suggested, alternatives: alternatives, blocked: blocked)
        }
        policy = evaluation.policy
        reserved = commitments.slots.values.reduce(0, +)
        committedUSD = commitments.total
        expires = deadline
    }
}

struct RoutingSession: Sendable {
    enum Problem: Equatable, Sendable {
        case disabled, preferences, changed, missingSnapshot, invalidSnapshot, policyChanged
        case reservations, heldEvidence, expired
    }

    static let maximumJobs = 8
    private(set) var revision = UUID()
    private(set) var file: URL?
    private var preferences: Data?
    private(set) var menu: RoutingPreferences.Menu?
    private(set) var jobs: [RoutingJob] = []
    private(set) var advice: RoutingAdvice?
    private(set) var problem: Problem?

    mutating func choose(_ url: URL) {
        self = Self()
        file = url
    }

    mutating func edit(_ next: [RoutingJob]) {
        guard let menu, (1...Self.maximumJobs).contains(next.count),
              next.allSatisfy({ menu.tasks.contains($0.task) && (-1_000_000...1_000_000).contains($0.priority) })
        else { return }
        jobs = next
        invalidate()
    }

    mutating func invalidate(_ issue: Problem? = nil) {
        revision = UUID()
        advice = nil
        problem = issue
    }

    mutating func expire(at now: Date) {
        if let deadline = advice?.expires, now >= deadline { invalidate(.expired) }
    }

    mutating func accept(_ result: Self, at now: Date) {
        guard result.revision == revision, !Task.isCancelled else { return }
        self = result
        expire(at: now)
    }

    /// A nonisolated async function runs the entire bounded read and evaluation
    /// off the main actor. No ledger lock is retained across a sleep or UI change.
    nonisolated func checked(
        enabled: Bool, policy: WorkloadPolicy, snapshotURL: URL? = nil, ledgerDirectory: URL? = nil,
        now: () -> Date = Date.init
    ) async -> Self {
        guard let file else { return self }
        var result = self
        result.advice = nil
        result.problem = nil
        do {
            let bytes = try T3PreferencesFile.read(file)
            guard preferences == nil || bytes == preferences else {
                result.problem = .changed
                return result
            }
            if preferences == nil {
                let choices = try RoutingPreferences.Menu(bytes)
                result.preferences = bytes
                result.menu = choices
                result.jobs = [RoutingJob(task: choices.tasks[0])]
            }
        } catch {
            result.problem = .preferences
            return result
        }
        guard enabled else { result.problem = .disabled; return result }
        guard let preferences = result.preferences, let menu = result.menu, !Task.isCancelled else { return result }
        do {
            let active = try ReservationLedger(directory: ledgerDirectory ?? ReservationLedger.defaultDirectory).reservations()
            let data = try CoordinatorCommand.readSnapshot(snapshotURL ?? StatusPaths.snapshotFileURL)
            let snapshot = try RecommendationCommand.decodeSnapshot(data)
            guard (snapshot.planningPolicy ?? WorkloadPolicy()) == policy else {
                result.problem = .policyChanged
                return result
            }
            let queue = try RoutingJob.encode(result.jobs, prefix: revision.uuidString)
            let evaluation = try CoordinatorPlanning.previewIncluded(
                queue: queue, preferences: preferences, snapshot: snapshot, active: active, now: now
            )
            let advice = try RoutingAdvice(evaluation, menu: menu)
            // A file may have been replaced while waiting for the inspection lock.
            guard (try? T3PreferencesFile.read(file)) == preferences else {
                result.problem = .changed
                return result
            }
            result.advice = advice
        } catch RecommendationCommand.Failure.snapshotMissing {
            result.problem = .missingSnapshot
        } catch let error as ReservationError {
            result.problem = [.expired, .unavailable].contains(error) ? .heldEvidence : .reservations
        } catch is RoutingPreferencesError {
            result.problem = .preferences
        } catch {
            result.problem = .invalidSnapshot
        }
        return result
    }
}
