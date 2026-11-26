#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import VoiceHubControl
import XCTest
@testable import VoiceCore

/// The REAL listener (`VoiceModelsServer` on Network.framework) driven over TCP
/// on 127.0.0.1 with an ephemeral port and a stub handler: no models, no
/// network beyond loopback, no shared state. `classifyPeer` makes the same
/// loopback connection look like a Local network or Tailscale client, so every
/// auth path is exercised end to end, including the access log.
final class ServerListenerIntegrationTests: XCTestCase {
    private var directory: URL!
    private var store: APIKeyStore!
    private var accessLog: ServerAccessLog!
    private var server: VoiceModelsServer?
    private var port: UInt16 = 0
    private let peer = Box<ClientNetworkKind?>(.loopback)
    private let requireLocal = Box(false)
    private let seen = Box<[VoiceModelsServer.Request]>([])
    private let jobs = JobManager(caps: [.whisper: 1, .kokoro: 1])
    /// #96: closed unless a test opens it.
    private let pairing = PairingWindow()
    /// `POST /stt?hold=1` parks its reply here until the test sends it.
    private let held = Box<((VoiceModelsServer.Response) -> Void)?>(nil)
    private let holding = DispatchSemaphore(value: 0)
    // Split so the public-tree audit's private-address scan stays meaningful.
    private static let lanAddress = "192" + ".168.1.5"
    private static let otherLANAddress = "10" + ".0.0.2"
    private static let tailscaleIPv6 = "fd7a:115c:" + "a1e0::5"
    private static let riff = Data("RIFF".utf8) + Data([0x24, 0, 0, 0]) + Data("WAVEfmt ".utf8) + Data(repeating: 0, count: 28)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("vhs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = APIKeyStore(url: directory.appendingPathComponent("api-keys.json"))
        accessLog = ServerAccessLog(url: directory.appendingPathComponent("server-access.jsonl"))
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        accessLog?.flush()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - Same Mac

    func testSameMacDefaultNeedsNoKey() throws {
        try startServer(scope: .loopback)
        XCTAssertEqual(server?.boundScope, .loopback)
        let health = request("GET", "/health")
        XCTAssertEqual(health.status, 200)
        XCTAssertEqual(request("GET", "/voices").status, 200)
        XCTAssertEqual(request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav").status, 200)
        XCTAssertEqual(seen.value.last?.caller, .local)
        let log = entries()
        XCTAssertEqual(log.map(\.auth), ["open", "local", "local"])
        XCTAssertEqual(log.map(\.keyName), [nil, nil, nil])
        XCTAssertEqual(log.map(\.networkKind), ["loopback", "loopback", "loopback"])
    }

    /// Same-Mac OpenAI-style clients always send some API key; with no key
    /// required on this Mac, a placeholder, a revoked key or a key without the
    /// route's scope must not turn a request that needs no key into a 401.
    /// A valid key does not change the caller either (still .local); the
    /// access log names any active key, and its last use is noted.
    func testSameMacPlaceholderKeyNeverRefusesAKeylessRequest() throws {
        let (_, ttsSecret) = try store.create(name: "phone", scopes: [.tts], expiresAt: nil)
        let (_, goneSecret) = try store.create(name: "gone", scopes: [.stt], expiresAt: nil)
        let (_, sttSecret) = try store.create(name: "script", scopes: [.stt], expiresAt: nil)
        _ = try store.revoke("gone")
        try startServer(scope: .loopback)
        for bearer in ["sk-placeholder", ttsSecret, goneSecret, sttSecret] {
            let response = request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav",
                                   headers: ["Authorization": "Bearer \(bearer)"])
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(seen.value.last?.caller, .local)
        }
        let log = entries()
        XCTAssertEqual(log.map(\.auth), ["local", "local", "local", "local"])
        XCTAssertEqual(log.map(\.keyName), [nil, "phone", nil, "script"])
        XCTAssertEqual(store.key(matching: "script")?.lastClient, "loopback")
        XCTAssertEqual(store.key(matching: "phone")?.lastClient, "loopback")
        XCTAssertNil(store.key(matching: "gone")?.lastUsedAt, "a revoked key is never marked used")
        let text = try String(contentsOf: accessLog.url)
        for secret in [ttsSecret, goneSecret, sttSecret] {
            XCTAssertFalse(text.contains(secret), "the access log must never hold a presented key")
        }
    }

    /// A same-Mac script whose key lacks the route's scope submits an async
    /// job and polls it with the same headers: the job is its own (no owner,
    /// .local both times), so the poll answers instead of 404 unknown job.
    func testSameMacKeyWithoutTheScopeCanPollItsOwnJob() throws {
        let (_, ttsSecret) = try store.create(name: "phone", scopes: [.tts], expiresAt: nil)
        try startServer(scope: .loopback)
        let headers = ["Authorization": "Bearer \(ttsSecret)"]
        let submitted = request("POST", "/stt?async=1", body: Data("audio".utf8), contentType: "audio/wav",
                                headers: headers)
        XCTAssertEqual(submitted.status, 202)
        let id = try XCTUnwrap(submitted.json?["id"] as? String)
        XCTAssertNil(jobs.snapshot(id: id)?.owner)
        let deadline = Date().addingTimeInterval(3)
        while jobs.snapshot(id: id)?.state != .done, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        let polled = request("GET", "/jobs/\(id)", headers: headers)
        XCTAssertEqual(polled.status, 200)
        XCTAssertEqual(polled.json?["state"] as? String, "done")
        XCTAssertEqual(request("GET", "/jobs/\(id)/result", headers: headers).status, 200)
        XCTAssertEqual(seen.value.last?.caller, .local)
        XCTAssertEqual(entries().map(\.keyName), ["phone", "phone", "phone"])
    }

    func testRequireAKeyFromThisMacToo() throws {
        let (_, secret) = try store.create(name: "local-script", scopes: [.stt], expiresAt: nil)
        requireLocal.value = true
        try startServer(scope: .loopback)
        let refused = request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav")
        XCTAssertEqual(refused.status, 401)
        XCTAssertEqual(refused.json as? [String: String], ["error": "unauthorized", "reason": "missing_key"])
        XCTAssertEqual(request("GET", "/health").status, 200, "/health stays open")
        let allowed = request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav",
                              headers: ["Authorization": "Bearer \(secret)"])
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(seen.value.last?.caller.keyName, "local-script")
        // Turning the option off applies to the next request, without a rebind;
        // the key then only names the caller in the log.
        requireLocal.value = false
        XCTAssertEqual(request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav").status, 200)
        XCTAssertEqual(request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav",
                               headers: ["Authorization": "Bearer \(secret)"]).status, 200)
        XCTAssertEqual(seen.value.last?.caller, .local)
        let log = entries()
        XCTAssertEqual(log.map(\.auth), ["missing_key", "open", "key", "local", "local"])
        XCTAssertEqual(log.map(\.keyName), [nil, nil, "local-script", nil, "local-script"])
    }

