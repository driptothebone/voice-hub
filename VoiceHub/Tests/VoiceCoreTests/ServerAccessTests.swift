import Foundation
import XCTest
@testable import VoiceCore

final class ServerAccessTests: XCTestCase {
    func testSourceClassificationAndMappedIPv4() {
        let cases: [(String, ClientNetworkKind?)] = [
            ("127.0.0.1", .loopback), ("127.9.8.7", .loopback), ("::1", .loopback),
            ("::ffff:127.0.0.1", .loopback), ("10" + ".1.2.3", .lan),
            ("172" + ".16.0.1", .lan), ("172" + ".31.255.255", .lan),
            ("192" + ".168.5.4", .lan), ("169.254.1.2", .lan),
            ("fd" + "00::123", .lan), ("fc" + "42::1", .lan), ("fe" + "80::123%en0", .lan),
            ("100.64.0.1", .tailscale), ("100.127.255.255", .tailscale),
            ("::ffff:100.64.0.1", .tailscale),
            ("fd7a:115c:" + "a1e0::1", .tailscale),
            ("fd7a:115c:" + "a1e1::1", .lan), ("100.63.255.255", nil),
            ("100.128.0.1", nil), ("172.32.0.1", nil),
            ("169.255.1.2", nil), ("8.8.8.8", nil), ("2001:4860::1", nil),
            ("::ffff:8.8.8.8", nil), ("localhost", nil), ("", nil)
        ]
        for (address, expected) in cases {
            XCTAssertEqual(ClientNetworkKind.classify(address), expected, address)
        }
    }

    func testSwitchCombinationsAndWarning() {
        for policy in [ServerBindScope.loopback, .lanOnly, .tailscaleOnly, .network] {
            XCTAssertTrue(policy.allows(.loopback))
            XCTAssertEqual(policy.allows(.lan), policy.lan)
            XCTAssertEqual(policy.allows(.tailscale), policy.tailscale)
            XCTAssertFalse(policy.allows(nil))
            XCTAssertEqual(policy.allowsRemote, policy.lan || policy.tailscale)
            XCTAssertEqual(policy.bindHost == nil, policy.lan || policy.tailscale)
        }
        XCTAssertEqual(NetworkLaunchOverrides.bindScope(environment: ["VOICEHUB_SERVER_BIND": "network"]), .network)
        XCTAssertEqual(NetworkLaunchOverrides.bindScope(environment: ["VOICEHUB_SERVER_BIND": "lan"]), .lanOnly)
        XCTAssertEqual(NetworkLaunchOverrides.bindScope(environment: ["VOICEHUB_SERVER_BIND": "tailscale"]), .tailscaleOnly)
    }

    /// #89: only a LAN or Tailscale peer whose own switch is off is told
    /// "network closed"; loopback, unknown sources and open networks never.
    func testClosedNetworkIsNamedOnlyForASwitchedOffRemoteNetwork() {
        for policy in [ServerBindScope.loopback, .lanOnly, .tailscaleOnly, .network] {
            XCTAssertNil(policy.closedNetwork(for: .loopback))
            XCTAssertNil(policy.closedNetwork(for: nil))
            XCTAssertEqual(policy.closedNetwork(for: .lan), policy.lan ? nil : .lan)
            XCTAssertEqual(policy.closedNetwork(for: .tailscale), policy.tailscale ? nil : .tailscale)
        }
    }

    /// #89: container and VM bridges by interface name; real NICs and
    /// ordinary bridges (`br0`, macOS `bridge0`) are not.
    func testContainerBridgeNames() {
        for name in ["docker0", "docker_gwbridge", "br-3f2a9c1d7e11", "veth1a2b3c4", "veth1a2b3c4@if2",
                     "virbr0", "virbr0-nic", "cni0", "podman0", "podman1", "lxcbr0", "DOCKER0"] {
            XCTAssertTrue(ContainerBridges.isContainerBridge(name), name)
        }
        for name in ["eth0", "enp3s0", "en0", "wlan0", "wlp2s0", "br0", "bridge0", "bridge100",
                     "tailscale0", "utun3", "eno1", "lo", ""] {
            XCTAssertFalse(ContainerBridges.isContainerBridge(name), name)
        }
    }

