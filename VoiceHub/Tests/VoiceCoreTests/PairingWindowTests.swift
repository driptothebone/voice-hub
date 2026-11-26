import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// One-time pairing (#96): the window, `POST /pair` and the link.
final class PairingWindowTests: XCTestCase {
    private var directory: URL!
    private var store: APIKeyStore!
    private let clock = Box(Date(timeIntervalSince1970: 1_800_000_000))
    private var window: PairingWindow!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vhp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = APIKeyStore(url: directory.appendingPathComponent("api-keys.json"))
        let clock = clock
        window = PairingWindow(now: { clock.value })
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func open(_ client: String = "laptop", replace: Bool = false) throws -> String {
        try XCTUnwrap(window.open(client: client, replace: replace)).code
    }

    // MARK: - The code

    func testCodeIsEightCrockfordCharactersShownInTwoGroups() throws {
        for _ in 0..<50 {
            let code = try open()
            XCTAssertEqual(code.count, 9)
            XCTAssertEqual(Array(code)[4], "-")
            let bare = code.replacingOccurrences(of: "-", with: "")
            XCTAssertTrue(bare.utf8.allSatisfy { PairingWindow.alphabet.contains($0) }, code)
            XCTAssertFalse(bare.contains { "ILOU".contains($0) }, code)
        }
    }

    func testFixedRandomBytesMapToTheAlphabet() throws {
        let fixed = PairingWindow(random: { _ in Data([0, 1, 31, 32, 63, 255, 10, 18]) })
        // 0→0 1→1 31→Z 32→0 63→Z 255→Z 10→A 18→J
        XCTAssertEqual(fixed.open(client: "x", replace: false)?.code, "01Z0-ZZAJ")
        XCTAssertNil(PairingWindow(random: { _ in nil }).open(client: "x", replace: false), "no randomness, no window")
        XCTAssertNil(PairingWindow(random: { _ in Data([1, 2]) }).open(client: "x", replace: false))
    }

    func testTypedCodeIgnoresCaseDashesSpacesAndLookalikes() {
        let held = Array("K7QM2XF0".utf8)
        for typed in ["K7QM-2XF0", "k7qm2xf0", " k7qm 2xf0 ", "K7QM-2XFO", "k7qm-2xfo"] {
            XCTAssertEqual(PairingWindow.normalized(typed), held, typed)
        }
        XCTAssertEqual(PairingWindow.normalized("1111-iiii"), Array("11111111".utf8))
        XCTAssertEqual(PairingWindow.normalized("llll-LLLL"), Array("11111111".utf8))
        for bad in ["", "K7QM-2XF", "K7QM-2XF00", "K7QM-2XFU", "K7QM_2XF0", "K7QM-2XF0\n", "К7QM-2XF0"] {
            XCTAssertNil(PairingWindow.normalized(bad), bad)
        }
    }

    // MARK: - The window

    func testTheRightCodeWorksOnceAndClosesTheWindow() throws {
        let code = try open()
        XCTAssertTrue(window.isOpen)
        XCTAssertEqual(window.pending?.client, "laptop")
        guard case .paired(let pending) = window.redeem(code.lowercased()) else { return XCTFail("not paired") }
        XCTAssertEqual(pending, PairingWindow.Pending(client: "laptop", replace: false,
                                                      expiresAt: clock.value.addingTimeInterval(300)))
        XCTAssertFalse(window.isOpen)
        XCTAssertEqual(window.redeem(code), .closed, "a used code is closed")
    }

    func testFiveWrongCodesCloseTheWindowAndTheRightOneIsThenRefused() throws {
        let code = try open()
        let wrong = code == "0000-0000" ? "1111-1111" : "0000-0000"
        for left in [4, 3, 2, 1] {
            XCTAssertEqual(window.redeem(wrong), .wrongCode(triesLeft: left))
            XCTAssertTrue(window.isOpen)
        }
        XCTAssertEqual(window.redeem("not even a code"), .wrongCode(triesLeft: 0), "a malformed code is a wrong try")
        XCTAssertFalse(window.isOpen)
        XCTAssertEqual(window.redeem(code), .closed)
    }