    // MARK: - Other devices

    func testEveryKeyPathFromAnotherDevice() throws {
        let now = Date()
        let (pi, piSecret) = try store.create(name: "desk-pi", scopes: [.stt], expiresAt: nil)
        let (_, phoneSecret) = try store.create(name: "phone", scopes: [.tts], expiresAt: nil)
        let (_, oldSecret) = try store.create(name: "old", scopes: [.stt], expiresAt: now.addingTimeInterval(1), now: now)
        let (_, goneSecret) = try store.create(name: "gone", scopes: [.stt], expiresAt: nil)
        _ = try store.revoke("gone")
        try startServer(scope: .network)
        XCTAssertEqual(server?.boundScope, .network)
        Thread.sleep(forTimeInterval: 1.1)   // let "old" expire
        let audio = Data("audio".utf8)
        for kind in [ClientNetworkKind.tailscale, .lan] {
            peer.value = kind
            func stt(_ headers: [String: String]) -> RawResponse {
                request("POST", "/stt", body: audio, contentType: "audio/ogg", headers: headers)
            }
            XCTAssertEqual(stt([:]).reason, "missing_key")
            XCTAssertEqual(stt([:]).status, 401)
            XCTAssertEqual(stt(["Authorization": "Bearer wrong"]).reason, "invalid_key")
            XCTAssertEqual(stt(["Authorization": "Bearer \(oldSecret)"]).reason, "expired_key")
            XCTAssertEqual(stt(["Authorization": "Bearer \(goneSecret)"]).reason, "revoked_key")
            let scope = stt(["Authorization": "Bearer \(phoneSecret)"])
            XCTAssertEqual(scope.status, 403)
            XCTAssertEqual(scope.json as? [String: String],
                           ["error": "forbidden", "reason": "missing_scope", "required_scope": "stt"])
            let ok = stt(["Authorization": "Bearer \(piSecret)"])
            XCTAssertEqual(ok.status, 200)
            XCTAssertEqual(ok.json?["text"] as? String, "hello from the stub")
            XCTAssertEqual(seen.value.last?.caller, pi.caller)
            XCTAssertEqual(stt(["X-Voice-Hub-Token": piSecret]).status, 200)
            // A placeholder Bearer does not hide the real key in the other header.
            XCTAssertEqual(stt(["Authorization": "Bearer sk-placeholder", "X-Voice-Hub-Token": piSecret]).status, 200)
            XCTAssertEqual(request("GET", "/health").status, 200)
        }
        XCTAssertEqual(store.key(matching: "desk-pi")?.lastClient, "lan")
        let log = entries()
        XCTAssertEqual(log.filter { $0.auth == "key" }.map(\.keyName), Array(repeating: "desk-pi", count: 6))
        XCTAssertEqual(Set(log.compactMap(\.auth)),
                       ["missing_key", "invalid_key", "expired_key", "revoked_key", "missing_scope", "key", "open"])
        // A refused key that matched is logged by name (which device still uses
        // it); a missing or unknown key has none.
        for (auth, name) in [("revoked_key", "gone"), ("expired_key", "old"), ("missing_scope", "phone")] {
            XCTAssertEqual(log.filter { $0.auth == auth }.map(\.keyName), [name, name], auth)
        }
        XCTAssertTrue(log.filter { ["missing_key", "invalid_key", "open"].contains($0.auth) }.allSatisfy { $0.keyName == nil })
        let text = try String(contentsOf: accessLog.url)
        for secret in [piSecret, phoneSecret, oldSecret, goneSecret, "wrong"] {
            XCTAssertFalse(text.contains(secret), "the access log must never hold a presented key")
        }
        XCTAssertFalse(text.contains("Bearer"))
    }

    func testRemoteSwitchStaysClosedWithoutAUsableKey() throws {
        try startServer(scope: .lanOnly)
        XCTAssertEqual(server?.boundScope, .loopback, "no key: the switch is on but the listener stays on this Mac")
        peer.value = .lan
        XCTAssertNil(request("GET", "/health").status, "refused before any HTTP is read")
        // The Tailscale switch itself is off: told so at once (#89).
        peer.value = .tailscale
        XCTAssertEqual(request("GET", "/health").json as? [String: String], Self.closed("tailscale"))
        peer.value = .loopback
        XCTAssertEqual(request("GET", "/health").status, 200)

        // The first usable key opens the switched-on network at once (the app
        // also rebinds within a second); the Tailscale switch stays off.
        let (_, secret) = try store.create(name: "laptop", scopes: [.tts], expiresAt: nil)
        peer.value = .lan
        XCTAssertEqual(request("GET", "/voices").status, 401)
        XCTAssertEqual(request("GET", "/voices", headers: ["Authorization": "Bearer \(secret)"]).status, 200)
        peer.value = .tailscale
        XCTAssertEqual(request("GET", "/voices", headers: ["Authorization": "Bearer \(secret)"]).status, 403)

        // Revoking the last key closes it again.
        _ = try store.revoke("laptop")
        peer.value = .lan
        XCTAssertNil(request("GET", "/voices", headers: ["Authorization": "Bearer \(secret)"]).status)
        XCTAssertEqual(entries().map(\.auth),
                       ["no_remote_key", "refused_network", "open", "missing_key", "key", "refused_network", "no_remote_key"])

        // A listener started while a key exists binds for the switches.
        _ = try store.create(name: "laptop2", scopes: [.tts], expiresAt: nil)
        let second = VoiceModelsServer(port: try Self.freePort(), bindScope: .lanOnly, accessLog: accessLog,
                                       auth: .keys(store, requireLocalKey: { false }),
                                       listenHostOverride: "127.0.0.1") { _, respond in respond(.json([:])) }
        second.start()
        defer { second.stop() }
        XCTAssertEqual(second.boundScope, .lanOnly)
    }

    // MARK: - Pairing code (#96)

