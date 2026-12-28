import AgentMeterStatusKit
import Foundation

enum OutcomeError: String, Error {
    case invalid = "invalid_outcomes"
    case unsupported = "unsupported_outcomes_version"
    case tooLarge = "outcomes_too_large"
}

struct ReservationOutcomes: Decodable {
    static let maxBytes = 128 * 1024

    enum Outcome: String, Decodable { case completed, cancelled, running, interrupted, unknown }

    struct Report: Decodable {
        let jobId: String
        let reservationId: String
        let outcome: Outcome
    }

    let outcomesVersion: Int
    let outcomes: [Report]

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maxBytes else { throw OutcomeError.tooLarge }
        let batch: Self
        do {
            try WorkloadRequest.checkTokens(Array(data), fields: [
                "": ["outcomesVersion", "outcomes"],
                "outcomes": ["jobId", "reservationId", "outcome"]
            ])
            batch = try JSONDecoder().decode(Self.self, from: data)
        } catch { throw OutcomeError.invalid }
        guard batch.outcomesVersion == 1 else { throw OutcomeError.unsupported }
        guard (1...ReservationRecord.maximumCount).contains(batch.outcomes.count),
              batch.outcomes.allSatisfy({
                  WorkloadRequest.validID($0.jobId) && UUID(uuidString: $0.reservationId)?.uuidString == $0.reservationId
              }) else { throw OutcomeError.invalid }
        return batch
    }

    /// Decide against one immutable generation. A conflicting report later
    /// in the batch must veto an earlier terminal report for the same pair.
    func evaluate(_ active: [ReservationRecord], apply: Bool) -> (Reconciliation, Set<String>) {
        let jobs = Set(active.map(\.jobId))
        let byID = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0.jobId) })
        var reported = [String: Set<Outcome>]()
        for row in outcomes where byID[row.reservationId] == row.jobId {
            reported[row.reservationId, default: []].insert(row.outcome)
        }
        var seen = Set<String>()
        var release = Set<String>()
        let results = outcomes.map { row -> Reconciliation.Status in
            let id = row.reservationId
            guard byID[id] == row.jobId else {
                return byID[id] != nil || jobs.contains(row.jobId) ? .mismatch : .notFound
            }
            guard reported[id]?.count == 1 else { return .conflict }
            guard seen.insert(id).inserted else { return .duplicate }
            switch row.outcome {
            case .running: return .running
            case .interrupted: return .interrupted
            case .unknown: return .unknown
            case .completed, .cancelled:
                release.insert(id)
                return apply ? .released : .wouldRelease
            }
        }
        return (Reconciliation(dryRun: !apply, results: results, releasedCount: apply ? release.count : 0), release)
    }
}

struct Reconciliation: Encodable {
    enum Status: String, Encodable {
        case wouldRelease = "would_release"
        case released, running, interrupted, unknown, mismatch, conflict, duplicate
        case notFound = "not_found"
    }

    let coordinatorVersion = 1
    let dryRun: Bool
    /// One result per input, in order. No identifiers or unrelated rows leave the ledger.
    let results: [Status]
    let releasedCount: Int
}
