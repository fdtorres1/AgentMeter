import Foundation

enum SessionPhase: Equatable, Sendable { case unknown, planning, execution }

enum SessionPredictionReason: Equatable, Sendable {
    case noRequest, incompleteRequest, partialHistory, missingTelemetry, missingIdentity, clockInvalid
    case sourceUnavailable, sourceStale, invalidTTL, checkpoint, modelChanged, effortChanged, phaseChanged
    case priorTTL, unsupported
}

struct CodexRequestUsage: Equatable, Sendable {
    let inputTokens: Int
    let totalTokens: Int?
    let reportedCapacity: Int?
}

struct SessionRequestMeasurement: Equatable, Sendable {
    let contextTokens: Int?
    let newInputTokens: Int?
    let cacheReadTokens: Int?
    let outputTokens: Int?
    let reuseRatio: Double?
    let observedAt: Date?
    let model: String?
    let effort: String?
    let phase: SessionPhase
    var codex: CodexRequestUsage? = nil
}

struct SessionTranscriptState: Equatable, Sendable {
    var lastRequest: SessionRequestMeasurement?
    var invalidationReason: SessionPredictionReason?
}

protocol SessionMetadataParser {
    var state: SessionTranscriptState { get }
    mutating func reset()
    mutating func lostRecord()
    mutating func consume(line: Data)
}

extension AntigravitySessionParser: SessionMetadataParser {
    // The store suppresses warmth across history gaps but keeps the measurement.
    mutating func lostRecord() {}
}

struct SessionCachePrediction: Equatable, Sendable {
    enum Kind: Equatable, Sendable { case likelyWarm, expiring, likelyCold, unknown, reset }
    let kind: Kind
    let remainingSeconds: TimeInterval?
    let reason: SessionPredictionReason

    static func evaluate(state: SessionTranscriptState, now: Date, lastCheckedAt: Date?, ttl: TimeInterval = 300) -> Self {
        func result(_ kind: Kind, _ reason: SessionPredictionReason, _ remaining: TimeInterval? = nil) -> Self {
            .init(kind: kind, remainingSeconds: remaining, reason: reason)
        }
        guard state.lastRequest?.codex == nil else { return result(.unknown, .unsupported) }
        guard ttl.isFinite, ttl > 0 else { return result(.unknown, .invalidTTL) }
        guard let checked = lastCheckedAt else { return result(.unknown, .sourceUnavailable) }
        let checkAge = now.timeIntervalSince(checked)
        guard checkAge.isFinite, checkAge >= 0 else { return result(.unknown, .clockInvalid) }
        // A source must have been successfully checked within the prediction horizon.
        guard checkAge <= ttl else { return result(.unknown, .sourceStale) }
        if let reason = state.invalidationReason {
            switch reason {
            case .checkpoint, .modelChanged, .effortChanged, .phaseChanged:
                return result(.reset, reason)
            default: return result(.unknown, reason)
            }
        }
        guard let request = state.lastRequest else { return result(.unknown, .noRequest) }
        guard request.contextTokens != nil else { return result(.unknown, .missingTelemetry) }
        guard request.model != nil, let observed = request.observedAt else { return result(.unknown, .missingIdentity) }
        let age = now.timeIntervalSince(observed)
        guard age.isFinite, age >= 0, observed <= checked else { return result(.unknown, .clockInvalid) }
        let remaining = max(0, ttl - age)
        if remaining == 0 { return result(.likelyCold, .priorTTL, 0) }
        return result(remaining <= ttl * 0.2 ? .expiring : .likelyWarm, .priorTTL, remaining)
    }
}
