import Combine
import XCTest
@testable import AgentMeter

final class PaceTooltipPresentationTests: XCTestCase {
    @MainActor
    func testHoverHighlightsImmediatelyThenShowsAndDismisses() async {
        let presentation = PaceTooltipPresentation(hoverDelay: .milliseconds(25))
        let shown = expectation(description: "Tooltip shows after the hover delay")
        let observation = presentation.$isShowing.filter { $0 }.sink { _ in
            shown.fulfill()
        }
        defer { observation.cancel() }

        presentation.hoverChanged(true)
        XCTAssertTrue(presentation.isHovered)
        XCTAssertFalse(presentation.isShowing)
        await fulfillment(of: [shown], timeout: 2)
        XCTAssertTrue(presentation.isShowing)

        presentation.hoverChanged(false)
        XCTAssertFalse(presentation.isHovered)
        XCTAssertFalse(presentation.isShowing)
    }

    @MainActor
    func testLeavingBeforeTheHoverDelayPreventsTheTooltipFromReopening() async {
        let presentation = PaceTooltipPresentation(hoverDelay: .milliseconds(25))
        presentation.hoverChanged(true)
        presentation.hoverChanged(false)

        let shown = expectation(description: "Cancelled hover stays dismissed")
        shown.isInverted = true
        let observation = presentation.$isShowing.filter { $0 }.sink { _ in
            shown.fulfill()
        }
        defer { observation.cancel() }

        await fulfillment(of: [shown], timeout: 0.15)
        XCTAssertFalse(presentation.isShowing)
    }

    @MainActor
    func testClickShowsImmediatelyAndPointerExitDismisses() {
        let presentation = PaceTooltipPresentation()

        presentation.showImmediately()
        XCTAssertTrue(presentation.isShowing)

        presentation.hoverChanged(false)
        XCTAssertFalse(presentation.isShowing)
    }
}
