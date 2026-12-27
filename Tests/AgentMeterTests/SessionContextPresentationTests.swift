import XCTest
@testable import AgentMeter

final class SessionContextPresentationTests: XCTestCase {
    func testUnknownAndZeroCountsAreDistinct() {
        XCTAssertEqual(SessionContextPresentation.count(nil), L("Unavailable"))
        XCTAssertEqual(SessionContextPresentation.count(0), "0")
    }

    func testPredictionLabelsAndReasonsRemainDistinct() {
        XCTAssertNotEqual(SessionContextPresentation.prediction(.likelyWarm), SessionContextPresentation.prediction(.unknown))
        XCTAssertNotEqual(SessionContextPresentation.prediction(.reset), SessionContextPresentation.prediction(.likelyCold))
        let reset = SessionCachePrediction(kind: .reset, remainingSeconds: nil, reason: .modelChanged)
        let recovered = SessionCachePrediction(kind: .likelyWarm, remainingSeconds: 60, reason: .priorTTL)
        XCTAssertEqual(SessionContextPresentation.blocker(reset, availability: .ready), L("Model changed"))
        XCTAssertNil(SessionContextPresentation.blocker(recovered, availability: .ready))
    }

    func testDetailsBlockersRemainDistinct() {
        let reasons: [(SessionPredictionReason, String)] = [
            (.partialHistory, L("Limited history. Waiting for a new completed request.")),
            (.incompleteRequest, L("A request record is incomplete.")),
            (.missingTelemetry, L("Request token counts are unavailable.")),
            (.missingIdentity, L("Missing model or request time")),
            (.sourceStale, L("Source check is stale")),
        ]
        for (reason, copy) in reasons {
            let prediction = SessionCachePrediction(kind: .unknown, remainingSeconds: nil, reason: reason)
            XCTAssertEqual(SessionContextPresentation.blocker(prediction, availability: .ready), copy)
            XCTAssertEqual(SessionContextPresentation.blocker(prediction, availability: .unavailable),
                           L("Selected session unavailable."))
        }
    }

    func testCapacityReadingFollowsCountDirection() throws {
        let used = try XCTUnwrap(SessionContextPresentation.CapacityReading(
            contextTokens: 120_000, capacity: 200_000, direction: .used
        ))
        let remaining = try XCTUnwrap(SessionContextPresentation.CapacityReading(
            contextTokens: 120_000, capacity: 200_000, direction: .remaining
        ))
        XCTAssertEqual(used.label, L("Context used"))
        XCTAssertEqual(used.displayedTokens, 120_000)
        XCTAssertEqual(used.fraction, 0.6)
        XCTAssertEqual(remaining.label, L("Context remaining"))
        XCTAssertEqual(remaining.displayedTokens, 80_000)
        XCTAssertEqual(remaining.fraction, 0.4)
        XCTAssertTrue(remaining.counts.contains(200_000.formatted()))
        XCTAssertTrue(remaining.counts.contains(80_000.formatted()))
    }

    func testCapacityReadingRequiresBothValuesAndBoundsOverCapacityFill() throws {
        XCTAssertNil(SessionContextPresentation.CapacityReading(contextTokens: 120_000, capacity: nil, direction: .used))
        XCTAssertNil(SessionContextPresentation.CapacityReading(contextTokens: 120_000, capacity: 0, direction: .used))
        XCTAssertNil(SessionContextPresentation.CapacityReading(contextTokens: nil, capacity: 100_000, direction: .remaining))
        let used = try XCTUnwrap(SessionContextPresentation.CapacityReading(
            contextTokens: 120_000, capacity: 100_000, direction: .used
        ))
        let remaining = try XCTUnwrap(SessionContextPresentation.CapacityReading(
            contextTokens: 120_000, capacity: 100_000, direction: .remaining
        ))
        XCTAssertEqual(used.fraction, 1.2)
        XCTAssertEqual(used.fillFraction, 1)
        XCTAssertEqual(used.overage, 20_000)
        XCTAssertEqual(remaining.displayedTokens, 0)
        XCTAssertEqual(remaining.fillFraction, 0)
        XCTAssertEqual(remaining.overage, 20_000)
    }

    func testRequestAgeAndSourceStalenessAreSeparate() {
        let now = Date(timeIntervalSinceReferenceDate: 10_000)
        let oldRequest = now.addingTimeInterval(-1_200)
        XCTAssertNotEqual(SessionContextPresentation.requestRecency(oldRequest, now: now),
                          L("Last request (time unavailable)"))
        XCTAssertNil(SessionContextPresentation.sourceNotice(checkedAt: now.addingTimeInterval(-300), now: now, ttl: 300))
        XCTAssertEqual(SessionContextPresentation.sourceNotice(checkedAt: now.addingTimeInterval(-301), now: now, ttl: 300),
                       L("Source check is stale"))
        XCTAssertEqual(SessionContextPresentation.requestRecency(now.addingTimeInterval(60), now: now),
                       L("Last request (time unavailable)"))
    }

    func testSourceLabelsDoNotExposePath() {
        let source = SessionContextSource(rootURL: URL(fileURLWithPath: "/private/example"), kind: .t3Profile, number: 2)
        let label = SessionContextPresentation.source(source)
        XCTAssertFalse(label.contains(source.rootPath))
        XCTAssertFalse(label.contains(source.id))
        XCTAssertTrue(label.contains("2"))
        var renamed = source
        renamed.nickname = "  Example profile  "
        XCTAssertEqual(SessionContextPresentation.source(renamed), "Example profile")
    }

    func testSessionContextStringsHaveEnglishAndSpanishTranslations() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let catalogURL = root.appendingPathComponent("Sources/AgentMeter/Resources/Localizable.xcstrings")
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: Any])
        let expression = try NSRegularExpression(pattern: #"L\(\"([^\"]+)\"\)"#)
        for file in ["SessionContextSection.swift", "SessionContextSettings.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent("Sources/AgentMeter/\(file)"), encoding: .utf8)
            let range = NSRange(source.startIndex..., in: source)
            for match in expression.matches(in: source, range: range) {
                let key = String(source[Range(match.range(at: 1), in: source)!])
                let entry = try XCTUnwrap(strings[key] as? [String: Any], key)
                let locales = try XCTUnwrap(entry["localizations"] as? [String: Any], key)
                for locale in ["en", "es"] { XCTAssertNotNil(locales[locale], "\(key): \(locale)") }
            }
        }
    }
}
