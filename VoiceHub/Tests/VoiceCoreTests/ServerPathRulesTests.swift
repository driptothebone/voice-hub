import XCTest
@testable import VoiceCore

/// The path rules of one server with several addresses (issue #80 PR 3,
/// design §2), replayed with scripted answers. Pure: no network, no
/// preferences, so the Linux target runs every case.
final class ServerPathRulesTests: XCTestCase {
    static let serverX = "6f1c2a4e-0000-4000-8000-00000000000a"
    static let serverY = "6f1c2a4e-0000-4000-8000-00000000000b"
    static let lan = "198.51.100.10"
    static let lan2 = "198.51.100.11"
    static let tailscale = "100.64.0.5"
    static let typedOnly = "198.51.100.7"

    /// A bound entry: LAN and Tailscale from the server, one typed address it no longer reports.
    static let bound = ServerRoundEntry(addresses: [
        ServerAddressRecord(host: typedOnly, network: .lan, source: .typed),
        ServerAddressRecord(host: lan, network: .lan, source: .server),
        ServerAddressRecord(host: tailscale, network: .tailscale, source: .server),
    ], serverID: serverX)

    /// What each host answers, and every request each one got.
    final class Script {
        var health: [String: ServerHealthAnswer] = [:]
        var keys: [String: ServerKeyCheck] = [:]
        var info: [String: ServerInfoAnswer] = [:]
        private(set) var asked: [String] = []
        /// The hosts a key was sent to (key probes and `/server/info`).
        private(set) var keySentTo: [String] = []

        var io: ServerRoundIO {
            ServerRoundIO(
                health: { paths in
                    var answers: [ServerPath: ServerHealthAnswer] = [:]
                    for path in paths {
                        self.asked.append("health \(path.host)")
                        answers[path] = self.health[path.host] ?? .noAnswer
                    }
                    return answers
                },
                checkKey: { path in
                    self.asked.append("key \(path.host)")
                    self.keySentTo.append(path.host)
                    return self.keys[path.host] ?? .accepted
                },
                serverInfo: { path in
                    self.asked.append("info \(path.host)")
                    self.keySentTo.append(path.host)
                    return self.info[path.host] ?? .missing
                })
        }

        var dialled: Set<String> { Set(asked.map { String($0.split(separator: " ").last!) }) }
    }

    static func report(_ id: String, addresses: [(String, String)] = [(lan, "lan"), (tailscale, "tailscale")],
                       models: String = #"{"stt":["large-v3"],"tts":{"kokoro":54,"piper":0}}"#) -> ServerInfoAnswer {
        let list = addresses.map { #"{"network":"\#($0.1)","address":"\#($0.0)","open":true}"# }.joined(separator: ",")
        let json = #"{"id":"\#(id)","name":"speech-box","platform":"linux","version":"1.6.60","port":8788,"addresses":[\#(list)],"models":\#(models),"key":{"name":"my-macbook","scopes":["stt","tts"],"expires_at":null}}"#
        return .report(ServerInfoReport.parse(Data(json.utf8))!)
    }

    private func path(_ host: String, _ step: ServerPathStep) -> ServerPath { ServerPath(host: host, step: step) }

    // MARK: Order and timeouts

    func testOrderIsLocalNetworkThenTailscaleThenTypedWithTheirTimeouts() {
        let plan = ServerPathRules.plan(Self.bound, thisMacHasTailscale: true)
        XCTAssertEqual(plan.steps.map(\.0), [.localNetwork, .tailscale, .typed])
        XCTAssertEqual(plan.steps.map { $0.1.map(\.host) }, [[Self.lan], [Self.tailscale], [Self.typedOnly]])
        XCTAssertTrue(plan.skipped.isEmpty)
        XCTAssertEqual(ServerPathStep.localNetwork.timeout, 1, "design §2: Local network 1 s")
        XCTAssertEqual(ServerPathStep.tailscale.timeout, 3, "design §2: Tailscale 3 s")
        XCTAssertEqual(ServerPathStep.typed.timeout, 3, "design §2: typed 3 s")
        XCTAssertEqual(ServerPathRules.lanRetryInterval, 60, "back to LAN every minute (#96)")
        XCTAssertEqual(ServerPathRules.networkChangeDebounce, 2)
    }

    func testATypedAddressTheServerReportsIsTriedOnItsNetworkStepOnce() {
        let entry = ServerRoundEntry(addresses: [
            ServerAddressRecord(host: Self.lan, network: .lan, source: .typed),
            ServerAddressRecord(host: Self.lan, network: .lan, source: .server),
            ServerAddressRecord(host: Self.tailscale, network: .tailscale, source: .found),
        ], serverID: Self.serverX)
        let plan = ServerPathRules.plan(entry, thisMacHasTailscale: true)
        XCTAssertEqual(plan.steps.map(\.0), [.localNetwork, .tailscale])
        XCTAssertEqual(plan.steps.flatMap(\.1).map(\.host), [Self.lan, Self.tailscale])
    }

    func testAnUnboundEntrysTypedAddressesGoByTheirNetwork() {
        let entry = ServerRoundEntry(addresses: [
            ServerAddressRecord(host: Self.tailscale, network: .tailscale, source: .typed),
            ServerAddressRecord(host: Self.lan, network: .lan, source: .typed),
        ], serverID: nil)
        let plan = ServerPathRules.plan(entry, thisMacHasTailscale: true)
        XCTAssertEqual(plan.steps.map(\.0), [.localNetwork, .tailscale])
    }

    // MARK: The design's cases

    func testLANDownTailscaleUpIsReadyViaTailscaleWithNoErrorAndAGreyNote() {
        let script = Script()
        script.health[Self.tailscale] = .answered(.candidate(Self.serverX))
        script.info[Self.tailscale] = Self.report(Self.serverX)
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.outcome, .ready(via: path(Self.tailscale, .tailscale)))
        let status = ServerPathRules.status(after: result, bound: true, previous: .notChecked)
        XCTAssertNil(ServerPathRules.failureText(status, server: "speech-box", platform: "linux", bound: true), "no error")
        XCTAssertEqual(ServerPathRules.fallbackNote(status), "Local network: no answer, using Tailscale")
        XCTAssertFalse(script.asked.contains("health \(Self.typedOnly)"), "the round stops at the first answer")
    }

