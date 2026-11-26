import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// #101: every command that hands out a secret or grants control refuses
/// without --yes (exit 6, "check with the user first", nothing sent); with
/// --yes it sends `confirm: true`. Secrets go to a file on request and never
/// show up anywhere else; the API key for another device can come from a
/// file or stdin.
final class CLIConsentTests: XCTestCase {
    private var cli = CLIHarness()
    private let secret = "vhk_3f9a1c2e_DummySecretForTestsOnly0123456789abcd"

    private var created: JSONValue { ["key": Fixtures.keyInfo, "secret": .string(secret)] }

    private func networkReplies() {
        cli.control.replies["settings.set"] = ["setting": ["key": "network.lan", "value": true], "changed": true]
        cli.control.replies["network.status"] = Fixtures.network
    }

    /// Every gated spelling, with the effect its refusal names.
    private let gated: [[String]] = [
        ["keys", "create", "desk-pi"],
        ["keys", "create", "desk-pi", "--scope", "stt", "--to-file", "/tmp/vh-test/k.txt"],
        ["pair", "studio-mac"],
        ["network", "api", "on"], ["network", "lan", "on"], ["network", "tailscale", "on"],
        ["network", "lan", "yes"], ["network", "require-key", "off"],
        ["settings", "set", "network.api", "on"], ["settings", "set", "network.lan", "true"],
        ["settings", "set", "Network.Tailscale", "1"], ["settings", "set", "network.require_key_local", "off"],
        ["settings", "set", "network.lan", "maybe"],
    ]

    func testEveryGatedCommandRefusesWithoutYesAndSendsNothing() throws {
        cli.control.replies["keys.create"] = created
        cli.control.replies["pairing.open"] = ["pairing": ["client": "studio-mac", "code": "K7QM-2XFD"]]
        networkReplies()
        for args in gated {
            for json in [false, true] {
                for terminal in [false, true] {
                    cli.console.stdinIsTerminal = terminal
                    cli.console.input = ["yes"]   // typing yes is not consent: the user is asked by the agent
                    let result = cli.run((json ? ["--json"] : []) + args)
                    XCTAssertEqual(result.code, CLIExitCode.confirmationRequired.rawValue, "\(args) json=\(json)")
                    XCTAssertEqual(cli.control.sent.count, 0, "nothing sent: \(args)")
                    XCTAssertEqual(cli.system.files.count, 0, "no file made: \(args)")
                    let text = result.out + result.err
                    XCTAssertTrue(text.contains(ControlConsent.checkFirst), "\(args): \(text)")
                    XCTAssertFalse(text.contains(secret))
                    if json {
                        let error = try JSONValue.decode(Data(result.out.utf8))["error"]
                        XCTAssertEqual(error?["code"]?.stringValue, "confirmation_required")
                    }
                }
            }
        }
    }

    func testWithYesEachGatedCommandSendsConfirm() {
        cli.control.replies["keys.create"] = created
        cli.control.replies["pairing.open"] = ["pairing": ["client": "studio-mac", "code": "K7QM-2XFD"]]
        networkReplies()
        let expected: [([String], String)] = [
            (["keys", "create", "desk-pi"], "keys.create"),
            (["pair", "studio-mac"], "pairing.open"),
            (["network", "api", "on"], "settings.set"), (["network", "lan", "on"], "settings.set"),
            (["network", "tailscale", "on"], "settings.set"), (["network", "require-key", "off"], "settings.set"),
            (["settings", "set", "network.lan", "on"], "settings.set"),
        ]
        for (args, cmd) in expected {
            let result = cli.run(["--yes"] + args)
            XCTAssertEqual(result.code, 0, "\(args): \(result.err)")
            let request = cli.control.sent.first { $0.request.cmd == cmd }?.request
            XCTAssertEqual(request?.args["confirm"], true, "\(args)")
        }
    }

