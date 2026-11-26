import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// `voice-hub cli status|install|remove` (#101) against a temporary home and
/// a temporary Voice Hub.app: the same link rules as the app's launch and
/// Settings (`CommandLineToolLink`, tested on its own in VoiceHubControlTests).
final class CLICommandLineToolTests: XCTestCase {
    private var root = ""
    private var app = ""
    private let fm = FileManager.default
    private var cli = CLIHarness()

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent("vhcli-" + UUID().uuidString.prefix(8).lowercased()).path
        app = root + "/Applications/Voice Hub.app"
        try fm.createDirectory(atPath: app + "/Contents/MacOS", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/fixture-home", withIntermediateDirectories: true)
        let tool = app + "/Contents/MacOS/voice-hub"
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: tool))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.driptothebone.voicehub"],
                                                       format: .xml, options: 0)
        try plist.write(to: URL(fileURLWithPath: app + "/Contents/Info.plist"))
        cli.linksCommandLineTool = true
        cli.system.homeDirectory = root + "/fixture-home"
        cli.system.executablePath = tool
        cli.environment["PATH"] = "/usr/bin:\(root)/fixture-home/.local/bin"
    }

    override func tearDown() {
        try? fm.removeItem(atPath: root)
    }

    private var link: String { root + "/fixture-home/.local/bin/voice-hub" }

    private func json(_ args: [String]) throws -> (code: Int32, value: JSONValue) {
        let result = cli.run(["--json"] + args)
        return (result.code, try JSONValue.decode(Data(result.out.utf8)))
    }

    func testInstallRemoveAndStatusFollowTheLinkRules() throws {
        var status = try json(["cli", "status"])
        XCTAssertEqual(status.code, 0)
        XCTAssertEqual(status.value["state"], "missing")
        XCTAssertEqual(status.value["link"]?.stringValue, link)
        XCTAssertEqual(status.value["on_path"], true)

        let installed = try json(["cli", "install"])
        XCTAssertEqual(installed.code, 0)
        XCTAssertEqual(installed.value["state"], "linked")
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link), app + "/Contents/MacOS/voice-hub")

        let removed = try json(["cli", "remove"])
        XCTAssertEqual(removed.code, 0)
        XCTAssertEqual(removed.value["state"], "missing")
        XCTAssertEqual(removed.value["removed_by_user"], true)
        XCTAssertFalse(fm.fileExists(atPath: link))

        status = try json(["cli", "status"])
        XCTAssertEqual(status.value["removed_by_user"], true, "the app's next launch leaves it removed")
        XCTAssertEqual(try json(["cli", "install"]).value["removed_by_user"], false)
        XCTAssertEqual(cli.control.sent.count, 0, "the app need not run")
    }

    func testSomeoneElsesFileIsNeverTouched() throws {
        try fm.createDirectory(atPath: root + "/fixture-home/.local/bin", withIntermediateDirectories: true)
        try Data("other tool".utf8).write(to: URL(fileURLWithPath: link))
        for command in ["install", "remove"] {
            let result = cli.run(["cli", command])
            XCTAssertEqual(result.code, CLIExitCode.failed.rawValue, command)
            XCTAssertTrue(result.err.contains("left alone"), result.err)
        }
        XCTAssertEqual(try String(contentsOfFile: link, encoding: .utf8), "other tool")
        let status = cli.run(["cli", "status"])
        XCTAssertEqual(status.code, 0)
        XCTAssertTrue(status.out.contains("belongs to another program"), status.out)
    }

    func testACopyOutsideTheAppCannotInstall() throws {
        cli.system.executablePath = root + "/build/debug/voice-hub"
        let result = cli.run(["cli", "install"])
        XCTAssertEqual(result.code, CLIExitCode.unavailable.rawValue)
        XCTAssertFalse(fm.fileExists(atPath: root + "/fixture-home/.local"))
        XCTAssertEqual(try json(["cli", "status"]).value["tool"], .null)
    }

    func testPathWarning() {
        cli.environment["PATH"] = "/usr/bin"
        XCTAssertTrue(cli.run(["cli", "status"]).out.contains("~/.local/bin is not on your PATH"))
    }

    func testOnLinuxThereIsNothingToLink() throws {
        cli.linksCommandLineTool = false
        let status = try json(["cli", "status"])
        XCTAssertEqual(status.code, 0)
        XCTAssertEqual(status.value["state"], "not_applicable")
        XCTAssertEqual(cli.run(["cli", "install"]).code, CLIExitCode.unavailable.rawValue)
        XCTAssertEqual(cli.run(["cli", "remove"]).code, CLIExitCode.unavailable.rawValue)
        XCTAssertFalse(fm.fileExists(atPath: root + "/fixture-home/.local"))
    }
}
