import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// The Mac as a server: Settings → Local API → Add a device… (#96, E3–E4c).
final class DevicePairingTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func shown(_ client: String = "studio-mac", expiresAt: Date? = nil) -> DevicePairing.Shown {
        .init(client: client, code: "K7QM-2XFD", link: "voicehub://pair?code=K7QM-2XFD", expiresAt: expiresAt ?? start.addingTimeInterval(300))
    }

    func testTheScreenFollowsTheWindow() throws {
        var now = start
        let window = PairingWindow(now: { now }, random: { _ in Data([1, 2, 3, 4, 5, 6, 7, 8]) })
        let opened = try XCTUnwrap(window.open(client: "studio-mac", replace: false))
        // The shown expiry came through JSON: whole seconds.
        let screen = shown(expiresAt: Date(timeIntervalSince1970: opened.pending.expiresAt.timeIntervalSince1970.rounded(.down)))
        XCTAssertEqual(DevicePairing.stage(screen, status: window.status, now: now), .waiting(secondsLeft: 300))
        now = start.addingTimeInterval(48.2)
        XCTAssertEqual(DevicePairing.stage(screen, status: window.status, now: now), .waiting(secondsLeft: 252))
        _ = window.redeem(opened.code)
        XCTAssertEqual(DevicePairing.stage(screen, status: window.status, now: now), .paired)

        _ = window.open(client: "studio-mac", replace: false)
        let second = shown(expiresAt: now.addingTimeInterval(300))
        now = now.addingTimeInterval(300)
        XCTAssertEqual(DevicePairing.stage(second, status: window.status, now: now), .expired)
    }

    func testFiveWrongCodesAndAReplacedCodeEachSaySo() throws {
        let window = PairingWindow(now: { self.start }, random: { _ in Data([1, 2, 3, 4, 5, 6, 7, 8]) })
        _ = window.open(client: "studio-mac", replace: false)
        for _ in 0..<5 { _ = window.redeem("0000-0000") }
        XCTAssertEqual(DevicePairing.stage(shown(), status: window.status, now: start), .tooManyWrongCodes)

        _ = window.open(client: "phone", replace: false)
        XCTAssertEqual(DevicePairing.stage(shown(), status: window.status, now: start), .replaced,
                       "voice-hub pair for another device took its place")
        window.close()
        XCTAssertEqual(DevicePairing.stage(shown(), status: window.status, now: start), .replaced)
        XCTAssertEqual(DevicePairing.stage(shown(), status: .none, now: start.addingTimeInterval(301)), .expired)
    }

    func testTimeLeftReadsAsMinutesAndSeconds() {
        XCTAssertEqual(DevicePairing.timeLeft(300), "5:00")
        XCTAssertEqual(DevicePairing.timeLeft(252), "4:12")
        XCTAssertEqual(DevicePairing.timeLeft(9), "0:09")
        XCTAssertEqual(DevicePairing.timeLeft(-3), "0:00")
    }

    func testTheOpenedWindowIsReadFromPairingOpen() throws {
        let json: JSONValue = ["pairing": ["client": "studio-mac", "code": "K7QM-2XFD", "link": "voicehub://pair?code=K7QM-2XFD",
                                           "expires_at": ControlTime.string(start.addingTimeInterval(300)), "replaces": false]]
        XCTAssertEqual(DevicePairing.shown(from: json), shown())
        XCTAssertNil(DevicePairing.shown(from: ["pairing": ["client": "x"]]))
    }

    func testRefusalsBecomeWords() {
        XCTAssertEqual(DevicePairing.refusal(ControlError(.confirmationRequired, "x"), client: "studio-mac"),
                       .alreadyPaired("studio-mac"))
        XCTAssertEqual(DevicePairing.refusal(ControlError(.unavailable, "x"), client: "a"), .noNetwork)
        XCTAssertEqual(DevicePairing.refusal(ControlError(.invalidArgument, "x"), client: "a"), .invalidName)
        XCTAssertEqual(DevicePairing.refusal(NSError(domain: "x", code: 1), client: "a"), .failed)
        XCTAssertEqual(DevicePairing.words(.alreadyPaired("studio-mac")),
                       "studio-mac is already paired. Pair it again? Its current key stops working when the new code is used.")
    }
}
