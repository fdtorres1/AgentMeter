import Foundation

/// Codex rollouts contain snapshots, including repeated reports on quota
/// updates. Decode only the metadata for the discriminated record type.
struct CodexSessionParser: SessionMetadataParser {
    private(set) var state = SessionTranscriptState()
    private var model: String?
    private var previous: Usage?
    private var latestTimestamp: Date?

    mutating func reset() { self = Self() }

    mutating func lostRecord() {
        // Preserve the duplicate marker across gaps. The missing line may
        // have been a model change, a rollback or a compaction.
        model = nil
        invalidate(.missingTelemetry)
    }

    mutating func consume(line: Data) {
        guard let record = try? JSONDecoder().decode(Record.self, from: line) else {
            lostRecord()
            return
        }
        switch record {
        case .other: return
        case .session: reset()
        case .boundary: invalidate(.checkpoint)
        case .model(let next):
            if state.lastRequest != nil, next != model || next == nil { invalidate(.modelChanged) }
            model = next
        case .usage(let usage, let capacity, let timestamp):
            // A re-emission must neither refresh the time nor resurrect an
            // invalidated request with the next turn's model or capacity.
            guard usage != previous else { return }
            guard let input = usage.input, input > 0 else {
                // Includes fill_to_context_window's synthetic zero-input delta.
                invalidate(.missingTelemetry)
                return
            }
            let cache = usage.cache.flatMap { $0 <= input ? $0 : nil }
            let total = usage.total.flatMap { total -> Int? in
                guard total >= input, let output = usage.output, total - input == output else { return nil }
                return total
            }
            if total != nil { previous = usage }
            let backwards = timestamp.map { $0 < (latestTimestamp ?? .distantPast) } ?? false
            if let timestamp, !backwards { latestTimestamp = timestamp }
            state.lastRequest = SessionRequestMeasurement(
                contextTokens: total, newInputTokens: cache.map { input - $0 },
                cacheReadTokens: cache, outputTokens: usage.output,
                reuseRatio: cache.map { Double($0) / Double(input) },
                observedAt: backwards ? nil : timestamp, model: model, effort: nil, phase: .unknown,
                codex: CodexRequestUsage(inputTokens: input, totalTokens: total, reportedCapacity: capacity))
            state.invalidationReason = backwards ? .clockInvalid : (total == nil ? .missingTelemetry : nil)
        }
    }

    private mutating func invalidate(_ reason: SessionPredictionReason) {
        state = SessionTranscriptState(lastRequest: nil, invalidationReason: reason)
    }

    private struct Usage: Equatable {
        let input, cache, output, total: Int?
        // Equality only. Never used to compute or display a token count.
        let cumulativeMarker: Int?
    }

    private enum Record: Decodable {
        case session, boundary, other
        case model(String?)
        case usage(Usage, Int?, Date?)

        enum Key: String, CodingKey {
            case type, timestamp, payload, model, info, rate_limits
            case last_token_usage, total_token_usage, model_context_window
            case input_tokens, cached_input_tokens, output_tokens, total_tokens
        }

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: Key.self)
            switch try root.decode(String.self, forKey: .type) {
            case "session_meta": self = .session
            case "compacted": self = .boundary
            case "turn_context":
                let payload = try root.nestedContainer(keyedBy: Key.self, forKey: .payload)
                let raw = try? payload.decode(String.self, forKey: .model)
                self = .model(raw.flatMap(Self.technicalName))
            case "event_msg":
                let payload = try root.nestedContainer(keyedBy: Key.self, forKey: .payload)
                switch try payload.decode(String.self, forKey: .type) {
                case "context_compacted", "thread_rolled_back":
                    self = .boundary
                case "token_count":
                    if (try? payload.nestedContainer(keyedBy: Key.self, forKey: .rate_limits)) != nil,
                       !payload.contains(.info) || (try? payload.decodeNil(forKey: .info)) == true {
                        self = .other
                        return
                    }
                    let info = try payload.nestedContainer(keyedBy: Key.self, forKey: .info)
                    let last = try info.nestedContainer(keyedBy: Key.self, forKey: .last_token_usage)
                    let cumulative = try? info.nestedContainer(keyedBy: Key.self, forKey: .total_token_usage)
                    func count(_ key: Key) -> Int? {
                        guard let value = try? last.decode(Int.self, forKey: key), value >= 0 else { return nil }
                        return value
                    }
                    let usage = Usage(input: count(.input_tokens), cache: count(.cached_input_tokens),
                                      output: count(.output_tokens), total: count(.total_tokens),
                                      cumulativeMarker: try? cumulative?.decode(Int.self, forKey: .total_tokens))
                    let window = try? info.decode(Int.self, forKey: .model_context_window)
                    let date = try? root.decode(String.self, forKey: .timestamp)
                    self = .usage(usage, window.flatMap { (1...1_000_000_000).contains($0) ? $0 : nil },
                                  date.flatMap(Self.timestamp))
                default: self = .other
                }
            default: self = .other
            }
        }

        private static func technicalName(_ raw: String) -> String? {
            guard !raw.isEmpty, raw.utf8.count <= 128,
                  raw.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0)
                      || (97...122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95 }) else { return nil }
            return raw
        }

        private static func timestamp(_ raw: String) -> Date? {
            guard raw.utf8.count <= 40 else { return nil }
            return (try? Date(raw, strategy: .iso8601.time(includingFractionalSeconds: true)))
                ?? (try? Date(raw, strategy: .iso8601))
        }
    }
}