    func testTheClosingDirectionNeedsNoYesAndSendsNoConfirm() {
        networkReplies()
        cli.control.replies["settings.set"] = ["setting": ["key": "tts.speed", "value": 1.2], "changed": true]
        for args in [["network", "api", "off"], ["network", "lan", "off"], ["network", "tailscale", "no"],
                     ["network", "require-key", "on"], ["settings", "set", "network.lan", "off"],
                     ["settings", "set", "tts.speed", "1.2"], ["network", "port", "8790"]] {
            let result = cli.run(args)
            XCTAssertEqual(result.code, 0, "\(args): \(result.err)")
            let request = cli.control.sent.last { $0.request.cmd == "settings.set" }?.request
            XCTAssertNil(request?.args["confirm"], "\(args)")
        }
    }

    func testEveryGatedCommandSaysSoInItsHelp() {
        for path in [["keys", "create"], ["pair"], ["network", "api"], ["network", "lan"], ["network", "tailscale"],
                     ["network", "require-key"], ["settings", "set"]] {
            let help = cli.run(["help"] + path)
            XCTAssertEqual(help.code, 0)
            XCTAssertTrue(help.out.contains(ControlConsent.helpLine), "\(path): \(help.out)")
        }
        let top = cli.run(["--help"]).out
        XCTAssertTrue(top.contains("check with the user first"), top)
        XCTAssertTrue(top.contains("6  Needs --yes"), top)
        for path in [["keys", "list"], ["network", "status"], ["network", "port"], ["settings", "get"]] {
            XCTAssertFalse(cli.run(["help"] + path).out.contains(ControlConsent.checkFirst), "\(path)")
        }
    }

    // MARK: keys create

    func testKeysCreateHandsOutTheSecretOnStdoutOnlyWithYes() {
        cli.control.replies["keys.create"] = created
        let result = cli.run(["--yes", "keys", "create", "desk-pi", "--scope", "stt"])
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(result.out, secret + "\n")
        XCTAssertFalse(result.err.contains(secret))
        XCTAssertEqual(cli.control.args(0), #"{"confirm":true,"expires_at":null,"name":"desk-pi","scopes":["stt"]}"#)
    }

    func testKeysCreateToFilePutsTheSecretOnlyInTheFile() throws {
        cli.control.replies["keys.create"] = created
        let file = "/tmp/vh-test/desk-pi.key"
        let human = cli.run(["--yes", "keys", "create", "desk-pi", "--to-file", file])
        XCTAssertEqual(human.code, 0, human.err)
        XCTAssertEqual(cli.system.files[file], Data((secret + "\n").utf8))
        XCTAssertTrue(cli.system.privateFiles.contains(file))
        XCTAssertFalse((human.out + human.err).contains(secret))
        XCTAssertTrue(human.out.contains("The secret is in \(file)"), human.out)

        cli.system.files[file] = nil
        let json = cli.run(["--yes", "--json", "keys", "create", "desk-pi", "--to-file", file])
        XCTAssertEqual(json.code, 0, json.err)
        XCTAssertFalse(json.out.contains(secret), json.out)
        let object = try JSONValue.decode(Data(json.out.utf8))
        XCTAssertNil(object["secret"])
        XCTAssertEqual(object["secret_file"]?.stringValue, file)
        XCTAssertEqual(object["key"]?["name"]?.stringValue, "desk-pi")
    }

    func testKeysCreateToFileRefusesAnExistingFileBeforeMakingAKey() {
        cli.control.replies["keys.create"] = created
        let file = "/tmp/vh-test/taken.key"
        cli.system.files[file] = Data("keep".utf8)
        let result = cli.run(["--yes", "keys", "create", "desk-pi", "--to-file", file])
        XCTAssertEqual(result.code, CLIExitCode.usage.rawValue)
        XCTAssertEqual(cli.control.sent.count, 0, "no key is made for a file that can't be made")
        XCTAssertEqual(cli.system.files[file], Data("keep".utf8))
    }

    func testKeysCreateToFileWriteFailureNamesTheLostKeyButNeverPrintsIt() {
        cli.control.replies["keys.create"] = created
        cli.system.failPrivateWrites = true
        let result = cli.run(["--yes", "keys", "create", "desk-pi", "--to-file", "/tmp/vh-test/k.key"])
        XCTAssertEqual(result.code, CLIExitCode.failed.rawValue)
        XCTAssertNil(cli.system.files["/tmp/vh-test/k.key"])
        XCTAssertTrue(result.err.contains("voice-hub --yes keys revoke desk-pi"), result.err)
        XCTAssertFalse((result.out + result.err).contains(secret))
    }

    func testAFailedCreateRemovesTheEmptyFile() {
        cli.control.errors["keys.create"] = ControlError(.invalidArgument, "A key named desk-pi already exists.")
        let result = cli.run(["--yes", "keys", "create", "desk-pi", "--to-file", "/tmp/vh-test/k.key"])
        XCTAssertEqual(result.code, CLIExitCode.usage.rawValue)
        XCTAssertNil(cli.system.files["/tmp/vh-test/k.key"])
    }

    // MARK: --api-key-file and the other key inputs (#101: consent before credential input)

    private let remoteKey = "vhk_77aa_FromAFileNeverTyped0123456789abcdef01"
    private let keyFile = "/tmp/vh-test/remote.key"

    private func assertNothingReadOrSent(_ result: CLIRun, _ args: [String], file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.code, CLIExitCode.confirmationRequired.rawValue, "\(args): \(result.err)", file: file, line: line)
        XCTAssertEqual(cli.console.input, [remoteKey], "stdin was not read: \(args)", file: file, line: line)
        XCTAssertFalse(cli.system.reads.contains(keyFile), "the key file was not read: \(args)", file: file, line: line)
        XCTAssertEqual(cli.http.requests.count, 0, "nothing sent over HTTP: \(args)", file: file, line: line)
        XCTAssertEqual(cli.control.sent.count, 0, "nothing sent on the control channel: \(args)", file: file, line: line)
        let text = result.out + result.err
        XCTAssertTrue(text.contains(ControlConsent.checkFirst), "\(args): \(text)", file: file, line: line)
        XCTAssertFalse(text.contains(remoteKey), file: file, line: line)
    }