    func testLANUpNeverDialsTailscale() {
        let script = Script()
        script.health[Self.lan] = .answered(.candidate(Self.serverX))
        script.health[Self.tailscale] = .answered(.candidate(Self.serverX))
        script.info[Self.lan] = Self.report(Self.serverX)
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.outcome, .ready(via: path(Self.lan, .localNetwork)))
        XCTAssertEqual(script.dialled, [Self.lan], "Tailscale and the typed address are never dialled")
        XCTAssertNil(ServerPathRules.fallbackNote(ServerPathRules.status(after: result, bound: true, previous: .notChecked)))
    }

    func testEveryLocalNetworkAddressIsAskedInTheSameStep() {
        let entry = ServerRoundEntry(addresses: [
            ServerAddressRecord(host: Self.lan, network: .lan, source: .server),
            ServerAddressRecord(host: Self.lan2, network: .lan, source: .server),
            ServerAddressRecord(host: Self.tailscale, network: .tailscale, source: .server),
        ], serverID: Self.serverX)
        var steps: [[String]] = []
        let script = Script()
        script.health[Self.lan2] = .answered(.candidate(Self.serverX))
        var io = script.io
        let health = io.health
        io.health = { paths in steps.append(paths.map(\.host)); return health(paths) }
        let result = ServerPathRules.runRound(entry, thisMacHasTailscale: true, io: io)
        XCTAssertEqual(steps, [[Self.lan, Self.lan2]], "all LAN addresses at once, Tailscale never")
        XCTAssertEqual(result.outcome, .ready(via: path(Self.lan2, .localNetwork)))
    }

    func testAllDownIsOneErrorListingEveryPath() {
        let script = Script()
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.outcome, .unreachable)
        XCTAssertEqual(result.misses.map(\.path.host), [Self.lan, Self.tailscale, Self.typedOnly])
        let status = ServerPathRules.status(after: result, bound: true, previous: .notChecked)
        let text = ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true)
        XCTAssertEqual(text, "Can't reach speech-box. Tried, in order: Local network 198.51.100.10: No answer (1 s); "
                       + "Tailscale 100.64.0.5: No answer (3 s); Typed address 198.51.100.7: No answer (3 s)")
        XCTAssertNil(ServerPathRules.fallbackNote(status))
        XCTAssertTrue(script.keySentTo.isEmpty, "no key goes anywhere nothing answered")
    }

    func testNetworkClosedGivesTheFixLine() {
        let script = Script()
        script.health[Self.lan] = .closed(.lan)
        script.health[Self.tailscale] = .closed(.tailscale)
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.misses.first?.reason, .networkClosed(network: .lan, why: "switch_off"))
        let lines = ServerPathRules.pathLines(Array(result.misses.prefix(2)), server: "speech-box", platform: "linux", bound: true)
        XCTAssertEqual(lines, [
            "Local network 198.51.100.10: Local network sharing is off on speech-box. On speech-box run: voice-hub --yes network lan on",
            "Tailscale 100.64.0.5: Tailscale sharing is off on speech-box. On speech-box run: voice-hub --yes network tailscale on",
        ])
        let closed = ServerPathReason.networkClosed(network: .lan, why: "switch_off")
        XCTAssertEqual(ServerPathRules.fixLine(closed, server: "studio-mac", platform: "macos"),
                       "On studio-mac, turn on Local network in Settings → Local API.")
        XCTAssertEqual(ServerPathRules.fixLine(.networkClosed(network: .tailscale, why: nil), server: "studio-mac", platform: "macos"),
                       "On studio-mac, turn on Tailscale in Settings → Local API.")
        XCTAssertEqual(ServerPathRules.fixLine(.networkClosed(network: .lan, why: "no_keys"), server: "speech-box", platform: "linux"),
                       "On speech-box, create a key first.")
        XCTAssertNil(ServerPathRules.fixLine(.unreachable, server: "speech-box", platform: "linux"))
        XCTAssertTrue(script.keySentTo.isEmpty, "a closed network says nothing about the key; none is sent")
        // Ready over Tailscale with the LAN closed (C2): a grey note, no error.
        script.health[Self.tailscale] = .answered(.candidate(Self.serverX))
        let partial = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        let status = ServerPathRules.status(after: partial, bound: true, previous: .notChecked)
        XCTAssertEqual(ServerPathRules.fallbackNote(status), "Local network: sharing is off, using Tailscale")
        XCTAssertNil(ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true))
    }

    func testKeyRefusedStopsABoundRound() {
        let script = Script()
        script.health[Self.lan] = .answered(.candidate(Self.serverX))
        script.health[Self.tailscale] = .answered(.candidate(Self.serverX))
        script.info[Self.lan] = .refused(authReason: "revoked_key")
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.outcome, .keyRefused(at: path(Self.lan, .localNetwork), authReason: "revoked_key"))
        XCTAssertEqual(script.dialled, [Self.lan], "all paths reach the same key list: the round ends")
        let status = ServerPathRules.status(after: result, bound: true, previous: .notChecked)
        XCTAssertEqual(status, .keyRefused(at: path(Self.lan, .localNetwork), authReason: "revoked_key", bound: true))
        XCTAssertNil(ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true),
                     "Key refused, not Can't reach")
        XCTAssertEqual(ServerPathRules.reasonText(.keyRefused(authReason: "revoked_key"), server: "speech-box",
                                                  platform: nil, bound: true, host: Self.lan), "Key refused: revoked")
        XCTAssertNil(result.verified, "nothing is learned from a refused key")
    }

    func testTailscaleOffHereIsSkippedAndNeverDialled() {
        let script = Script()
        script.health[Self.tailscale] = .answered(.candidate(Self.serverX))
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: false, io: script.io)
        XCTAssertFalse(script.dialled.contains(Self.tailscale))
        XCTAssertEqual(result.outcome, .unreachable)
        XCTAssertEqual(result.misses.map(\.reason), [.unreachable, .tailscaleOffHere, .unreachable])
        let text = ServerPathRules.failureText(.cantReach(misses: result.misses), server: "speech-box", platform: nil, bound: true)
        XCTAssertTrue(text?.contains("Tailscale 100.64.0.5: Tailscale is off on this Mac") == true, text ?? "")
    }

    func testSixtyRoundLANFlapNeverShowsAnError() {
        let script = Script()
        script.health[Self.tailscale] = .answered(.candidate(Self.serverX))
        script.info[Self.tailscale] = Self.report(Self.serverX)
        script.info[Self.lan] = Self.report(Self.serverX)
        var status = ServerPathStatus.notChecked
        for round in 0..<60 {
            script.health[Self.lan] = round.isMultiple(of: 2) ? .answered(.candidate(Self.serverX)) : .noAnswer
            let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
            status = ServerPathRules.status(after: result, bound: true, previous: status)
            XCTAssertNil(ServerPathRules.failureText(status, server: "speech-box", platform: nil, bound: true), "round \(round)")
            guard case .ready = status else { return XCTFail("round \(round): \(status)") }
            // The 5-minute LAN re-check between rounds never turns it into an error either.
            let check = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io, onlySteps: [.localNetwork])
            status = ServerPathRules.status(afterLANCheck: check, previous: status)
            guard case .ready = status else { return XCTFail("LAN check after round \(round): \(status)") }
        }
    }

    // MARK: Who answers

    func testABoundEntrySendsNoKeyToAnotherDeviceOrAnUnconfirmedOne() {
        let script = Script()
        script.health[Self.lan] = .answered(.candidate(Self.serverY))
        script.health[Self.tailscale] = .answered(.olderServer)
        script.health[Self.typedOnly] = .answered(.candidate(Self.serverX))
        script.info[Self.typedOnly] = Self.report(Self.serverX)
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.misses.map(\.reason), [.otherDevice, .unverified])
        XCTAssertEqual(result.outcome, .ready(via: path(Self.typedOnly, .typed)))
        XCTAssertEqual(script.keySentTo, [Self.typedOnly], "no key to the other device or the server without an id")
    }

    func testABoundEntryWhoseServerInfoFailsStillAnswersAndLearnsNothing() {
        for answer in [ServerInfoAnswer.missing, .failed] {
            let script = Script()
            script.health[Self.lan] = .answered(.candidate(Self.serverX))
            script.info[Self.lan] = answer
            let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
            XCTAssertEqual(result.outcome, .ready(via: path(Self.lan, .localNetwork)), "\(answer)")
            XCTAssertNil(result.verified, "addresses are kept: \(answer)")
        }
        // A `/server/info` naming another server does not confirm the path.
        let script = Script()
        script.health[Self.lan] = .answered(.candidate(Self.serverX))
        script.info[Self.lan] = Self.report(Self.serverY)
        let result = ServerPathRules.runRound(Self.bound, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.misses.first?.reason, .unverified)
        XCTAssertNil(result.verified)
    }

    func testAnUnboundOlderServerIsLegacyModeAndNoKeyIsAskedForIt() {
        let entry = ServerRoundEntry(addresses: [ServerAddressRecord(host: Self.lan, network: .lan, source: .typed)], serverID: nil)
        let script = Script()
        script.health[Self.lan] = .answered(.olderServer)
        let result = ServerPathRules.runRound(entry, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(result.outcome, .olderServer(via: path(Self.lan, .localNetwork)))
        XCTAssertNil(result.verified)
        XCTAssertTrue(script.keySentTo.isEmpty, "/server/info is not called for an older server")
    }

    func testAnUnboundEntryBindsOnlyThroughKeyAndServerInfo() {
        let entry = ServerRoundEntry(addresses: [ServerAddressRecord(host: Self.lan, network: .lan, source: .typed)], serverID: nil)
        let script = Script()
        script.health[Self.lan] = .answered(.candidate(Self.serverX))
        script.info[Self.lan] = Self.report(Self.serverX)
        let result = ServerPathRules.runRound(entry, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(script.asked, ["health \(Self.lan)", "key \(Self.lan)", "info \(Self.lan)"])
        XCTAssertEqual(result.verified?.serverID, Self.serverX)
        XCTAssertEqual(result.verified?.keyName, "my-macbook")
        XCTAssertEqual(result.offers, ServerInfoReport.Offers(stt: ["large-v3"], kokoroVoices: 54, piperVoices: 0))
        // `/server/info` 404 after an id: still an older server, never bound.
        script.info[Self.lan] = .missing
        let older = ServerPathRules.runRound(entry, thisMacHasTailscale: true, io: script.io)
        XCTAssertEqual(older.outcome, .olderServer(via: path(Self.lan, .localNetwork)))
        XCTAssertNil(older.verified)
    }

    // MARK: Per network

    func testFingerprintIsTheInterfaceAndItsIPv4SubnetNeverTailscale() {
        let interfaces = [
            ServerLocalInterface(name: "utun4", address: "100.64.0.9", prefixLength: 32, isIPv4: true),
            ServerLocalInterface(name: "en0", address: "198.51.100.23", prefixLength: 24, isIPv4: true),
            ServerLocalInterface(name: "en0", address: "2001:db8::23", prefixLength: 64, isIPv4: false),
        ]
        XCTAssertEqual(ServerPathRules.fingerprint(primary: "en0", interfaces: interfaces), "en0|198.51.100.0/24")
        XCTAssertEqual(ServerPathRules.fingerprint(primary: "utun4", interfaces: interfaces), "en0|198.51.100.0/24",
                       "a tunnel as primary falls back to the network under it")
        XCTAssertEqual(ServerPathRules.fingerprint(primary: nil, interfaces: interfaces), "en0|198.51.100.0/24")
        XCTAssertNil(ServerPathRules.fingerprint(primary: "en0", interfaces: [interfaces[0]]))
        XCTAssertTrue(ServerPathRules.hasTailscale(interfaces))
        XCTAssertFalse(ServerPathRules.hasTailscale([interfaces[1]]))
        XCTAssertEqual(ServerPathRules.ipv4Subnet("192.0.2.130", prefix: 25), "192.0.2.128/25")
        XCTAssertNil(ServerPathRules.ipv4Subnet("192.0.2.300", prefix: 24))
    }

    func testRequestsUseTheVerifiedPathThenTheRememberedOneThenARound() {
        let fingerprintA = "en0|198.51.100.0/24"
        let fingerprintB = "en0|192.0.2.0/24"
        let viaLAN = path(Self.lan, .localNetwork)
        let remembered = [ServerNetworkPath(fingerprint: fingerprintB, host: Self.tailscale)]
        XCTAssertEqual(ServerPathRules.requestPlan(Self.bound, fingerprint: fingerprintA, thisMacHasTailscale: true,
                                                   verified: viaLAN, verifiedOn: fingerprintA, lastPath: remembered),
                       .use(viaLAN))
        XCTAssertEqual(ServerPathRules.requestPlan(Self.bound, fingerprint: fingerprintB, thisMacHasTailscale: true,
                                                   verified: viaLAN, verifiedOn: fingerprintA, lastPath: remembered),
                       .remembered(path(Self.tailscale, .tailscale)), "back on a known network: its last path at once")
        XCTAssertEqual(ServerPathRules.requestPlan(Self.bound, fingerprint: fingerprintB, thisMacHasTailscale: false,
                                                   verified: nil, verifiedOn: nil, lastPath: remembered),
                       .round, "a remembered Tailscale path is not used while Tailscale is off here")
        XCTAssertEqual(ServerPathRules.requestPlan(Self.bound, fingerprint: "en1|203.0.113.0/24", thisMacHasTailscale: true,
                                                   verified: viaLAN, verifiedOn: fingerprintA, lastPath: remembered),
                       .round)
    }

    func testTheLANIsAskedAgainEveryMinuteWhileItIsNotInUse() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let viaTailscale = path(Self.tailscale, .tailscale)
        XCTAssertTrue(ServerPathRules.lanRetryDue(Self.bound, inUse: viaTailscale, lastLANCheck: nil, now: start))
        XCTAssertFalse(ServerPathRules.lanRetryDue(Self.bound, inUse: viaTailscale, lastLANCheck: start,
                                                   now: start.addingTimeInterval(44)))
        XCTAssertTrue(ServerPathRules.lanRetryDue(Self.bound, inUse: viaTailscale, lastLANCheck: start,
                                                  now: start.addingTimeInterval(60)))
        // The minute tick fires up to 10 s late: ticks 50 s apart must not skip one.
        XCTAssertTrue(ServerPathRules.lanRetryDue(Self.bound, inUse: viaTailscale, lastLANCheck: start,
                                                  now: start.addingTimeInterval(50)))
        XCTAssertFalse(ServerPathRules.lanRetryDue(Self.bound, inUse: path(Self.lan, .localNetwork), lastLANCheck: nil, now: start),
                       "on the LAN already")
        let tailscaleOnly = ServerRoundEntry(addresses: [ServerAddressRecord(host: Self.tailscale, network: .tailscale, source: .server)],
                                             serverID: Self.serverX)
        XCTAssertFalse(ServerPathRules.lanRetryDue(tailscaleOnly, inUse: viaTailscale, lastLANCheck: nil, now: start),
                       "no LAN address to go back to")
    }

    // MARK: Per kind

    func testOffersAreReadOnlyFromTheServersShape() {
        let offers = try? XCTUnwrap(ServerInfoReport.Offers.parse(.object([
            "stt": .array([]), "tts": .object(["kokoro": .int(54), "piper": .int(0)])])))
        XCTAssertEqual(offers?.speechToText, false)
        XCTAssertEqual(offers?.readAloud(engine: nil), true)
        XCTAssertEqual(offers?.readAloud(engine: "kokoro"), true)
        XCTAssertEqual(offers?.readAloud(engine: "piper"), false)
        XCTAssertEqual(offers?.readAloud(engine: "something-new"), true, "an engine this build does not know is asked")
        XCTAssertNil(ServerInfoReport.Offers.parse(nil))
        XCTAssertNil(ServerInfoReport.Offers.parse(.object(["stt": .array([.int(1)]),
                                                            "tts": .object(["kokoro": .int(1), "piper": .int(0)])])))
        XCTAssertNil(ServerInfoReport.Offers.parse(.object(["stt": .array([])])), "half a report is not a report")
    }
}
