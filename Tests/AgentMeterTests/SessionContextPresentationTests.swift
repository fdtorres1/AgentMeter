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
        XCTAssertNotEqual(SessionContextPresentation.reason(.modelChanged), SessionContextPresentation.reason(.priorTTL))
    }

    func testSourceLabelsDoNotExposePath() {
        let source = SessionContextSource(rootURL: URL(fileURLWithPath: "/private/example"), kind: .t3Profile, number: 2)
        let label = SessionContextPresentation.source(source)
        XCTAssertFalse(label.contains(source.rootPath))
        XCTAssertFalse(label.contains(source.id))
        XCTAssertTrue(label.contains("2"))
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