    func testTheWindowEndsAfterFiveMinutes() throws {
        let code = try open()
        clock.value = clock.value.addingTimeInterval(299)
        XCTAssertTrue(window.isOpen)
        clock.value = clock.value.addingTimeInterval(1)
        XCTAssertFalse(window.isOpen)
        XCTAssertNil(window.pending)
        XCTAssertEqual(window.redeem(code), .closed)
    }

    func testANewWindowReplacesTheOneBefore() throws {
        let first = try open("laptop")
        let second = try open("studio-mac", replace: true)
        XCTAssertEqual(window.pending?.client, "studio-mac")
        XCTAssertEqual(window.pending?.replace, true)
        if first != second { XCTAssertEqual(window.redeem(first), .wrongCode(triesLeft: 4), "the old code is gone") }
        guard case .paired(let pending) = window.redeem(second) else { return XCTFail("not paired") }
        XCTAssertEqual(pending.client, "studio-mac")
    }

    func testCloseEndsTheWindow() throws {
        let code = try open()
        window.close()
        XCTAssertFalse(window.isOpen)
        XCTAssertEqual(window.redeem(code), .closed)
    }

    /// What the Mac's Add a device screen shows (E4, E4b, E4c): who the code
    /// is for, or how it ended. A cancelled or replaced code leaves nothing.
    func testStatusSaysHowTheLastWindowEnded() throws {
        XCTAssertEqual(window.status, .none)
        var code = try open("laptop")
        guard case .waiting(let pending) = window.status else { return XCTFail("not waiting") }
        XCTAssertEqual(pending.client, "laptop")
        _ = window.redeem(code)
        XCTAssertEqual(window.status, .ended(client: "laptop", .used))

        _ = try open("phone")
        clock.value = clock.value.addingTimeInterval(300)
        XCTAssertEqual(window.status, .ended(client: "phone", .expired))

        code = try open("tablet")
        let wrong = code == "0000-0000" ? "1111-1111" : "0000-0000"
        for _ in 0..<5 { _ = window.redeem(wrong) }
        XCTAssertEqual(window.status, .ended(client: "tablet", .tooManyWrongCodes))

        _ = try open("laptop")
        window.close()
        XCTAssertEqual(window.status, .none, "Cancel ends the code and leaves nothing to report")
        _ = try open("laptop")
        _ = try open("phone")
        guard case .waiting(let replaced) = window.status else { return XCTFail("not waiting") }
        XCTAssertEqual(replaced.client, "phone")
        XCTAssertFalse(String(describing: window.status).contains(code))
    }

    func testConstantTimeCompare() {
        XCTAssertTrue(PairingWindow.constantTimeEqual(Array("ABCD".utf8), Array("ABCD".utf8)))
        XCTAssertFalse(PairingWindow.constantTimeEqual(Array("ABCD".utf8), Array("ABCE".utf8)))
        XCTAssertFalse(PairingWindow.constantTimeEqual(Array("ABC".utf8), Array("ABCD".utf8)))
    }

    // MARK: - POST /pair

    private func pair(_ body: String) -> VoiceModelsServer.Response {
        PairingExchange.response(body: Data(body.utf8), window: window, serverID: "6f1c-test") { pending in
            try self.store.create(name: pending.client, scopes: [.stt, .tts], expiresAt: nil, replacing: pending.replace)
        }
    }

