import Foundation
import XCTest
@testable import VoiceHubControl

/// #101: which commands share a secret or grant control, shared by the CLI
/// and the app's router.
final class ControlConsentTests: XCTestCase {
    func testKeysAndPairingAlwaysNeedConsent() {
        XCTAssertEqual(Set(ControlConsent.commands.keys), ["keys.create", "pairing.open",
                                                           // #103: adding, pairing again and removing a speech server.
                                                           "servers.add", "servers.pair_again", "servers.remove"])
        XCTAssertTrue(Set(["servers.add", "servers.pair_again", "servers.remove"]).isSubset(of: Set(ControlServers.commands)))
    }

    func testOpeningDirectionsNeedConsentInEverySpelling() {
        let on: [JSONValue] = ["on", "ON", " on ", "true", "yes", "1", 1, true]
        let off: [JSONValue] = ["off", "OFF", "false", "no", "0", 0, false]
        for key in ["network.api", "network.lan", "network.tailscale", " Network.LAN "] {
            for value in on {
                XCTAssertTrue(ControlConsent.settingNeedsConsent(key: key, value: value), "\(key) \(value)")
            }
            for value in off {
                XCTAssertFalse(ControlConsent.settingNeedsConsent(key: key, value: value), "\(key) \(value)")
            }
        }
        for value in off {
            XCTAssertTrue(ControlConsent.settingNeedsConsent(key: "network.require_key_local", value: value), "\(value)")
        }
        for value in on {
            XCTAssertFalse(ControlConsent.settingNeedsConsent(key: "network.require_key_local", value: value), "\(value)")
        }
    }

    func testAValueThatIsNotABooleanNeverSlipsThrough() {
        for value: JSONValue in ["maybe", "", 2, .null, ["on"], ["value": "on"]] {
            XCTAssertTrue(ControlConsent.settingNeedsConsent(key: "network.lan", value: value), "\(value)")
            XCTAssertTrue(ControlConsent.settingNeedsConsent(key: "network.require_key_local", value: value), "\(value)")
        }
    }

    func testOtherSettingsNeedNoConsent() {
        for key in ["network.port", "tts.voice", "interface.theme", "network.lanx", "network"] {
            XCTAssertFalse(ControlConsent.settingNeedsConsent(key: key, value: "on"), key)
            XCTAssertNil(ControlConsent.settingEffect(key: key, value: "on"), key)
        }
    }

    func testRefusalSaysCheckWithTheUserFirstAndExitsSix() {
        let effect = ControlConsent.settingEffect(key: "network.lan", value: "on")
        XCTAssertEqual(effect, "It lets devices on the local network reach the HTTP API.")
        let refusal = ControlConsent.refusal(effect ?? "")
        XCTAssertEqual(refusal.code, .confirmationRequired)
        XCTAssertEqual(refusal.code.exitCode, .confirmationRequired)
        XCTAssertEqual(CLIExitCode.confirmationRequired.rawValue, 6)
        XCTAssertTrue(refusal.message.hasPrefix("This shares a secret / grants control: check with the user first."), refusal.message)
        XCTAssertTrue(refusal.message.hasSuffix("Once the user agrees, run it again with --yes."), refusal.message)
        XCTAssertEqual(ControlConsent.helpLine, "This shares a secret / grants control: check with the user first. Needs --yes.")
    }
}