    /// #89: a peer inside a container bridge's subnet is not a LAN client
    /// (it is unknown, so refused like a public address); a LAN peer outside
    /// it, Tailscale and loopback keep their class. IPv4-mapped peers follow
    /// the IPv4 subnet.
    func testPeersInsideAContainerSubnetAreNotLAN() {
        let docker = InterfaceSubnet(address: [172, 17, 0, 1], mask: [255, 255, 0, 0])
        let ula = InterfaceSubnet(address: [0xfd, 0, 0xde, 0xad] + [UInt8](repeating: 0, count: 11) + [1],
                                  mask: [UInt8](repeating: 0xff, count: 8) + [UInt8](repeating: 0, count: 8))
        let excluded = [docker, ula]
        let cases: [(String, ClientNetworkKind?)] = [
            ("172" + ".17.0.2", nil), ("172" + ".17.255.254", nil), ("::ffff:172" + ".17.0.2", nil),
            ("172" + ".18.0.2", .lan), ("192" + ".168.1.20", .lan), ("10" + ".0.0.2", .lan),
            ("fd" + "00:dead::5", nil), ("fd" + "00:beef::5", .lan),
            ("100.64.0.9", .tailscale), ("127.0.0.1", .loopback), ("::1", .loopback), ("8.8.8.8", nil),
        ]
        for (address, expected) in cases {
            XCTAssertEqual(ClientNetworkKind.classify(address, excluding: excluded), expected, address)
        }
        // A loopback "subnet" never excludes loopback; families never mix.
        let loopbackNet = InterfaceSubnet(address: [127, 0, 0, 1], mask: [255, 0, 0, 0])
        XCTAssertEqual(ClientNetworkKind.classify("127.0.0.1", excluding: [loopbackNet]), .loopback)
        XCTAssertFalse(docker.contains([UInt8](repeating: 0, count: 16)))
        // Without exclusions it is the plain classifier.
        XCTAssertEqual(ClientNetworkKind.classify("172" + ".17.0.2", excluding: []), .lan)
    }

    /// #89: `network status` no longer lists the Docker bridge (or any
    /// container bridge) under Local network, and only bridges' subnets are
    /// excluded for peers.
    func testInterfaceListDropsContainerBridges() {
        let lan = "192" + ".168.1.40"
        let entries: [NetworkInterfaces.Entry] = [
            .init(interface: "eth0", address: lan, subnet: nil),
            .init(interface: "docker0", address: "172" + ".17.0.1",
                  subnet: InterfaceSubnet(address: [172, 17, 0, 1], mask: [255, 255, 0, 0])),
            .init(interface: "br-3f2a9c1d7e11", address: "172" + ".18.0.1",
                  subnet: InterfaceSubnet(address: [172, 18, 0, 1], mask: [255, 255, 0, 0])),
            .init(interface: "virbr0", address: "192" + ".168.122.1",
                  subnet: InterfaceSubnet(address: [192, 168, 122, 1], mask: [255, 255, 255, 0])),
            .init(interface: "tailscale0", address: "100.64.0.10", subnet: nil),
        ]
        let listed = NetworkInterfaces.classify(interfaces: entries)
        XCTAssertEqual(listed.map(\.address), [lan, "100.64.0.10"])
        XCTAssertEqual(listed.map(\.kind), [.lan, .tailscale])
        XCTAssertEqual(NetworkInterfaces.containerSubnets(entries).count, 3)
        let subnets = NetworkInterfaces.containerSubnets(entries)
        XCTAssertNil(ClientNetworkKind.classify("192" + ".168.122.50", excluding: subnets))
        XCTAssertEqual(ClientNetworkKind.classify("192" + ".168.1.20", excluding: subnets), .lan)
    }

