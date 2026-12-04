// Informed by Antigravity Context Monitor, copyright (c) 2026 souhhcong, MIT.
// See the repository's third-party notices for the license.
import Foundation

/// Consumes one complete JSONL record at a time; only allowlisted metadata is decoded.
struct AntigravitySessionParser {
    private(set) var state = SessionTranscriptState()
    private var phase: SessionPhase = .unknown
    private var previous: SessionRequestMeasurement?
    private var latestRequestTime: Date?

    mutating func reset() { self = Self() }

    mutating func consume(line: Data) {
        guard let record = try? JSONDecoder().decode(Record.self, from: line) else {
            state.invalidationReason = .missingTelemetry
            previous = nil
            return
        }
        guard record.type != nil else {
            state.invalidationReason = .missingTelemetry
            previous = nil
            return
        }
        if record.type == "CHECKPOINT" {
            if record.status == "DONE" || (record.outputTokens ?? 0) > 0 {
                state.invalidationReason = .checkpoint; previous = nil; phase = .unknown
            }
            return
        }
        if (record.type == "USER_INPUT" || record.source == "USER_EXPLICIT"), phase == .execution {
            phase = .planning
            state.invalidationReason = .phaseChanged
            previous = nil
            return
        }
        guard record.type == "PLANNER_RESPONSE" else { return }
        guard record.status == nil || record.status == "DONE" else {
            state.invalidationReason = .incompleteRequest
            previous = nil
            return
        }
        guard record.inputTokens != nil || record.cacheReadTokens != nil || record.status == "DONE" else {
            state.invalidationReason = .missingTelemetry
            previous = nil
            return
        }
        let identity = Self.modelParts(record.model)
        let timestamp = Self.date(record.createdAt)
        let input = record.inputTokens
        let cache = record.cacheReadTokens
        let context: Int? = {
            guard let input, let cache else { return nil }
            let (sum, overflow) = input.addingReportingOverflow(cache)
            return overflow ? nil : sum
        }()
        // A zero-token response is not evidence of a completed request.
        if context == 0 {
            state.invalidationReason = .incompleteRequest
            previous = nil
            return
        }
        let measurement = SessionRequestMeasurement(
            contextTokens: context, newInputTokens: input, cacheReadTokens: cache,
            outputTokens: record.outputTokens,
            reuseRatio: context.flatMap { count in cache.flatMap { count > 0 ? Double($0) / Double(count) : nil } },
            observedAt: timestamp, model: identity.model, effort: identity.effort, phase: phase)
        state.lastRequest = measurement
        if context == nil { state.invalidationReason = .missingTelemetry }
        else if identity.model == nil || timestamp == nil { state.invalidationReason = .missingIdentity }
        else if let latestRequestTime, timestamp! < latestRequestTime {
            state.invalidationReason = .clockInvalid
        } else if let prior = previous, prior.model != measurement.model {
            state.invalidationReason = .modelChanged
        } else if let prior = previous, prior.effort != measurement.effort {
            state.invalidationReason = .effortChanged
        } else { state.invalidationReason = nil }
        if let timestamp, latestRequestTime == nil || timestamp > latestRequestTime! {
            latestRequestTime = timestamp
        }
        previous = state.invalidationReason == nil || state.invalidationReason == .modelChanged || state.invalidationReason == .effortChanged ? measurement : nil

        for tool in record.toolCalls ?? [] {
            let next: SessionPhase?
            switch tool.name {
            case "enter_plan_mode": next = .planning
            case "exit_plan_mode": next = .execution
            default: next = nil
            }
            if let next, next != phase {
                phase = next
                if state.invalidationReason == nil || state.invalidationReason == .modelChanged || state.invalidationReason == .effortChanged {
                    state.invalidationReason = .phaseChanged
                }
                previous = nil
            }
        }
    }

    private static func modelParts(_ raw: String?) -> (model: String?, effort: String?) {
        guard let raw, !raw.isEmpty, raw.utf8.count <= 128,
              raw.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }) else { return (nil, nil) }
        for effort in ["low", "xlow", "minimal", "medium", "high", "xhigh", "max", "ultra"] where raw.hasSuffix("-" + effort) {
            let base = String(raw.dropLast(effort.count + 1))
            return base.isEmpty ? (nil, nil) : (base, effort)
        }
        return (raw, nil)
    }

    private static func date(_ value: String?) -> Date? {
        guard let value, value.utf8.count <= 40 else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let result = formatter.date(from: value) { return result }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
}

private struct Record: Decodable {
    let type: String?
    let status: String?
    let source: String?
    let createdAt: String?
    let model: String?
    let inputTokens: Int?
    let cacheReadTokens: Int?
    let outputTokens: Int?
    let toolCalls: [Tool]?
    struct Tool: Decodable { let name: String? }
    enum CodingKeys: String, CodingKey {
        case type, status, source, model
        case createdAt = "created_at", inputTokens = "input_tokens", cacheReadTokens = "cache_read_tokens"
        case outputTokens = "output_tokens", toolCalls = "tool_calls"
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try? c.decode(String.self, forKey: .type)
        source = try? c.decode(String.self, forKey: .source)
        // A present but malformed status must not be treated as a completed request.
        if c.contains(.status) {
            status = (try? c.decode(String.self, forKey: .status)) ?? "INVALID"
        } else {
            status = nil
        }
        createdAt = try? c.decode(String.self, forKey: .createdAt)
        model = try? c.decode(String.self, forKey: .model)
        func count(_ key: CodingKeys) -> Int? {
            guard let value = try? c.decode(Int.self, forKey: key), value >= 0 else { return nil }
            return value
        }
        inputTokens = count(.inputTokens)
        cacheReadTokens = count(.cacheReadTokens)
        outputTokens = count(.outputTokens)
        toolCalls = try? c.decode([Tool].self, forKey: .toolCalls)
    }
}
