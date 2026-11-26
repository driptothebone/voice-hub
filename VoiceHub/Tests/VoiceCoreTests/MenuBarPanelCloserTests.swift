import XCTest
@testable import VoiceCore

/// Suite fix (owner, 2026-10-05): the menu-bar popover closes when another
/// menu-bar item opens or on any click outside Voice Hub. The global monitor
/// and the distributed notification are faked here; what a real click in
/// another app does needs a live check.
final class MenuBarPanelCloserTests: XCTestCase {
    private let own = "com.driptothebone.voicehub"
    private var center: NotificationCenter!
    private var announced: [String] = []
    private var installed = 0
    private var removed = 0
    private var outsideClick: (() -> Void)?
    private var closes = 0

    override func setUp() {
        center = NotificationCenter()
        announced = []; installed = 0; removed = 0; outsideClick = nil; closes = 0
    }

    private func makeCloser() -> MenuBarPanelCloser {
        let closer = MenuBarPanelCloser(
            bundleID: own, center: center,
            announce: { [unowned self] id in
                announced.append(id)
                center.post(name: MenuBarPanelCloser.panelDidOpenName, object: id)   // we hear our own echo
            },
            installMonitor: { [unowned self] handler in installed += 1; outsideClick = handler; return "monitor" },
            removeMonitor: { [unowned self] _ in removed += 1 },
            close: { [unowned self] in closes += 1 })
        closer.startObserving()
        return closer
    }

    private func drainMain() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

    func testHandshakeClosesForOtherAppsOnly() {
        XCTAssertTrue(MenuBarPanelCloser.shouldClose(forPanelOpenedBy: "com.driptothebone.visualizer", ownBundleID: own))
        XCTAssertFalse(MenuBarPanelCloser.shouldClose(forPanelOpenedBy: own, ownBundleID: own))
        XCTAssertTrue(MenuBarPanelCloser.shouldClose(forPanelOpenedBy: nil, ownBundleID: own))
        XCTAssertEqual(MenuBarPanelCloser.panelDidOpenName.rawValue, "com.tictools.menubar.panelDidOpen")
    }

    func testOpeningAnnouncesOurBundleIDAndIgnoresTheEcho() {
        let closer = makeCloser()
        closer.panelDidOpen()
        XCTAssertEqual(announced, [own])
        XCTAssertEqual(closes, 0, "our own announcement never closes us")
        center.post(name: MenuBarPanelCloser.panelDidOpenName, object: "com.driptothebone.snippetbar")
        XCTAssertEqual(closes, 1, "another suite app opened its panel")
    }

    func testAnnouncementWhileClosedDoesNothing() {
        let closer = makeCloser()
        center.post(name: MenuBarPanelCloser.panelDidOpenName, object: "com.driptothebone.visualizer")
        XCTAssertEqual(closes, 0)
        XCTAssertFalse(closer.isOpen)
    }

    func testMonitorLivesOnlyWhileOpenAndClosesOnOutsideClick() {
        let closer = makeCloser()
        XCTAssertFalse(closer.isMonitoring)
        closer.panelDidOpen()
        closer.panelDidOpen()   // a second show never stacks monitors
        XCTAssertTrue(closer.isMonitoring)
        XCTAssertEqual(installed, 1)
        outsideClick?()
        drainMain()
        XCTAssertEqual(closes, 1, "a click in another app closes the popover")
        closer.panelDidClose()
        XCTAssertFalse(closer.isMonitoring)
        XCTAssertEqual(removed, 1)
        outsideClick?()          // a straggler event after close
        drainMain()
        XCTAssertEqual(closes, 1)
        closer.panelDidClose()
        XCTAssertEqual(removed, 1, "closing twice removes once")
    }

    func testReleasingTheCloserRemovesItsMonitor() {
        var closer: MenuBarPanelCloser? = makeCloser()
        closer?.panelDidOpen()
        closer = nil
        XCTAssertEqual(removed, 1)
        center.post(name: MenuBarPanelCloser.panelDidOpenName, object: "com.driptothebone.visualizer")
        XCTAssertEqual(closes, 0)
    }
}
