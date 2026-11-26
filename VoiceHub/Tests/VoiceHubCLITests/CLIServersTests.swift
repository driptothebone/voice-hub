import Foundation
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// `voice-hub servers …` (#103), the command's side: parsing, --yes before
/// anything is read or sent, the code/link/key read from stdin or a file and
/// never printed, the app's JSON passed through, and Mac-only on Linux. The
/// app's side (the list, pairing, the Keychain) is SpeechServerCommandsTests.
final class CLIServersTests: XCTestCase {
    private var cli = CLIHarness()
    private let code = "K7QM-2XFD"
    private let foundID = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
    private let key = "vhk_3f9a1c2e_DummyServerKeyForTestsOnly0123456789"
    private let link = "voicehub://pair?code=K7QM2XFD&id=6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b&name=speech-box&platform=linux&port=8788&a=100.64.0.5"

    /// The app's `servers.*` shapes (SpeechServerCommands.serverJSON / lightJSON).
    private static let serverJSON = #"{"addresses":[{"dns_name":null,"host":"100.64.0.5","network":"tailscale","removable":false,"source":"server"}],"bound":true,"damaged":false,"display_name":"Studio","has_key":true,"id":"paired-1","key_name":"my-macbook","light":{"detail":"Press Connect to check this server.","state":"not_checked","title":"Not checked"},"name":"Studio","port":8788,"position":1,"reported_name":"speech-box","server_id":"6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"}"#
    private static let server = Fixtures.value(serverJSON)
    private static let ready = Fixtures.value(#"{"detail":"Speech to text and read-aloud run on this server.","engines":{"kokoro":true,"piper":false,"whisper":true},"state":"ready","title":"Ready"}"#)
    private var added: JSONValue { ["outcome": "added", "server": Self.server, "light": Self.ready, "speech_engine": "servers"] }

    override func setUp() {
        super.setUp()
        cli = CLIHarness()
        cli.managesSpeechServers = true
    }

    private func parsed(_ arguments: [String]) throws -> CLICommand {
        try CLIParser.parse(arguments, environment: [:]).command
    }

    private func everything(_ run: CLIRun) -> String { run.out + run.err }

    private func assertNoSecrets(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        for secret in [code, "K7QM2XFD", key, link, "vhk_"] {
            XCTAssertFalse(text.contains(secret), "\(secret) in \(text)", file: file, line: line)
        }
    }

    // MARK: Parsing

    func testEveryServersCommandParses() throws {
        let cases: [([String], ServersCommand)] = [
            (["servers", "list"], .list),
            (["servers", "found"], .found(seconds: nil)),
            (["servers", "found", "--seconds", "5"], .found(seconds: 5)),
            (["servers", "add", "100.64.0.7", "--code", "-"], .add(address: "100.64.0.7", credential: .code(.stdin), name: nil)),
            (["servers", "add", "100.64.0.7:18788", "--code", code, "--name", "Studio"],
             .add(address: "100.64.0.7:18788", credential: .code(.literal(code)), name: "Studio")),
            (["servers", "add", "100.64.0.7", "--code-file", "c.txt"], .add(address: "100.64.0.7", credential: .code(.file("c.txt")), name: nil)),
            (["servers", "add", "100.64.0.5:8788", "--server-id", foundID, "--code", "-"],
             .add(address: "100.64.0.5:8788", credential: .code(.stdin), name: nil, serverID: foundID)),
            (["servers", "add", "--link", "-"], .add(address: nil, credential: .link(.stdin), name: nil)),
            (["servers", "add", "--link-file", "p.pairing"], .add(address: nil, credential: .link(.file("p.pairing")), name: nil)),
            (["servers", "add", "[2001:db8::7]:8788", "--key-file", "-"],
             .add(address: "[2001:db8::7]:8788", credential: .key(.stdin), name: nil)),
            (["servers", "pair-again", "Studio", "--code", "-"], .pairAgain(server: "Studio", credential: .code(.stdin))),
            (["servers", "pair-again", "2", "--key-file", "k.key"], .pairAgain(server: "2", credential: .key(.file("k.key")))),
            (["servers", "rename", "1", ""], .rename(server: "1", name: "")),
            (["servers", "move", "Studio", "UP"], .move(server: "Studio", up: true)),
            (["servers", "move", "Studio", "down"], .move(server: "Studio", up: false)),
            (["servers", "address", "add", "Studio", "100.64.0.9"], .addressAdd(server: "Studio", host: "100.64.0.9")),
            (["servers", "address", "remove", "Studio", "192.0.2.10"], .addressRemove(server: "Studio", host: "192.0.2.10")),
            (["servers", "remove", "Studio"], .remove(server: "Studio")),
            (["servers", "remove-key", "Studio"], .removeKey(server: "Studio")),
            (["servers", "reset"], .reset),
            (["servers", "check", "1"], .check(server: "1")),
        ]
        for (arguments, expected) in cases {
            XCTAssertEqual(try parsed(arguments), .servers(expected), "\(arguments)")
        }
    }

    func testServerAddresses() throws {
        XCTAssertEqual(try ServersCommand.serverAddress("100.64.0.7").host, "100.64.0.7")
        XCTAssertNil(try ServersCommand.serverAddress("100.64.0.7").port)
        XCTAssertEqual(try ServersCommand.serverAddress("100.64.0.7:18788").port, 18788)
        XCTAssertEqual(try ServersCommand.serverAddress("2001:db8::7").host, "2001:db8::7")
        XCTAssertNil(try ServersCommand.serverAddress("2001:db8::7").port)
        XCTAssertEqual(try ServersCommand.serverAddress("[2001:db8::7]").host, "2001:db8::7")
        XCTAssertEqual(try ServersCommand.serverAddress("[2001:db8::7]:8789").port, 8789)
        for bad in ["100.64.0.7:80", "100.64.0.7:x", "100.64.0.7:", "[2001:db8::7", "[2001:db8::7]8788", "[2001:db8::7]:99999"] {
            XCTAssertThrowsError(try ServersCommand.serverAddress(bad), bad)
        }
    }

    func testWrongServersCommandLinesAreUsageErrors() {
        let wrong: [[String]] = [
            ["servers"], ["servers", "frob"], ["servers", "add", "100.64.0.7"],
            ["servers", "add", "100.64.0.7", "--code", "-", "--key-file", "k"],
            ["servers", "add", "100.64.0.7", "--link", "-"], ["servers", "add", "--code", "-"],
            ["servers", "add", "100.64.0.7", "--key", key], ["servers", "pair-again", "1", "--link", "-"],
            ["servers", "pair-again", "1"], ["servers", "move", "1", "sideways"], ["servers", "move", "1"],
            ["servers", "address", "frob", "1", "100.64.0.9"], ["servers", "address", "add", "1"],
            ["servers", "found", "--seconds", "0"], ["servers", "found", "--seconds", "31"], ["servers", "list", "x"],
            ["servers", "add", "100.64.0.7:80", "--code", "-"], ["servers", "rename", "1"],
            ["servers", "check", "1", "--code", "-"],
            // --server-id names the server a code may go to: not with a link (it names its own) or a key (never sent for a check).
            ["servers", "add", "--link", "-", "--server-id", foundID],
            ["servers", "add", "100.64.0.7", "--key-file", "-", "--server-id", foundID],
            ["servers", "add", "100.64.0.7", "--code", "-", "--server-id", " "],
            ["servers", "pair-again", "1", "--code", "-", "--server-id", foundID],
        ]
        for arguments in wrong {
            let result = cli.run(["--json"] + arguments)
            XCTAssertEqual(result.code, CLIExitCode.usage.rawValue, "\(arguments): \(result.out)")
            assertNoSecrets(everything(result))
        }
        XCTAssertTrue(cli.control.sent.isEmpty)
    }

    // MARK: --yes before anything is read or sent

    func testAddingPairingAgainAndRemovingRefuseWithoutYesAndReadNothing() throws {
        cli.system.files["c.txt"] = Data((code + "\n").utf8)
        cli.system.files["k.key"] = Data((key + "\n").utf8)
        let gated: [[String]] = [
            ["servers", "add", "100.64.0.7", "--code", "-"], ["servers", "add", "100.64.0.7", "--code-file", "c.txt"],
            ["servers", "add", "100.64.0.7", "--code", code], ["servers", "add", "--link", "-"],
            ["servers", "add", "--link-file", "c.txt"], ["servers", "add", "100.64.0.7", "--key-file", "k.key"],
            ["servers", "add", "100.64.0.7", "--key-file", "-"], ["servers", "pair-again", "1", "--code", "-"],
            ["servers", "pair-again", "1", "--key-file", "k.key"], ["servers", "remove", "1"],
        ]
        for arguments in gated {
            for json in [false, true] {
                for terminal in [false, true] {
                    cli.console.stdinIsTerminal = terminal
                    cli.console.input = [code]
                    let result = cli.run((json ? ["--json"] : []) + arguments)
                    XCTAssertEqual(result.code, CLIExitCode.confirmationRequired.rawValue, "\(arguments)")
                    XCTAssertTrue(everything(result).contains(ControlConsent.checkFirst), "\(arguments)")
                    XCTAssertEqual(cli.console.input, [code], "stdin was not read: \(arguments)")
                    XCTAssertTrue(cli.system.reads.isEmpty, "no file was read: \(arguments)")
                    XCTAssertTrue(cli.control.sent.isEmpty, "nothing was sent: \(arguments)")
                    if json {
                        XCTAssertEqual(try JSONValue.decode(Data(result.out.utf8))["error"]?["code"], "confirmation_required")
                    }
                    assertNoSecrets(everything(result))
                }
            }
        }
    }

    func testRemovingAKeyOrResettingTheListAreConfirmedLikeOtherDeletions() throws {
        cli.control.replies["servers.remove_key"] = ["server": Self.server, "key_name": "my-macbook"]
        cli.control.replies["servers.reset"] = ["speech_engine": "this_mac", "list_unreadable": false, "maximum": 32, "servers": []]
        for arguments in [["servers", "remove-key", "1"], ["servers", "reset"]] {
            XCTAssertEqual(cli.run(arguments).code, CLIExitCode.confirmationRequired.rawValue, "\(arguments)")
            XCTAssertTrue(cli.control.sent.isEmpty)
        }
        XCTAssertEqual(cli.run(["--yes", "servers", "remove-key", "1"]).code, 0)
        XCTAssertEqual(cli.control.sent.last?.request.args, ["server": "1", "confirm": true])
        XCTAssertEqual(cli.run(["--yes", "servers", "reset"]).code, 0)
        XCTAssertEqual(cli.control.sent.last?.request.args, ["confirm": true])
    }

    /// PR #105 review pass 6: Remove key whose server still has an earlier
    /// item the Keychain kept (`key_deleted: false`) never says the key was
    /// deleted; `--json` passes `key_deleted` through.
    func testARemoveKeyWhoseEarlierCopyIsKeptSaysSo() throws {
        cli.control.replies["servers.remove_key"] = ["server": Self.server, "key_name": "my-macbook", "key_deleted": false]
        let kept = cli.run(["--yes", "servers", "remove-key", "Studio"])
        XCTAssertEqual(kept.code, 0)
        XCTAssertTrue(kept.out.contains("A copy of the key stays in the Keychain for now; Voice Hub removes it on the next change."), kept.out)
        XCTAssertFalse(kept.out.contains("Deleted this Mac's key"), "never reported as deleted")
        XCTAssertTrue(kept.out.contains("servers pair-again"), kept.out)
        let json = try JSONValue.decode(Data(cli.run(["--json", "--yes", "servers", "remove-key", "Studio"]).out.utf8))
        XCTAssertEqual(json["key_deleted"], false)

        cli.control.replies["servers.remove_key"] = ["server": Self.server, "key_name": "my-macbook", "key_deleted": true]
        let deleted = cli.run(["--yes", "servers", "remove-key", "Studio"])
        XCTAssertTrue(deleted.out.hasPrefix("Deleted this Mac's key for Studio; it stays in the list."), deleted.out)
        XCTAssertFalse(deleted.out.contains("stays in the Keychain"))
    }

    // MARK: Credentials

    func testACodeFromStdinIsSentOnceAndNeverPrinted() throws {
        cli.control.replies["servers.add"] = added
        for json in [false, true] {
            cli.console.input = ["  \(code)  "]
            let result = cli.run((json ? ["--json"] : []) + ["--yes", "servers", "add", "100.64.0.7:18788", "--code", "-", "--name", "Studio"])
            XCTAssertEqual(result.code, 0, everything(result))
            XCTAssertEqual(cli.control.sent.last?.request.cmd, "servers.add")
            XCTAssertEqual(cli.control.sent.last?.request.args,
                           ["host": "100.64.0.7", "port": 18788, "code": .string(code), "name": "Studio", "confirm": true])
            XCTAssertTrue(cli.console.input.isEmpty, "stdin was read")
            assertNoSecrets(everything(result))
            if json {
                let output = try JSONValue.decode(Data(result.out.utf8))
                XCTAssertEqual(output["ok"], true)
                XCTAssertEqual(output["outcome"], "added")
                XCTAssertEqual(output["server"], Self.server)
                XCTAssertEqual(output["light"]?["state"], "ready")
            } else {
                XCTAssertTrue(result.out.contains("Added Studio (id paired-1)"), result.out)
                XCTAssertTrue(result.out.contains("Ready"), result.out)
            }
        }
    }

    func testAFoundServersIdTravelsWithTheCodeAndTheListedCommandParses() throws {
        cli.control.replies["servers.add"] = added
        cli.console.input = [code]
        let result = cli.run(["--yes", "servers", "add", "100.64.0.5:8788", "--server-id", " \(foundID) ", "--code", "-"])
        XCTAssertEqual(result.code, 0, everything(result))
        XCTAssertEqual(cli.control.sent.last?.request.args,
                       ["host": "100.64.0.5", "port": 8788, "code": .string(code), "server_id": .string(foundID), "confirm": true])
        assertNoSecrets(everything(result))

        // The command `servers found` prints parses back to exactly that.
        cli.control.replies["servers.found"] = ["seconds": 3, "state": "ready", "servers": [
            ["server_id": .string(foundID), "name": "speech-box", "platform": "linux", "pairing": true,
             "host": "100.64.0.5", "port": 8788, "added": nil],
        ]]
        let line = cli.run(["servers", "found"]).out
        let listed = try XCTUnwrap(line.components(separatedBy: "voice-hub ").last).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(try parsed(listed.split(separator: " ").map(String.init)),
                       .servers(.add(address: "100.64.0.5:8788", credential: .code(.stdin), name: nil, serverID: foundID)))
    }

    func testALinkFileFromPairToFileSendsTheLink() throws {
        // `voice-hub --yes pair <name> --to-file` writes the code, then the link.
        cli.system.files["laptop.pairing"] = Data("\(code)\n\(link)\n".utf8)
        cli.control.replies["servers.add"] = added
        let result = cli.run(["--yes", "servers", "add", "--link-file", "laptop.pairing"])
        XCTAssertEqual(result.code, 0, everything(result))
        XCTAssertEqual(cli.control.sent.last?.request.args, ["link": .string(link), "confirm": true])
        assertNoSecrets(everything(result))
    }

    func testAKeyIsReadFromAFileOrStdinAndNeverPrinted() throws {
        cli.control.replies["servers.pair_again"] = ["outcome": "paired_again", "server": Self.server, "light": Self.ready,
                                                     "speech_engine": "servers"]
        cli.system.files["studio.key"] = Data("\n\(key)\n".utf8)
        let fromFile = cli.run(["--yes", "servers", "pair-again", "Studio", "--key-file", "studio.key"])
        XCTAssertEqual(fromFile.code, 0, everything(fromFile))
        XCTAssertEqual(cli.control.sent.last?.request.args, ["server": "Studio", "key": .string(key), "confirm": true])
        XCTAssertTrue(fromFile.out.contains("Paired Studio again"))
        assertNoSecrets(everything(fromFile))

        cli.console.input = [key]
        let fromStdin = cli.run(["--yes", "--json", "servers", "pair-again", "Studio", "--key-file", "-"])
        XCTAssertEqual(fromStdin.code, 0)
        XCTAssertEqual(cli.control.sent.last?.request.args["key"], .string(key))
        assertNoSecrets(everything(fromStdin))
    }

    func testAMissingOrEmptySecretSendsNothingAndIsNeverRepeated() throws {
        cli.system.files["empty.txt"] = Data("\n  \n".utf8)
        cli.system.files["big.key"] = Data(String(repeating: "k", count: 5000).utf8)
        let attempts: [[String]] = [
            ["--yes", "servers", "add", "100.64.0.7", "--code", "-"],
            ["--yes", "servers", "add", "100.64.0.7", "--code-file", "empty.txt"],
            ["--yes", "servers", "add", "100.64.0.7", "--key-file", "missing.key"],
            ["--yes", "servers", "add", "100.64.0.7", "--key-file", "big.key"],
        ]
        for arguments in attempts {
            cli.console.input = []
            let result = cli.run(arguments)
            XCTAssertEqual(result.code, CLIExitCode.usage.rawValue, "\(arguments)")
            XCTAssertFalse(everything(result).contains("kkkk"))
        }
        XCTAssertTrue(cli.control.sent.isEmpty)
    }

    func testTheAppsRefusalKeepsItsExitCodeAndDetails() throws {
        cli.control.errors["servers.add"] = ControlError(.unauthorized, "Wrong code. 4 tries left.",
                                                         details: ["outcome": "wrong_code", "tries_left": 4])
        cli.console.input = [code]
        let result = cli.run(["--yes", "--json", "servers", "add", "100.64.0.7", "--code", "-"])
        XCTAssertEqual(result.code, CLIExitCode.unauthorized.rawValue)
        let error = try JSONValue.decode(Data(result.out.utf8))["error"]
        XCTAssertEqual(error?["details"]?["outcome"], "wrong_code")
        assertNoSecrets(everything(result))

        cli.control.errors["servers.add"] = ControlError(.unavailable, "Speech server runs an older Voice Hub without pairing codes.",
                                                         details: ["outcome": "older_server"])
        cli.console.input = [code]
        XCTAssertEqual(cli.run(["--yes", "servers", "add", "100.64.0.7", "--code", "-"]).code, CLIExitCode.unavailable.rawValue)
    }

    // MARK: Other commands

    func testListFoundCheckAndEditsPrintWhatTheAppSays() throws {
        cli.control.replies["servers.list"] = ["speech_engine": "servers", "list_unreadable": false, "maximum": 32,
                                               "servers": [Self.server]]
        let list = cli.run(["servers", "list"])
        XCTAssertEqual(list.code, 0)
        XCTAssertTrue(list.out.contains("1. Studio · id paired-1 · port 8788 · 100.64.0.5 (Tailscale, server) · key saved"), list.out)
        let json = try JSONValue.decode(Data(cli.run(["--json", "servers", "list"]).out.utf8))
        XCTAssertEqual(json["servers"], [Self.server])

        cli.control.replies["servers.found"] = ["seconds": 3, "state": "ready", "servers": [
            ["server_id": "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b", "name": "speech-box", "platform": "linux", "pairing": true,
             "host": "100.64.0.5", "port": 8788, "added": nil],
        ]]
        let found = cli.run(["servers", "found"])
        XCTAssertEqual(cli.control.sent.last?.request.args, ["seconds": 3])
        // The suggested command carries the found server's id: the code can only go to that server.
        XCTAssertTrue(found.out.contains("speech-box (Linux) · 100.64.0.5:8788 · waiting for a device: voice-hub --yes servers add 100.64.0.5:8788 --server-id 6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b --code -"),
                      found.out)

        cli.control.replies["servers.check"] = ["server": Self.server, "light": Self.ready]
        let check = cli.run(["servers", "check", "Studio"])
        XCTAssertEqual(check.out, "Studio: Ready: Speech to text and read-aloud run on this server.\n")

        cli.control.replies["servers.rename"] = ["server": Self.server, "duplicate_of": "Studio"]
        XCTAssertTrue(cli.run(["servers", "rename", "2", "Studio"]).out.contains("Another server is called Studio too."))
        XCTAssertEqual(cli.control.sent.last?.request.args, ["server": "2", "name": "Studio"])

        cli.control.replies["servers.move"] = ["server": Self.server, "moved": false]
        XCTAssertEqual(cli.run(["servers", "move", "1", "up"]).out, "Studio is already first.\n")
        XCTAssertEqual(cli.control.sent.last?.request.args, ["server": "1", "direction": "up"])

        cli.control.replies["servers.address_add"] = ["server": Self.server]
        XCTAssertEqual(cli.run(["servers", "address", "add", "1", "100.64.0.9"]).code, 0)
        XCTAssertEqual(cli.control.sent.last?.request.cmd, "servers.address_add")
        XCTAssertEqual(cli.control.sent.last?.request.args, ["server": "1", "host": "100.64.0.9"])

        cli.control.replies["servers.remove"] = ["removed": Self.server, "key_name": "my-macbook"]
        let removed = cli.run(["--yes", "servers", "remove", "Studio"])
        XCTAssertTrue(removed.out.contains("voice-hub --yes keys revoke my-macbook"), removed.out)
        XCTAssertEqual(cli.control.sent.last?.request.args, ["server": "Studio", "confirm": true])
    }

    /// Remove when the Keychain refused to delete the key (`key_deleted:
    /// false`): the line says the key stays for now, never that it was
    /// deleted; `--json` passes `key_deleted` through.
    func testARemoveWhoseKeyIsNotDeletedYetSaysSo() throws {
        cli.control.replies["servers.remove"] = ["removed": Self.server, "key_name": "my-macbook", "key_deleted": false]
        let removed = cli.run(["--yes", "servers", "remove", "Studio"])
        XCTAssertEqual(removed.code, 0)
        XCTAssertTrue(removed.out.hasPrefix("Removed Studio. Key stays in the Keychain for now; Voice Hub removes it on the next change."),
                      removed.out)
        XCTAssertFalse(removed.out.contains("and this Mac's key for it"), "never reported as deleted")
        XCTAssertTrue(removed.out.contains("voice-hub --yes keys revoke my-macbook"), removed.out)
        let json = try JSONValue.decode(Data(cli.run(["--json", "--yes", "servers", "remove", "Studio"]).out.utf8))
        XCTAssertEqual(json["key_deleted"], false)

        cli.control.replies["servers.remove"] = ["removed": Self.server, "key_name": "my-macbook", "key_deleted": true]
        let deleted = cli.run(["--yes", "servers", "remove", "Studio"])
        XCTAssertTrue(deleted.out.hasPrefix("Removed Studio and this Mac's key for it."), deleted.out)
        XCTAssertFalse(deleted.out.contains("Key stays"))
    }

    /// PR #105 review pass 5, finding 2: a key whose name this Mac does not
    /// know (`key_name: null`) gets no revoke command naming any key, kept
    /// or not; the line says the name is unknown and how to find it.
    func testARemoveWhoseKeyNameIsUnknownNamesNoKey() throws {
        for deleted in [true, false] {
            cli.control.replies["servers.remove"] = ["removed": Self.server, "key_name": .null, "key_deleted": .bool(deleted)]
            let removed = cli.run(["--yes", "servers", "remove", "Studio"])
            XCTAssertEqual(removed.code, 0)
            XCTAssertTrue(removed.out.contains("doesn't know that key's name on the server"), removed.out)
            XCTAssertTrue(removed.out.contains("voice-hub keys list"), removed.out)
            XCTAssertTrue(removed.out.contains("voice-hub --yes keys revoke <name>"), removed.out)
            XCTAssertFalse(removed.out.contains("keys revoke my-macbook"), removed.out)
            XCTAssertEqual(removed.out.contains("Key stays in the Keychain for now"), !deleted, removed.out)
            let json = try JSONValue.decode(Data(cli.run(["--json", "--yes", "servers", "remove", "Studio"]).out.utf8))
            XCTAssertEqual(json["key_name"], .null)
        }
    }

    /// The help says what Remove does now: the server goes first; a key the
    /// Keychain keeps is removed at the next change.
    func testRemoveHelpSaysTheServerGoesFirst() {
        let help = cli.run(["servers", "remove", "--help"]).out
        XCTAssertFalse(help.contains("Nothing is removed if the Keychain refuses"), help)
        XCTAssertTrue(help.contains("The server is removed first"), help)
        XCTAssertTrue(help.contains("removes it on the next change"), help)
    }

    func testAnUnreadableListSaysHowToReset() {
        cli.control.replies["servers.list"] = ["speech_engine": "this_mac", "list_unreadable": true, "maximum": 32, "servers": []]
        XCTAssertTrue(cli.run(["servers", "list"]).out.contains("voice-hub --yes servers reset"))
    }

    // MARK: Linux

    func testOnLinuxEveryServersCommandIsMacOnlyAndReadsNothing() throws {
        cli.managesSpeechServers = false
        cli.system.files["k.key"] = Data(key.utf8)
        for arguments in [["servers", "list"], ["--yes", "servers", "add", "100.64.0.7", "--code", "-"],
                          ["--yes", "servers", "add", "100.64.0.7", "--key-file", "k.key"], ["servers", "found"],
                          ["servers", "add", "100.64.0.7", "--code", "-"], ["--yes", "servers", "remove", "1"]] {
            cli.console.input = [code]
            let result = cli.run(["--json"] + arguments)
            XCTAssertEqual(result.code, CLIExitCode.unavailable.rawValue, "\(arguments)")
            let error = try JSONValue.decode(Data(result.out.utf8))["error"]
            XCTAssertEqual(error?["message"]?.stringValue, ControlServers.macOnly.message)
            XCTAssertEqual(cli.console.input, [code])
            XCTAssertTrue(cli.system.reads.isEmpty)
        }
        XCTAssertTrue(cli.control.sent.isEmpty)
        let help = cli.run(["servers", "--help"])
        XCTAssertEqual(help.code, 0, "help works everywhere")
        XCTAssertTrue(help.out.contains("Mac only"))
    }
}