    func testAKeyGivenOnTheCommandLineNeedsYesBeforeItIsReadAndBeforeAnythingIsSent() throws {
        cli.control.replies["keys.create"] = created
        cli.control.replies["status"] = Fixtures.status
        cli.http.routes["GET /health"] = jsonBody(["status": "ok", "version": "1.6.43"])
        let inputs: [[String]] = [
            ["--api-key-file", "-"], ["--api-key-file", keyFile], ["--api-key", remoteKey], ["--token", remoteKey],
            ["--host", "192.0.2.9", "--api-key-file", "-"], ["--host", "192.0.2.9", "--api-key-file", keyFile],
            ["--host", "192.0.2.9", "--api-key", remoteKey], ["--host", "192.0.2.9", "--token", remoteKey],
        ]
        let commands: [[String]] = [["status"], ["voices"], ["transcribe", "a.wav"], ["keys", "create", "review"],
                                    ["keys", "list"], ["doctor"], ["settings", "list"]]
        for json in [false, true] {
            for input in inputs {
                for command in commands {
                    cli.system.files = [keyFile: Data((remoteKey + "\n").utf8), "a.wav": Data([1])]
                    cli.console.input = [remoteKey]
                    let args = (json ? ["--json"] : []) + input + command
                    assertNothingReadOrSent(cli.run(args), args)
                }
            }
        }
    }

    func testRefusedKeysCreateReadsNoGlobalCredentialInputFirst() {
        cli.control.replies["keys.create"] = created
        cli.system.files = [keyFile: Data((remoteKey + "\n").utf8)]
        for source in ["-", keyFile] {
            cli.console.input = [remoteKey]
            let args = ["--api-key-file", source, "keys", "create", "review"]
            assertNothingReadOrSent(cli.run(args), args)
        }
    }

    func testHelpAndVersionUseNoKeyAndNeedNoYes() {
        cli.console.input = [remoteKey]
        for args in [["--api-key-file", "-", "--help"], ["--api-key", remoteKey, "help", "keys"], ["--token", remoteKey, "--version"]] {
            let result = cli.run(args)
            XCTAssertEqual(result.code, 0, "\(args): \(result.err)")
            XCTAssertEqual(cli.console.input, [remoteKey], "stdin untouched: \(args)")
            XCTAssertFalse((result.out + result.err).contains(remoteKey))
        }
    }

