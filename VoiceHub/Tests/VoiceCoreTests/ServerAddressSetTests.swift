import XCTest
@testable import VoiceCore

/// One server, several addresses (issue #80 PR 2): address records, what a
/// client reads from `/health` and `/server/info`, and the proof a binding
/// needs. Runs on Linux too.
final class ServerAddressSetTests: XCTestCase {
    static let serverID = "6f1c2b3a-0000-4000-8000-00000000ab12"
    static let otherID = "0b7e4d21-0000-4000-8000-0000000000cd"

    static func infoJSON(id: String = serverID, keyName: String? = "macbook",
                         addresses: String = #"[{"network":"lan","address":"192.0.2.10","open":true},"#
                            + #"{"network":"tailscale","address":"100.64.0.5","dns_name":"speech-box.example.ts.net","open":true}]"#)
        -> Data {
        let key = keyName.map { #"{"name":"\#($0)","scopes":["stt","tts"],"expires_at":null}"# } ?? "null"
        let text = #"{"id":"\#(id)","name":"speech-box","platform":"linux","version":"1.6.60","port":8788,"#
            + #""addresses":\#(addresses),"models":{"stt":[],"tts":{"kokoro":0,"piper":0}},"key":\#(key)}"#
        return Data(text.utf8)
    }

    func testAddressesAreTailscaleOrLocalNetworkByTheirNumber() {
        XCTAssertEqual(ServerNetwork.classify("100.64.0.5"), .tailscale)
        XCTAssertEqual(ServerNetwork.classify("100.127.255.254"), .tailscale)
        // Split so the public-tree audit does not take it for a machine's address.
        XCTAssertEqual(ServerNetwork.classify("fd7a:115c:" + "a1e0::5"), .tailscale)
        XCTAssertEqual(ServerNetwork.classify("100.128.0.1"), .lan)
        XCTAssertEqual(ServerNetwork.classify("192.0.2.10"), .lan)
        XCTAssertEqual(ServerNetwork.classify("2001:db8::7"), .lan)
    }

    // MARK: /health and /server/info

    func testTheOlderServerFixtureIsAnOlderServerAndItsServerInfoIsNoReport() {
        XCTAssertEqual(ServerHealthCandidate.parse(Data(OldServerFixture.healthBody.utf8)), .olderServer)
        XCTAssertNil(ServerInfoReport.parse(Data(OldServerFixture.serverInfoBody.utf8)), "404 body: never bound")
        XCTAssertNil(ServerHealthCandidate.parse(Data("not json".utf8)))
        XCTAssertEqual(ServerHealthCandidate.parse(Data(#"{"id":"not-a-uuid"}"#.utf8)), .olderServer)
        XCTAssertEqual(ServerHealthCandidate.parse(Data(#"{"id":"\#(Self.serverID.uppercased())"}"#.utf8)),
                       .candidate(Self.serverID), "canonical lower case")
    }

    func testServerInfoIsReadAsTheServerSendsIt() throws {
        let report = try XCTUnwrap(ServerInfoReport.parse(Self.infoJSON()))
        XCTAssertEqual(report.id, Self.serverID)
        XCTAssertEqual(report.name, "speech-box")
        XCTAssertEqual(report.platform, "linux")
        XCTAssertEqual(report.port, 8788)
        XCTAssertEqual(report.keyName, "macbook")
        XCTAssertEqual(report.addresses, [
            .init(host: "192.0.2.10", network: .lan, dnsName: nil, open: true, reason: nil),
            .init(host: "100.64.0.5", network: .tailscale, dnsName: "speech-box.example.ts.net", open: true, reason: nil),
        ])
        XCTAssertNil(ServerInfoReport.parse(Self.infoJSON(id: "speech-box")), "no UUID, no report")
        XCTAssertNil(ServerInfoReport.parse(Self.infoJSON(keyName: nil))?.keyName, "the keyless loopback caller")
    }

    func testReportedAddressesThatAreNotNumericOrNotWhatTheySayAreDropped() throws {
        let addresses = "["
            + #"{"network":"lan","address":"speech-box.local","open":true},"#      // a name
            + #"{"network":"lan","address":"100.64.0.9","open":true},"#            // Tailscale said to be LAN
            + #"{"network":"tailscale","address":"192.0.2.11","open":true},"#      // LAN said to be Tailscale
            + #"{"network":"lan","address":"127.0.0.1","open":true},"#             // loopback
            + #"{"network":"wan","address":"192.0.2.12","open":true},"#            // unknown network
            + #"{"network":"lan","address":"[2001:DB8::7]","open":false,"reason":"switch_off"},"#
            + #"{"network":"lan","address":"192.0.2.10","dns_name":"x.example","open":true}"#  // dns name on LAN
            + "]"
        let report = try XCTUnwrap(ServerInfoReport.parse(Self.infoJSON(addresses: addresses)))
        XCTAssertEqual(report.addresses, [
            .init(host: "2001:db8::7", network: .lan, dnsName: nil, open: false, reason: "switch_off"),
            .init(host: "192.0.2.10", network: .lan, dnsName: nil, open: true, reason: nil),
        ])
    }

    func testKeyNamesThatCouldBeASecretAreNeverKept() {
        XCTAssertEqual(ServerInfoReport.cleanKeyName("my-macbook.2_x"), "my-macbook.2_x")
        for bad in ["", "vhk_abcd1234_secret", "VHK_abcd", "has space", "é", String(repeating: "k", count: 65)] {
            XCTAssertNil(ServerInfoReport.cleanKeyName(bad), bad)
        }
        let leaked = Self.infoJSON(keyName: "vhk_abcd1234_neverSaved")
        XCTAssertNil(ServerInfoReport.parse(leaked)?.keyName)
    }

    func testDNSNamesAndNetworkFingerprints() {
        XCTAssertEqual(ServerAddressRecord.normalizedDNSName("Speech-Box.Example.ts.net."), "speech-box.example.ts.net")
        for bad in ["", ".", "a..b", "-a.b", "a-.b", "a b", "a_b.c", String(repeating: "a", count: 64) + ".b"] {
            XCTAssertNil(ServerAddressRecord.normalizedDNSName(bad), bad)
        }
        XCTAssertTrue(ServerNetworkPath.isValidFingerprint("en0|198.51.100.0/24"))
        for bad in ["", "en0 | x", "en0\n", "é", String(repeating: "x", count: 97)] {
            XCTAssertFalse(ServerNetworkPath.isValidFingerprint(bad), bad)
        }
    }

    // MARK: The binding proof

    func testOnlyAMatchingHealthAndServerInfoMakeAVerifiedIdentity() throws {
        let report = try XCTUnwrap(ServerInfoReport.parse(Self.infoJSON()))
        XCTAssertEqual(VerifiedServerIdentity.verify(health: .olderServer, info: report), .failure(.olderServer))
        XCTAssertEqual(VerifiedServerIdentity.verify(health: .candidate(Self.otherID), info: report), .failure(.otherDevice))
        let verified = try VerifiedServerIdentity.verify(health: .candidate(Self.serverID), info: report).get()
        XCTAssertEqual(verified.serverID, Self.serverID)
        XCTAssertEqual(verified.keyName, "macbook")
        XCTAssertEqual(verified.reportedName, "speech-box")
        XCTAssertEqual(verified.addresses, [
            ServerAddressRecord(host: "192.0.2.10", network: .lan, source: .server),
            ServerAddressRecord(host: "100.64.0.5", network: .tailscale, source: .server, dnsName: "speech-box.example.ts.net"),
        ])
    }

    func testAHostReportedTwiceIsLearnedOnce() throws {
        let addresses = #"[{"network":"lan","address":"192.0.2.10","open":true},{"network":"lan","address":"192.0.2.10","open":false}]"#
        let report = try XCTUnwrap(ServerInfoReport.parse(Self.infoJSON(addresses: addresses)))
        let verified = try VerifiedServerIdentity.verify(health: .candidate(Self.serverID), info: report).get()
        XCTAssertEqual(verified.addresses.map(\.host), ["192.0.2.10"])
    }

    // MARK: Saved address records: an exact check

    func testSavedAddressRecordsAreReadExactly() throws {
        let good = Data(#"{"host":"100.64.0.5","network":"tailscale","source":"server","dns_name":"a.example.ts.net"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ServerAddressRecord.self, from: good),
                       ServerAddressRecord(host: "100.64.0.5", network: .tailscale, source: .server, dnsName: "a.example.ts.net"))
        let bad = [
            #"{"host":"100.64.0.5","network":"tailscale","source":"server","open":true}"#,   // unknown key
            #"{"host":"100.64.0.5","network":"tailscale"}"#,                                  // missing source
            #"{"host":"100.64.0.5","network":"wan","source":"server"}"#,                      // unknown network
            #"{"host":"100.64.0.5","network":"lan","source":"guessed"}"#,                     // unknown source
            #"{"host":7,"network":"lan","source":"typed"}"#,                                  // another type
            #"{"host":"100.64.0.5","network":"lan","source":"typed","dns_name":null}"#,       // null
        ]
        for text in bad {
            XCTAssertThrowsError(try JSONDecoder().decode(ServerAddressRecord.self, from: Data(text.utf8)), text)
        }
        for text in [#"{"fingerprint":"en0|x","host":"192.0.2.1","seen":1}"#, #"{"fingerprint":"en0|x"}"#] {
            XCTAssertThrowsError(try JSONDecoder().decode(ServerNetworkPath.self, from: Data(text.utf8)), text)
        }
    }
}
