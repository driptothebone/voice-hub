import AppKit
import XCTest
@testable import VoiceCore

/// Independent Dock/menu-bar presence, including both-off and legacy defaults.
final class InterfaceSurfacesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let throwaway = ThrowawayDefaults.make("InterfaceSurfacesTests")
        suiteName = throwaway.suite
        defaults = throwaway.defaults
    }

    override func tearDown() {
        defaults = nil
        ThrowawayDefaults.remove(suiteName)
        super.tearDown()
    }

    // MARK: Defaults

    func testNewInstallShowsMenuBarAndNoDock() {
        let surfaces = InterfaceSurfaces.load(from: defaults)
        XCTAssertEqual(surfaces, InterfaceSurfaces(dock: false, menuBar: true))
        XCTAssertEqual(surfaces.activationPolicy, .accessory)
    }

    func testKeysAreTheExistingDockKeyAndOneNewMenuBarKey() {
        XCTAssertEqual(InterfaceSurfaces.dockKey, "interface.showInDock")
        XCTAssertEqual(InterfaceSurfaces.menuBarKey, "interface.showInMenuBar")
    }

    // MARK: Migration (the old single "Show in Dock" switch)

    /// Before 1.6.37 the menu-bar icon was always shown and Show in Dock added
    /// the Dock icon + window. Dock on stays on, menu bar stays on.
    func testLegacyDockOnKeepsDockAndMenuBar() {
        defaults.set(true, forKey: "interface.showInDock")
        let surfaces = InterfaceSurfaces.load(from: defaults)
        XCTAssertEqual(surfaces, InterfaceSurfaces(dock: true, menuBar: true))
        XCTAssertEqual(surfaces.activationPolicy, .regular)
    }

    func testLegacyDockOffKeepsMenuBarOnly() {
        defaults.set(false, forKey: "interface.showInDock")
        let surfaces = InterfaceSurfaces.load(from: defaults)
        XCTAssertEqual(surfaces, InterfaceSurfaces(dock: false, menuBar: true))
        XCTAssertEqual(surfaces.activationPolicy, .accessory)
    }

    func testUnreadableValuesFallBackToDefaults() {
        defaults.set("yes please", forKey: InterfaceSurfaces.dockKey)
        defaults.set(["no"], forKey: InterfaceSurfaces.menuBarKey)
        XCTAssertEqual(InterfaceSurfaces.load(from: defaults), .defaults)
    }

    /// Both-off is a supported saved choice for CLI/macros-only use.
    func testStoredBothOffRemainsBothOff() {
        defaults.set(false, forKey: InterfaceSurfaces.dockKey)
        defaults.set(false, forKey: InterfaceSurfaces.menuBarKey)
        XCTAssertEqual(InterfaceSurfaces.load(from: defaults), InterfaceSurfaces(dock: false, menuBar: false))
    }

    func testSaveThenLoadRoundTrips() {
        let chosen = InterfaceSurfaces(dock: true, menuBar: false)
        chosen.save(to: defaults)
        XCTAssertEqual(defaults.object(forKey: InterfaceSurfaces.dockKey) as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: InterfaceSurfaces.menuBarKey) as? Bool, false)
        XCTAssertEqual(InterfaceSurfaces.load(from: defaults), chosen)
    }

    // MARK: Independence

    func testMenuBarOffWhileDockOffAllowsBothOff() {
        let next = InterfaceSurfaces(dock: false, menuBar: true).setting(.menuBar, to: false)
        XCTAssertEqual(next, InterfaceSurfaces(dock: false, menuBar: false))
        XCTAssertEqual(next.activationPolicy, .accessory)
    }

    func testDockOffWhileMenuBarOffAllowsBothOff() {
        let next = InterfaceSurfaces(dock: true, menuBar: false).setting(.dock, to: false)
        XCTAssertEqual(next, InterfaceSurfaces(dock: false, menuBar: false))
    }

    func testTurningOneOffWhileTheOtherIsOnChangesNothingElse() {
        let both = InterfaceSurfaces(dock: true, menuBar: true)
        XCTAssertEqual(both.setting(.dock, to: false), InterfaceSurfaces(dock: false, menuBar: true))
        XCTAssertEqual(both.setting(.menuBar, to: false), InterfaceSurfaces(dock: true, menuBar: false))
    }

    func testTurningOnNeverTurnsTheOtherOff() {
        XCTAssertEqual(InterfaceSurfaces(dock: false, menuBar: true).setting(.dock, to: true),
                       InterfaceSurfaces(dock: true, menuBar: true))
        XCTAssertEqual(InterfaceSurfaces(dock: true, menuBar: false).setting(.menuBar, to: true),
                       InterfaceSurfaces(dock: true, menuBar: true))
    }

    /// Every start state × switch × value preserves the other switch and round-trips.
    func testEverySwitchIsIndependentAndEveryChoiceRoundTrips() {
        for dock in [false, true] {
            for menuBar in [false, true] {
                for surface in [InterfaceSurfaces.Surface.dock, .menuBar] {
                    for on in [false, true] {
                        let next = InterfaceSurfaces(dock: dock, menuBar: menuBar).setting(surface, to: on)
                        XCTAssertEqual(surface == .dock ? next.menuBar : next.dock,
                                       surface == .dock ? menuBar : dock)
                        next.save(to: defaults)
                        XCTAssertEqual(InterfaceSurfaces.load(from: defaults), next)
                        XCTAssertEqual(surface == .dock ? next.dock : next.menuBar, on)
                    }
                }
            }
        }
    }
}