    func testAKeyFromTheEnvironmentIsNotSentOverHTTPWithoutYes() throws {
        cli.http.routes["GET /health"] = jsonBody(["status": "ok", "version": "1.6.43"])
        for name in ["VOICEHUB_API_KEY", "VOICEHUB_TOKEN"] {
            cli.environment[name] = remoteKey
            for args in [["--host", "192.0.2.9", "status"], ["--json", "--host", "192.0.2.9", "status"]] {
                let result = cli.run(args)
                XCTAssertEqual(result.code, CLIExitCode.confirmationRequired.rawValue, "\(name) \(args): \(result.err)")
                XCTAssertEqual(cli.http.requests.count, 0, "nothing sent over HTTP: \(name)")
                XCTAssertTrue((result.out + result.err).contains(ControlConsent.checkFirst))
                XCTAssertFalse((result.out + result.err).contains(remoteKey))
            }
            // The same key in the local fallback (the control channel is down).
            cli.control.running = false
            let fallback = cli.run(["status"])
            XCTAssertEqual(fallback.code, CLIExitCode.confirmationRequired.rawValue, "\(name): \(fallback.err)")
            XCTAssertEqual(cli.http.requests.count, 0, "the fallback sends nothing without --yes: \(name)")
            // Transcribe is refused before the audio is read or any progress is shown.
            cli.system.files["a.wav"] = Data([1])
            let transcribe = cli.run(["--host", "192.0.2.9", "transcribe", "a.wav"])
            XCTAssertEqual(transcribe.code, CLIExitCode.confirmationRequired.rawValue)
            XCTAssertFalse(transcribe.err.contains("Sending"), transcribe.err)
            XCTAssertEqual(cli.http.requests.count, 0)
            cli.control.running = true
            cli.environment[name] = nil
        }
    }

    func testAnEnvironmentKeyNeverLeavesTheControlChannelSoItNeedsNoYesThere() {
        cli.environment["VOICEHUB_API_KEY"] = remoteKey
        cli.control.replies["status"] = Fixtures.status
        let result = cli.run(["status"])
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(cli.control.commands, ["status"])
        XCTAssertEqual(cli.http.requests.count, 0)
    }

