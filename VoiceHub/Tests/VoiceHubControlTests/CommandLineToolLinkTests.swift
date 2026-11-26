import Foundation
import XCTest
@testable import VoiceHubControl

/// `~/.local/bin/voice-hub` (#101): linked at launch only where the path is
/// free or already Voice Hub's, never over someone else's file, and a removal
/// by the user is remembered. Every test uses its own temporary home folder.
final class CommandLineToolLinkTests: XCTestCase {
    private var root = ""
    private var home = ""
    private let fm = FileManager.default

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vhlink-" + UUID().uuidString.prefix(8).lowercased()).path
        home = root + "/home"
        try fm.createDirectory(atPath: home, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? fm.removeItem(atPath: root)
    }

    // MARK: Fixtures

    /// An app folder with an executable `Contents/MacOS/voice-hub` and,
    /// unless `identifier` is nil, an Info.plist naming it.
    @discardableResult
    private func makeApp(_ name: String, identifier: String? = CommandLineToolLink.bundleIdentifier) throws -> String {
        let app = root + "/Applications/" + name
        try fm.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
        let tool = CommandLineToolLink.toolPath(appPath: app)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: URL(fileURLWithPath: tool))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        if let identifier {
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": identifier],
                                                           format: .xml, options: 0)
            try plist.write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
        }
        return app
    }

    private func link(for app: String?) -> CommandLineToolLink {
        CommandLineToolLink(home: home, toolPath: app.map(CommandLineToolLink.toolPath(appPath:)))
    }

    private var linkPath: String { home + "/.local/bin/voice-hub" }

    private func destination() -> String? { try? fm.destinationOfSymbolicLink(atPath: linkPath) }

    private func putFile(_ text: String) throws {
        try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try Data(text.utf8).write(to: URL(fileURLWithPath: linkPath))
    }

    private func putLink(to target: String) throws {
        try fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: linkPath, withDestinationPath: target)
    }

    private func assertForeign(_ subject: CommandLineToolLink, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(subject.ensureAtLaunch(), .leftAlone(.foreign), file: file, line: line)
        XCTAssertThrowsError(try subject.install(), file: file, line: line) { error in
            XCTAssertEqual((error as? CommandLineToolLink.Failure)?.kind, .foreign, file: file, line: line)
        }
        XCTAssertThrowsError(try subject.remove(), file: file, line: line) { error in
            XCTAssertEqual((error as? CommandLineToolLink.Failure)?.kind, .foreign, file: file, line: line)
        }
        XCTAssertFalse(subject.removedByUser, "a refused removal remembers nothing", file: file, line: line)
    }

    // MARK: Launch

    func testLaunchLinksAFreePathAndThenLeavesItAlone() throws {
        let app = try makeApp("Voice Hub.app")
        let subject = link(for: app)
        XCTAssertEqual(subject.state(), .missing)
        XCTAssertEqual(subject.ensureAtLaunch(), .linked)
        XCTAssertEqual(destination(), CommandLineToolLink.toolPath(appPath: app))
        XCTAssertEqual(subject.state(), .linked)
        XCTAssertEqual(subject.ensureAtLaunch(), .alreadyLinked)
        let mode = try XCTUnwrap(fm.attributesOfItem(atPath: home + "/.local/bin")[.posixPermissions] as? NSNumber)
        XCTAssertEqual(mode.intValue & 0o777, 0o755, "a new ~/.local/bin is a normal folder")
    }

    func testOurOwnLinkCountsAsLinkedEvenWhenWrittenRelative() throws {
        let app = try makeApp("Voice Hub.app")
        try putLink(to: "../../../Applications/Voice Hub.app/Contents/MacOS/voice-hub")
        let subject = link(for: app)
        XCTAssertEqual(subject.state(), .linked)
        XCTAssertEqual(subject.ensureAtLaunch(), .alreadyLinked)
        XCTAssertEqual(try subject.install(), .linked)
        XCTAssertEqual(destination(), "../../../Applications/Voice Hub.app/Contents/MacOS/voice-hub", "not rewritten")
    }

    func testAForeignFileIsKeptByLaunchInstallAndRemove() throws {
        let app = try makeApp("Voice Hub.app")
        try putFile("someone else's voice-hub\n")
        assertForeign(link(for: app))
        XCTAssertEqual(try String(contentsOfFile: linkPath, encoding: .utf8), "someone else's voice-hub\n")
    }

    func testAForeignFolderAndForeignLinksAreKept() throws {
        let app = try makeApp("Voice Hub.app")
        let subject = link(for: app)

        try fm.createDirectory(atPath: linkPath, withIntermediateDirectories: true)
        assertForeign(subject)
        var isDirectory: ObjCBool = false
        XCTAssertTrue(fm.fileExists(atPath: linkPath, isDirectory: &isDirectory) && isDirectory.boolValue)
        try fm.removeItem(atPath: linkPath)

        for target in ["/bin/sh", root + "/nowhere/voice-hub", root + "/Gone/Other Tool.app/Contents/MacOS/voice-hub"] {
            try putLink(to: target)
            assertForeign(subject)
            XCTAssertEqual(destination(), target, "\(target) is kept as it was")
            try fm.removeItem(atPath: linkPath)
        }
    }

    func testALookAlikeAppWithAnotherIdentifierIsSomeoneElses() throws {
        let app = try makeApp("Voice Hub.app")
        let subject = link(for: app)
        for (name, identifier) in [("Voice Hub 2.app", "org.example.unrelated"), ("Other.app", "org.example.other"),
                                   ("Voice Hub copy.app", nil as String?)] {
            let other = try makeApp(name, identifier: identifier)
            let target = CommandLineToolLink.toolPath(appPath: other)
            try putLink(to: target)
            assertForeign(subject)
            XCTAssertEqual(destination(), target)
            // The same, once that app's tool is gone (a dangling link into a bundle that still exists).
            try fm.removeItem(atPath: target)
            assertForeign(subject)
            XCTAssertEqual(destination(), target)
            try fm.removeItem(atPath: linkPath)
        }
    }

    func testAWorkingLinkIntoAnotherCopyIsKeptAtLaunchAndReplacedOnInstall() throws {
        let app = try makeApp("Voice Hub.app")
        let other = try makeApp("Voice Hub 2.app")
        let otherTool = CommandLineToolLink.toolPath(appPath: other)
        try putLink(to: otherTool)
        let subject = link(for: app)
        XCTAssertEqual(subject.state(), .otherCopy(target: otherTool, present: true))
        XCTAssertEqual(subject.ensureAtLaunch(), .leftAlone(.otherCopy(target: otherTool, present: true)))
        XCTAssertEqual(destination(), otherTool)
        XCTAssertEqual(try subject.install(), .linked)
        XCTAssertEqual(destination(), CommandLineToolLink.toolPath(appPath: app))
        let leftovers = try fm.contentsOfDirectory(atPath: home + "/.local/bin").filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [], "the replacement leaves no temporary link")
    }

    func testACandidateCopyIsVoiceHubs() throws {
        let app = try makeApp("Voice Hub.app")
        let candidate = try makeApp("Voice Hub Candidate.app", identifier: CommandLineToolLink.candidateBundleIdentifier)
        try putLink(to: CommandLineToolLink.toolPath(appPath: candidate))
        XCTAssertTrue(link(for: app).state().isVoiceHubs)
    }

    func testABrokenLinkIntoAnotherCopyIsReplacedAtLaunch() throws {
        let app = try makeApp("Voice Hub.app")
        // A copy whose tool is gone but whose Info.plist still says Voice Hub.
        let other = try makeApp("Voice Hub 2.app")
        try fm.removeItem(atPath: CommandLineToolLink.toolPath(appPath: other))
        try putLink(to: CommandLineToolLink.toolPath(appPath: other))
        XCTAssertEqual(link(for: app).ensureAtLaunch(), .linked)
        XCTAssertEqual(destination(), CommandLineToolLink.toolPath(appPath: app))
    }

    /// A link into a bundle that is gone cannot be shown to be Voice Hub's, and
    /// a name such as `Voice Hub (1).app` proves nothing: launch, Install and
    /// Remove all leave it untouched (and Remove remembers nothing).
    func testADanglingLinkIntoAnAbsentBundleIsForeignWhateverItsName() throws {
        let app = try makeApp("Voice Hub.app")
        for name in ["Voice Hub (1).app", "Voice Hub.app", "VoiceHub.app", "Voice Hub 2.app", "Voice Hub copy.app", "Other.app"] {
            let gone = root + "/Downloads/" + name + "/Contents/MacOS/voice-hub"
            try? fm.removeItem(atPath: linkPath)
            try putLink(to: gone)
            let subject = link(for: app)
            XCTAssertEqual(subject.state(), .foreign, name)
            XCTAssertEqual(subject.ensureAtLaunch(), .leftAlone(.foreign), name)
            XCTAssertEqual(destination(), gone, "launch left \(name) alone")
            XCTAssertThrowsError(try subject.install(), name) { error in
                XCTAssertEqual((error as? CommandLineToolLink.Failure)?.kind, .foreign)
            }
            XCTAssertEqual(destination(), gone, "Install left \(name) alone")
            XCTAssertThrowsError(try subject.remove(), name) { error in
                XCTAssertEqual((error as? CommandLineToolLink.Failure)?.kind, .foreign)
            }
            XCTAssertEqual(destination(), gone, "Remove left \(name) alone")
            XCTAssertFalse(subject.removedByUser, "a refused removal remembers nothing")
            XCTAssertFalse(fm.fileExists(atPath: root + "/Downloads/" + name), "nothing was created there")
        }
    }

    /// The same for a bundle folder that exists but whose Info.plist is gone.
    func testAnExistingBundleWithoutInfoPlistIsForeignEvenWithAVoiceHubName() throws {
        let app = try makeApp("Voice Hub.app")
        let bare = try makeApp("Voice Hub (2).app", identifier: nil)
        try fm.removeItem(atPath: CommandLineToolLink.toolPath(appPath: bare))
        try putLink(to: CommandLineToolLink.toolPath(appPath: bare))
        assertForeign(link(for: app))
    }

    /// A bundle whose Info.plist says Voice Hub but whose tool is gone is
    /// genuinely identified: launch and Install repair it, Remove takes it.
    func testAnIdentifiedBundleWithoutItsToolIsStillRepairable() throws {
        let app = try makeApp("Voice Hub.app")
        let other = try makeApp("Voice Hub 2.app")
        let otherTool = CommandLineToolLink.toolPath(appPath: other)
        try fm.removeItem(atPath: otherTool)
        try putLink(to: otherTool)
        XCTAssertEqual(link(for: app).state(), .otherCopy(target: otherTool, present: false))
        XCTAssertEqual(try link(for: app).install(), .linked)
        XCTAssertEqual(destination(), CommandLineToolLink.toolPath(appPath: app))
        try fm.removeItem(atPath: linkPath)
        try putLink(to: otherTool)
        XCTAssertEqual(try link(for: app).remove(), .missing)
        XCTAssertNil(destination())
    }

    func testAnEmptyBundleFolderIsNoProof() throws {
        let app = try makeApp("Voice Hub.app")
        let bare = root + "/Applications/Voice Hub 3.app"
        try fm.createDirectory(atPath: bare + "/Contents/MacOS", withIntermediateDirectories: true)
        try putLink(to: CommandLineToolLink.toolPath(appPath: bare))
        assertForeign(link(for: app))
    }

    // MARK: Removal is remembered

    func testRemovalIsRememberedUntilInstall() throws {
        let app = try makeApp("Voice Hub.app")
        let subject = link(for: app)
        XCTAssertEqual(subject.ensureAtLaunch(), .linked)
        XCTAssertEqual(try subject.remove(), .missing)
        XCTAssertNil(destination())
        XCTAssertTrue(subject.removedByUser)
        let marker = try fm.attributesOfItem(atPath: subject.markerPath)
        XCTAssertEqual((marker[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(subject.ensureAtLaunch(), .keptRemoved)
        XCTAssertNil(destination(), "launch does not bring it back")
        XCTAssertEqual(try subject.install(), .linked)
        XCTAssertFalse(subject.removedByUser)
        XCTAssertEqual(subject.ensureAtLaunch(), .alreadyLinked)
    }

    func testRemoveTakesAnotherCopysLinkButNeverWhatItPointsTo() throws {
        let app = try makeApp("Voice Hub.app")
        let other = try makeApp("Voice Hub 2.app")
        try putLink(to: CommandLineToolLink.toolPath(appPath: other))
        XCTAssertEqual(try link(for: app).remove(), .missing)
        XCTAssertTrue(fm.isExecutableFile(atPath: CommandLineToolLink.toolPath(appPath: other)))
        XCTAssertTrue(fm.isExecutableFile(atPath: CommandLineToolLink.toolPath(appPath: app)))
    }

    func testRemovingNothingStillRemembersTheChoice() throws {
        let subject = link(for: try makeApp("Voice Hub.app"))
        XCTAssertEqual(try subject.remove(), .missing)
        XCTAssertEqual(subject.ensureAtLaunch(), .keptRemoved)
    }

    func testAMarkerThatIsALinkIsNeitherFollowedNorTrusted() throws {
        let subject = link(for: try makeApp("Voice Hub.app"))
        let elsewhere = root + "/elsewhere"
        try Data("keep".utf8).write(to: URL(fileURLWithPath: elsewhere))
        try fm.createDirectory(atPath: (subject.markerPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: subject.markerPath, withDestinationPath: elsewhere)
        XCTAssertFalse(subject.removedByUser)
        XCTAssertEqual(subject.ensureAtLaunch(), .linked)
        XCTAssertThrowsError(try subject.remove())
        XCTAssertEqual(subject.state(), .linked, "nothing was changed")
        XCTAssertEqual(try String(contentsOfFile: elsewhere, encoding: .utf8), "keep")
    }

    // MARK: No tool, odd folders

    func testACopyWithoutABundledToolLinksNothing() throws {
        let subject = link(for: nil)
        XCTAssertEqual(subject.ensureAtLaunch(), .noTool)
        XCTAssertThrowsError(try subject.install()) { error in
            XCTAssertEqual((error as? CommandLineToolLink.Failure)?.kind, .noTool)
        }
        XCTAssertFalse(fm.fileExists(atPath: home + "/.local"), "nothing was created")
    }

    func testABinFolderThatIsAFileFailsWithoutTouchingIt() throws {
        let app = try makeApp("Voice Hub.app")
        try fm.createDirectory(atPath: home + "/.local", withIntermediateDirectories: true)
        try Data("not a folder".utf8).write(to: URL(fileURLWithPath: home + "/.local/bin"))
        let subject = link(for: app)
        XCTAssertEqual(subject.state(), .missing)
        guard case .failed = subject.ensureAtLaunch() else { return XCTFail("expected a failure") }
        XCTAssertEqual(try String(contentsOfFile: home + "/.local/bin", encoding: .utf8), "not a folder")
    }

    // MARK: Who may link, PATH, report

    func testOnlyTheReleasedAppLinksAtLaunch() {
        XCTAssertTrue(CommandLineToolLink.linksAtLaunch(bundleIdentifier: "com.driptothebone.voicehub", environment: [:]))
        XCTAssertTrue(CommandLineToolLink.linksAtLaunch(bundleIdentifier: "com.driptothebone.voicehub",
                                                        environment: ["VOICEHUB_APP_SUPPORT_DIR": ""]))
        XCTAssertFalse(CommandLineToolLink.linksAtLaunch(bundleIdentifier: "com.driptothebone.voicehub.candidate", environment: [:]))
        XCTAssertFalse(CommandLineToolLink.linksAtLaunch(bundleIdentifier: "org.example.voicehub", environment: [:]))
        XCTAssertFalse(CommandLineToolLink.linksAtLaunch(bundleIdentifier: nil, environment: [:]))
        XCTAssertFalse(CommandLineToolLink.linksAtLaunch(bundleIdentifier: "com.driptothebone.voicehub",
                                                         environment: ["VOICEHUB_APP_SUPPORT_DIR": "/tmp/test-copy"]))
    }

    func testTheBundledToolIsFoundOnlyInsideVoiceHub() throws {
        let app = try makeApp("Voice Hub.app")
        let tool = CommandLineToolLink.toolPath(appPath: app)
        XCTAssertEqual(CommandLineToolLink.bundledTool(executable: tool), tool)
        let other = try makeApp("Other.app", identifier: "org.example.other")
        XCTAssertNil(CommandLineToolLink.bundledTool(executable: CommandLineToolLink.toolPath(appPath: other)))
        XCTAssertNil(CommandLineToolLink.bundledTool(executable: "/usr/local/bin/voice-hub"))
        XCTAssertNil(CommandLineToolLink.bundledTool(executable: root + "/VoiceHub/.build/debug/voice-hub"))
    }

    func testPathCheck() {
        let subject = link(for: nil)
        XCTAssertNil(subject.isOnPath(nil))
        XCTAssertEqual(subject.isOnPath("/usr/bin:\(home)/.local/bin/"), true)
        XCTAssertEqual(subject.isOnPath("/usr/bin:~/.local/bin"), true)
        XCTAssertEqual(subject.isOnPath("/usr/bin:\(home)/.local//bin"), true)
        XCTAssertEqual(subject.isOnPath("/usr/bin:.local/bin:\(home)/bin"), false)
    }

    func testReportNamesATargetOnlyForVoiceHubLinks() throws {
        let app = try makeApp("Voice Hub.app")
        let subject = link(for: app)
        try putLink(to: "/bin/sh")
        let foreign = subject.report(state: subject.state(), onPath: true)
        XCTAssertEqual(foreign["state"], "foreign")
        XCTAssertEqual(foreign["target"], .null, "someone else's link target is not shown")
        XCTAssertEqual(foreign["link"]?.stringValue, linkPath)
        XCTAssertEqual(foreign["on_path"], true)
        try fm.removeItem(atPath: linkPath)
        XCTAssertEqual(subject.ensureAtLaunch(), .linked)
        let linked = subject.report(state: subject.state(), onPath: nil)
        XCTAssertEqual(linked["state"], "linked")
        XCTAssertEqual(linked["target"]?.stringValue, CommandLineToolLink.toolPath(appPath: app))
        XCTAssertEqual(linked["removed_by_user"], false)
        XCTAssertEqual(linked["on_path"], .null)
    }
}
