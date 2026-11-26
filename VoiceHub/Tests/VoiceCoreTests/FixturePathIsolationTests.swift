import Foundation
import XCTest

/// #71: the busy-navigation fixture guard must accept a symlinked temp root
/// (macOS /var -> /private/var) and still refuse anything outside the root.
final class FixturePathIsolationTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        // `real` holds the fixture; `link` -> `real` stands in for /var -> /private/var.
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("fixture-isolation-\(UUID().uuidString)")
        let fm = FileManager.default
        for dir in ["real/fixture/home", "real/fixture/support", "real/fixture-evil", "real/outside"] {
            try fm.createDirectory(at: base.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        try fm.createSymbolicLink(atPath: base.appendingPathComponent("link").path,
                                  withDestinationPath: base.appendingPathComponent("real").path)
    }

    override func tearDownWithError() throws {
        if let base { try? FileManager.default.removeItem(at: base) }
    }

    private func path(_ relative: String) -> String { base.appendingPathComponent(relative).path }

    func testSymlinkedTempRootIsAcceptedBothWays() {
        // The script's case: resolved root, home reported through the symlink.
        let resolvedRoot = path("real/fixture")
        XCTAssertTrue(FixturePathIsolation.isInside(path("link/fixture/home"), root: resolvedRoot))
        XCTAssertTrue(FixturePathIsolation.isInside(path("link/fixture/support"), root: resolvedRoot))
        // APIKeyStore.defaultURL does not exist before the first key.
        XCTAssertTrue(FixturePathIsolation.isInside(path("link/fixture/support/api-keys.json"), root: resolvedRoot))
        // And the other way round: root through the symlink, paths resolved.
        let linkedRoot = path("link/fixture")
        XCTAssertTrue(FixturePathIsolation.isInside(path("real/fixture/home"), root: linkedRoot))
        XCTAssertTrue(FixturePathIsolation.isInside(path("link/fixture/home"), root: linkedRoot))
        XCTAssertEqual(FixturePathIsolation.canonicalPath(path("link/fixture/home")),
                       FixturePathIsolation.canonicalPath(path("real/fixture/home")))
    }

    func testThePlainPrefixCheckFailsOnTheSymlinkedRoot() {
        // The comparison BusyNavigationTests used before #71, for the record.
        let root = URL(fileURLWithPath: path("real/fixture")).standardizedFileURL.path
        let home = URL(fileURLWithPath: path("link/fixture/home")).standardizedFileURL.path
        XCTAssertFalse(home.hasPrefix(root + "/"))
    }

    func testPathsOutsideTheRootAreStillRefused() throws {
        for root in [path("real/fixture"), path("link/fixture")] {
            for outside in ["real/outside", "link/outside", "real/fixture-evil", "link/fixture-evil/home",
                            "real/fixture/home/../../outside", "link/fixture/../outside/new-file",
                            "real/fixture/missing/../../outside", "real"] {
                XCTAssertFalse(FixturePathIsolation.isInside(path(outside), root: root), "\(outside) under \(root)")
            }
            // The root itself is not "inside" (the old check required root + "/").
            XCTAssertFalse(FixturePathIsolation.isInside(path("real/fixture"), root: root))
            XCTAssertFalse(FixturePathIsolation.isInside(path("link/fixture/"), root: root))
            XCTAssertFalse(FixturePathIsolation.isInside(FileManager.default.homeDirectoryForCurrentUser.path, root: root))
            XCTAssertFalse(FixturePathIsolation.isInside("relative/home", root: root))
        }
    }

    func testSymlinkInsideTheRootThatLeavesItIsRefused() throws {
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: path("real/fixture/escape"), withDestinationPath: path("real/outside"))
        try fm.createSymbolicLink(atPath: path("real/fixture/dangling"), withDestinationPath: path("real/outside/gone"))
        for root in [path("real/fixture"), path("link/fixture")] {
            XCTAssertFalse(FixturePathIsolation.isInside(path("real/fixture/escape"), root: root))
            XCTAssertFalse(FixturePathIsolation.isInside(path("link/fixture/escape/api-keys.json"), root: root))
            XCTAssertFalse(FixturePathIsolation.isInside(path("real/fixture/dangling"), root: root))
            XCTAssertFalse(FixturePathIsolation.isInside(path("real/fixture/dangling/x"), root: root))
        }
    }

    func testMissingOrUnsafeRootRefusesEverything() {
        XCTAssertFalse(FixturePathIsolation.isInside(path("real/fixture/home"), root: "/"))
        XCTAssertFalse(FixturePathIsolation.isInside(path("real/fixture/home"), root: "relative"))
        XCTAssertFalse(FixturePathIsolation.isInside(path("real/missing-root/home"), root: path("real/missing-root")))
        XCTAssertFalse(FixturePathIsolation.isInside(path("link/missing-root/home"), root: path("link/missing-root")))
    }

    func testBusyNavigationTestsUsesTheSymlinkSafeGuard() throws {
        // BusyNavigationTests needs AppKit; check its wiring from source.
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().appendingPathComponent("BusyNavigationTests.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains(
            "[Paths.home, Paths.appSupportDir, Paths.modelsRoot, APIKeyStore.defaultURL.path]"))
        XCTAssertTrue(source.contains("FixturePathIsolation.isInside(path, root: root)"))
        XCTAssertFalse(source.contains(".standardizedFileURL.path.hasPrefix(root"))
    }
}