    func testWithYesAKeyFromAFileOrStdinGoesOnlyInTheHeader() throws {
        cli.system.files[keyFile] = Data((remoteKey + "\n").utf8)
        cli.http.routes["GET /health"] = jsonBody(["status": "ok", "version": "1.6.43"])
        let fromFile = cli.run(["--yes", "--host", "100.64.0.9", "--api-key-file", keyFile, "status"])
        XCTAssertEqual(fromFile.code, 0, fromFile.err)
        XCTAssertEqual(cli.http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer \(remoteKey)")
        XCTAssertFalse((fromFile.out + fromFile.err).contains(remoteKey))

        cli.console.input = [remoteKey]
        let fromStdin = cli.run(["--host", "100.64.0.9", "--api-key-file", "-", "--json", "--yes", "status"])
        XCTAssertEqual(fromStdin.code, 0, fromStdin.err)
        XCTAssertEqual(cli.console.input, [], "stdin was read")
        XCTAssertEqual(cli.http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer \(remoteKey)")
        XCTAssertFalse(fromStdin.out.contains(remoteKey))

        // The flag spellings and the environment, confirmed.
        for args in [["--api-key", remoteKey], ["--token", remoteKey]] {
            let result = cli.run(["--yes", "--host", "100.64.0.9"] + args + ["status"])
            XCTAssertEqual(result.code, 0, result.err)
            XCTAssertEqual(cli.http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer \(remoteKey)")
        }
        cli.environment["VOICEHUB_API_KEY"] = remoteKey
        XCTAssertEqual(cli.run(["--yes", "--host", "100.64.0.9", "status"]).code, 0)
        XCTAssertEqual(cli.http.requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer \(remoteKey)")
    }

    func testWithYesAnUnreadableOrEmptyKeyFileIsAUsageErrorThatShowsNothingOfIt() {
        let missing = cli.run(["--yes", "--host", "100.64.0.9", "--api-key-file", "/tmp/vh-test/none.key", "status"])
        XCTAssertEqual(missing.code, CLIExitCode.usage.rawValue)
        XCTAssertEqual(cli.http.requests.count, 0)
        cli.system.files["/tmp/vh-test/empty.key"] = Data("\n".utf8)
        XCTAssertEqual(cli.run(["--yes", "--host", "100.64.0.9", "--api-key-file", "/tmp/vh-test/empty.key", "status"]).code,
                       CLIExitCode.usage.rawValue)
        cli.system.files["/tmp/vh-test/big.key"] = Data(repeating: 65, count: 5000)
        let big = cli.run(["--yes", "--host", "100.64.0.9", "--api-key-file", "/tmp/vh-test/big.key", "status"])
        XCTAssertEqual(big.code, CLIExitCode.usage.rawValue)
        XCTAssertFalse(big.err.contains("AAAA"))
    }

    // MARK: Small parity commands

    func testSpeakSelectionPressesTheSpeakButton() {
        cli.control.replies["tts.speak_selection"] = ["started": true, "source": "selection"]
        let result = cli.run(["speak", "--selection"])
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(cli.control.commands, ["tts.speak_selection"])
        XCTAssertEqual(result.out, "Reading the selected text aloud.\n")
    }

    func testUpdateCheckOpenOpensOnlyAnHTTPSReleasePage() {
        let page = "https://github.com/driptothebone/voice-hub/releases/tag/v1.7.0"
        cli.control.replies["update.check"] = ["outcome": "update_available", "current": "1.6.43", "latest": "1.7.0", "page": .string(page)]
        let opened = cli.run(["--json", "update", "check", "--open"])
        XCTAssertEqual(opened.code, 0, opened.err)
        XCTAssertEqual(cli.system.runs.last?.0, "/usr/bin/open")
        XCTAssertEqual(cli.system.runs.last?.1, [page])
        XCTAssertTrue(opened.out.contains(#""opened":true"#), opened.out)

        let runs = cli.system.runs.count
        cli.control.replies["update.check"] = ["outcome": "up_to_date", "current": "1.7.0"]
        XCTAssertTrue(cli.run(["--json", "update", "check", "--open"]).out.contains(#""opened":false"#))
        cli.control.replies["update.check"] = ["outcome": "update_available", "page": "file:///etc/passwd"]
        XCTAssertEqual(cli.run(["update", "check", "--open"]).code, 0)
        XCTAssertEqual(cli.system.runs.count, runs, "nothing but an https page is opened")
        cli.control.replies["update.check"] = ["outcome": "update_available", "page": .string(page)]
        _ = cli.run(["update", "check"])
        XCTAssertEqual(cli.system.runs.count, runs, "without --open nothing is opened")
    }

    func testRelaunchQuitsThenStartsTheApp() {
        let appPath = "/tmp/vh-test/Voice Hub.app"
        cli.system.executablePath = appPath + "/Contents/MacOS/voice-hub"
        cli.control.replies["app.quit"] = ["quitting": true]
        cli.control.replies["app.info"] = Fixtures.appInfo
        var quit = false
        cli.control.handler = { [unowned self] request, _ in
            switch request.cmd {
            case "app.quit":
                quit = true
                return ControlReply(result: ["quitting": true])
            case "app.info":
                guard self.cli.system.runs.count > 0 else { throw ControlError.notRunning() }
                return ControlReply(result: Fixtures.appInfo)
            default:
                throw ControlError(.unknownCommand, request.cmd)
            }
        }
        let result = cli.run(["app", "relaunch"])
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertTrue(quit)
        XCTAssertEqual(cli.system.runs.first?.0, "/usr/bin/open")
        XCTAssertEqual(result.out, "Voice Hub relaunched.\n")
    }
}