    /// The same on this machine's real interfaces (vacuous where there are
    /// no container bridges, as on a Mac): no bridge address is listed, and
    /// a peer at a bridge's own address is not a LAN client.
    func testRealInterfacesNeverListAContainerBridge() {
        let entries = NetworkInterfaces.entries()
        let listed = Set(NetworkInterfaces.addresses().map(\.address))
        for entry in entries where ContainerBridges.isContainerBridge(entry.interface) {
            let bare = String(entry.address.split(separator: "%").first ?? "")
            XCTAssertFalse(listed.contains(bare), "\(entry.interface) \(bare) listed as Local network")
            if entry.subnet != nil, ClientNetworkKind.classify(bare) == .lan {
                XCTAssertNil(NetworkInterfaces.classifyPeer(bare), "\(entry.interface) peer counted as LAN")
            }
        }
    }

    /// #89: the body a switched-off network gets, with the exact command.
    func testNetworkClosedResponse() throws {
        for (network, command) in [(ClientNetworkKind.lan, "voice-hub --yes network lan on"),
                                   (.tailscale, "voice-hub --yes network tailscale on")] {
            let response = VoiceModelsServer.networkClosedResponse(network)
            XCTAssertEqual(response.status, 403)
            XCTAssertEqual(response.contentType, "application/json")
            let body = try JSONSerialization.jsonObject(with: response.body) as? [String: String]
            XCTAssertEqual(body, ["error": "network_closed", "network": network.rawValue,
                                  "hint": "On the server run: \(command)"])
        }
    }

