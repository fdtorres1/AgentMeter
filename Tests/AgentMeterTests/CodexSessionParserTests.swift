import XCTest
@testable import AgentMeter

func codexUsageLine(input: Int = 1000, total: Int? = nil, cumulative: Int = 9000,
                    time: String = "2026-01-02T10:00:00.250Z") -> String {
    #"{"timestamp":"\#(time)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":\#(cumulative)},"last_token_usage":{"input_tokens":\#(input),"cached_input_tokens":800,"output_tokens":50,"reasoning_output_tokens":25,"total_tokens":\#(total ?? input + 50)},"model_context_window":200000}}}"#
}

final class CodexSessionParserTests: XCTestCase {
    func testLastTotalIncludesOutputAndInputAlreadyContainsCache() throws {
        var parser = CodexSessionParser()
        parser.consume(line: Data(#"{"type":"turn_context","payload":{"model":"example-high","cwd":"SENTINEL"}}"#.utf8))
        parser.consume(line: Data(codexUsageLine().utf8))
        let request = try XCTUnwrap(parser.state.lastRequest)
        XCTAssertEqual(request.contextTokens, 1050)
        XCTAssertEqual(request.codex?.inputTokens, 1000)
        XCTAssertEqual(request.codex?.reportedCapacity, 200000)
        XCTAssertEqual(request.newInputTokens, 200)
        XCTAssertEqual(request.cacheReadTokens, 800)
        XCTAssertEqual(request.reuseRatio, 0.8)
        XCTAssertEqual(request.outputTokens, 50)
        XCTAssertEqual(request.model, "example-high")
        let time = try XCTUnwrap(request.observedAt)
        XCTAssertEqual(time.timeIntervalSince1970.truncatingRemainder(dividingBy: 1), 0.25)
        XCTAssertEqual(SessionCachePrediction.evaluate(state: parser.state, now: time, lastCheckedAt: time).reason, .unsupported)
        parser.consume(line: Data(#"{"type":"event_msg","payload":{"type":"token_count","info":null,"rate_limits":{}}}"#.utf8))
        parser.consume(line: Data(codexUsageLine(time: "2026-02-02T10:00:00Z").utf8))
        XCTAssertEqual(parser.state.lastRequest, request)
        parser.consume(line: Data(codexUsageLine(cumulative: 10050, time: "2026-02-02T10:00:00Z").utf8))
        XCTAssertGreaterThan(try XCTUnwrap(parser.state.lastRequest?.observedAt), time)
        parser.consume(line: Data(codexUsageLine(input: 1100).utf8))
        XCTAssertEqual(parser.state.invalidationReason, .clockInvalid)
        XCTAssertNil(parser.state.lastRequest?.observedAt)
    }

    func testCountersAreIndependentAndMalformedTelemetryCannotReuseOldData() {
        for bad in ["true", "-1", "1.2", "null", "999999999999999999999999", #""42""#] {
            var parser = CodexSessionParser()
            parser.consume(line: Data(codexUsageLine().utf8))
            let invalid = codexUsageLine().replacingOccurrences(of: ":1000", with: ":" + bad)
            parser.consume(line: Data(invalid.utf8))
            XCTAssertNil(parser.state.lastRequest)
            let missingCache = codexUsageLine().replacingOccurrences(of: ":800", with: ":" + bad)
                .replacingOccurrences(of: ":200000", with: ":" + bad)
            parser.consume(line: Data(missingCache.utf8))
            XCTAssertEqual(parser.state.lastRequest?.contextTokens, 1050)
            XCTAssertNil(parser.state.lastRequest?.newInputTokens)
            XCTAssertNil(parser.state.lastRequest?.reuseRatio)
            XCTAssertNil(parser.state.lastRequest?.codex?.reportedCapacity)
        }
        var parser = CodexSessionParser()
        parser.consume(line: Data(codexUsageLine(input: 500).utf8))
        XCTAssertNil(parser.state.lastRequest?.cacheReadTokens)
        XCTAssertEqual(parser.state.lastRequest?.contextTokens, 550)
        parser.consume(line: Data(codexUsageLine(input: 0, total: 200000).utf8))
        XCTAssertNil(parser.state.lastRequest)
        parser.consume(line: Data(codexUsageLine(input: Int.max, total: Int.max).utf8))
        XCTAssertNil(parser.state.lastRequest?.contextTokens)
        parser.consume(line: Data(#"{"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":42}}}}"#.utf8))
        XCTAssertEqual(parser.state.lastRequest?.codex?.inputTokens, 42)
        XCTAssertNil(parser.state.lastRequest?.contextTokens)
        XCTAssertNil(parser.state.lastRequest?.outputTokens)
        XCTAssertNil(parser.state.lastRequest?.observedAt)
        parser.consume(line: Data(#"{"type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":8000}}}}"#.utf8))
        XCTAssertNil(parser.state.lastRequest)
    }

    func testCompactionRollbackModelAndMalformedBoundariesInvalidateEvenOnReplay() {
        for boundary in [
            #"{"type":"compacted","payload":{"message":"SENTINEL"}}"#,
            #"{"type":"event_msg","payload":{"type":"context_compacted"}}"#,
            #"{"type":"event_msg","payload":{"type":"thread_rolled_back"}}"#,
            #"{"type":"turn_context","payload":{"model":"different"}}"#,
            codexUsageLine(input: 0, total: 200000),
            "{bad"
        ] {
            var parser = CodexSessionParser()
            parser.consume(line: Data(#"{"type":"turn_context","payload":{"model":"first"}}"#.utf8))
            parser.consume(line: Data(codexUsageLine().utf8))
            parser.consume(line: Data(boundary.utf8))
            XCTAssertNil(parser.state.lastRequest)
            parser.consume(line: Data(codexUsageLine().utf8))
            XCTAssertNil(parser.state.lastRequest)
            parser.consume(line: Data(codexUsageLine(input: 1050).utf8))
            XCTAssertEqual(parser.state.lastRequest?.contextTokens, 1100)
            if boundary.contains("different") { XCTAssertEqual(parser.state.lastRequest?.model, "different") }
            parser.consume(line: Data(#"{"type":"session_meta","payload":{"id":"SENTINEL"}}"#.utf8))
            XCTAssertNil(parser.state.lastRequest)
            parser.consume(line: Data(codexUsageLine(input: 1050).utf8))
            XCTAssertNil(parser.state.lastRequest?.model)
        }
    }
}
