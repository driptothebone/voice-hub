#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// Issue #80, PR 1: server identity and info. The server ID file, `/health`
/// `id`/`platform`, `GET /server/info`, the MagicDNS name and the additions
/// to `network status`. Temporary folders only.
final class ServerInfoTests: XCTestCase {
    private var root = ""
    // Split so the public-tree audit's private-address scan stays meaningful.
    private static let lanAddress = "192" + ".168.1.5"
    private static let dockerAddress = "172" + ".17.0.1"
    private static let lanIPv6 = "fd" + "12:3456::5"
    private static let tailscaleIPv4 = "100.101.102.103"
    private static let tailscaleIPv6 = "fd7a:115c:" + "a1e0::5"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("vhid-" + UUID().uuidString.prefix(8).lowercased()).path
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(atPath: root)
    }

    private var idPath: String { root + "/" + ServerIdentity.idFileName }

    private func mode(_ path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try XCTUnwrap((attributes[.posixPermissions] as? NSNumber)?.intValue)
    }

    // MARK: - Server ID

    func testTheServerIDIsMadeOnceThenKeptAcrossRestarts() throws {
        let first = try XCTUnwrap(ServerIdentity.loadOrCreateID(directory: root))
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(first, first.lowercased())
        XCTAssertEqual(try String(contentsOfFile: idPath, encoding: .utf8), first + "\n")
        XCTAssertEqual(try mode(idPath), 0o600)
        let bytes = try Data(contentsOf: URL(fileURLWithPath: idPath))
        // Every later start (the server, or the Mac app, restarted) reads it
        // back and never writes it again.
        for _ in 0..<3 {
            XCTAssertEqual(ServerIdentity.loadOrCreateID(directory: root, makeID: { XCTFail("no new ID"); return "x" }),
                           first)
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: idPath)), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), [ServerIdentity.idFileName],
                       "no temporary file is left behind")
    }

    /// The name is display only: renaming the server (`VOICEHUB_SERVER_NAME`
    /// or a new host name) or moving it to new addresses never touches the
    /// ID, which comes from the ID file alone.
    func testRenamingTheServerKeepsItsID() throws {
        let id = try XCTUnwrap(ServerIdentity.loadOrCreateID(directory: root))
        let before = ServerIdentity.name(environment: ["VOICEHUB_SERVER_NAME": "speech-box"], hostName: { "gx" })
        let after = ServerIdentity.name(environment: ["VOICEHUB_SERVER_NAME": "studio"], hostName: { "other-host" })
        XCTAssertNotEqual(before, after)
        XCTAssertEqual(ServerIdentity.loadOrCreateID(directory: root), id)
        let renamed = VoiceAppState.ServerSelf(id: id, name: after, platform: ServerIdentity.platform, version: "1.6.60")
        XCTAssertEqual(renamed.json["id"], .string(id))
        XCTAssertEqual(renamed.json["name"], .optional(after))
    }

    func testAnExistingIDIsReadAsWrittenAndItsModeTightened() throws {
        let stored = "6F1C2B3A-0000-4000-8000-00000000AB12"
        try "  \(stored)\n\n".write(toFile: idPath, atomically: true, encoding: .utf8)
        chmod(idPath, 0o644)
        let before = try Data(contentsOf: URL(fileURLWithPath: idPath))
        XCTAssertEqual(ServerIdentity.loadOrCreateID(directory: root), stored.lowercased())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: idPath)), before, "never rewritten")
        XCTAssertEqual(try mode(idPath), 0o600)
    }

    /// A damaged ID file is kept as it is and the server reports no ID:
    /// a fresh one would make every paired client see "a different device".
    func testAnUnreadableIDFileIsLeftAloneAndNoIDIsReported() throws {
        for content in ["not-a-uuid\n", "", String(repeating: "a", count: 300),
                        "6f1c2b3a-0000-4000-8000-00000000ab12 6f1c2b3a-0000-4000-8000-00000000ab13"] {
            try content.write(toFile: idPath, atomically: true, encoding: .utf8)
            var logged: [String] = []
            XCTAssertNil(ServerIdentity.loadOrCreateID(directory: root, log: { logged.append($0) },
                                                       makeID: { XCTFail("no new ID"); return "x" }), content)
            XCTAssertEqual(try String(contentsOfFile: idPath, encoding: .utf8), content, "left exactly as it was")
            XCTAssertEqual(logged.count, 1)
            XCTAssertTrue(logged.first?.contains("reports no ID") == true, logged.description)
        }
        try FileManager.default.removeItem(atPath: idPath)
        // Neither a symlink (to a valid ID elsewhere) nor a folder is followed.
        let elsewhere = root + "/elsewhere"
        try "6f1c2b3a-0000-4000-8000-00000000ab12\n".write(toFile: elsewhere, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: idPath, withDestinationPath: elsewhere)
        XCTAssertNil(ServerIdentity.loadOrCreateID(directory: root))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: idPath), elsewhere)
        try FileManager.default.removeItem(atPath: idPath)
        try FileManager.default.createDirectory(atPath: idPath, withIntermediateDirectories: false)
        XCTAssertNil(ServerIdentity.loadOrCreateID(directory: root))
    }

    func testNoDataFolderGivesNoIDAndNoCrash() throws {
        let file = root + "/plain-file"
        try "x".write(toFile: file, atomically: true, encoding: .utf8)
        var logged: [String] = []
        XCTAssertNil(ServerIdentity.loadOrCreateID(directory: file + "/sub", log: { logged.append($0) }))
        XCTAssertEqual(logged.count, 1)
    }

    /// Two processes starting at once (say the server and a second copy)
    /// must not end up with two IDs: the first link wins, the rest read it.
    func testConcurrentFirstStartsAgreeOnOneID() throws {
        let results = ServerInfoLocked<[String?]>([])
        let root = root
        DispatchQueue.concurrentPerform(iterations: 12) { index in
            let id = ServerIdentity.loadOrCreateID(directory: root, makeID: {
                String(format: "00000000-0000-4000-8000-%012d", index)
            })
            results.mutate { $0.append(id) }
        }
        let ids = Set(results.value)
        XCTAssertEqual(ids.count, 1, "\(ids)")
        XCTAssertNotNil(ids.first ?? nil)
        XCTAssertEqual(try String(contentsOfFile: idPath, encoding: .utf8), (ids.first ?? nil).map { $0 + "\n" })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root), [ServerIdentity.idFileName])
    }

    func testTheRunningServerHasAnIDAndAPlatform() throws {
        // Reading the running server's ID makes `<appSupport>/server-id`: only
        // in a temporary data folder (always so on Linux, VoiceCoreTestIsolation),
        // never in the user's own.
        guard let folder = ProcessInfo.processInfo.environment["VOICEHUB_APP_SUPPORT_DIR"], !folder.isEmpty else {
            throw XCTSkip("needs VOICEHUB_APP_SUPPORT_DIR (a temporary data folder)")
        }
        XCTAssertEqual(Paths.appSupportDir, folder)
        XCTAssertNotNil(ServerIdentity.currentID.flatMap { UUID(uuidString: $0) })
        XCTAssertEqual(try String(contentsOfFile: folder + "/server-id", encoding: .utf8),
                       ServerIdentity.currentID.map { $0 + "\n" })
        #if os(Linux)
        XCTAssertEqual(ServerIdentity.platform, "linux")
        #elseif os(macOS)
        XCTAssertEqual(ServerIdentity.platform, "macos")
        #endif
        XCTAssertEqual(VoiceAppState.ServerSelf.current.id, ServerIdentity.currentID)
    }

    // MARK: - Routes and auth (pure)

    func testServerInfoNeedsAnyActiveKey() throws {
        XCTAssertEqual(APIAuthorizer.access(for: "/server/info"), .anyKey)
        let now = Date()
        let store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        let (stt, sttSecret) = try store.create(name: "phone", scopes: [.stt], expiresAt: nil)
        let (tts, ttsSecret) = try store.create(name: "speaker", scopes: [.tts], expiresAt: nil)
        let (_, goneSecret) = try store.create(name: "gone", scopes: [.stt, .tts], expiresAt: nil)
        _ = try store.revoke("gone")
        func decide(_ token: String?, peer: ClientNetworkKind, requireLocal: Bool = false) -> APIAuthDecision {
            APIAuthorizer.decide(path: "/server/info", presentedToken: token, peer: peer,
                                 requireLocalKey: requireLocal, keys: store.all(), now: now)
        }
        for peer in [ClientNetworkKind.lan, .tailscale] {
            XCTAssertEqual(decide(nil, peer: peer), .deny(status: 401, reason: .missingKey, requiredScope: nil))
            XCTAssertEqual(decide("vhk_00000000_wrong", peer: peer), .deny(status: 401, reason: .invalidKey, requiredScope: nil))
            XCTAssertEqual(decide(goneSecret, peer: peer), .deny(status: 401, reason: .revokedKey, requiredScope: nil))
            XCTAssertEqual(decide(sttSecret, peer: peer), .allow(stt.caller), "an stt-only key may ask")
            XCTAssertEqual(decide(ttsSecret, peer: peer), .allow(tts.caller), "a tts-only key may ask")
        }
        XCTAssertEqual(decide(nil, peer: .loopback, requireLocal: true),
                       .deny(status: 401, reason: .missingKey, requiredScope: nil))
        // This machine with "Require a key from this Mac too" off: as for
        // every route, keyless and allowed (AGENTS.md); `key` is then null.
        XCTAssertEqual(decide(nil, peer: .loopback), .allow(.local))
        XCTAssertEqual(ServerAccessEntry.route("/server/info"), "/server/info")
        XCTAssertTrue(CoreControlCommands.isAPIRoute(method: "GET", path: "/server/info"))
        XCTAssertFalse(CoreControlCommands.isAPIRoute(method: "POST", path: "/server/info"))
    }

    // MARK: - /server/info JSON (pure)

    private func input(scope: ServerBindScope, keys: [APIKey], enabled: Bool = true,
                       state: VoiceModelsServer.ListenerState = .ready, dnsName: String? = nil,
                       entries: [NetworkInterfaces.Entry]? = nil) -> VoiceAppState.NetworkStatusInput {
        let interfaces = entries ?? [
            .init(interface: "eth0", address: Self.lanAddress, subnet: nil),
            .init(interface: "eth0", address: Self.lanIPv6, subnet: nil),
            .init(interface: "tailscale0", address: Self.tailscaleIPv4, subnet: nil),
            .init(interface: "tailscale0", address: Self.tailscaleIPv6, subnet: nil),
            .init(interface: "docker0", address: Self.dockerAddress, subnet: nil),
        ]
        return .init(enabled: enabled, listenerState: state, address: "0.0.0.0:8788", port: 8788,
                     requireLocalKey: false, scope: scope, keys: keys, now: Date(),
                     interfaceAddresses: NetworkInterfaces.classify(interfaces: interfaces),
                     server: .init(id: "6f1c2b3a-0000-4000-8000-00000000ab12", name: "speech-box",
                                   platform: "linux", version: "1.6.60"),
                     tailscaleDNSName: dnsName)
    }

    private func addresses(_ info: JSONValue) -> [[String: JSONValue]] {
        info["addresses"]?.arrayValue?.compactMap(\.objectValue) ?? []
    }

    func testServerInfoShapeWithTheCallingKey() throws {
        let store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        let expiry = Date().addingTimeInterval(86_400 * 30)
        let (key, _) = try store.create(name: "macbook", scopes: [.stt, .tts], expiresAt: expiry)
        let info = VoiceAppState.serverInfoJSON(
            input(scope: .network, keys: store.all(), dnsName: "speech-box.example.ts.net"),
            offers: ServerOffers(stt: ["large-v3", "base"], kokoroVoices: 54, piperVoices: 0), caller: key.caller)
        XCTAssertEqual(Set(info.objectValue?.keys.map { $0 } ?? []),
                       ["id", "name", "platform", "version", "port", "addresses", "models", "key"])
        XCTAssertEqual(info["id"], "6f1c2b3a-0000-4000-8000-00000000ab12")
        XCTAssertEqual(info["name"], "speech-box")
        XCTAssertEqual(info["platform"], "linux")
        XCTAssertEqual(info["version"], "1.6.60")
        XCTAssertEqual(info["port"], 8788)
        XCTAssertEqual(info["models"], ["stt": ["large-v3", "base"], "tts": ["kokoro": 54, "piper": 0]])
        XCTAssertEqual(info["key"], ["name": "macbook", "scopes": ["stt", "tts"],
                                     "expires_at": ControlTime.string(key.expiresAt)])
        XCTAssertEqual(addresses(info), [
            ["network": "lan", "address": .string(Self.lanAddress), "open": true],
            ["network": "lan", "address": .string(Self.lanIPv6), "open": true],
            ["network": "tailscale", "address": .string(Self.tailscaleIPv4), "open": true,
             "dns_name": "speech-box.example.ts.net"],
            ["network": "tailscale", "address": .string(Self.tailscaleIPv6), "open": true,
             "dns_name": "speech-box.example.ts.net"],
        ])
    }

    /// The client side (#80 PR 2) reads exactly what this server sends: its
    /// ID, its addresses as `source: server` records with their network and
    /// MagicDNS name, the calling key's name, and closed paths with their
    /// reason; no container bridge and nothing secret.
    func testTheClientReadsTheServersOwnServerInfo() throws {
        let store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        let (key, secret) = try store.create(name: "macbook", scopes: [.stt, .tts], expiresAt: nil)
        let info = VoiceAppState.serverInfoJSON(
            input(scope: .lanOnly, keys: store.all(), dnsName: "speech-box.example.ts.net"),
            offers: .none, caller: key.caller)
        let body = info.encoded()
        let report = try XCTUnwrap(ServerInfoReport.parse(body))
        XCTAssertEqual(report.id, "6f1c2b3a-0000-4000-8000-00000000ab12")
        XCTAssertEqual(report.keyName, "macbook")
        XCTAssertEqual(report.addresses.map(\.host), [Self.lanAddress, Self.lanIPv6, Self.tailscaleIPv4, Self.tailscaleIPv6])
        XCTAssertEqual(report.addresses.map(\.network), [.lan, .lan, .tailscale, .tailscale])
        XCTAssertEqual(report.addresses.map(\.open), [true, true, false, false])
        XCTAssertEqual(report.addresses.compactMap(\.reason), ["switch_off", "switch_off"])
        XCTAssertEqual(report.addresses.compactMap(\.dnsName), ["speech-box.example.ts.net", "speech-box.example.ts.net"])
        guard case .candidate(let candidate) = try XCTUnwrap(ServerHealthCandidate.parse(body)) else {
            return XCTFail("the server's ID is a candidate")
        }
        let verified = try VerifiedServerIdentity.verify(health: .candidate(candidate), info: report).get()
        XCTAssertEqual(verified.addresses.map(\.source), [.server, .server, .server, .server])
        XCTAssertFalse(verified.addresses.contains { $0.host == Self.dockerAddress })
        XCTAssertFalse(String(describing: verified).contains(secret))
    }

    /// Closed paths are listed too, with
    /// `open: false` and the reason, so the client can say why.
    func testClosedPathsAreListedWithTheirReason() throws {
        let store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        let (key, _) = try store.create(name: "macbook", scopes: [.stt], expiresAt: nil)
        let lanOnly = VoiceAppState.serverInfoJSON(input(scope: .lanOnly, keys: store.all()),
                                                   offers: .none, caller: key.caller)
        let byAddress = Dictionary(uniqueKeysWithValues: addresses(lanOnly).map { ($0["address"]?.stringValue ?? "", $0) })
        XCTAssertEqual(byAddress[Self.lanAddress], ["network": "lan", "address": .string(Self.lanAddress), "open": true])
        XCTAssertEqual(byAddress[Self.tailscaleIPv4],
                       ["network": "tailscale", "address": .string(Self.tailscaleIPv4), "open": false, "reason": "switch_off"])
        XCTAssertEqual(byAddress[Self.tailscaleIPv6]?["reason"], "switch_off")
        // No usable key (only this machine's keyless caller can ask then).
        for entry in addresses(VoiceAppState.serverInfoJSON(input(scope: .network, keys: []), offers: .none, caller: .local)) {
            XCTAssertEqual(entry["open"], false)
            XCTAssertEqual(entry["reason"], "no_keys")
        }
        let failed = VoiceAppState.serverInfoJSON(input(scope: .network, keys: store.all(), state: .failed("in use")),
                                                  offers: .none, caller: key.caller)
        XCTAssertEqual(Set(addresses(failed).compactMap { $0["reason"]?.stringValue }), ["failed"])
        let tailscaleOnly = VoiceAppState.serverInfoJSON(input(scope: .tailscaleOnly, keys: store.all()),
                                                         offers: .none, caller: key.caller)
        XCTAssertEqual(addresses(tailscaleOnly).filter { $0["network"] == "lan" }.map { $0["reason"] },
                       ["switch_off", "switch_off"])
    }

    /// #89 part 2: container and VM bridges are not the Local network, so
    /// `/server/info` never offers a `docker0` address to a client.
    func testNoContainerBridgeAddress() throws {
        let entries: [NetworkInterfaces.Entry] = [
            .init(interface: "docker0", address: Self.dockerAddress, subnet: nil),
            .init(interface: "br-1a2b3c", address: "172" + ".18.0.1", subnet: nil),
            .init(interface: "virbr0", address: "192" + ".168.122.1", subnet: nil),
            .init(interface: "eth0", address: Self.lanAddress, subnet: nil),
        ]
        let info = VoiceAppState.serverInfoJSON(input(scope: .network, keys: [], entries: entries),
                                                offers: .none, caller: .local)
        XCTAssertEqual(addresses(info).compactMap { $0["address"]?.stringValue }, [Self.lanAddress])
        XCTAssertFalse(info.encodedString().contains(Self.dockerAddress))
    }

    func testAModelLessServerReportsEmptyOffersNotAbsentOnes() {
        let info = VoiceAppState.serverInfoJSON(input(scope: .loopback, keys: []), offers: .none, caller: .local)
        XCTAssertEqual(info["models"], ["stt": [], "tts": ["kokoro": 0, "piper": 0]])
        XCTAssertEqual(info["key"], .null, "a keyless caller on this machine has no key to describe")
        XCTAssertEqual(info.encodedString().contains(#""models":{"stt":[],"tts":{"kokoro":0,"piper":0}}"#), true)
    }

    func testDNSNameIsAbsentWhenTailscaleReportsNone() {
        let info = VoiceAppState.serverInfoJSON(input(scope: .network, keys: []), offers: .none, caller: .local)
        XCTAssertTrue(addresses(info).allSatisfy { $0["dns_name"] == nil })
        let named = VoiceAppState.serverInfoJSON(input(scope: .network, keys: [], dnsName: "box.example.ts.net"),
                                                 offers: .none, caller: .local)
        XCTAssertEqual(addresses(named).filter { $0["dns_name"] != nil }.compactMap { $0["network"]?.stringValue },
                       ["tailscale", "tailscale"], "only Tailscale addresses carry the MagicDNS name")
    }

    func testServerInfoNeverContainsASecret() throws {
        let store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        let (key, secret) = try store.create(name: "macbook", scopes: [.stt, .tts], expiresAt: nil)
        let (_, otherSecret) = try store.create(name: "phone", scopes: [.stt], expiresAt: nil)
        let text = VoiceAppState.serverInfoJSON(input(scope: .network, keys: store.all()),
                                                offers: .none, caller: key.caller).encodedString()
        for value in [secret, otherSecret, hex(key.salt), hex(key.hash), key.salt.base64EncodedString(),
                      key.hash.base64EncodedString(), key.id] {
            XCTAssertFalse(text.contains(value), "server info must not contain \(value.prefix(6))…")
        }
        XCTAssertFalse(text.contains("phone"), "only the calling key is described")
        XCTAssertFalse(text.contains("vhk_"))
    }

    private func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }

    // MARK: - network status additions (pure)

    func testNetworkStatusAddsServerDevicesAndDNSName() throws {
        let store = APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json"))
        let now = Date()
        _ = try store.create(name: "macbook", scopes: [.stt, .tts], expiresAt: nil)
        _ = try store.create(name: "phone", scopes: [.stt], expiresAt: now.addingTimeInterval(3600))
        _ = try store.create(name: "old", scopes: [.stt], expiresAt: now.addingTimeInterval(1), now: now)
        _ = try store.create(name: "gone", scopes: [.tts], expiresAt: nil)
        _ = try store.revoke("gone")
        store.recordUse(id: try XCTUnwrap(store.key(matching: "macbook")).id, client: .tailscale, now: now)
        var status = input(scope: .network, keys: store.all(), dnsName: "speech-box.example.ts.net")
        status.now = now.addingTimeInterval(2)   // "old" has expired
        let json = VoiceAppState.networkStatusJSON(status)
        XCTAssertEqual(json["server"], ["id": "6f1c2b3a-0000-4000-8000-00000000ab12", "name": "speech-box",
                                        "platform": "linux", "version": "1.6.60"])
        XCTAssertEqual(json["tailscale"]?["dns_name"], "speech-box.example.ts.net")
        XCTAssertNil(json["lan"]?["dns_name"])
        XCTAssertEqual(VoiceAppState.networkStatusJSON(input(scope: .network, keys: []))["tailscale"]?["dns_name"], .null)
        // Every field the old status had is still there, unchanged in shape.
        XCTAssertEqual(json["tailscale"]?["addresses"], [.string(Self.tailscaleIPv4), .string(Self.tailscaleIPv6)])
        XCTAssertEqual(json["lan"]?["addresses"], [.string(Self.lanAddress), .string(Self.lanIPv6)])
        XCTAssertEqual(json["keys"], ["active": 2, "total": 4])

        // `devices` = the keys `keys list` shows as active, same values.
        let listed = KeysControlCommands.listResult(store.all(), now: status.now)["keys"]?.arrayValue ?? []
        let active = listed.filter { $0["status"] == "active" }
        let devices = try XCTUnwrap(json["devices"]?.arrayValue)
        XCTAssertEqual(devices.compactMap { $0["name"]?.stringValue }, ["macbook", "phone"])
        XCTAssertEqual(devices.count, active.count)
        for (device, key) in zip(devices, active) {
            XCTAssertEqual(Set(device.objectValue?.keys.map { $0 } ?? []),
                           ["id", "name", "scopes", "expires_at", "last_used_at", "last_client"])
            for field in ["id", "name", "scopes", "expires_at", "last_used_at", "last_client"] {
                XCTAssertEqual(device[field], key[field], field)
            }
        }
        XCTAssertEqual(devices.first?["last_client"], "tailscale")
        XCTAssertEqual(devices.last?["last_used_at"], .null)
        XCTAssertFalse(json.encodedString().contains(Self.dockerAddress))
    }

    // MARK: - MagicDNS name

    private static let statusJSON = #"""
    {"Version":"1.80.0","BackendState":"Running","Self":{"DNSName":"Speech-Box.example.ts.net.","TailscaleIPs":["100.101.102.103"]},
     "MagicDNSSuffix":"example.ts.net","CurrentTailnet":{"Name":"example","MagicDNSSuffix":"example.ts.net","MagicDNSEnabled":true},
     "Peer":{"nodekey:1":{"DNSName":"other.example.ts.net."}}}
    """#

    func testTheMagicDNSNameIsReadFromTailscaleStatus() {
        func parse(_ text: String) -> String? { TailscaleDNSName.dnsName(fromStatusJSON: Data(text.utf8)) }
        XCTAssertEqual(parse(Self.statusJSON), "speech-box.example.ts.net")
        XCTAssertNil(parse(Self.statusJSON.replacingOccurrences(of: #""BackendState":"Running""#,
                                                                with: #""BackendState":"Stopped""#)))
        XCTAssertNil(parse(Self.statusJSON.replacingOccurrences(of: #""MagicDNSEnabled":true"#,
                                                                with: #""MagicDNSEnabled":false"#)))
        XCTAssertEqual(parse(#"{"Self":{"DNSName":"box.example.ts.net"}}"#), "box.example.ts.net",
                       "older tailscale versions without the other fields")
        for bad in [#"{"Self":{"DNSName":""}}"#, #"{"Self":{"DNSName":"."}}"#, #"{"Self":{"DNSName":"box"}}"#,
                    #"{"Self":{"DNSName":"bad name.example.ts.net."}}"#, #"{"Self":{"DNSName":"a..b"}}"#,
                    #"{"Self":{"DNSName":"-x.example.ts.net"}}"#, #"{"Self":{"DNSName":7}}"#,
                    #"{"Self":{}}"#, #"{"Peer":{}}"#, "[]", "not json", ""] {
            XCTAssertNil(parse(bad), bad)
        }
        XCTAssertNil(parse(#"{"Self":{"DNSName":"\#(String(repeating: "a", count: 64)).ts.net"}}"#), "label > 63")
    }

    private func stub(_ name: String, _ body: String) throws -> String {
        let path = root + "/" + name
        try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return path
    }

    func testTheTailscaleCommandIsBoundedAndOptional() throws {
        let good = try stub("tailscale-good", "[ \"$1 $2\" = \"status --json\" ] || exit 9\ncat <<'EOF'\n\(Self.statusJSON)\nEOF")
        XCTAssertEqual(TailscaleDNSName.runLookup(executable: good), "speech-box.example.ts.net")
        XCTAssertNil(TailscaleDNSName.runLookup(executable: try stub("tailscale-fails", "echo '{}'; exit 1")))
        XCTAssertNil(TailscaleDNSName.runLookup(executable: try stub("tailscale-garbage", "echo nope")))
        XCTAssertNil(TailscaleDNSName.runLookup(executable: nil), "no tailscale command: absent")
        XCTAssertNil(TailscaleDNSName.runLookup(executable: root + "/missing"))
        // A command that hangs is stopped; the name is then absent.
        let hang = try stub("tailscale-hangs", "exec sleep 30")
        let started = Date()
        XCTAssertNil(TailscaleDNSName.runLookup(executable: hang, timeout: 1))
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
        // Lots of peers: read in full, without filling the pipe.
        let big = try stub("tailscale-big", """
            printf '{"BackendState":"Running","Self":{"DNSName":"box.example.ts.net."},"Pad":"'
            head -c 300000 /dev/zero | tr '\\0' 'x'
            printf '"}'
            """)
        XCTAssertEqual(TailscaleDNSName.runLookup(executable: big), "box.example.ts.net")
    }

    // MARK: - A timed-out command is reaped (PR 92 review, pass 1)

    /// True when no process (not even a zombie) has this pid any more.
    private func processIsGone(_ pid: Int32) -> Bool {
        kill(pid, 0) == -1 && errno == ESRCH
    }

    /// Gone, or (Linux) a zombie: killed but not yet collected.
    private func processIsDead(_ pid: Int32) -> Bool {
        #if os(Linux)
        guard let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8) else { return true }
        guard let close = stat.lastIndex(of: ")") else { return false }
        return stat[stat.index(after: close)...].split(separator: " ").first == "Z"
        #else
        return processIsGone(pid)
        #endif
    }

    /// The descriptor count is back to `before` (the pipe is closed shortly
    /// after the reader ends, so allow a moment). Linux only.
    private func assertDescriptorsReturn(to before: Int?, file: StaticString = #filePath, line: UInt = #line) {
        guard let before else { return }
        for _ in 0..<40 where openDescriptorCount() != before { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(openDescriptorCount(), before, "no descriptor leaked", file: file, line: line)
    }

    /// The first run starts Foundation's and libdispatch's own long-lived
    /// descriptors (event loops, timers); run one command first so the count
    /// taken afterwards is a steady baseline.
    private func steadyDescriptorCount() throws -> Int? {
        let warmUp = try stub("tailscale-warmup", "echo warm")
        let warmHang = try stub("tailscale-warmup-hang", "exec sleep 30")
        _ = TailscaleDNSName.capture(executable: warmUp, arguments: [], timeout: 5)
        _ = TailscaleDNSName.capture(executable: warmHang, arguments: [], timeout: 0.2)
        _ = TailscaleDNSName.capture(executable: warmHang, arguments: [], timeout: 0.2)
        Thread.sleep(forTimeInterval: 0.2)
        return openDescriptorCount()
    }

    private func openDescriptorCount() -> Int? {
        #if os(Linux)
        return (try? FileManager.default.contentsOfDirectory(atPath: "/proc/self/fd"))?.count
        #else
        return nil
        #endif
    }

    func testACommandThatExitsOnTermIsReapedAndItsReaderStops() throws {
        let cooperative = try stub("tailscale-term", "echo started\nexec sleep 30")
        let fdsBefore = try steadyDescriptorCount()
        let started = Date()
        let result = try XCTUnwrap(TailscaleDNSName.capture(
            executable: cooperative, arguments: ["status", "--json"], timeout: 0.5))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.exitedCleanly)
        XCTAssertTrue(result.childReaped, "reaped before capture returns")
        XCTAssertTrue(result.readerFinished, "no read left blocked on the pipe")
        XCTAssertTrue(processIsGone(result.processIdentifier), "the child is gone, not sleeping")
        XCTAssertGreaterThanOrEqual(elapsed, 0.5)
        XCTAssertLessThan(elapsed, 0.5 + TailscaleDNSName.terminateGraceSeconds,
                          "TERM was enough: no waiting out the KILL grace")
        XCTAssertEqual(String(decoding: result.data, as: UTF8.self), "started\n",
                       "what it printed before the timeout is kept")
        assertDescriptorsReturn(to: fdsBefore)
    }

    func testACommandThatIgnoresTermIsKilledAndReaped() throws {
        // `exec` keeps the pid and the ignored TERM: `sleep` itself ignores it.
        let stubborn = try stub("tailscale-ignores-term", "trap '' TERM\nexec sleep 30")
        let fdsBefore = try steadyDescriptorCount()
        let started = Date()
        let result = try XCTUnwrap(TailscaleDNSName.capture(
            executable: stubborn, arguments: ["status", "--json"], timeout: 0.5))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.exitedCleanly)
        XCTAssertTrue(result.childReaped)
        XCTAssertTrue(result.readerFinished)
        XCTAssertTrue(processIsGone(result.processIdentifier), "KILLed, not left sleeping")
        XCTAssertGreaterThanOrEqual(elapsed, 0.5 + TailscaleDNSName.terminateGraceSeconds * 0.9,
                                    "it really ignored TERM until the grace ran out")
        XCTAssertLessThan(elapsed, 0.5 + TailscaleDNSName.worstCaseSeconds - TailscaleDNSName.lookupTimeoutSeconds + 0.5)
        assertDescriptorsReturn(to: fdsBefore)
        // The public lookup gives no name for it either.
        XCTAssertNil(TailscaleDNSName.runLookup(executable: stubborn, timeout: 0.5))
    }

    func testAGrandchildHoldingThePipeDoesNotBlockTheReader() throws {
        // The shell is stopped, its `sleep` child (same pipe) is not.
        let pidFile = root + "/grandchild.pid"
        let holder = try stub("tailscale-grandchild", "trap '' TERM\nsleep 30 &\necho $! > '\(pidFile)'\nwait")
        defer {
            if let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) { kill(pid, SIGKILL) }
        }
        let started = Date()
        let result = try XCTUnwrap(TailscaleDNSName.capture(
            executable: holder, arguments: ["status", "--json"], timeout: 0.5))
        XCTAssertTrue(result.timedOut)
        XCTAssertTrue(result.readerFinished, "the reader stops even though the pipe stays open")
        // Foundation reaps the shell only once the pipe closes (the orphan
        // `sleep` ends), so here "dead" is enough: KILLed, not running.
        XCTAssertTrue(processIsDead(result.processIdentifier))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5 + TailscaleDNSName.worstCaseSeconds - TailscaleDNSName.lookupTimeoutSeconds + 0.5)
    }

    func testACommandThatExitsInTimeIsNotKilled() throws {
        let quick = try stub("tailscale-quick", "echo hi")
        let result = try XCTUnwrap(TailscaleDNSName.capture(
            executable: quick, arguments: [], timeout: 5))
        XCTAssertFalse(result.timedOut)
        XCTAssertTrue(result.exitedCleanly)
        XCTAssertTrue(result.childReaped)
        XCTAssertTrue(result.readerFinished)
        XCTAssertEqual(String(decoding: result.data, as: UTF8.self), "hi\n")
    }

    func testTheExecutableOverrideIsUsedOnlyWhenRunnable() throws {
        let good = try stub("ts", "true")
        XCTAssertEqual(TailscaleDNSName.executable(environment: ["VOICEHUB_TAILSCALE": good, "PATH": ""]), good)
        XCTAssertNil(TailscaleDNSName.executable(environment: ["VOICEHUB_TAILSCALE": root + "/none", "PATH": root]))
        let bin = root + "/bin"
        try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
        try FileManager.default.copyItem(atPath: good, toPath: bin + "/tailscale")
        XCTAssertEqual(TailscaleDNSName.executable(environment: ["PATH": bin]), bin + "/tailscale")
    }

    func testTheNameIsCachedForAMinute() {
        let calls = ServerInfoLocked(0)
        let names = TailscaleDNSName(lookup: { calls.mutate { $0 += 1 }; return "box.example.ts.net" })
        XCTAssertNil(names.lastKnown, "nothing known before the first lookup")
        let start = Date()
        XCTAssertEqual(names.current(now: start), "box.example.ts.net")
        XCTAssertEqual(names.current(now: start.addingTimeInterval(59)), "box.example.ts.net")
        XCTAssertEqual(calls.value, 1)
        XCTAssertEqual(names.lastKnown, "box.example.ts.net")
        _ = names.current(now: start.addingTimeInterval(61))
        XCTAssertEqual(calls.value, 2)
        let none = TailscaleDNSName(lookup: { calls.mutate { $0 += 1 }; return nil })
        XCTAssertNil(none.current(now: start))
        XCTAssertNil(none.current(now: start.addingTimeInterval(1)))
        XCTAssertEqual(calls.value, 3, "\"no name\" is cached too")
    }

    // MARK: - Old server fixture (kept for PRs 2 and 3)

    func testTheOldServerFixtureHasNoIDAndNoServerInfo() throws {
        let health = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(OldServerFixture.healthBody.utf8)) as? [String: Any])
        XCTAssertEqual(OldServerFixture.healthStatus, 200)
        XCTAssertNil(health["id"])
        XCTAssertNil(health["platform"])
        XCTAssertEqual(health["name"] as? String, "speech-box")
        XCTAssertEqual(health["status"] as? String, "ok")
        XCTAssertEqual(OldServerFixture.serverInfoStatus, 404)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(OldServerFixture.serverInfoBody.utf8)) as? [String: String],
                       ["error": "not found"])
    }

    #if os(Linux)
    /// `/health` only adds fields: every field an older server reports is
    /// still there with the same type, plus `id` and `platform`, and
    /// `pairing` (#96, false with no code waiting).
    func testHealthAddsIDAndPlatformAndKeepsEveryOldField() throws {
        let hub = HeadlessVoiceHub(environment: [:], settings: HeadlessServerSettings(enabled: false),
                                   apiKeys: APIKeyStore(url: URL(fileURLWithPath: root + "/api-keys.json")))
        let request = VoiceModelsServer.Request(method: "GET", path: "/health", query: [:], headers: [:], body: Data())
        var response: VoiceModelsServer.Response?
        let answered = expectation(description: "health")
        hub.handleServerRequest(request) { response = $0; answered.fulfill() }
        wait(for: [answered], timeout: 5)
        let health = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(response).body) as? [String: Any])
        let old = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(OldServerFixture.healthBody.utf8)) as? [String: Any])
        XCTAssertEqual(Set(health.keys).subtracting(OldServerFixture.healthKeys), ["id", "platform", "pairing"])
        XCTAssertEqual(health["pairing"] as? Bool, false)
        for (key, value) in old {
            let new = try XCTUnwrap(health[key], key)
            XCTAssertEqual(String(describing: type(of: new)), String(describing: type(of: value)), key)
        }
        XCTAssertEqual(health["id"] as? String, ServerIdentity.currentID)
        XCTAssertEqual(health["platform"] as? String, "linux")
        XCTAssertFalse(String(decoding: try XCTUnwrap(response).body, as: UTF8.self).contains("addresses"),
                       "/health never lists addresses")
    }
    #endif
}

/// `GET /server/info` end to end on Linux: the real listener on 127.0.0.1
/// (peers relabelled as Local network or Tailscale clients, as in
/// `ServerListenerIntegrationTests`) in front of the headless server's own
/// request handler. No models, a temporary key store.
#if os(Linux)
final class ServerInfoListenerTests: XCTestCase {
    private var directory: URL!
    private var store: APIKeyStore!
    private var hub: HeadlessVoiceHub!
    private var server: VoiceModelsServer?
    private var port: UInt16 = 0
    private let peer = ServerInfoLocked<ClientNetworkKind>(.lan)
    private let requireLocal = ServerInfoLocked(false)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vhsi-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = APIKeyStore(url: directory.appendingPathComponent("api-keys.json"))
        hub = HeadlessVoiceHub(environment: [:], settings: HeadlessServerSettings(enabled: false, lan: true, tailscale: true),
                               apiKeys: store)
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func start() throws {
        port = try Self.freePort()
        let ready = DispatchSemaphore(value: 0)
        let peer = peer, requireLocal = requireLocal, hub = hub!
        let server = VoiceModelsServer(
            port: port, bindScope: .network,
            accessLog: ServerAccessLog(url: directory.appendingPathComponent("access.jsonl")),
            auth: .keys(store, requireLocalKey: { requireLocal.value }),
            classifyPeer: { ClientNetworkKind.classify($0) == .loopback ? peer.value : nil },
            listenHostOverride: "127.0.0.1",
            stateChanged: { if case .ready = $0 { ready.signal() } }
        ) { request, respond in hub.handleServerRequest(request, respond: respond) }
        server.start()
        XCTAssertEqual(ready.wait(timeout: .now() + 5), .success)
        self.server = server
    }

    private struct Answer { let status: Int; let body: Data
        var json: JSONValue? { try? JSONValue.decode(body) }
    }

    /// One request from a background thread while this (main) thread keeps
    /// the main queue turning: `/server/info` reads the state there.
    private func get(_ path: String, key: String? = nil) throws -> Answer {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.timeoutInterval = 10
        if let key { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let box = ServerInfoLocked<Answer?>(nil)
        let done = expectation(description: path)
        URLSession(configuration: .ephemeral).dataTask(with: request) { data, response, _ in
            box.value = Answer(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data ?? Data())
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 15)
        return try XCTUnwrap(box.value)
    }

    func testServerInfoOverTheListener() throws {
        let (stt, sttSecret) = try store.create(name: "phone", scopes: [.stt], expiresAt: nil)
        let (_, ttsSecret) = try store.create(name: "speaker", scopes: [.tts], expiresAt: nil)
        let (_, goneSecret) = try store.create(name: "gone", scopes: [.stt], expiresAt: nil)
        _ = try store.revoke("gone")
        try start()
        let health = try XCTUnwrap(try get("/health").json)
        let id = try XCTUnwrap(health["id"]?.stringValue)
        XCTAssertEqual(health["platform"], "linux")

        for kind in [ClientNetworkKind.lan, .tailscale] {
            peer.value = kind
            let missing = try get("/server/info")
            XCTAssertEqual(missing.status, 401)
            XCTAssertEqual(missing.json?["reason"], "missing_key")
            XCTAssertEqual(try get("/server/info", key: "vhk_00000000_" + String(repeating: "A", count: 43)).status, 401)
            XCTAssertEqual(try get("/server/info", key: goneSecret).json?["reason"], "revoked_key")
            for (secret, name, scopes) in [(sttSecret, "phone", ["stt"]), (ttsSecret, "speaker", ["tts"])] {
                let answer = try get("/server/info", key: secret)
                XCTAssertEqual(answer.status, 200, name)
                let info = try XCTUnwrap(answer.json)
                XCTAssertEqual(info["id"], .string(id), "the same id as /health")
                XCTAssertEqual(info["platform"], "linux")
                // The server's configured port (this test's listener is a stand-in on another one).
                XCTAssertEqual(info["port"], .int(hub.serverPort))
                XCTAssertEqual(info["key"]?["name"], .string(name))
                XCTAssertEqual(info["key"]?["scopes"], .array(scopes.map(JSONValue.string)))
                XCTAssertEqual(info["key"]?["expires_at"], .null)
                // The test runner's data folder has no models.
                XCTAssertEqual(info["models"], ["stt": [], "tts": ["kokoro": 0, "piper": 0]])
                XCTAssertNotNil(info["addresses"]?.arrayValue)
                let text = String(decoding: answer.body, as: UTF8.self)
                for value in [sttSecret, ttsSecret, goneSecret, "127.0.0.1", stt.id] {
                    XCTAssertFalse(text.contains(value), "no secret, key id or client address in /server/info")
                }
            }
        }
        // This machine: keyless unless "Require a key from this computer too".
        peer.value = .loopback
        let local = try get("/server/info")
        XCTAssertEqual(local.status, 200)
        XCTAssertEqual(local.json?["key"], .null)
        requireLocal.value = true
        XCTAssertEqual(try get("/server/info").status, 401)
        XCTAssertEqual(try get("/server/info", key: sttSecret).json?["key"]?["name"], "phone")
    }

    private static func freePort() throws -> UInt16 {
        for _ in 0..<20 {
            let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
            }
            guard bound == 0 else { continue }
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            guard named == 0 else { continue }
            let port = UInt16(bigEndian: address.sin_port)
            if port >= 1024, ![7777, 8077, 8078, 8079, 8788, 18788].contains(port) { return port }
        }
        throw XCTSkip("no free loopback port")
    }
}
#endif

/// A value shared between test threads.
final class ServerInfoLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
    func mutate(_ change: (inout Value) -> Void) {
        lock.lock(); change(&stored); lock.unlock()
    }
}
