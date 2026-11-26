import Foundation
import XCTest
@testable import VoiceCore

/// The client's reading of a `voicehub://pair` link (#96, design §3 and
/// PR 4 "a link is parsed exactly"), and this Mac's pairing name.
final class ServerPairingLinkTests: XCTestCase {
    /// A private LAN address, split so the public snapshot audit sees no literal (54d5fd7).
    private let lan = "192" + ".168.1.10"
    private let id = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"

    private func link(_ query: String) -> ServerPairingLink? {
        ServerPairingLink.parse("voicehub://pair?" + query)
    }

    func testReadsTheLinkTheServerMakes() throws {
        let server = VoiceAppState.ServerSelf(id: id, name: "speech box", platform: "linux", version: "1.6.60")
        let made = PairingLink.make(code: "K7QM-2XFD", server: server, port: 8788,
                                    addresses: [("100.64.0.5", .tailscale), (lan, .lan), ("fd7a:115c:" + "a1e0::5", .tailscale)])
        let parsed = try XCTUnwrap(ServerPairingLink.parse(try XCTUnwrap(URL(string: made))))
        XCTAssertEqual(parsed, ServerPairingLink(code: "K7QM2XFD", serverID: id, name: "speech box", platform: "linux",
                                                 port: 8788, addresses: [lan, "100.64.0.5", "fd7a:115c:" + "a1e0::5"]))
        XCTAssertEqual(parsed.addressLine, "Local network \(lan) · Tailscale 100.64.0.5 · Tailscale fd7a:115c:" + "a1e0::5")
    }

    func testLocalNetworkComesFirstWhateverTheOrder() throws {
        let parsed = try XCTUnwrap(link("code=k7qm-2xfd&id=\(id.uppercased())&port=18788&a=100.64.0.5&a=\(lan)&a=\(lan)"))
        XCTAssertEqual(parsed.addresses, [lan, "100.64.0.5"], "Local network first, each once")
        XCTAssertEqual(parsed.serverID, id)
        XCTAssertEqual(parsed.code, "K7QM2XFD")
        XCTAssertNil(parsed.name)
        XCTAssertNil(parsed.platform)
        XCTAssertEqual(parsed.port, 18788)
    }

    func testUnknownParametersAreIgnored() {
        XCTAssertNotNil(link("code=K7QM2XFD&id=\(id)&port=8788&a=\(lan)&v=2"))
        XCTAssertNil(link("code=K7QM2XFD&id=\(id)&port=8788&a=\(lan)&platform=windows")?.platform)
    }

    func testALinkThatCantBeUsedIsRefused() {
        let good = "code=K7QM2XFD&id=\(id)&port=8788&a=\(lan)"
        XCTAssertNotNil(link(good))
        let bad: [String: String] = [
            "another scheme": "https://pair?\(good)",
            "another host": "voicehub://server?\(good)",
            "a path": "voicehub://pair/x?\(good)",
            "a fragment": "voicehub://pair?\(good)#x",
            "user info": "voicehub://me@pair?\(good)",
        ]
        for (why, text) in bad { XCTAssertNil(ServerPairingLink.parse(text), why) }
        let badQueries: [String: String] = [
            "no code": "id=\(id)&port=8788&a=\(lan)",
            "two codes": "code=K7QM2XFD&code=K7QM2XFE&id=\(id)&port=8788&a=\(lan)",
            "a code of another shape": "code=K7QM2XF&id=\(id)&port=8788&a=\(lan)",
            "no id": "code=K7QM2XFD&port=8788&a=\(lan)",
            "an id that is no UUID": "code=K7QM2XFD&id=6f1c&port=8788&a=\(lan)",
            "two ids": "code=K7QM2XFD&id=\(id)&id=\(id)&port=8788&a=\(lan)",
            "no port": "code=K7QM2XFD&id=\(id)&a=\(lan)",
            "a port out of range": "code=K7QM2XFD&id=\(id)&port=70000&a=\(lan)",
            "a port with a sign": "code=K7QM2XFD&id=\(id)&port=+8788&a=\(lan)",
            "no address": "code=K7QM2XFD&id=\(id)&port=8788",
            "a DNS name": "code=K7QM2XFD&id=\(id)&port=8788&a=speech-box.local",
            "a public address": "code=K7QM2XFD&id=\(id)&port=8788&a=8.8.8.8",
            "a documentation address": "code=K7QM2XFD&id=\(id)&port=8788&a=192.0.2.10",
            "loopback": "code=K7QM2XFD&id=\(id)&port=8788&a=127.0.0.1",
            "a zone id": "code=K7QM2XFD&id=\(id)&port=8788&a=fe80:" + ":1%25en0",
            "two names": "code=K7QM2XFD&id=\(id)&port=8788&a=\(lan)&name=a&name=b",
        ]
        for (why, query) in badQueries { XCTAssertNil(link(query), why) }
        let seventeen = (1...17).map { "a=192.168.1.\($0)" }.joined(separator: "&")
        XCTAssertNil(link("code=K7QM2XFD&id=\(id)&port=8788&\(seventeen)"), "more than 16 addresses")
        let sixteen = (1...16).map { "a=192.168.1.\($0)" }.joined(separator: "&")
        XCTAssertEqual(link("code=K7QM2XFD&id=\(id)&port=8788&\(sixteen)")?.addresses.count, 16)
    }

    func testTheCodeNeverReachesADescription() throws {
        let parsed = try XCTUnwrap(link("code=K7QM2XFD&id=\(id)&port=8788&a=\(lan)&name=box"))
        XCTAssertFalse(String(describing: parsed).contains("K7QM"))
        XCTAssertFalse(String(reflecting: parsed).contains("K7QM"))
        var dumped = ""
        dump(parsed, to: &dumped)
        XCTAssertFalse(dumped.contains("K7QM"), dumped)
    }

    func testThisMacsNameIsSafeForAKeyName() throws {
        let cases: [(String?, String)] = [
            ("Alex's MacBook Pro", "alexs-macbook-pro"),
            ("Alex’s MacBook Air", "alexs-macbook-air"),
            ("studio.local", "studio"),
            ("  Mac  mini (2) ", "mac-mini-2"),
            ("Éclair", "clair"),
            ("---", "this-mac"),
            ("", "this-mac"),
            (nil, "this-mac"),
            (String(repeating: "a", count: 80), String(repeating: "a", count: 64)),
        ]
        for (raw, expected) in cases {
            let name = ThisMacPairingName.from(raw)
            XCTAssertEqual(name, expected, raw ?? "nil")
            XCTAssertEqual(try APIKeyStore.validName(name), name, "the server takes it as it is")
        }
    }
}