    private func json(_ response: VoiceModelsServer.Response) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]) ?? [:]
    }

    func testTheRightCodeGetsItsOwnKeyWithBothScopesThatNeverExpires() throws {
        let code = try open()
        let response = pair(#"{"code":"\#(code)"}"#)
        XCTAssertEqual(response.status, 200)
        let answer = json(response)
        let secret = try XCTUnwrap(answer["key"] as? String)
        XCTAssertNotNil(APIKeySecret.keyID(in: secret), "a normal vhk_ key")
        XCTAssertEqual(answer["key_name"] as? String, "laptop")
        XCTAssertEqual(answer["scopes"] as? [String], ["stt", "tts"])
        XCTAssertEqual(answer["server_id"] as? String, "6f1c-test")
        let key = try XCTUnwrap(store.key(matching: "laptop"))
        XCTAssertEqual(key.scopes, [.stt, .tts])
        XCTAssertNil(key.expiresAt)
        XCTAssertTrue(key.matches(secret))
        XCTAssertEqual(pair(#"{"code":"\#(code)"}"#).body, PairingExchange.closedResponse.body, "once only")
        XCTAssertEqual(store.all().count, 1)
    }

    func testNoWindowAUsedOneAndAnExpiredOneAnswerTheSameBytes() throws {
        let none = pair(#"{"code":"0000-0000"}"#)
        let code = try open()
        _ = pair(#"{"code":"\#(code)"}"#)
        let used = pair(#"{"code":"\#(code)"}"#)
        let late = try open("phone")
        clock.value = clock.value.addingTimeInterval(301)
        let expired = pair(#"{"code":"\#(late)"}"#)
        for response in [none, used, expired] {
            XCTAssertEqual(response.status, 403)
            XCTAssertEqual(response.body, PairingExchange.closedResponse.body)
        }
        XCTAssertEqual(json(none)["reason"] as? String, "pairing_closed")
        XCTAssertNil(store.key(matching: "phone"), "an unused window leaves nothing behind")
    }

    func testAWrongCodeSaysHowManyTriesAreLeft() throws {
        let code = try open()
        let wrong = code == "0000-0000" ? "1111-1111" : "0000-0000"
        let response = pair(#"{"code":"\#(wrong)"}"#)
        XCTAssertEqual(response.status, 403)
        XCTAssertEqual(json(response)["reason"] as? String, "wrong_code")
        XCTAssertEqual(json(response)["tries_left"] as? Int, 4)
        XCTAssertTrue(store.all().isEmpty)
    }

    func testABadBodyIsNotATry() throws {
        let code = try open()
        for body in ["", "{}", #"{"code":5}"#, "[]", "not json", #"{"code":"\#(code)""# + String(repeating: " ", count: 1100) + "}"] {
            XCTAssertEqual(pair(body).status, 400, body)
        }
        XCTAssertEqual(pair(#"{"code":"\#(code)"}"#).status, 200, "the window is still open")
    }

    func testPairingAgainRevokesTheOldKeyInTheSameWrite() throws {
        let (old, oldSecret) = try store.create(name: "laptop", scopes: [.stt], expiresAt: nil)
        let code = try open("laptop", replace: true)
        XCTAssertEqual(store.key(matching: "laptop")?.id, old.id, "nothing changes until the code is used")
        let answer = json(pair(#"{"code":"\#(code)"}"#))
        let secret = try XCTUnwrap(answer["key"] as? String)
        let keys = store.all()
        XCTAssertEqual(keys.count, 2)
        XCTAssertNotNil(keys.first { $0.id == old.id }?.revokedAt)
        let new = try XCTUnwrap(store.key(matching: "laptop"))
        XCTAssertNotEqual(new.id, old.id)
        XCTAssertTrue(new.matches(secret))
        XCTAssertFalse(new.matches(oldSecret))
    }

    func testANameTakenSinceTheWindowOpenedIsRefusedWithTheFix() throws {
        let code = try open("laptop")
        _ = try store.create(name: "laptop", scopes: [.stt], expiresAt: nil)
        let response = pair(#"{"code":"\#(code)"}"#)
        XCTAssertEqual(response.status, 500)
        XCTAssertEqual(json(response)["error"] as? String, "pairing_failed")
        XCTAssertEqual(json(response)["hint"] as? String, "On the server run: voice-hub --yes pair laptop")
        XCTAssertFalse(window.isOpen, "the code is used up")
        XCTAssertEqual(store.all().count, 1)
    }

    // MARK: - Key store: replacing is one write

    func testReplacingKeepsBothKeysWhenTheSaveFails() throws {
        let (old, _) = try store.create(name: "laptop", scopes: [.stt, .tts], expiresAt: nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        guard !FileManager.default.isWritableFile(atPath: directory.path) else {
            throw XCTSkip("running as a user who can write anywhere")
        }
        XCTAssertThrowsError(try store.create(name: "laptop", scopes: [.stt, .tts], expiresAt: nil, replacing: true))
        XCTAssertEqual(store.all().map(\.id), [old.id])
        XCTAssertNil(store.all().first?.revokedAt, "the old key still works")
    }

    func testWithoutReplacingAPairedNameIsStillRefused() throws {
        _ = try store.create(name: "laptop", scopes: [.stt], expiresAt: nil)
        XCTAssertThrowsError(try store.create(name: "LAPTOP", scopes: [.stt], expiresAt: nil)) { error in
            XCTAssertEqual(error as? APIKeyStoreError, .duplicateName("LAPTOP"))
        }
    }

    // MARK: - Link and status

    func testLinkCarriesTheServerAndItsAddressesLocalNetworkFirst() throws {
        let server = VoiceAppState.ServerSelf(id: "6f1c", name: "speech box", platform: "linux", version: "1.6.60")
        let link = PairingLink.make(code: "K7QM-2XFD", server: server, port: 8788,
                                    addresses: [("100.64.0.5", .tailscale), ("192.0.2.10", .lan), ("fd7a:115c:" + "a1e0::5", .tailscale)])
        XCTAssertEqual(link, "voicehub://pair?code=K7QM-2XFD&id=6f1c&name=speech%20box&platform=linux&port=8788"
                       + "&a=192.0.2.10&a=100.64.0.5&a=fd7a%3A115c%3Aa1e0%3A%3A5")
        let parsed = try XCTUnwrap(URLComponents(string: link))
        XCTAssertEqual(parsed.scheme, "voicehub")
        XCTAssertEqual(parsed.host, "pair")
        XCTAssertEqual(parsed.queryItems?.filter { $0.name == "a" }.map(\.value),
                       ["192.0.2.10", "100.64.0.5", "fd7a:115c:" + "a1e0::5"])
        XCTAssertEqual(parsed.queryItems?.first { $0.name == "name" }?.value, "speech box")
    }

    func testStatusNamesTheWaitingDeviceButNeverTheCode() throws {
        let code = try open("laptop")
        let pending = try XCTUnwrap(window.pending)
        let input = VoiceAppState.NetworkStatusInput(
            enabled: true, listenerState: .ready, address: "0.0.0.0:8788", port: 8788, requireLocalKey: false,
            scope: .lanOnly, keys: [], now: clock.value, interfaceAddresses: [("192.0.2.10", .lan), ("100.64.0.5", .tailscale)],
            server: .init(id: "6f1c", name: "box", platform: "linux", version: nil), pairing: pending)
        let status = VoiceAppState.networkStatusJSON(input)
        XCTAssertEqual(status["pairing"], ["client": "laptop", "expires_at": ControlTime.string(pending.expiresAt),
                                           "replaces": false])
        XCTAssertEqual(status["lan"]?["reason"], "open", "a waiting code opens the switch with no key yet")
        XCTAssertEqual(status["tailscale"]?["reason"], "switch_off")
        var closed = input
        closed.pairing = nil
        XCTAssertEqual(VoiceAppState.networkStatusJSON(closed)["lan"]?["reason"], "no_keys")
        XCTAssertEqual(VoiceAppState.networkStatusJSON(closed)["pairing"], .null)
        let text = status.encodedString()
        XCTAssertFalse(text.contains(code.replacingOccurrences(of: "-", with: "")) || text.contains(code))

        let opened = VoiceAppState.pairingOpenedJSON(code: code, pending: pending, input: input)
        XCTAssertEqual(opened["pairing"]?["code"]?.stringValue, code)
        XCTAssertEqual(opened["pairing"]?["addresses"], [["network": "lan", "address": "192.0.2.10"]],
                       "only the networks whose switch is on")
        XCTAssertEqual(opened["pairing"]?["link"]?.stringValue?.hasPrefix("voicehub://pair?code=\(code)&id=6f1c"), true)
    }
}

private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
