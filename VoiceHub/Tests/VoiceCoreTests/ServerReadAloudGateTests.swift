import XCTest
@testable import VoiceCore

/// The Speak / Speak Selection gate with the speech servers selected (issue #62): with
/// no local model the button is enabled while the server is not known to be down,
/// says why it is disabled while the server is skipped after being unreachable,
/// and the engine switch still refuses. This Mac alone is unchanged.
/// Foundation only, apart from the source check of `TTSSection.swift`.
final class ServerReadAloudGateTests: XCTestCase {
    private let key = "vhk_test0001_fakeSecretForTestsOnly0123456789"
    private var server: FakeSpeechServer?

    override func tearDown() {
        server?.stop()
        server = nil
        super.tearDown()
    }

    private func block(on: Bool, installed: Bool, _ gx: ServerRouteState) -> ReadAloudBlock? {
        ServerEntryGates.readAloudBlock(switchOn: on, installedHere: installed, gx: gx)
    }

    private let skipped = ServerRouteState.coolingDown(reason: "unreachable", until: Date(timeIntervalSince1970: 1_794_400_030))

    // MARK: Decisions

    func testSpeakStartsWithNoLocalModelWhenTheServerIsSelected() {
        // The reviewer's case: server selected, switch on, no backup → enabled.
        XCTAssertNil(block(on: true, installed: false, .ready))
        XCTAssertNil(block(on: true, installed: true, .ready))
    }

    func testThisMacAloneKeepsTheOldGate() {
        // Same answers as the old `selectedEngineDisabled || selectedEngineMissing`.
        XCTAssertEqual(block(on: true, installed: false, .notSelected), .notInstalled)
        XCTAssertEqual(block(on: false, installed: false, .notSelected), .notInstalled,
                       "not installed comes first: the popover's notice explains it, no 'is off' line")
        XCTAssertEqual(block(on: false, installed: true, .notSelected), .engineOff)
        XCTAssertNil(block(on: true, installed: true, .notSelected))
    }

    func testTheEngineSwitchStillRefusesOnTheServer() {
        for gx in [ServerRouteState.ready, skipped] {
            XCTAssertEqual(block(on: false, installed: false, gx), .engineOff)
            XCTAssertEqual(block(on: false, installed: true, gx), .engineOff)
        }
    }

    func testAnUnreachableServerWithNoBackupIsRefusedWithAReason() {
        XCTAssertEqual(block(on: true, installed: false, skipped), .serverUnavailable)
        XCTAssertNil(block(on: true, installed: true, skipped), "the backup reads it while the servers are skipped")
        for engine in TTSEngine.allCases {
            let notice = ServerEntryGates.readAloudUnavailableNotice(engine: engine)
            XCTAssertTrue(notice.hasPrefix("No speech server is available"), notice)
            XCTAssertTrue(notice.contains(engine.rawValue), notice)
        }
    }

    // MARK: Router state, through the real client on loopback

    private func router(_ endpoint: ServerEndpoint, selected: Bool = true, clock: ServerTestClock,
                        changes: ServerNotes) -> SpeechServerRouter {
        let secret = key
        return SpeechServerRouter(
            isSelected: { selected },
            makeClient: {
                SpeechServerClient(endpoint: endpoint, key: secret,
                               limits: ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05))
            },
            log: nil, budget: ServerRoutingBudget(sttBase: 1, sttPerAudioSecond: 0, ttsBase: 1, ttsPerCharacter: 0,
                                              cooldown: 30),
            now: clock.read, stateChanged: { changes.add("changed") })
    }

    private func speak(_ gx: SpeechServerRouter) {
        _ = gx.synthesize(ServerSpeechRequest(text: "Hello", engine: "kokoro", format: "wav"),
                          source: .readAloud, localAvailable: false)
    }

    func testThisMacSelectedIsNotSelected() throws {
        let dead = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let gx = router(dead, selected: false, clock: ServerTestClock(), changes: ServerNotes())
        XCTAssertEqual(gx.state(), .notSelected)
        speak(gx)
        XCTAssertEqual(gx.state(), .notSelected, "the server is not contacted, so nothing is learned")
    }

    func testAnUnreachableServerDisablesSpeakUntilTheCooldownEnds() throws {
        let clock = ServerTestClock()
        let changes = ServerNotes()
        let dead = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: try FakeSpeechServer.closedPort()))
        let gx = router(dead, clock: clock, changes: changes)
        XCTAssertEqual(gx.state(), .ready, "not known to be down before any request")
        XCTAssertNil(block(on: true, installed: false, gx.state()))

        speak(gx)
        let until = clock.read().addingTimeInterval(30)
        XCTAssertEqual(gx.state(), .coolingDown(reason: "unreachable", until: until))
        XCTAssertEqual(changes.lines.count, 1, "the UI is told the cool-down started")
        XCTAssertEqual(block(on: true, installed: false, gx.state()), .serverUnavailable)
        XCTAssertNil(block(on: true, installed: true, gx.state()))

        clock.advance(29)
        XCTAssertEqual(block(on: true, installed: false, gx.state()), .serverUnavailable)
        clock.advance(1)
        XCTAssertEqual(gx.state(), .ready, "the end is reported by state(), at `until`")
        XCTAssertNil(block(on: true, installed: false, gx.state()))
    }

    func testAFastRefusalDoesNotDisableSpeak() throws {
        // 401 comes back at once: no cool-down, so the next request tries the server again.
        let fake = try FakeSpeechServer { _ in FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "invalid_key"]) }
        server = fake
        let changes = ServerNotes()
        let gx = router(try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: fake.port)),
                        clock: ServerTestClock(), changes: changes)
        speak(gx)
        XCTAssertEqual(gx.state(), .ready)
        XCTAssertTrue(changes.lines.isEmpty)
    }

    // MARK: The real button uses this gate

    private func source(_ relative: String) throws -> String {
        // …/VoiceHub/Tests/VoiceCoreTests/<this file>
        let root = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }

    func testTheSpeakButtonIsDisabledOnlyByTheServerAwareGate() throws {
        let section = try source("Sources/VoiceCore/TTSSection.swift")
        XCTAssertTrue(section.contains(".disabled(appState.readAloudBlock != nil)"),
                      "Speak / Speak Selection must use VoiceAppState.readAloudBlock")
        for localOnly in ["kokoroAvailable()", "piperAvailable", "kokoroLoaded", "piperLoaded"] {
            XCTAssertFalse(section.contains(localOnly),
                           "TTSSection must not gate on \(localOnly) itself: it ignores the speech servers choice")
        }
        XCTAssertTrue(section.contains("readAloudBlock == .serverUnavailable"), "the disabled button says why")

        let state = try source("Sources/VoiceCore/VoiceAppState.swift")
        guard let start = state.range(of: "var readAloudBlock: ReadAloudBlock? {") else {
            return XCTFail("VoiceAppState.readAloudBlock is missing")
        }
        let body = String(state[start.upperBound...].prefix(600))
        XCTAssertEqual(body.components(separatedBy: "gx: serverRoute").count - 1, 2,
                       "both engines are decided with the server route")
    }
}
