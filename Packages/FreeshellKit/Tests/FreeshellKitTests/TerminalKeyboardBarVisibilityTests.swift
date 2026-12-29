import XCTest
@testable import FreeshellKit

final class TerminalKeyboardBarVisibilityTests: XCTestCase {
    func testSinglePaneRendersExactlyOneBar() {
        XCTAssertTrue(TerminalKeyboardBarVisibility.isVisible(showsKeyboardBar: true))
        XCTAssertEqual(TerminalKeyboardBarVisibility.renderedCount(showsKeyboardBar: true), 1)
    }

    func testHiddenPaneRendersNoBar() {
        XCTAssertFalse(TerminalKeyboardBarVisibility.isVisible(showsKeyboardBar: false))
        XCTAssertEqual(TerminalKeyboardBarVisibility.renderedCount(showsKeyboardBar: false), 0)
    }

    func testSplitPanesNeverRenderMoreThanOneBarInTotal() {
        let primary = UUID()
        let secondary = UUID()
        for focused in [primary, secondary] {
            let counts = [primary, secondary].map { pane in
                TerminalKeyboardBarVisibility.renderedCount(
                    showsKeyboardBar: TerminalKeyboardBarVisibility
                        .splitPaneShowsKeyboardBar(focusedPaneID: focused, paneID: pane))
            }
            XCTAssertEqual(counts.reduce(0, +), 1)
            XCTAssertEqual(counts.max(), 1)
        }
    }

    func testSplitFocusSwitchMovesTheSingleBar() {
        let primary = UUID()
        let secondary = UUID()
        XCTAssertTrue(TerminalKeyboardBarVisibility
            .splitPaneShowsKeyboardBar(focusedPaneID: primary, paneID: primary))
        XCTAssertFalse(TerminalKeyboardBarVisibility
            .splitPaneShowsKeyboardBar(focusedPaneID: primary, paneID: secondary))
        XCTAssertFalse(TerminalKeyboardBarVisibility
            .splitPaneShowsKeyboardBar(focusedPaneID: secondary, paneID: primary))
        XCTAssertTrue(TerminalKeyboardBarVisibility
            .splitPaneShowsKeyboardBar(focusedPaneID: secondary, paneID: secondary))
    }
}