    /// A new server has no key, so its switched-on network is closed. A
    /// waiting code opens it for `/health` and `POST /pair` only; the code
    /// works once, and the device's key then keeps it open.
    func testAWaitingCodeOpensTheNetworkForPairingOnly() throws {
        try startServer(scope: .lanOnly)
        peer.value = .lan
        XCTAssertNil(request("GET", "/health").status, "no key, no code: refused before any HTTP")

        let code = try XCTUnwrap(pairing.open(client: "laptop", replace: false)).code
        XCTAssertEqual(request("GET", "/health").status, 200)
        XCTAssertEqual(request("GET", "/voices").reason, "missing_key", "every other route still needs a key")
        XCTAssertEqual(request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav").status, 401)
        let wrong = code.hasPrefix("0") ? "1111-1111" : "0000-0000"
        let refused = request("POST", "/pair", body: Data(#"{"code":"\#(wrong)"}"#.utf8), contentType: "application/json")
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(refused.reason, "wrong_code")
        XCTAssertEqual(refused.json?["tries_left"] as? Int, 4)

        let paired = request("POST", "/pair", body: Data(#"{"code":"\#(code)"}"#.utf8), contentType: "application/json")
        XCTAssertEqual(paired.status, 200)
        let secret = try XCTUnwrap(paired.json?["key"] as? String)
        XCTAssertEqual(paired.json?["key_name"] as? String, "laptop")
        XCTAssertFalse(pairing.isOpen)
        XCTAssertEqual(request("GET", "/voices", headers: ["Authorization": "Bearer \(secret)"]).status, 200,
                       "the new key works at once, over the same network")
        let again = request("POST", "/pair", body: Data(#"{"code":"\#(code)"}"#.utf8), contentType: "application/json")
        XCTAssertEqual(again.body, PairingExchange.closedResponse.body)

        let log = try String(contentsOf: accessLog.url)
        XCTAssertFalse(log.contains(secret), "the access log never holds the new key")
        XCTAssertFalse(log.contains(code) || log.contains(code.replacingOccurrences(of: "-", with: "")),
                       "nor the code")
        XCTAssertEqual(entries().filter { $0.route == "/pair" }.map(\.auth), ["open", "open", "open"])
    }

    func testACodeThatEndsUnusedClosesTheNetworkAgain() throws {
        try startServer(scope: .lanOnly)
        peer.value = .lan
        _ = try XCTUnwrap(pairing.open(client: "laptop", replace: false))
        XCTAssertEqual(request("GET", "/health").status, 200)
        pairing.close()
        XCTAssertNil(request("GET", "/health").status, "no key and no code: closed at the next connection")
        XCTAssertTrue(store.all().isEmpty, "an unused code leaves nothing behind")
    }

    /// With no code waiting, `POST /pair` is answered from the headers: the
    /// body is never read, and the answer is the same bytes as a used code.
    func testPairWithoutAWindowIsAnsweredBeforeTheBodyIsRead() throws {
        _ = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        try startServer(scope: .lanOnly)
        peer.value = .lan
        let head = "POST /pair HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: application/json\r\n"
            + "Content-Length: 100\r\nConnection: close\r\n\r\n"
        let started = Date()
        let response = send(Data(head.utf8))
        XCTAssertLessThan(Date().timeIntervalSince(started), VoiceModelsServer.requestBodyProgressTimeoutSeconds)
        XCTAssertEqual(response.status, 403)
        XCTAssertEqual(response.body, PairingExchange.closedResponse.body)
        XCTAssertFalse(seen.value.contains { $0.path == "/pair" }, "nothing reached the handler")
        let big = request("POST", "/pair", body: Data(repeating: 0x20, count: 2000), contentType: "application/json")
        XCTAssertEqual(big.status, 413, "a body over 1 KB is refused")
    }

    // MARK: - Closed networks (#89)

    private static func closed(_ network: String) -> [String: String] {
        ["error": "network_closed", "network": network, "hint": "On the server run: voice-hub --yes network \(network) on"]
    }

    /// A Local network client while only Tailscale is on: a `403
    /// network_closed` within a second on every route, whatever key it sends
    /// (the same bytes for a valid, a wrong and no key: a closed network never
    /// says whether a key is good). Nothing reaches the handler.
    func testClosedLANAnswersAtOnceWithNetworkClosed() throws {
        let (_, secret) = try store.create(name: "laptop", scopes: [.stt, .tts], expiresAt: nil)
        try startServer(scope: .tailscaleOnly)
        XCTAssertEqual(server?.boundScope, .tailscaleOnly)
        peer.value = .lan
        var bodies = Set<Data>()
        // 12 requests: under the burst bound (`testClosedNetworkAnswersAreBounded`).
        for headers in [[:], ["Authorization": "Bearer \(secret)"], ["X-Voice-Hub-Token": "wrong"]] {
            for (method, path) in [("GET", "/health"), ("GET", "/voices"), ("POST", "/stt"), ("POST", "/v1/audio/speech")] {
                let started = Date()
                let response = request(method, path, body: Data("audio".utf8), contentType: "audio/wav", headers: headers)
                XCTAssertLessThan(Date().timeIntervalSince(started), 1, "\(method) \(path) answered at once")
                XCTAssertEqual(response.status, 403, "\(method) \(path)")
                XCTAssertEqual(response.headers["content-type"], "application/json")
                XCTAssertEqual(response.json as? [String: String], Self.closed("lan"), "\(method) \(path)")
                bodies.insert(response.body)
            }
        }
        XCTAssertEqual(bodies.count, 1, "the answer never depends on the key")
        XCTAssertTrue(seen.value.isEmpty, "a closed network never reaches the handler")
        XCTAssertNil(store.key(matching: "laptop")?.lastUsedAt, "a closed network never checks the key")
        let log = entries()
        XCTAssertEqual(log.count, 12)
        XCTAssertTrue(log.allSatisfy { $0.auth == "refused_network" && $0.status == 403 && $0.networkKind == "lan" })
        XCTAssertTrue(log.allSatisfy { $0.keyName == nil })
        // This machine and the open network are unchanged.
        peer.value = .loopback
        XCTAssertEqual(request("GET", "/health").status, 200)
        peer.value = .tailscale
        XCTAssertEqual(request("GET", "/voices", headers: ["Authorization": "Bearer \(secret)"]).status, 200)
        XCTAssertEqual(request("GET", "/voices").status, 401)
    }

    /// The same for a Tailscale client while only the Local network is on;
    /// the Local network itself serves as before.
    func testClosedTailscaleAnswersAtOnceAndOpenLANServes() throws {
        let (_, secret) = try store.create(name: "phone", scopes: [.stt], expiresAt: nil)
        try startServer(scope: .lanOnly)
        peer.value = .tailscale
        let started = Date()
        let refused = request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav",
                              headers: ["Authorization": "Bearer \(secret)"])
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(refused.json as? [String: String], Self.closed("tailscale"))
        XCTAssertTrue(seen.value.isEmpty)

        peer.value = .lan
        let served = request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav",
                             headers: ["Authorization": "Bearer \(secret)"])
        XCTAssertEqual(served.status, 200)
        XCTAssertEqual(served.json?["text"] as? String, "hello from the stub")
        XCTAssertEqual(request("GET", "/health").status, 200)
        XCTAssertEqual(request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav").reason, "missing_key")
        XCTAssertEqual(entries().map(\.auth), ["refused_network", "key", "open", "missing_key"])
        XCTAssertEqual(entries().first?.networkKind, "tailscale")
    }

    /// A closed network answers from the accept alone: an announced upload is
    /// never waited for, and a peer that sends nothing still gets the answer.
    func testClosedNetworkAnswersWithoutReadingTheRequest() throws {
        _ = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        try startServer(scope: .tailscaleOnly)
        peer.value = .lan
        let head = "POST /stt HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: audio/wav\r\n"
            + "Content-Length: 100000000\r\nConnection: close\r\n\r\n"
        let started = Date()
        let announced = send(Data(head.utf8))
        XCTAssertEqual(announced.status, 403)
        XCTAssertEqual(announced.json as? [String: String], Self.closed("lan"))
        let silent = send(Data(), halfClose: true)
        XCTAssertEqual(silent.status, 403)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        XCTAssertTrue(seen.value.isEmpty)
    }

    /// Unknown sources (public addresses, container bridges) and a
    /// switched-on network without a key are still closed without an answer;
    /// only a network whose own switch is off is named.
    func testOnlyASwitchedOffNetworkIsNamed() throws {
        _ = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        try startServer(scope: .tailscaleOnly)
        peer.value = nil
        XCTAssertNil(request("GET", "/health").status, "unknown source: no answer")
        XCTAssertEqual(entries().last?.auth, "refused_network")
        _ = try store.revoke("pi")
        peer.value = .tailscale
        XCTAssertNil(request("GET", "/health").status, "switch on, no key: no answer, as before")
        XCTAssertEqual(entries().last?.auth, "no_remote_key")
        peer.value = .lan
        XCTAssertEqual(request("GET", "/health").json as? [String: String], Self.closed("lan"),
                       "the LAN switch is off whether or not a key exists")
    }

    /// At most 16 answers are held at a time; a burst beyond that is closed
    /// bare (as before #89), and this machine is never affected.
    func testClosedNetworkAnswersAreBounded() throws {
        _ = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        try startServer(scope: .tailscaleOnly)
        peer.value = .lan
        let statuses = (0..<(VoiceModelsServer.maximumClosedNetworkAnswers + 2)).map { _ in request("GET", "/health").status }
        XCTAssertEqual(Array(statuses.prefix(VoiceModelsServer.maximumClosedNetworkAnswers)),
                       Array(repeating: 403, count: VoiceModelsServer.maximumClosedNetworkAnswers))
        XCTAssertEqual(Array(statuses.suffix(2)), [nil, nil])
        peer.value = .loopback
        XCTAssertEqual(request("GET", "/health").status, 200)
        XCTAssertEqual(entries().filter { $0.auth == "refused_network" }.count,
                       VoiceModelsServer.maximumClosedNetworkAnswers + 2)
    }

    /// End to end with the app's own peer classifier (no relabelling) on this
    /// machine's real addresses, each listener bound to one address only:
    /// with only the Local network on, a real LAN address is served, a real
    /// Tailscale address gets `403 network_closed`, and the listener's default
    /// classifier does not count a container on a bridge (`docker0`) as a LAN
    /// client. (A container cannot be faked from the host itself: Docker's
    /// MASQUERADE rule rewrites host traffic sent from the bridge address to
    /// the LAN source, measured on a Linux host.) Parts whose interface this
    /// machine lacks are skipped. Linux only: container bridges are a Linux
    /// server's, and on a Mac binding its own LAN address from a test runner
    /// can raise the Local Network prompt.
    func testRealAddressesWithTheDefaultClassifier() throws {
        #if !os(Linux)
        throw XCTSkip("Linux speech server only")
        #else
        _ = try store.create(name: "laptop", scopes: [.stt], expiresAt: nil)
        let interfaces = NetworkInterfaces.entries().filter { !$0.address.contains(":") }
        let bridge = interfaces.first { ContainerBridges.isContainerBridge($0.interface) && ClientNetworkKind.classify($0.address) == .lan }
        let lan = interfaces.first { !ContainerBridges.isContainerBridge($0.interface) && ClientNetworkKind.classify($0.address) == .lan }
        let tailnet = interfaces.first { ClientNetworkKind.classify($0.address) == .tailscale }
        guard bridge != nil || lan != nil || tailnet != nil else { throw XCTSkip("no LAN, Tailscale or bridge IPv4 address") }
        func health(on address: String) throws -> RawResponse {
            port = try Self.freePort()
            let ready = DispatchSemaphore(value: 0)
            let server = VoiceModelsServer(port: port, bindScope: .lanOnly, accessLog: accessLog,
                                           auth: .keys(store, requireLocalKey: { false }),
                                           listenHostOverride: address,
                                           stateChanged: { if case .ready = $0 { ready.signal() } }) { _, respond in
                respond(.json(["status": "ok"]))
            }
            server.start()
            defer { server.stop() }
            XCTAssertEqual(ready.wait(timeout: .now() + 5), .success, "listener on \(address)")
            let head = "GET /health HTTP/1.1\r\nHost: \(address):\(port)\r\nConnection: close\r\n\r\n"
            // The caller's own address is the interface's.
            let response = send(Data(head.utf8), to: address, from: address)
            XCTAssertNil(response.headers["x-test"], "client bound to \(address)")
            return response
        }
        if let lan {
            XCTAssertEqual(try health(on: lan.address).status, 200, "\(lan.interface) is the Local network")
        }
        if let tailnet {
            XCTAssertEqual(try health(on: tailnet.address).json as? [String: String], Self.closed("tailscale"),
                           "\(tailnet.interface): Tailscale switch off")
        }
        if let bridge, let subnet = bridge.subnet {
            // A container's address: the bridge's own with the last byte moved.
            var bytes = subnet.address
            bytes[3] = bytes[3] == 2 ? 3 : 2
            let container = bytes.map(String.init).joined(separator: ".")
            XCTAssertTrue(subnet.contains(bytes))
            XCTAssertEqual(ClientNetworkKind.classify(container), .lan, "a private address by range alone")
            XCTAssertNil(VoiceModelsServer.defaultClassifyPeer(container), "\(bridge.interface) peers are not LAN clients")
        }
        #endif
    }

    func testRemoteRequestIsRecheckedAfterTheLastKeyGoes() throws {
        // Usable for the listener start and the accept, gone by the time the
        // request head arrives: the key was revoked mid-connection.
        let calls = Box(0)
        let auth = ServerAuthContext(
            hasUsableRemoteKey: { calls.mutate { $0 += 1; return $0 <= 2 } },
            requireLocalKey: { false },
            decide: { _, _, _ in .allow(.local) })
        try startServer(scope: .network, auth: auth)
        peer.value = .tailscale
        let refused = request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav")
        XCTAssertEqual(refused.status, 403)
        XCTAssertEqual(refused.json as? [String: String], ["error": "remote access requires an API key"])
        XCTAssertEqual(entries().last?.auth, "no_remote_key")
        XCTAssertTrue(seen.value.isEmpty)
    }

    /// A rebind cancels every open connection. When the last key goes
    /// (revoked, or expired with nobody watching) the move back to this Mac
    /// waits until no request is in progress, so a long same-Mac transcription
    /// such as a Hermes voice note keeps its reply; other devices are refused
    /// meanwhile by the live checks. A first key opens at once.
    func testClosingRebindWaitsForTheRequestsInProgress() throws {
        let (_, secret) = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        try startServer(scope: .lanOnly)
        let server = try XCTUnwrap(self.server)
        XCTAssertEqual(server.boundScope, .lanOnly)
        XCTAssertEqual(server.requestsInFlight, 0)
        let response = Box<RawResponse?>(nil)
        let answered = expectation(description: "held request answered")
        DispatchQueue.global().async {
            response.value = self.request("POST", "/stt?hold=1", body: Data("audio".utf8), contentType: "audio/wav")
            answered.fulfill()
        }
        XCTAssertEqual(holding.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(server.requestsInFlight, 1)

        // The last key goes: the listener should close, but not mid-request...
        _ = try store.revoke("pi")
        let effective = ServerBindScope.lanOnly.effective(hasUsableRemoteKey: store.hasUsableRemoteKey())
        XCTAssertEqual(effective, .loopback)
        XCTAssertFalse(VoiceAppState.keyRebindIsDue(bound: server.boundScope, effective: effective,
                                                    requestsInFlight: server.requestsInFlight))
        // ...and other devices are refused already, key or not.
        peer.value = .lan
        XCTAssertNil(request("GET", "/health").status)
        XCTAssertNil(request("POST", "/stt", body: Data("audio".utf8), contentType: "audio/wav",
                             headers: ["Authorization": "Bearer \(secret)"]).status)
        peer.value = .loopback

        held.value?(.json(["text": "a long voice note"]))
        wait(for: [answered], timeout: 5)
        XCTAssertEqual(response.value?.status, 200)
        XCTAssertEqual(response.value?.json?["text"] as? String, "a long voice note")
        let deadline = Date().addingTimeInterval(3)
        while server.requestsInFlight > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(server.requestsInFlight, 0)
        XCTAssertTrue(VoiceAppState.keyRebindIsDue(bound: server.boundScope, effective: effective, requestsInFlight: 0))
        // A first key (someone just created it) opens at once; no change, no rebind.
        XCTAssertTrue(VoiceAppState.keyRebindIsDue(bound: .loopback, effective: .lanOnly, requestsInFlight: 1))
        XCTAssertFalse(VoiceAppState.keyRebindIsDue(bound: .lanOnly, effective: .lanOnly, requestsInFlight: 0))
        XCTAssertFalse(VoiceAppState.keyRebindIsDue(bound: .loopback, effective: .loopback, requestsInFlight: 0))
    }

    func testBrowserAndHostRefusalsAreLogged() throws {
        try startServer(scope: .loopback)
        XCTAssertEqual(request("GET", "/voices", headers: ["Origin": "https://evil.example"]).status, 403)
        XCTAssertEqual(request("GET", "/voices", host: "evil.example:\(port)").status, 403)
        XCTAssertEqual(entries().map(\.auth), ["refused_browser", "refused_host"])
    }

    func testKeyIsCheckedBeforeTheBodyIsRead() throws {
        try startServer(scope: .network)
        _ = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        peer.value = .lan
        // Announce a large upload but send none of it: the refusal must come
        // from the headers alone, long before the body timeout.
        let head = "POST /stt HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Type: audio/wav\r\n"
            + "Content-Length: 100000000\r\nConnection: close\r\n\r\n"
        let started = Date()
        let response = send(Data(head.utf8))
        XCTAssertEqual(response.status, 401)
        XCTAssertLessThan(Date().timeIntervalSince(started), VoiceModelsServer.requestBodyProgressTimeoutSeconds)
        XCTAssertTrue(seen.value.isEmpty)
    }

    func testJobsAreVisibleOnlyToTheKeyThatSubmittedThem() throws {
        let (_, aliceSecret) = try store.create(name: "alice", scopes: [.stt], expiresAt: nil)
        let (_, tabletSecret) = try store.create(name: "tablet", scopes: [.stt], expiresAt: nil)
        let (_, carolSecret) = try store.create(name: "carol", scopes: [.tts], expiresAt: nil)
        try startServer(scope: .tailscaleOnly)
        peer.value = .tailscale
        let submitted = request("POST", "/stt?async=1", body: Data("audio".utf8), contentType: "audio/wav",
                                headers: ["Authorization": "Bearer \(aliceSecret)"])
        XCTAssertEqual(submitted.status, 202)
        let id = try XCTUnwrap(submitted.json?["id"] as? String)
        XCTAssertEqual(jobs.snapshot(id: id)?.owner, store.key(matching: "alice")?.id)
        func poll(_ secret: String?, _ suffix: String = "") -> Int? {
            request("GET", "/jobs/\(id)\(suffix)", headers: secret.map { ["Authorization": "Bearer \($0)"] } ?? [:]).status
        }
        let deadline = Date().addingTimeInterval(3)
        while jobs.snapshot(id: id)?.state != .done, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertEqual(poll(aliceSecret), 200)
        XCTAssertEqual(poll(aliceSecret, "/result"), 200)
        XCTAssertEqual(poll(tabletSecret), 404, "another key's job is unknown")
        XCTAssertEqual(poll(tabletSecret, "/result"), 404)
        XCTAssertEqual(poll(carolSecret), 404, "a tts key cannot see an stt job")
        XCTAssertEqual(poll(nil), 401, "no key from another device")
        peer.value = .loopback
        XCTAssertEqual(poll(nil), 200, "this Mac without a key sees every job")
        XCTAssertEqual(poll(tabletSecret), 200, "a key sent from this Mac changes nothing while none is needed")
        // With "Require a key from this Mac too" on, this Mac follows the
        // strict rules: only the key that submitted the job sees it.
        requireLocal.value = true
        XCTAssertEqual(poll(aliceSecret), 200)
        XCTAssertEqual(poll(tabletSecret), 404)
        XCTAssertEqual(poll(carolSecret), 404)
        XCTAssertEqual(poll(nil), 401)
    }

    // MARK: - Hermes compatibility

    /// The owner's Hermes voice scripts (`voicehub_stt.py`, `voicehub_tts.py`)
    /// POST to http://127.0.0.1:8788 with Python's urllib and no key. These
    /// are byte-for-byte the requests urllib sends for them; they must keep
    /// working with no key, also after a key for another device exists.
    func testHermesVoiceScriptsKeepWorkingWithoutAKey() throws {
        try startServer(scope: .lanOnly)
        for round in 0..<2 {
            if round == 1 { _ = try store.create(name: "desk-pi", scopes: [.stt], expiresAt: nil) }
            // Every Content-Type the Hermes adapter sends (content_type_for).
            for contentType in ["audio/ogg", "audio/wav", "audio/mpeg", "audio/mp4", "application/octet-stream"] {
                let audio = Data("OggS".utf8) + Data((0..<512).map { UInt8($0 % 251) })
                let stt = send(hermesRequest(path: "/stt", contentType: contentType,
                                             accept: "application/json", body: audio))
                XCTAssertEqual(stt.status, 200, "Hermes STT \(contentType) round \(round)")
                XCTAssertEqual(stt.headers["content-type"], "application/json")
                XCTAssertEqual(stt.json?["text"] as? String, "hello from the stub")
                let received = try XCTUnwrap(seen.value.last)
                XCTAssertEqual(received.caller, .local)
                XCTAssertEqual(received.headers["content-type"], contentType)
                XCTAssertEqual(received.body, audio)
            }
            let payload = try JSONSerialization.data(withJSONObject: ["text": "Voice Hub check.", "voice": "River"])
            let tts = send(hermesRequest(path: "/tts", contentType: "application/json",
                                         accept: "audio/wav", body: payload))
            XCTAssertEqual(tts.status, 200, "Hermes TTS round \(round)")
            XCTAssertEqual(tts.headers["content-type"], "audio/wav")
            XCTAssertTrue(tts.body.starts(with: Data("RIFF".utf8)))
            let received = try XCTUnwrap(seen.value.last)
            XCTAssertEqual(received.caller, .local)
            XCTAssertEqual(received.headers["accept"], "audio/wav")
            XCTAssertEqual((try JSONSerialization.jsonObject(with: received.body) as? [String: String])?["voice"], "River")
        }
        XCTAssertTrue(entries().allSatisfy { $0.auth == "local" && $0.status == 200 })
    }

    private func hermesRequest(path: String, contentType: String, accept: String, body: Data) -> Data {
        var head = "POST \(path) HTTP/1.1\r\n"
        head += "Host: 127.0.0.1:\(port)\r\n"
        head += "Accept-Encoding: identity\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Content-type: \(contentType)\r\n"     // urllib capitalizes header names this way
        head += "User-Agent: Python-urllib/3.12\r\n"
        head += "Accept: \(accept)\r\n"
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }

    // MARK: - Status JSON (pure)

    func testNetworkStatusShapeAndReasons() throws {
        let (key, _) = try store.create(name: "pi", scopes: [.stt], expiresAt: nil)
        let addresses: [(address: String, kind: ClientNetworkKind)] = [(Self.lanAddress, .lan), ("100.64.0.9", .tailscale)]
        func status(enabled: Bool = true, state: VoiceModelsServer.ListenerState = .ready,
                    scope: ServerBindScope, keys: [APIKey]) -> JSONValue {
            VoiceAppState.networkStatusJSON(.init(enabled: enabled, listenerState: state, address: "0.0.0.0:8788",
                                                  port: 8788, requireLocalKey: false, scope: scope, keys: keys,
                                                  now: Date(), interfaceAddresses: addresses))
        }
        let open = status(scope: .lanOnly, keys: [key])
        XCTAssertEqual(open["api"], ["enabled": true, "state": "ready", "address": "0.0.0.0:8788", "error": nil])
        XCTAssertEqual(open["port"], 8788)
        XCTAssertEqual(open["require_key_local"], false)
        XCTAssertEqual(open["loopback"], ["open": true])
        XCTAssertEqual(open["lan"], ["switch": true, "open": true, "reason": "open", "addresses": [.string(Self.lanAddress)]])
        XCTAssertEqual(open["tailscale"], ["switch": false, "open": false, "reason": "switch_off", "addresses": ["100.64.0.9"],
                                           "dns_name": nil])   // #80: the MagicDNS name, null when unknown
        XCTAssertEqual(open["keys"], ["active": 1, "total": 1])
        XCTAssertEqual(status(scope: .network, keys: [])["lan"]?["reason"], "no_keys")
        XCTAssertEqual(status(enabled: false, state: .stopped, scope: .network, keys: [key])["lan"]?["reason"], "api_off")
        let failed = status(state: .failed("Address already in use"), scope: .network, keys: [key])
        XCTAssertEqual(failed["tailscale"]?["reason"], "failed")
        XCTAssertEqual(failed["api"]?["error"], "Address already in use")
        XCTAssertEqual(failed["api"]?["address"], .null)
        XCTAssertEqual(failed["loopback"], ["open": false])
    }

    func testInterfaceAddressesKeepOnlyLANAndTailscale() {
        let classified = NetworkInterfaces.classify([
            "127.0.0.1", "::1", Self.lanAddress, Self.otherLANAddress, "100.100.1.2", Self.tailscaleIPv6,
            "fe" + "80::1%en0", "8.8.8.8", "2001:db8::1", Self.lanAddress, "169.254.3.4"])
        XCTAssertEqual(classified.map(\.address), [Self.otherLANAddress, "169.254.3.4", Self.lanAddress,
                                                    "100.100.1.2", Self.tailscaleIPv6])
        XCTAssertEqual(classified.map(\.kind), [.lan, .lan, .lan, .tailscale, .tailscale])
    }

    /// Services Hub's `tcp` health check connects and hangs up every ~2 s
    /// without sending a byte. That is not a request: no reply, no log line.
    /// A caller that sent anything at all is still answered and logged.
    func testEmptyProbeIsClosedSilentlyAndNotLogged() throws {
        try startServer(scope: .loopback)
        for _ in 0..<3 {
            let probe = send(Data(), halfClose: true)
            XCTAssertNil(probe.status)
            XCTAssertTrue(probe.body.isEmpty, "an empty probe gets no response bytes")
        }
        XCTAssertEqual(request("GET", "/health").status, 200)
        XCTAssertEqual(entries().map(\.route), ["/health"])
        XCTAssertEqual(send(Data("x".utf8), halfClose: true).status, 400)
        let log = entries()
        XCTAssertEqual(log.map(\.route), ["/health", "/other"])
        XCTAssertEqual(log.map(\.status), [200, 400])
    }

    func testAccessLogJSONShape() throws {
        accessLog.record(clientIP: "100.64.0.9", kind: .tailscale, method: "POST", path: "/stt",
                         status: 200, durationMS: 12, keyName: "desk-pi", auth: "key")
        accessLog.record(clientIP: "127.0.0.1", kind: .loopback, method: "GET", path: "/health",
                         status: 200, durationMS: 1, auth: "open")
        accessLog.flush()
        let json = VoiceAppState.accessLogJSON(accessLog.entries(limit: 50))
        let rows = try XCTUnwrap(json["entries"]?.arrayValue)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0]["client_ip"], "100.64.0.9")
        XCTAssertEqual(rows[0]["network"], "tailscale")
        XCTAssertEqual(rows[0]["route"], "/stt")
        XCTAssertEqual(rows[0]["duration_ms"], 12)
        XCTAssertEqual(rows[0]["key"], "desk-pi")
        XCTAssertEqual(rows[0]["auth"], "key")
        XCTAssertEqual(rows[1]["key"], .null)
        XCTAssertEqual(Set(rows[0].objectValue?.keys.map { $0 } ?? []),
                       ["time", "client_ip", "network", "method", "route", "status", "duration_ms", "key", "auth"])
        XCTAssertEqual(VoiceAppState.accessLogJSON(accessLog.entries(limit: 1))["entries"]?.arrayValue?.first?["route"], "/health")
    }

    func testUploadBudgetAllowsLongAudioAndIsAlwaysBounded() {
        let pcmBytes = 30 * 60 * 16_000 * 2 + 44
        XCTAssertEqual(VoiceModelsServer.requestBodyUploadTimeoutSeconds(contentLength: 0), 60)
        XCTAssertGreaterThan(VoiceModelsServer.requestBodyUploadTimeoutSeconds(contentLength: pcmBytes), 900)
        XCTAssertEqual(VoiceModelsServer.requestBodyUploadTimeoutSeconds(
            contentLength: VoiceModelsServer.maximumRequestBodyBytes), 3600)
    }

    func testCompletedUploadDisarmsDeadlineDuringHandlerWork() throws {
        try startServer(scope: .loopback, uploadTimeout: { _ in 0.05 })
        let response = Box<RawResponse?>(nil)
        let answered = expectation(description: "held reply")
        DispatchQueue.global().async {
            response.value = self.request("POST", "/stt?hold=1", body: Data("audio".utf8))
            answered.fulfill()
        }
        XCTAssertEqual(holding.wait(timeout: .now() + 2), .success)
        Thread.sleep(forTimeInterval: 0.15)
        XCTAssertEqual(server?.requestsInFlight, 1)
        held.value?(.json(["text": "done"]))
        wait(for: [answered], timeout: 2)
        XCTAssertEqual(response.value?.status, 200)
        XCTAssertEqual(entries().map(\.status), [200])
    }

    func testUploadDeadlineCannotBeExtendedByBodyChunks() throws {
        try startServer(scope: .loopback, uploadTimeout: { _ in 0.2 })
        let head = "POST /stt HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nContent-Length: 100\r\n\r\n"
        let started = Date()
        let response = send(Data(head.utf8), trickle: (0.03, 20))
        XCTAssertEqual(response.status, 408)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertTrue(seen.value.isEmpty)
        let deadline = Date().addingTimeInterval(2)
        while server!.requestsInFlight > 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(server?.requestsInFlight, 0)
        XCTAssertEqual(entries().map(\.status), [408])
        XCTAssertEqual(request("POST", "/stt", body: Data("audio".utf8)).status, 200)
    }

    // MARK: - Harness

    /// Starts the listener on a fresh loopback port. A port the kernel just
    /// handed out can still lose a race to another process, so a listener that
    /// does not come up is replaced once on a new port; the states seen are
    /// reported if it still fails.
    private func startServer(scope: ServerBindScope, auth: ServerAuthContext? = nil,
                             uploadTimeout: ((Int) -> TimeInterval)? = nil) throws {
        var seenStates: [[String]] = []
        for _ in 0..<2 {
            port = try Self.freePort()
            let ready = DispatchSemaphore(value: 0)
            let states = Box<[String]>([])
            let peer = peer, seen = seen, jobs = jobs, requireLocal = requireLocal, held = held, holding = holding
            let pairing = pairing, store = store!
            let server = VoiceModelsServer(
                port: port, bindScope: scope, accessLog: accessLog,
                auth: auth ?? .keys(store, pairing: pairing, requireLocalKey: { requireLocal.value }),
                classifyPeer: { address in
                    // Only real loopback connections exist here; relabel them.
                    ClientNetworkKind.classify(address) == .loopback ? peer.value : nil
                },
                listenHostOverride: "127.0.0.1",
                bodyUploadTimeout: uploadTimeout ?? VoiceModelsServer.requestBodyUploadTimeoutSeconds,
                stateChanged: { state in
                    states.mutate { $0.append("\(state)") }
                    if case .ready = state { ready.signal() }
                }
            ) { request, respond in
                seen.mutate { $0.append(request) }
                switch (request.method, request.path) {
                case ("GET", "/health"): respond(.json(["status": "ok"]))
                case ("GET", "/voices"): respond(.json(["voices": []]))
                case ("POST", "/stt") where request.query["hold"] == "1":
                    held.value = respond
                    holding.signal()
                case ("POST", "/stt") where request.query["async"] == "1":
                    let job = jobs.submit(kind: .stt, engine: .whisper, owner: request.caller.keyID,
                                          work: { JobOutcome(text: "hello from the stub") })
                    respond(.json(["id": job?.id ?? "", "state": "queued"], status: 202))
                case ("POST", "/stt"): respond(.json(["text": "hello from the stub", "id": "stub"]))
                case ("POST", "/tts"):
                    respond(VoiceModelsServer.Response(status: 200, contentType: "audio/wav", body: Self.riff))
                case ("POST", "/pair"):
                    respond(PairingExchange.response(body: request.body, window: pairing, serverID: "test-id") {
                        try store.create(name: $0.client, scopes: [.stt, .tts], expiresAt: nil, replacing: $0.replace)
                    })
                default:
                    if request.path.hasPrefix("/jobs/") {
                        respond(VoiceAppState.jobQueryResponse(path: request.path, caller: request.caller, jobs: jobs))
                    } else {
                        respond(.json(["error": "not found"], status: 404))
                    }
                }
            }
            server.start()
            if ready.wait(timeout: .now() + 5) == .success {
                self.server = server
                return
            }
            server.stop()
            seenStates.append(states.value)
        }
        throw NSError(domain: "ServerListenerIntegrationTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "the listener never became ready; states per attempt: \(seenStates)"])
    }

    private func entries() -> [ServerAccessEntry] {
        accessLog.flush()
        return accessLog.entries(limit: 1000)
    }

    /// A free loopback port picked by the kernel, never one of the live
    /// services' ports.
    private static func freePort() throws -> UInt16 {
        for _ in 0..<20 {
            let fd = socket(AF_INET, Sock.stream, 0)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var address = sockaddr_in()
            #if canImport(Darwin)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Sock.bind(fd, $0, length) }
            }
            guard bound == 0 else { continue }
            let named = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Sock.getsockname(fd, $0, &length) }
            }
            guard named == 0 else { continue }
            let port = UInt16(bigEndian: address.sin_port)
            if port >= 1024, ![7777, 8077, 8078, 8079, 8788, 18788].contains(port) { return port }
        }
        throw XCTSkip("no free loopback port")
    }

    private struct RawResponse {
        let status: Int?
        let headers: [String: String]
        let body: Data
        var json: [String: Any]? { try? JSONSerialization.jsonObject(with: body) as? [String: Any] }
        var reason: String? { json?["reason"] as? String }
    }

    private func request(_ method: String, _ path: String, body: Data = Data(), contentType: String? = nil,
                         headers: [String: String] = [:], host: String? = nil) -> RawResponse {
        var head = "\(method) \(path) HTTP/1.1\r\nHost: \(host ?? "127.0.0.1:\(port)")\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        if method == "POST" { head += "Content-Length: \(body.count)\r\n" }
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "Connection: close\r\n\r\n"
        return send(Data(head.utf8) + body)
    }

    /// One raw HTTP exchange over a BSD socket: write everything, read to EOF.
    /// A connection the listener refuses before HTTP yields `status: nil`.
    /// `halfClose` shuts the write side after writing, like a caller that
    /// sends what it has and hangs up (a bare port probe sends nothing).
    private func send(_ raw: Data, timeout: Int = 5, halfClose: Bool = false,
                      trickle: (interval: TimeInterval, count: Int)? = nil,
                      to target: String = "127.0.0.1", from source: String? = nil) -> RawResponse {
        let fd = socket(AF_INET, Sock.stream, 0)
        guard fd >= 0 else { return RawResponse(status: nil, headers: [:], body: Data()) }
        defer { close(fd) }
        if let source {
            // Pin the client's own address (the kernel would otherwise pick
            // any local address as the source of a connection to this host).
            var local = sockaddr_in()
            #if canImport(Darwin)
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            local.sin_family = sa_family_t(AF_INET)
            local.sin_addr.s_addr = inet_addr(source)
            let bound = withUnsafePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Sock.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            guard bound == 0 else { return RawResponse(status: nil, headers: ["x-test": "bind failed"], body: Data()) }
        }
        var on: Int32 = 1
        #if canImport(Darwin)
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        #if canImport(Darwin)
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr(target)
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Sock.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return RawResponse(status: nil, headers: [:], body: Data()) }
        raw.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Sock.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { break }
                offset += written
            }
        }
        if let trickle {
            var byte: UInt8 = 65
            for _ in 0..<trickle.count {
                Thread.sleep(forTimeInterval: trickle.interval)
                if Sock.write(fd, &byte, 1) != 1 { break }
            }
        }
        if halfClose { shutdown(fd, Int32(SHUT_WR)) }
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = Sock.read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            received.append(contentsOf: chunk[0..<count])
        }
        guard let split = received.range(of: Data([13, 10, 13, 10])),
              let head = String(data: received[..<split.lowerBound], encoding: .utf8) else {
            return RawResponse(status: nil, headers: [:], body: received)
        }
        var lines = head.components(separatedBy: "\r\n")
        let statusLine = lines.removeFirst().split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return RawResponse(status: statusLine.count > 1 ? Int(statusLine[1]) : nil, headers: headers,
                           body: Data(received[split.upperBound...]))
    }
}

