import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// `voice-hub pair <client-name>` (#96): a one-time code, valid 5 minutes,
/// alone on stdout; the link and where the device finds this server on
/// stderr. No key is made or shown here: the device gets its own when it
/// uses the code. #101: handing out the code needs --yes ("check with the
/// user first"); --to-file keeps the code and link out of the terminal.
final class CLIPairTests: XCTestCase {
    private var cli = CLIHarness()
    private let code = "K7QM-2XFD"
    private let link = "voicehub://pair?code=K7QM-2XFD&id=6f1c&name=speech-box&platform=linux&port=8788&a=192.0.2.5&a=100.64.0.5"

    private func opened(replaces: Bool = false, addresses: JSONValue? = nil) -> JSONValue {
        ["pairing": [
            "client": "studio-mac",
            "code": .string(code),
            "link": .string(link),
            "expires_at": "2026-11-15T18:05:00Z",
            "replaces": .bool(replaces),
            "server": ["id": "6f1c", "name": "speech-box", "platform": "linux", "version": nil],
            "port": 8788,
            "addresses": addresses ?? [["network": "lan", "address": "192.0.2.5"],
                                       ["network": "tailscale", "address": "100.64.0.5"]],
        ]]
    }

    private func run(_ args: [String], reply: JSONValue? = nil) -> (code: Int32, out: String, err: String) {
        cli.control.replies["pairing.open"] = reply ?? opened()
        cli.system.timeZone = TimeZone(identifier: "UTC")!
        let result = cli.run(args)
        return (result.code, result.out, result.err)
    }

    func testParsesOneClientName() throws {
        XCTAssertEqual(try CLIParser.parse(["pair", "studio-mac"], environment: [:]).command, .pair(client: "studio-mac", toFile: nil))
        XCTAssertThrowsError(try CLIParser.parse(["pair"], environment: [:]))
        XCTAssertThrowsError(try CLIParser.parse(["pair", "a", "b"], environment: [:]))
    }

    func testWithoutYesNothingIsSentAndTheUserMustBeAskedFirst() {
        for args in [["pair", "studio-mac"], ["--json", "pair", "studio-mac"], ["pair", "studio-mac", "--to-file", "/tmp/vh-test/p.txt"]] {
            cli.console.stdinIsTerminal = true   // a terminal does not turn it into a prompt
            let result = run(args)
            XCTAssertEqual(result.code, CLIExitCode.confirmationRequired.rawValue, "\(args)")
            XCTAssertEqual(cli.control.sent.count, 0, "refused before anything is sent: \(args)")
            XCTAssertNil(cli.system.files["/tmp/vh-test/p.txt"], "no file is made")
            let text = result.out + result.err
            XCTAssertTrue(text.contains("This shares a secret / grants control: check with the user first."), text)
            XCTAssertTrue(text.contains("--yes"), text)
            XCTAssertFalse(text.contains(code), "never the code")
        }
    }

