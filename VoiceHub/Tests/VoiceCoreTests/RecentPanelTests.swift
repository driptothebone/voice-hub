import XCTest
@testable import VoiceCore

/// Retro's Recent list (1.6.34): placed in the popover, anchored to the
/// Recent button, never over the header, scrolling when it cannot fit.
final class RecentPanelTests: XCTestCase {
    private typealias Placement = RecentPanelPlacement
    /// The real popover at 1x: 660 wide, header bottom 49, Recent button low
    /// in the STT card (from a RenderCheck frame).
    private let popover = CGSize(width: 660, height: 330)
    private let button = CGRect(x: 525, y: 207, width: 105, height: 30)
    private let header: CGFloat = 49

    func testOpensUpwardAboveALowButtonWithoutCoveringTheHeader() {
        let placed = Placement.place(button: button, container: popover, rows: 8, ceiling: header)
        XCTAssertTrue(placed.opensUpward)
        XCTAssertEqual(placed.frame.maxY, button.minY - Placement.gap, "sits just above the button")
        XCTAssertGreaterThanOrEqual(placed.frame.minY, header + Placement.gap, "title and gear stay whole")
        XCTAssertLessThan(placed.frame.height, Placement.naturalHeight(rows: 8), "8 rows scroll here")
    }

    func testShortListIsExactlyItsRows() {
        let placed = Placement.place(button: button, container: popover, rows: 5, ceiling: header)
        XCTAssertTrue(placed.opensUpward)
        XCTAssertEqual(placed.frame.height, Placement.naturalHeight(rows: 5))
        XCTAssertEqual(placed.frame.maxY, button.minY - Placement.gap)
        let tiny = Placement.place(button: button, container: popover, rows: 2, ceiling: header)
        XCTAssertFalse(tiny.opensUpward, "two rows fit below the button, over the caption and footer")
        XCTAssertEqual(tiny.frame.height, Placement.naturalHeight(rows: 2))
    }

    func testOpensDownwardWhenThereIsRoomBelow() {
        let high = CGRect(x: 525, y: 60, width: 105, height: 30)
        let placed = Placement.place(button: high, container: CGSize(width: 660, height: 500), rows: 8)
        XCTAssertFalse(placed.opensUpward)
        XCTAssertEqual(placed.frame.minY, high.maxY + Placement.gap)
        XCTAssertEqual(placed.frame.height, Placement.naturalHeight(rows: 8))
    }

    func testTrailingEdgeMeetsTheCardsAndStaysInsideTheWindow() {
        let placed = Placement.place(button: button, container: popover, rows: 20, ceiling: header)
        XCTAssertEqual(placed.frame.maxX, popover.width - 16, "lines up with the cards' trailing edge")
        XCTAssertEqual(placed.frame.width, Placement.preferredWidth)
        let narrow = Placement.place(button: CGRect(x: 200, y: 207, width: 100, height: 30),
                                     container: CGSize(width: 300, height: 330), rows: 20, ceiling: header)
        XCTAssertGreaterThanOrEqual(narrow.frame.minX, Placement.margin)
        XCTAssertLessThanOrEqual(narrow.frame.maxX, 300 - Placement.margin)
    }

    func testFullHistoryAlwaysGetsAtLeastOneRow() {
        let cramped = Placement.place(button: CGRect(x: 525, y: 60, width: 105, height: 30),
                                      container: CGSize(width: 660, height: 100), rows: 20, ceiling: 49)
        XCTAssertGreaterThanOrEqual(cramped.frame.height, Placement.rowHeight)
    }

    func testTallDesktopKeepsRecentBoundedWithoutChangingPopoverSizing() {
        let tall = CGSize(width: 700, height: 900)
        let desktop = Placement.place(button: button, container: tall, rows: 20, ceiling: header,
                                      heightLimit: Placement.desktopHeightLimit)
        let uncapped = Placement.place(button: button, container: tall, rows: 20, ceiling: header)
        XCTAssertEqual(desktop.frame.height, Placement.naturalHeight(rows: 7))
        XCTAssertEqual(uncapped.frame.height, Placement.naturalHeight(rows: 20))
        let short = Placement.place(button: button, container: tall, rows: 2, ceiling: header,
                                    heightLimit: Placement.desktopHeightLimit)
        XCTAssertEqual(short.frame.height, Placement.naturalHeight(rows: 2))
    }
}