    func testLogRedactionAndRotation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ServerAccessLog(url: directory.appendingPathComponent("access.jsonl"))
        XCTAssertEqual(log.count(), 0)
        XCTAssertEqual(ServerAccessEntry.route("/jobs/private-job-id"), "/jobs/:id")
        XCTAssertEqual(ServerAccessEntry.route("/private-text-or-token"), "/other")
        XCTAssertEqual(ServerAccessEntry.route("/pair"), "/pair", "#96: pairing attempts are named")
        log.record(clientIP: "100.64.2.3", kind: .tailscale, method: "POST",
                   path: "/tts?text=secret", status: 401, durationMS: 27)
        log.flush()
        let first = try String(contentsOf: log.url)
        XCTAssertFalse(first.contains("secret"))
        XCTAssertFalse(first.contains("text="))
        XCTAssertTrue(first.contains("100.64.2.3"))
        XCTAssertTrue(first.contains("\"status\":401"))
        XCTAssertTrue(first.contains("\"durationMS\":27"))
        // Enough to force a trim: the oldest (private) entry is then gone.
        for _ in 0..<(ServerAccessLog.maximumEntries + ServerAccessLog.trimSlack) {
            log.record(clientIP: "127.0.0.1", kind: .loopback,
                       method: "GET", path: "/health", status: 200, durationMS: 1)
        }
        log.flush()
        XCTAssertEqual(log.count(), ServerAccessLog.maximumEntries)
        let data = try Data(contentsOf: log.url)
        XCTAssertEqual(data.filter { $0 == 10 }.count, ServerAccessLog.maximumEntries)
        XCTAssertLessThanOrEqual(data.count, ServerAccessLog.maximumBytes)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("100.64.2.3"))
        // Key name and auth are kept; an unknown auth value is dropped.
        log.record(clientIP: "100.64.2.3", kind: .tailscale, method: "POST", path: "/stt",
                   status: 200, durationMS: 5, keyName: "desk-pi", auth: "key")
        log.record(clientIP: "100.64.2.3", kind: .tailscale, method: "POST", path: "/stt",
                   status: 401, durationMS: 1, auth: "Bearer vhk_secret")
        log.flush()
        let tail = log.entries(limit: 2)
        XCTAssertEqual(tail.map(\.keyName), ["desk-pi", nil])
        XCTAssertEqual(tail.map(\.auth), ["key", nil])
        XCTAssertFalse(try String(contentsOf: log.url).contains("vhk_secret"))
        try Data(repeating: 65, count: ServerAccessLog.maximumBytes + 100).write(to: log.url)
        log.record(clientIP: "127.0.0.1", kind: .loopback,
                   method: "GET", path: "/health", status: 200, durationMS: 1)
        log.flush()
        XCTAssertEqual(log.count(), 1)
        XCTAssertLessThanOrEqual(try Data(contentsOf: log.url).count, ServerAccessLog.maximumBytes)
    }

    /// A request appends one line; the file is rewritten only when it grows
    /// `trimSlack` lines past the cap, and is then back to exactly the cap.
    /// Readers never see more than `maximumEntries`.
    func testAppendOnlyAndTrimBounds() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = ServerAccessLog(url: directory.appendingPathComponent("access.jsonl"))
        func record(_ n: Int, ip: String = "127.0.0.1") {
            for _ in 0..<n {
                log.record(clientIP: ip, kind: .loopback, method: "GET", path: "/health",
                           status: 200, durationMS: 1)
            }
            log.flush()
        }
        func lines() throws -> Int { try Data(contentsOf: log.url).filter { $0 == 10 }.count }
        record(1, ip: "127.0.0.9")
        let firstLine = try Data(contentsOf: log.url)
        record(9)
        XCTAssertEqual(try Data(contentsOf: log.url).prefix(firstLine.count), firstLine,
                       "earlier lines are left in place, not rewritten")
        XCTAssertEqual(try lines(), 10)
        record(ServerAccessLog.maximumEntries + ServerAccessLog.trimSlack - 10)
        XCTAssertEqual(try lines(), ServerAccessLog.maximumEntries + ServerAccessLog.trimSlack,
                       "no trim until the slack is used up")
        XCTAssertEqual(log.count(), ServerAccessLog.maximumEntries)
        XCTAssertEqual(log.entries(limit: 5000).count, ServerAccessLog.maximumEntries)
        record(1)
        XCTAssertEqual(try lines(), ServerAccessLog.maximumEntries, "a trim keeps exactly the newest cap")
        XCTAssertFalse(try String(contentsOf: log.url).contains("127.0.0.9"), "the oldest entry is gone")
        XCTAssertLessThanOrEqual(try Data(contentsOf: log.url).count, ServerAccessLog.maximumBytes)
        // A partial last line (crash mid-write, hand edit) is never glued onto.
        try FileManager.default.removeItem(at: log.url)
        try Data("{\"partial\"".utf8).write(to: log.url)
        record(1)
        let text = try String(contentsOf: log.url)
        XCTAssertEqual(text.split(separator: "\n").count, 2)
        XCTAssertEqual(log.entries(limit: 10).count, 1, "the partial line is skipped, the new one reads")
        XCTAssertEqual(log.count(), 2)
    }

    /// After the first read, count() answers from memory: deleting the file
    /// behind the log's back does not change it, and the next write notices.
    func testCountAnswersFromMemoryAfterWarmUp() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("access.jsonl")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // An existing log from an earlier run is counted once, lazily.
        let existing = ServerAccessLog(url: url)
        for _ in 0..<3 {
            existing.record(clientIP: "127.0.0.1", kind: .loopback, method: "GET", path: "/health",
                            status: 200, durationMS: 1)
        }
        existing.flush()
        let log = ServerAccessLog(url: url)
        XCTAssertEqual(log.count(), 3)
        log.record(clientIP: "127.0.0.1", kind: .loopback, method: "GET", path: "/health",
                   status: 200, durationMS: 1)
        log.flush()
        XCTAssertEqual(log.count(), 4)
        try FileManager.default.removeItem(at: url)
        XCTAssertEqual(log.count(), 4, "count() did not read the file")
        log.record(clientIP: "127.0.0.1", kind: .loopback, method: "GET", path: "/health",
                   status: 200, durationMS: 1)
        log.flush()
        XCTAssertEqual(log.count(), 1, "a missing file starts a fresh count")
        // A file replaced behind the log's back is recounted on the next write.
        try Data(String(repeating: "{}\n", count: 7).utf8).write(to: url)
        log.record(clientIP: "127.0.0.1", kind: .loopback, method: "GET", path: "/health",
                   status: 200, durationMS: 1)
        log.flush()
        XCTAssertEqual(log.count(), 8)
    }
}
