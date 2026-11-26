import Foundation
import XCTest
@testable import VoiceCore

/// Found on this network (#80 PR 5, #96): what a server advertises, when,
/// and how a client reads it.
final class ServerDiscoveryTests: XCTestCase {
    private let id = "6f1c2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b"
    private var server: VoiceAppState.ServerSelf { .init(id: id, name: "speech-box", platform: "linux", version: "1.6.60") }

    func testAdvertisedOnlyWhileTheLocalNetworkIsOpen() {
        let open = ServerDiscovery.advert(server: server, port: 8788, bound: .lanOnly, listenerReady: true, pairing: false)
        XCTAssertEqual(open, .init(name: "speech-box", port: 8788,
                                   txt: ["id": id, "name": "speech-box", "platform": "linux", "v": "1"]))
        XCTAssertNotNil(ServerDiscovery.advert(server: server, port: 8788, bound: .network, listenerReady: true, pairing: false))
        XCTAssertNil(ServerDiscovery.advert(server: server, port: 8788, bound: .loopback, listenerReady: true, pairing: false),
                     "closed (no key, no code): bound to this machine only")
        XCTAssertNil(ServerDiscovery.advert(server: server, port: 8788, bound: .tailscaleOnly, listenerReady: true, pairing: false),
                     "Tailscale only: nothing on the local network")
        XCTAssertNil(ServerDiscovery.advert(server: server, port: 8788, bound: .lanOnly, listenerReady: false, pairing: false))
        XCTAssertNil(ServerDiscovery.advert(server: server, port: 8788, bound: nil, listenerReady: true, pairing: false))
        var noID = server
        noID.id = nil
        XCTAssertNil(ServerDiscovery.advert(server: noID, port: 8788, bound: .lanOnly, listenerReady: true, pairing: false))
    }

    func testAWaitingCodeAddsPairAndNothingElse() throws {
        let advert = try XCTUnwrap(ServerDiscovery.advert(server: server, port: 18788, bound: .lanOnly, listenerReady: true, pairing: true))
        XCTAssertEqual(advert.txt["pair"], "1")
        XCTAssertEqual(Set(advert.txt.keys), ["id", "name", "platform", "v", "pair"], "no address, no secret")
        XCTAssertEqual(ServerDiscovery.avahiArguments(advert),
                       ["speech-box", "_voicehub._tcp", "18788", "id=\(id)", "name=speech-box", "pair=1", "platform=linux", "v=1"])
    }

    func testALongNameIsCutToFitATXTEntry() throws {
        var long = server
        long.name = String(repeating: "é", count: 300)
        let advert = try XCTUnwrap(ServerDiscovery.advert(server: long, port: 8788, bound: .lanOnly, listenerReady: true, pairing: false))
        XCTAssertLessThanOrEqual(advert.name.utf8.count, ServerDiscovery.maximumValueBytes)
        XCTAssertLessThanOrEqual(("name=" + advert.txt["name"]!).utf8.count, 255)
    }

    func testAClientReadsWhatItFound() {
        let found = FoundServer.parse(txt: ["id": id.uppercased(), "name": "speech-box", "platform": "linux", "v": "1", "pair": "1"],
                                      serviceName: "speech-box")
        XCTAssertEqual(found, FoundServer(serverID: id, name: "speech-box", platform: "linux", pairing: true))
        XCTAssertEqual(found?.platformLabel, "Linux")
        XCTAssertEqual(FoundServer.parse(txt: ["id": id], serviceName: "studio")?.name, "studio", "the instance name stands in")
        XCTAssertEqual(FoundServer.parse(txt: ["id": id, "platform": "windows"], serviceName: "x")?.platform, nil)
        XCTAssertEqual(FoundServer.parse(txt: ["id": id], serviceName: "x")?.pairing, false)
        XCTAssertNil(FoundServer.parse(txt: ["id": "6f1c"], serviceName: "x"), "no UUID id: not a Voice Hub to pair with")
        XCTAssertNil(FoundServer.parse(txt: [:], serviceName: "x"))
    }

    // MARK: Linux: avahi-publish-service

    private final class FakeChildren {
        var launched: [[String]] = []
        var running: [Bool] = []
        var stopped = 0
        var fail = false
        func launch(_ executable: String, _ arguments: [String]) -> AvahiAdvertiser.Child? {
            guard !fail else { return nil }
            launched.append(arguments)
            let index = running.count
            running.append(true)
            return .init(isRunning: { self.running[index] }, stop: { self.running[index] = false; self.stopped += 1 })
        }
    }

    func testTheChildFollowsTheAdvert() throws {
        let children = FakeChildren()
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let advertiser = AvahiAdvertiser(executable: "/usr/bin/avahi-publish-service", launch: children.launch, now: { now })
        let plain = try XCTUnwrap(ServerDiscovery.advert(server: server, port: 8788, bound: .lanOnly, listenerReady: true, pairing: false))
        let pairing = try XCTUnwrap(ServerDiscovery.advert(server: server, port: 8788, bound: .lanOnly, listenerReady: true, pairing: true))

        XCTAssertEqual(advertiser.update(plain), .on)
        XCTAssertEqual(advertiser.update(plain), .on)
        XCTAssertEqual(children.launched.count, 1, "the same advert every second starts nothing new")

        XCTAssertEqual(advertiser.update(pairing), .on)
        XCTAssertEqual(children.launched.count, 2, "pair=1 needs a new record")
        XCTAssertEqual(children.stopped, 1, "the old child ends first")

        XCTAssertEqual(advertiser.update(nil), .off)
        XCTAssertEqual(children.stopped, 2)
        XCTAssertEqual(advertiser.update(nil), .off)
        XCTAssertEqual(children.stopped, 2)

        // A child that dies (the daemon restarted) is started again, but not every second.
        XCTAssertEqual(advertiser.update(plain), .on)
        children.running[children.running.count - 1] = false
        XCTAssertEqual(advertiser.update(plain), .unavailable)
        XCTAssertEqual(children.launched.count, 3)
        now = now.addingTimeInterval(AvahiAdvertiser.retryInterval)
        XCTAssertEqual(advertiser.update(plain), .on)
        XCTAssertEqual(children.launched.count, 4)
    }

    func testWithoutAvahiNothingRunsAndStatusSaysSo() throws {
        let children = FakeChildren()
        let advertiser = AvahiAdvertiser(executable: nil, launch: children.launch)
        let plain = try XCTUnwrap(ServerDiscovery.advert(server: server, port: 8788, bound: .lanOnly, listenerReady: true, pairing: false))
        XCTAssertEqual(advertiser.update(plain), .unavailable)
        XCTAssertEqual(advertiser.update(nil), .off, "nothing to advertise is off, Avahi or not")
        XCTAssertTrue(children.launched.isEmpty)
        XCTAssertNil(AvahiAdvertiser.findExecutable(environment: ["PATH": "/nonexistent"]).flatMap {
            $0.hasPrefix("/nonexistent") ? $0 : nil
        })
    }
}