    func testAsksForACodeAndMakesNoKey() {
        let result = run(["--yes", "pair", "studio-mac"])
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(cli.control.commands, ["pairing.open"], "no keys.create: the device gets its key itself")
        XCTAssertEqual(cli.control.args(0), #"{"client":"studio-mac","confirm":true}"#)
    }

    func testPrintsOnlyTheCodeOnStdout() {
        let result = run(["--yes", "pair", "studio-mac"])
        XCTAssertEqual(result.out, code + "\n", "CODE=$(voice-hub --yes pair studio-mac) gets the code and nothing else")
        XCTAssertEqual(result.err, """
        Pairing code for studio-mac: the line printed above. It works once, until 2026-11-15 18:05.
        Link: \(link)
        On studio-mac: open the link, or Voice Hub → Settings → Models → Add…, type this server's address and the code.
        This server: speech-box · Local network 192.0.2.5 · Tailscale 100.64.0.5 · port 8788
        Treat the code and the link like a password until they are used.

        """)
        XCTAssertFalse(result.err.contains("vhk_"), "no key anywhere")
    }

    func testSaysWhenTheCodeReplacesAPairedDevicesKey() {
        let result = run(["--yes", "pair", "studio-mac"], reply: opened(replaces: true))
        XCTAssertTrue(result.err.contains("studio-mac is already paired: its current key stops working when this code is used.\n"),
                      result.err)
    }

    func testJSONCarriesTheCodeTheLinkAndWhereToReachTheServer() {
        let result = run(["--yes", "--json", "pair", "studio-mac"])
        XCTAssertEqual(result.code, 0, result.err)
        let pairing = #"{"addresses":[{"address":"192.0.2.5","network":"lan"},{"address":"100.64.0.5","network":"tailscale"}],"client":"studio-mac","code":"K7QM-2XFD","expires_at":"2026-11-15T18:05:00Z","link":"\#(link)","port":8788,"replaces":false,"server":{"id":"6f1c","name":"speech-box","platform":"linux","version":null}}"#
        XCTAssertEqual(result.out, #"{"ok":true,"pairing":\#(pairing)}"# + "\n")
    }

    // MARK: --to-file

    func testToFileKeepsTheCodeAndLinkOutOfEveryOutput() throws {
        let file = "/tmp/vh-test/laptop.pairing"
        let human = run(["--yes", "pair", "studio-mac", "--to-file", file])
        XCTAssertEqual(human.code, 0, human.err)
        XCTAssertEqual(cli.system.files[file], Data("\(code)\n\(link)\n".utf8))
        XCTAssertTrue(cli.system.privateFiles.contains(file), "made as a new private file")
        XCTAssertEqual(human.out, "")
        XCTAssertTrue(human.err.contains("Pairing code for studio-mac: in \(file)"), human.err)
        XCTAssertFalse((human.out + human.err).contains(code))
        XCTAssertFalse((human.out + human.err).contains("voicehub://"))

        cli.system.files[file] = nil
        let json = run(["--yes", "--json", "pair", "studio-mac", "--to-file", file])
        XCTAssertEqual(json.code, 0, json.err)
        XCTAssertFalse(json.out.contains(code), json.out)
        XCTAssertFalse(json.out.contains("voicehub://"), json.out)
        let object = try JSONValue.decode(Data(json.out.utf8))
        XCTAssertEqual(object["secret_file"]?.stringValue, file)
        XCTAssertNil(object["pairing"]?["code"])
        XCTAssertNil(object["pairing"]?["link"])
        XCTAssertEqual(object["pairing"]?["client"]?.stringValue, "studio-mac")
    }

    func testToFileNeverOverwritesAndSendsNothingWhenTheFileExists() {
        let file = "/tmp/vh-test/existing.txt"
        cli.system.files[file] = Data("keep".utf8)
        let result = run(["--yes", "pair", "studio-mac", "--to-file", file])
        XCTAssertEqual(result.code, CLIExitCode.usage.rawValue)
        XCTAssertEqual(cli.control.sent.count, 0, "no code is opened for a file that can't be made")
        XCTAssertEqual(cli.system.files[file], Data("keep".utf8))
    }

    func testAFailedWriteSaysHowToEndTheCodeAndPrintsNoCode() {
        let file = "/tmp/vh-test/p.txt"
        cli.system.failPrivateWrites = true
        let result = run(["--yes", "pair", "studio-mac", "--to-file", file])
        XCTAssertEqual(result.code, CLIExitCode.failed.rawValue)
        XCTAssertNil(cli.system.files[file], "the empty file is removed")
        XCTAssertTrue(result.err.contains("voice-hub pair --cancel"), result.err)
        XCTAssertFalse((result.out + result.err).contains(code))
    }

    // MARK: Cancel

    func testCancelEndsTheWaitingCodeWithoutYes() {
        cli.control.replies["pairing.close"] = ["closed": true, "client": "studio-mac"]
        let result = cli.run(["pair", "--cancel"])
        XCTAssertEqual(result.code, 0, result.err)
        XCTAssertEqual(cli.control.commands, ["pairing.close"])
        XCTAssertEqual(cli.control.args(0), "{}")
        XCTAssertEqual(result.out, "The pairing code for studio-mac no longer works.\n")
        cli.control.replies["pairing.close"] = ["closed": false, "client": nil]
        XCTAssertEqual(cli.run(["pair", "--cancel"]).out, "No pairing code was waiting.\n")
    }

    func testNoNetworkSwitchOnIsTheServersRefusal() {
        cli.control.errors["pairing.open"] = ControlError(
            .unavailable, "Neither Local network nor Tailscale is on, so no device can reach this machine.",
            hint: "voice-hub --yes network lan on (or: voice-hub --yes network tailscale on)")
        let result = cli.run(["--yes", "pair", "studio-mac"])
        XCTAssertEqual(result.code, CLIExitCode.unavailable.rawValue)
        XCTAssertEqual(result.out, "")
        XCTAssertTrue(result.err.contains("voice-hub --yes network lan on"), result.err)
    }

    func testHelpListsPair() {
        let help = cli.run(["help", "pair"])
        XCTAssertEqual(help.code, 0, help.err)
        XCTAssertTrue(help.out.contains("voice-hub pair <client-name>"), help.out)
        XCTAssertTrue(help.out.contains("one-time code"), help.out)
        XCTAssertTrue(help.out.contains(ControlConsent.helpLine), help.out)
        XCTAssertTrue(help.out.contains("--cancel"), help.out)
        XCTAssertTrue(help.out.contains("--to-file"), help.out)
        XCTAssertTrue(cli.run(["help"]).out.contains("pair"))
    }
}