/// A value shared between the test thread and the listener's queue.
private final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
    @discardableResult
    func mutate<T>(_ change: (inout Value) -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return change(&stored)
    }
}

/// The BSD socket calls these tests make, under each platform's module name.
/// Linux has no SO_NOSIGPIPE: `Sock.write` passes MSG_NOSIGNAL instead.
private enum Sock {
    #if canImport(Darwin)
    static let stream = SOCK_STREAM
    static func bind(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 { Darwin.bind(fd, address, length) }
    static func getsockname(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>) -> Int32 { Darwin.getsockname(fd, address, length) }
    static func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 { Darwin.connect(fd, address, length) }
    static func write(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { Darwin.write(fd, bytes, count) }
    static func read(_ fd: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int { Darwin.read(fd, bytes, count) }
    #else
    static let stream = Int32(SOCK_STREAM.rawValue)
    static func bind(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 { Glibc.bind(fd, address, length) }
    static func getsockname(_ fd: Int32, _ address: UnsafeMutablePointer<sockaddr>, _ length: UnsafeMutablePointer<socklen_t>) -> Int32 { Glibc.getsockname(fd, address, length) }
    static func connect(_ fd: Int32, _ address: UnsafePointer<sockaddr>, _ length: socklen_t) -> Int32 { Glibc.connect(fd, address, length) }
    static func write(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) -> Int { Glibc.send(fd, bytes, count, Int32(MSG_NOSIGNAL)) }
    static func read(_ fd: Int32, _ bytes: UnsafeMutableRawPointer, _ count: Int) -> Int { Glibc.read(fd, bytes, count) }
    #endif
}
