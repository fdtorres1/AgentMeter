import AgentMeterCoordinatorKit
import AppKit
import SwiftUI
import XCTest
@testable import AgentMeter

final class ReservationSummaryTests: XCTestCase {
    @MainActor
    func testBackgroundReadDistinguishesEmptyBusyAndHeld() async {
        let empty = await ReservationObservation.read {
            XCTAssertFalse(Thread.isMainThread)
            return ReservationTotals()
        }
        XCTAssertEqual(empty, .empty)
        let unavailable = await ReservationObservation.read { throw ReservationError.busy }
        XCTAssertEqual(unavailable, .unavailable)
        let held = await ReservationObservation.read {
            var totals = ReservationTotals()
            totals.slots = 1
            return totals
        }
        guard case .held(let totals) = held else { return XCTFail("Expected an active reservation") }
        XCTAssertEqual(totals.slots, 1)
        XCTAssertFalse(ReservationSummary(observation: held).announcement.contains("Expired"))
    }

    @MainActor
    func testDetailsWidthInBothLanguages() throws {
        _ = NSApplication.shared
        var totals = ReservationTotals()
        totals.slots = 512
        totals.expiredAdvice = 123
        totals.maxCostUSD = 999_999.99
        for language in ["en", "es"] {
            let path = try XCTUnwrap(Bundle.module.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            let locale = Locale(identifier: language == "en" ? "en_US" : "es_ES")
            func summary(_ observation: ReservationObservation) -> ReservationSummary {
                ReservationSummary(observation: observation,
                                   localize: { String(localized: $0, bundle: bundle) }, locale: locale)
            }
            let view = summary(.held(totals))
            let unavailable = summary(.unavailable)
            XCTAssertTrue(view.announcement.contains(language == "en" ? "Expired recommendations" : "Recomendaciones vencidas"))
            XCTAssertTrue(view.announcement.contains(language == "en" ? "999,999.99" : "999.999,99"))
            XCTAssertTrue(view.announcement.contains("123"))
            XCTAssertTrue(view.announcement.contains("512"))
            XCTAssertTrue(unavailable.announcement.contains(language == "en" ? "Retrying" : "automáticamente"))
            XCTAssertFalse(unavailable.announcement.contains("USD"))
            XCTAssertEqual(NSHostingView(rootView: summary(.empty)).fittingSize.height, 0)
            let narrow = NSHostingView(rootView: view.frame(width: 292)).fittingSize
            let usual = NSHostingView(rootView: view.frame(width: 332)).fittingSize
            XCTAssertEqual(usual.width, 332, accuracy: 1)
            XCTAssertGreaterThan(usual.height, 70)
            XCTAssertLessThanOrEqual(usual.height, narrow.height)
            XCTAssertLessThan(narrow.height, 180)
            XCTAssertLessThan(NSHostingView(rootView: unavailable.frame(width: 292)).fittingSize.height, usual.height)
            guard let path = ProcessInfo.processInfo.environment["AGENTMETER_121_RENDER_DIR"],
                  path.hasPrefix("/") else { continue }
            let sample = VStack(alignment: .leading, spacing: 12) { view }
                .padding(14).frame(width: 360).background(Color.white).environment(\.colorScheme, .light)
            let renderer = ImageRenderer(content: sample)
            renderer.scale = 2
            let image = try XCTUnwrap(renderer.cgImage)
            let bytes = try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
            try bytes.write(to: URL(fileURLWithPath: path).appendingPathComponent("reservations-\(language).png"),
                            options: .atomic)
        }
    }
}
