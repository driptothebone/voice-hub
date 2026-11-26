#if os(Linux)
import Foundation
import Glibc
import VoiceCoreTestIsolation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// #101 on the app side: the real control router, over the real socket, with
/// the headless hub (the same handlers the macOS app registers). A direct
/// socket client without `confirm: true` gets the same refusal as the CLI,
/// and nothing happens; with it, the command runs. Secrets never reach the
/// diagnostic log. Temporary folders only.
final class ControlConsentServerTests: XCTestCase {
    private var root = ""
    private var hub: HeadlessVoiceHub!
    private var server: ControlServer!
    private var store: APIKeyStore!
    private var path: String { root + "/control/voicehub.sock" }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhc-" + UUID().uuidString.prefix(8).lowercased()).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        hub = HeadlessVoiceHub(environment: [:], settings: HeadlessServerSettings(enabled: false), apiKeys: store)
        server = ControlServer(socketPath: path) { [weak hub] incoming, reply in
            AppControlRouter.dispatch(incoming, reply: reply, appState: hub)
        }
        try server.start()
    }

    override func tearDown() {
        server?.stop()
        try? FileManager.default.removeItem(atPath: root)
    }

    private final class Box: @unchecked Sendable { var value: Result<ControlReply, Error>? }

    private func send(_ cmd: String, _ args: JSONValue = [:]) -> Result<ControlReply, Error> {
        let box = Box()
        let done = expectation(description: cmd)
        let path = path
        DispatchQueue.global().async {
            box.value = Result { try ControlClient(socketPath: path).send(ControlRequest(cmd: cmd, args: args), body: nil,
                                                                           timeout: 10) { _ in } }
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
        return box.value ?? .failure(ControlError(.timeout, "no reply"))
    }

    private func assertRefused(_ cmd: String, _ args: JSONValue, file: StaticString = #filePath, line: UInt = #line) {
        switch send(cmd, args) {
        case .success(let reply):
            XCTFail("\(cmd) \(args.encodedString()) ran without consent: \(reply.result.encodedString())", file: file, line: line)
        case .failure(let error):
            let failure = error as? ControlError
            XCTAssertEqual(failure?.code, .confirmationRequired, "\(cmd) \(args.encodedString())", file: file, line: line)
            XCTAssertTrue(failure?.message.hasPrefix(ControlConsent.checkFirst) == true, failure?.message ?? "", file: file, line: line)
        }
    }

    func testKeysCreateNeedsConsentAndThenHandsOutTheSecretOnce() throws {
        assertRefused("keys.create", ["name": "studio-mac"])
        assertRefused("keys.create", ["name": "studio-mac", "confirm": false])
        assertRefused("keys.create", ["name": "studio-mac", "confirm": "true"])
        XCTAssertEqual(store.all().count, 0, "no key was made")

        let created = try send("keys.create", ["name": "studio-mac", "confirm": true]).get()
        let secret = try XCTUnwrap(created.result["secret"]?.stringValue)
        XCTAssertTrue(secret.hasPrefix("vhk_"))
        XCTAssertEqual(store.all().count, 1)
        let listed = try send("keys.list").get()
        XCTAssertFalse(listed.result.encodedString().contains(secret))
        let status = try send("network.status").get()
        XCTAssertFalse(status.result.encodedString().contains(secret))
        let log = (try? String(contentsOfFile: Paths.diagnosticLog, encoding: .utf8)) ?? ""
        XCTAssertTrue(log.contains("API key created: studio-mac"), "the creation is logged by name")
        XCTAssertFalse(log.contains(secret), "never the secret")
    }

    func testPairingNeedsConsentBeforeAnythingElse() throws {
        assertRefused("pairing.open", ["client": "laptop"])
        XCTAssertFalse(hub.pairing.isOpen)
        // With consent the gate is passed; this hub's API is off, so the
        // pairing itself is refused for that reason, not for consent.
        switch send("pairing.open", ["client": "laptop", "confirm": true]) {
        case .success(let reply): XCTFail("API is off: \(reply.result.encodedString())")
        case .failure(let error): XCTAssertEqual((error as? ControlError)?.code, .unavailable)
        }
        XCTAssertFalse(hub.pairing.isOpen)
        let closed = try send("pairing.close").get()
        XCTAssertEqual(closed.result["closed"], false, "nothing was waiting")
    }

    func testPairingCloseEndsAWaitingCodeWithoutConsent() throws {
        _ = try XCTUnwrap(hub.pairing.open(client: "laptop", replace: false))
        XCTAssertTrue(hub.pairing.isOpen)
        let closed = try send("pairing.close").get()
        XCTAssertEqual(closed.result["closed"], true)
        XCTAssertEqual(closed.result["client"], "laptop")
        XCTAssertFalse(closed.result.encodedString().contains("code"), "the answer never holds the code")
        XCTAssertFalse(hub.pairing.isOpen)
    }

    func testOpeningSettingsNeedConsentClosingOnesDoNot() throws {
        for (key, value) in [("network.api", "on"), ("network.lan", "on"), ("network.tailscale", "yes"),
                             ("network.lan", "maybe"), ("network.require_key_local", "off")] as [(String, String)] {
            assertRefused("settings.set", ["key": .string(key), "value": .string(value)])
        }
        XCTAssertFalse(hub.serverEnabled)
        XCTAssertFalse(hub.serverBindScope.lan)
        XCTAssertFalse(hub.serverBindScope.tailscale)

        XCTAssertNoThrow(try send("settings.set", ["key": "network.require_key_local", "value": "on"]).get())
        XCTAssertTrue(hub.requireLocalKey)
        assertRefused("settings.set", ["key": "network.require_key_local", "value": "off"])
        XCTAssertTrue(hub.requireLocalKey, "still on")
        XCTAssertNoThrow(try send("settings.set", ["key": "network.require_key_local", "value": "off", "confirm": true]).get())
        XCTAssertFalse(hub.requireLocalKey)

        let lan = try send("settings.set", ["key": "network.lan", "value": "on", "confirm": true]).get()
        XCTAssertEqual(lan.result["changed"], true)
        XCTAssertTrue(hub.serverBindScope.lan)
        XCTAssertNoThrow(try send("settings.set", ["key": "network.lan", "value": "off"]).get())
        XCTAssertFalse(hub.serverBindScope.lan)
        XCTAssertNoThrow(try send("settings.set", ["key": "network.port", "value": "18790"]).get(), "not an access switch")
    }
}
#endif
