#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// `--to-file` (#101) against the real filesystem: the new private file
/// stays bound to the file the command created (O_EXCL, mode 600) until the
/// secret is written. A file put at that path meanwhile (a hard link to an
/// unrelated file, a link, another private file) is never written, emptied,
/// removed or reported as the result. Everything lives in a temporary folder
/// made for the test; the secrets are public dummy strings.
final class CLIPrivateOutputTests: XCTestCase {
    private var folder = ""
    private let fm = FileManager.default
    private let secret = "vhk_3f9a1c2e_DummySecretForTestsOnly0123456789abcd"
    private let code = "K7QM-2XFD"
    private let link = "voicehub://pair?code=K7QM-2XFD&id=6f1c&name=speech-box&platform=linux&port=8788&a=192.0.2.5"
    private let bystander = "an unrelated file that must never change\n"

    override func setUpWithError() throws {
        folder = fm.temporaryDirectory.appendingPathComponent("vhout-" + UUID().uuidString.prefix(8).lowercased()).path
        try fm.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDown() {
        try? fm.removeItem(atPath: folder)
    }

    // MARK: Helpers

    private func path(_ name: String) -> String { folder + "/" + name }

    private func mode(_ path: String) -> Int? {
        var info = stat()
        return lstat(path, &info) == 0 ? Int(info.st_mode & 0o7777) : nil
    }

    private func text(_ path: String) -> String? {
        (try? Data(contentsOf: URL(fileURLWithPath: path))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// An unrelated file, mode 0644, with known content.
    private func makeBystander(_ name: String = "bystander.txt", mode: mode_t = 0o644) throws -> String {
        let file = path(name)
        try Data(bystander.utf8).write(to: URL(fileURLWithPath: file))
        XCTAssertEqual(chmod(file, mode), 0)
        return file
    }

    /// Replaces `file` with a hard link to `target`.
    private func replaceWithHardLink(_ file: String, to target: String) {
        XCTAssertEqual(unlink(file), 0)
        XCTAssertEqual(Darwin_or_Glibc_link(target, file), 0)
    }

    // MARK: LivePrivateOutput itself

    func testWritesThroughTheDescriptorThatMadeTheFileWithMode600() throws {
        let file = path("k.key")
        let previous = umask(0o022)
        defer { umask(previous) }
        let output = try LivePrivateOutput(path: file)
        XCTAssertEqual(mode(file), 0o600, "exact whatever the umask")
        try output.write(Data("hello\n".utf8))
        output.close()
        XCTAssertEqual(text(file), "hello\n")
        XCTAssertEqual(mode(file), 0o600)
    }

    func testNeverTakesAnExistingFileOrFollowsALink() throws {
        let existing = try makeBystander()
        XCTAssertThrowsError(try LivePrivateOutput(path: existing))
        XCTAssertEqual(text(existing), bystander)
        XCTAssertEqual(mode(existing), 0o644)

        let viaLink = path("via-link")
        XCTAssertEqual(symlink(path("nowhere"), viaLink), 0)
        XCTAssertThrowsError(try LivePrivateOutput(path: viaLink))
        XCTAssertFalse(fm.fileExists(atPath: path("nowhere")), "a dangling link is not followed to create its target")
    }

    func testDiscardRemovesTheFileItMade() throws {
        let file = path("k.key")
        let output = try LivePrivateOutput(path: file)
        output.discard()
        XCTAssertFalse(fm.fileExists(atPath: file))
    }

    func testAHardLinkToAnUnrelatedFileIsNeitherWrittenNorEmptiedNorRemoved() throws {
        for bystanderMode in [mode_t(0o644), mode_t(0o600)] {
            let file = path("k-\(bystanderMode).key")
            let other = try makeBystander("other-\(bystanderMode).txt", mode: bystanderMode)
            let output = try LivePrivateOutput(path: file)
            replaceWithHardLink(file, to: other)

            XCTAssertThrowsError(try output.write(Data(secret.utf8)), "mode \(String(bystanderMode, radix: 8))")
            output.discard()
            XCTAssertEqual(text(other), bystander, "never written or emptied")
            XCTAssertEqual(mode(other), Int(bystanderMode))
            XCTAssertEqual(text(file), bystander, "the replacement is still there, and untouched")
            XCTAssertFalse((text(file) ?? "").contains(secret))
        }
    }

    func testAnotherPrivateFileAtThePathIsNotWrittenOrRemoved() throws {
        let file = path("k.key")
        let output = try LivePrivateOutput(path: file)
        XCTAssertEqual(unlink(file), 0)
        try Data("someone else's\n".utf8).write(to: URL(fileURLWithPath: file))
        XCTAssertEqual(chmod(file, 0o600), 0)

        XCTAssertThrowsError(try output.write(Data(secret.utf8)))
        output.discard()
        XCTAssertEqual(text(file), "someone else's\n")
        XCTAssertEqual(mode(file), 0o600)
    }

    func testALinkAtThePathIsNotFollowedOrRemoved() throws {
        let file = path("k.key")
        let other = try makeBystander()
        let output = try LivePrivateOutput(path: file)
        XCTAssertEqual(unlink(file), 0)
        XCTAssertEqual(symlink(other, file), 0)

        XCTAssertThrowsError(try output.write(Data(secret.utf8)))
        output.discard()
        XCTAssertEqual(text(other), bystander)
        XCTAssertEqual(try? fm.destinationOfSymbolicLink(atPath: file), other, "the link is still there")
    }

    func testAFileLoosenedOrLinkedAgainIsNotWrittenAndTheSecretNeverStays() throws {
        let file = path("k.key")
        let output = try LivePrivateOutput(path: file)
        XCTAssertEqual(chmod(file, 0o644), 0)
        XCTAssertThrowsError(try output.write(Data(secret.utf8)))
        output.discard()
        XCTAssertFalse(fm.fileExists(atPath: file), "it is still our file, so it is removed")

        let second = path("second.key")
        let again = try LivePrivateOutput(path: second)
        XCTAssertEqual(Darwin_or_Glibc_link(second, path("extra-name")), 0)
        XCTAssertThrowsError(try again.write(Data(secret.utf8)), "a second name for the file")
        again.discard()
        XCTAssertFalse(fm.fileExists(atPath: second))
        XCTAssertEqual(text(path("extra-name")), "", "nothing was written; the file we made is emptied")
    }

    func testAFileMovedAwayByNameIsNotTrustedAndHoldsNoSecret() throws {
        let file = path("k.key")
        let output = try LivePrivateOutput(path: file)
        // Our file renamed away: the path no longer names it, so nothing is
        // written, and the file we made is left empty.
        let moved = path("moved.key")
        XCTAssertEqual(rename(file, moved), 0)
        XCTAssertThrowsError(try output.write(Data(secret.utf8)))
        output.discard()
        XCTAssertEqual(text(moved), "", "the file we made holds no secret")
        XCTAssertFalse(fm.fileExists(atPath: file))
    }

    // MARK: Whole commands

    private struct Run {
        let code: Int32
        let out: String
        let err: String
    }

    private enum Command { case keysCreate, pair }

    private func arguments(_ command: Command, file: String, json: Bool = false) -> [String] {
        let base: [String] = command == .keysCreate ? ["keys", "create", "desk-pi"] : ["pair", "studio-mac"]
        return ["--yes"] + (json ? ["--json"] : []) + base + ["--to-file", file]
    }

    private func reply(_ command: Command) -> (name: String, result: JSONValue) {
        switch command {
        case .keysCreate:
            return ("keys.create", ["key": Fixtures.keyInfo, "secret": .string(secret)])
        case .pair:
            return ("pairing.open", ["pairing": ["client": "studio-mac", "code": .string(code), "link": .string(link),
                                                 "expires_at": "2026-11-15T18:05:00Z", "replaces": false,
                                                 "server": ["id": "6f1c", "name": "speech-box", "platform": "linux", "version": nil],
                                                 "port": 8788, "addresses": []]])
        }
    }

    private func expectedFileText(_ command: Command) -> String {
        command == .keysCreate ? secret + "\n" : "\(code)\n\(link)\n"
    }

    /// Runs the real command object against a recording control channel and
    /// the real filesystem (`LiveSystem`); `during` runs when the app answers.
    private func run(_ command: Command, file: String, json: Bool = false,
                     failing: ControlError? = nil, during: (() -> Void)? = nil) -> (Run, FakeControl) {
        let control = FakeControl()
        let (name, result) = reply(command)
        control.handler = { request, _ in
            XCTAssertEqual(request.cmd, name)
            during?()
            if let failing { throw failing }
            return ControlReply(result: result)
        }
        let console = RecordingConsole()
        let runner = CLIRunner(environment: ["VOICEHUB_CONTROL_SOCKET": path("control.sock")], console: console,
                               system: LiveSystem(), http: FakeHTTP(), makeControl: { _ in control })
        let code = runner.run(arguments(command, file: file, json: json))
        return (Run(code: code, out: console.out, err: console.err), control)
    }

    private func assertNoSecret(_ result: Run, file: StaticString = #filePath, line: UInt = #line) {
        let all = result.out + result.err
        for value in [secret, code, "voicehub://"] {
            XCTAssertFalse(all.contains(value), "\(value) leaked: \(all)", file: file, line: line)
        }
    }

    func testBothCommandsWriteAPrivateFileOnSuccessAndKeepTheSecretOffTheTerminal() throws {
        for command in [Command.keysCreate, .pair] {
            for json in [false, true] {
                let file = path("\(command)-\(json).out")
                let (result, _) = run(command, file: file, json: json)
                XCTAssertEqual(result.code, 0, result.err)
                XCTAssertEqual(text(file), expectedFileText(command))
                XCTAssertEqual(mode(file), 0o600)
                assertNoSecret(result)
                if json {
                    let object = try JSONValue.decode(Data(result.out.utf8))
                    XCTAssertEqual(object["secret_file"]?.stringValue, file)
                }
            }
        }
    }

    func testBothCommandsRefuseAnExistingFileBeforeAnythingIsSent() throws {
        for command in [Command.keysCreate, .pair] {
            let existing = try makeBystander("taken-\(command).txt")
            let (result, control) = run(command, file: existing)
            XCTAssertEqual(result.code, CLIExitCode.usage.rawValue)
            XCTAssertEqual(control.sent.count, 0, "nothing is made for a file that can't be made")
            XCTAssertEqual(text(existing), bystander)
            XCTAssertEqual(mode(existing), 0o644)
        }
    }

    func testAFailedCommandRemovesTheFileItMadeAndNothingElse() throws {
        for command in [Command.keysCreate, .pair] {
            let file = path("failed-\(command).out")
            let (result, control) = run(command, file: file, failing: ControlError(.invalidArgument, "refused by the app"))
            XCTAssertEqual(result.code, CLIExitCode.usage.rawValue)
            XCTAssertEqual(control.sent.count, 1)
            XCTAssertFalse(fm.fileExists(atPath: file), "the empty file is removed")
            assertNoSecret(result)
        }
    }

    func testAHardLinkPutAtThePathDuringTheReplyIsNeverTruncatedOrRemovedAndTheCommandFails() throws {
        for command in [Command.keysCreate, .pair] {
            for bystanderMode in [mode_t(0o644), mode_t(0o600)] {
                let file = path("replaced-\(command)-\(bystanderMode).out")
                let other = try makeBystander("other-\(command)-\(bystanderMode).txt", mode: bystanderMode)
                let (result, _) = run(command, file: file) { self.replaceWithHardLink(file, to: other) }
                XCTAssertEqual(result.code, CLIExitCode.failed.rawValue, "\(command) \(String(bystanderMode, radix: 8)): \(result.err)")
                XCTAssertEqual(text(other), bystander, "the unrelated file is not written or truncated")
                XCTAssertEqual(mode(other), Int(bystanderMode))
                XCTAssertEqual(text(file), bystander, "the replacement is not removed")
                XCTAssertTrue(result.err.contains("Could not write"), result.err)
                assertNoSecret(result)
            }
        }
    }

    func testAnotherPrivateFilePutAtThePathDuringTheReplyIsNotWrittenAndTheCommandFails() throws {
        for command in [Command.keysCreate, .pair] {
            let file = path("swapped-\(command).out")
            let (result, _) = run(command, file: file) {
                XCTAssertEqual(unlink(file), 0)
                try? Data("someone else's\n".utf8).write(to: URL(fileURLWithPath: file))
                XCTAssertEqual(chmod(file, 0o600), 0)
            }
            XCTAssertEqual(result.code, CLIExitCode.failed.rawValue, result.err)
            XCTAssertEqual(text(file), "someone else's\n", "a file that is not the one we made gets nothing and stays")
            XCTAssertEqual(mode(file), 0o600)
            assertNoSecret(result)
        }
    }

    func testALinkPutAtThePathDuringTheReplyIsNotFollowedAndTheCommandFails() throws {
        for command in [Command.keysCreate, .pair] {
            let file = path("linked-\(command).out")
            let other = try makeBystander("target-\(command).txt")
            let (result, _) = run(command, file: file) {
                XCTAssertEqual(unlink(file), 0)
                XCTAssertEqual(symlink(other, file), 0)
            }
            XCTAssertEqual(result.code, CLIExitCode.failed.rawValue, result.err)
            XCTAssertEqual(text(other), bystander)
            XCTAssertEqual(try? fm.destinationOfSymbolicLink(atPath: file), other)
            assertNoSecret(result)
        }
    }

    func testTheFailureNamesWhatWasLostSoTheUserCanRecover() throws {
        let file = path("lost.out")
        let other = try makeBystander()
        let (keys, _) = run(.keysCreate, file: file) { self.replaceWithHardLink(file, to: other) }
        XCTAssertTrue(keys.err.contains("voice-hub --yes keys revoke desk-pi"), keys.err)
        let file2 = path("lost2.out")
        let other2 = try makeBystander("other2.txt")
        let (pair, _) = run(.pair, file: file2) { self.replaceWithHardLink(file2, to: other2) }
        XCTAssertTrue(pair.err.contains("voice-hub pair --cancel"), pair.err)
    }
}

#if canImport(Darwin)
private func Darwin_or_Glibc_link(_ existing: String, _ new: String) -> Int32 { Darwin.link(existing, new) }
#else
private func Darwin_or_Glibc_link(_ existing: String, _ new: String) -> Int32 { Glibc.link(existing, new) }
#endif
