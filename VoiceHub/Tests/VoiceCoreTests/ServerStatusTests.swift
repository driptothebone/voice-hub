import XCTest
@testable import VoiceCore

/// Each server's light in Settings > Models, the Connect probe against a
/// fake speech server, and the add/edit form checks (issues #54, #80).
final class ServerStatusTests: XCTestCase {
    private let key = "vhk_test0054_fakeSecretForTestsOnly0123456789"
    private let fast = ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05)
    private var server: FakeSpeechServer?

    override func tearDown() {
        server?.stop()
        server = nil
        super.tearDown()
    }

    private let healthy: [String: Any] = ["status": "ok", "whisper": true, "kokoro": true, "piper": false]

    private func run(_ handler: @escaping (FakeSpeechServer.Request) -> FakeSpeechServer.Answer) throws -> ServerProbe.Result {
        let fake = try FakeSpeechServer(handler: handler)
        server = fake
        let endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: fake.port))
        return ServerProbe.run(SpeechServerClient(endpoint: endpoint, key: key, limits: fast))
    }

    private func probe(_ handler: @escaping (FakeSpeechServer.Request) -> FakeSpeechServer.Answer) throws -> ServerLight {
        try run(handler).light
    }

    /// The speech server's answer to Connect's empty `POST /stt` once the
    /// key was accepted with the `stt` scope.
    static let emptyBody = FakeSpeechServer.json(400, ["error": "empty body"])

    /// `/health` answers `health`, `/voices` answers `voices`, `/stt` answers `stt`.
    private func probe(health: FakeSpeechServer.Answer? = nil, voices: FakeSpeechServer.Answer,
                       stt: FakeSpeechServer.Answer = ServerStatusTests.emptyBody) throws -> ServerLight {
        let healthAnswer = health ?? FakeSpeechServer.json(200, healthy)
        return try probe { request in
            switch request.path {
            case "/health": return healthAnswer
            case "/voices": return voices
            default: return stt
            }
        }
    }

    private let voiceList = FakeSpeechServer.json(200, ["engine": "kokoro", "default": "River",
                                                    "voices": [["id": "af_river", "name": "River"]]])

    // MARK: Probe

    func testReadyWhenTheServerAnswersAndAcceptsTheKeyForBothScopes() throws {
        let light = try probe(voices: voiceList)
        XCTAssertEqual(light, .ready(ServerEngines(whisper: true, kokoro: true, piper: false)))
        XCTAssertEqual(light.titleKey, "Ready")
        XCTAssertEqual(light.tone, .good)
        XCTAssertFalse(light.detailIsWarning)

        let requests = try XCTUnwrap(server?.requests)
        XCTAssertEqual(requests.map(\.path), ["/health", "/voices", "/stt"],
                       "health is open, so the key is proven by a route needing tts, then one needing stt")
        XCTAssertEqual(requests.map(\.method), ["GET", "GET", "POST"])
        XCTAssertEqual(requests.last?.body, Data(), "no audio is sent to check the stt scope")
        XCTAssertTrue(requests.allSatisfy { $0.headers["authorization"] == "Bearer \(key)" })
    }

    func testTheServersOwnNameComesBackWithTheLight() throws {
        let result = try run { request in
            switch request.path {
            case "/health": return FakeSpeechServer.json(200, ["status": "ok", "whisper": true, "kokoro": true,
                                                               "name": "  studio\nlinux "])
            case "/voices": return self.voiceList
            default: return Self.emptyBody
            }
        }
        XCTAssertEqual(result.reportedName, "studio linux", "cleaned like a typed name")
        XCTAssertEqual(result.light.tone, .good)

        server?.stop()
        let older = try run { request in
            request.path == "/health" ? FakeSpeechServer.json(200, self.healthy)
                : request.path == "/voices" ? self.voiceList : Self.emptyBody
        }
        XCTAssertNil(older.reportedName, "a server that reports no name gets none invented")
    }

    func testAKeyWithoutTheSTTScopeIsABadKeyEvenThoughReadAloudWorks() throws {
        let light = try probe(voices: voiceList,
                              stt: FakeSpeechServer.json(403, ["error": "forbidden", "reason": "missing_scope",
                                                               "required_scope": "stt"]))
        XCTAssertEqual(light, .badKey(.missingScope))
        XCTAssertTrue(light.detailKey.contains("voice-hub --yes pair"), light.detailKey)
    }

    func testAKeyWithoutTheTTSScopeIsABadKeyAndSTTIsNotAsked() throws {
        let light = try probe(voices: FakeSpeechServer.json(403, ["error": "forbidden", "reason": "missing_scope",
                                                              "required_scope": "tts"]))
        XCTAssertEqual(light, .badKey(.missingScope))
        XCTAssertEqual(light.detailKey,
                       "The key needs both Speech to text and Text to speech. Use Pair again… (on the server: voice-hub --yes pair <name>).")
        XCTAssertEqual(server?.requests.map(\.path), ["/health", "/voices"])
    }

    func testWhisperOffOnTheServerStillProvesTheSTTScope() throws {
        let light = try probe(health: FakeSpeechServer.json(200, ["status": "ok", "whisper": false, "kokoro": true]),
                              voices: voiceList,
                              stt: FakeSpeechServer.json(503, ["error": "whisper disabled"]))
        XCTAssertEqual(light, .ready(ServerEngines(whisper: false, kokoro: true, piper: false)))
        XCTAssertTrue(light.detailIsWarning)
        XCTAssertEqual(light.detailKey, "Whisper is off on this server, so the next one or this Mac transcribes.")
    }

    func testAnUndocumentedAnswerToTheEmptySTTRequestIsOffline() throws {
        XCTAssertEqual(try probe(voices: voiceList, stt: FakeSpeechServer.json(200, ["text": "?"])), .offline(.error),
                       "an empty body must never be transcribed")
        server?.stop()
        XCTAssertEqual(try probe(voices: voiceList, stt: FakeSpeechServer.json(400, ["error": "something else"])),
                       .offline(.error))
        server?.stop()
        XCTAssertEqual(try probe(voices: voiceList,
                                 stt: FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "revoked_key"])),
                       .badKey(.revoked))
    }

    func testVoices503MeansTheKeyWasAcceptedAndReadAloudIsOff() throws {
        let light = try probe(health: FakeSpeechServer.json(200, ["status": "ok", "whisper": true, "kokoro": false]),
                              voices: FakeSpeechServer.json(503, ["error": "kokoro off", "reason": "disabled"]))
        XCTAssertEqual(light, .ready(ServerEngines(whisper: true, kokoro: false, piper: false)))
        XCTAssertEqual(light.detailKey, "Read-aloud is off on this server, so the next one or this Mac reads aloud.")
        XCTAssertEqual(server?.requests.map(\.path), ["/health", "/voices", "/stt"], "stt is still checked")
    }

    func testBadKeyNamesWhatIsWrongWithIt() throws {
        let cases: [(String, ServerKeyProblem)] = [("invalid_key", .invalid), ("revoked_key", .revoked),
                                               ("expired_key", .expired), ("missing_key", .missing),
                                               ("something_new", .invalid)]
        for (reason, problem) in cases {
            let light = try probe(voices: FakeSpeechServer.json(401, ["error": "unauthorized", "reason": reason]))
            XCTAssertEqual(light, .badKey(problem), reason)
            XCTAssertEqual(light.titleKey, "Bad key")
            XCTAssertEqual(light.tone, .warning)
            server?.stop()
        }
    }

    func testRefusedBeforeAnyKeyCheckIsOffline() throws {
        let light = try probe(health: FakeSpeechServer.json(403, ["error": "forbidden"]), voices: voiceList)
        XCTAssertEqual(light, .offline(.refused))
        XCTAssertEqual(server?.requests.count, 1, "nothing else is asked once health failed")
    }

    func testNothingListeningIsOfflineAtOnce() throws {
        let port = try FakeSpeechServer.closedPort()
        let endpoint = try XCTUnwrap(ServerEndpoint(host: "127.0.0.1", port: port))
        let started = Date()
        let light = ServerProbe.run(SpeechServerClient(endpoint: endpoint, key: key, limits: fast)).light
        XCTAssertEqual(light, .offline(.unreachable))
        XCTAssertEqual(light.titleKey, "Offline")
        XCTAssertEqual(light.tone, .problem)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
    }

    func testAServerThatNeverAnswersIsOfflineWithinTheTimeLimit() throws {
        let started = Date()
        let light = try probe { _ in .hang }
        XCTAssertEqual(light, .offline(.timeout))
        XCTAssertLessThan(Date().timeIntervalSince(started), fast.quickRequest + 1.5,
                          "the light never waits longer than one bounded request")
    }

    func testServerErrorsAndOddAnswersAreOffline() throws {
        XCTAssertEqual(try probe(health: FakeSpeechServer.json(500, ["error": "boom"]), voices: voiceList), .offline(.error))
        server?.stop()
        XCTAssertEqual(try probe(health: .reply(status: 200, contentType: "text/html", body: Data("<html>".utf8)),
                                 voices: voiceList), .offline(.error))
        server?.stop()
        // A connection closed without an answer is a lost connection or a bad
        // response depending on the platform (see SpeechServerClientTests); both are Offline.
        let closed = try probe(voices: .close)
        XCTAssertTrue(closed == .offline(.unreachable) || closed == .offline(.error), "\(closed)")
    }

    // MARK: Light

    func testEveryClientErrorMapsToALight() {
        let expected: [(SpeechServerError, ServerLight)] = [
            (.notConfigured, .notSetUp),
            (.unreachable, .offline(.unreachable)),
            (.cancelled, .offline(.unreachable)),
            (.timeout, .offline(.timeout)),
            (.unauthorized(reason: nil), .badKey(.invalid)),
            (.unauthorized(reason: "expired_key"), .badKey(.expired)),
            (.forbidden(reason: "missing_scope"), .badKey(.missingScope)),
            (.forbidden(reason: nil), .offline(.refused)),
            (.unavailable(message: nil), .offline(.error)),
            (.serverError(status: 500, message: nil), .offline(.error)),
            (.jobFailed(message: nil), .offline(.error)),
            (.badResponse(detail: "x"), .offline(.error)),
            (.unreadableAudio, .offline(.error)),
            (.blockedOnThisMac, .offline(.blockedOnThisMac)),
        ]
        for (error, light) in expected {
            XCTAssertEqual(ServerLight.from(error), light, "\(error)")
        }
    }

    func testEveryLightHasALabelAndADetailInEnglishAndFrench() throws {
        let lights: [ServerLight] = [
            .notSetUp, .notChecked, .checking,
            .ready(ServerEngines(whisper: true, kokoro: true, piper: false)),
            .ready(ServerEngines(whisper: true, kokoro: false, piper: false)),
            .ready(ServerEngines(whisper: false, kokoro: false, piper: true)),
            .ready(ServerEngines(whisper: false, kokoro: false, piper: false)),
            .offline(.unreachable), .offline(.timeout), .offline(.refused), .offline(.error),
            .offline(.blockedOnThisMac),
            .badKey(.missing), .badKey(.invalid), .badKey(.revoked), .badKey(.expired), .badKey(.missingScope),
        ]
        let errors: [ServerFormError] = [.missingHost, .invalidHost, .invalidPort, .missingKey, .invalidKey,
                                         .keychainFailed, .tooManyServers]
        let keys = Set(lights.flatMap { [$0.titleKey, $0.detailKey] } + errors.map(\.messageKey))
        XCTAssertEqual(Set(lights.map(\.titleKey)), ["Not set up", "Not checked", "Checking…", "Ready", "Offline", "Bad key"])
        for locale in ["en", "fr"] {
            let strings = try localized(locale)
            let missing = keys.filter { strings[$0] == nil }.sorted()
            XCTAssertTrue(missing.isEmpty, "\(locale) is missing \(missing)")
        }
        for text in keys {
            XCTAssertFalse(text.contains("GX"), "no machine is named in the app: \(text)")
        }
    }

    /// Issue #74: NSURLError -1022 never reached the server, so Settings says the
    /// problem is this Mac's build, not "A speech server answered with an error".
    func testAnATSRefusalSaysTheProblemIsThisMacsBuildNotTheServer() throws {
        let light = ServerLight.from(SpeechServerClient.transportError(NSError(domain: NSURLErrorDomain, code: -1022)))
        XCTAssertEqual(light, .offline(.blockedOnThisMac))
        XCTAssertEqual(light.titleKey, "Offline")
        XCTAssertEqual(light.tone, .problem)
        XCTAssertTrue(light.detailIsWarning)
        XCTAssertNotEqual(light.detailKey, ServerLight.offline(.error).detailKey)
        XCTAssertFalse(light.detailKey.contains("answered"), light.detailKey)
        for needed in ["This Mac", "-1022", "nothing reached the server", "not at fault"] {
            XCTAssertTrue(light.detailKey.contains(needed), "missing \(needed): \(light.detailKey)")
        }
        let french = try XCTUnwrap(try localized("fr")[light.detailKey])
        XCTAssertNotEqual(french, light.detailKey, "French must be translated")
        XCTAssertTrue(french.contains("-1022") && french.contains("ce Mac"), french)
        XCTAssertEqual(try localized("en")[light.detailKey], light.detailKey)
    }

    func testTheLightsToneSeparatesReadyOfflineAndBadKey() {
        XCTAssertEqual(ServerLight.ready(ServerEngines(whisper: true, kokoro: true, piper: true)).tone, .good)
        XCTAssertEqual(ServerLight.offline(.timeout).tone, .problem)
        XCTAssertEqual(ServerLight.badKey(.revoked).tone, .warning)
        XCTAssertEqual(ServerLight.notSetUp.tone, .off)
        XCTAssertEqual(ServerLight.checking.tone, .off)
    }

    // MARK: Form

    func testTheFormNeedsANumericAddress() {
        XCTAssertEqual(ServerForm(host: "  ", port: "8788", key: key).check(hasSavedKey: false), .failure(.missingHost))
        XCTAssertEqual(ServerForm(host: "studio.tail1234.ts.net", port: "8788", key: key).check(hasSavedKey: false),
                       .failure(.invalidHost))
        XCTAssertEqual(ServerForm(host: "100.64.0.7:8788", port: "8788", key: key).check(hasSavedKey: false),
                       .failure(.invalidHost))
        XCTAssertEqual(ServerForm(host: "100.1", port: "8788", key: key).check(hasSavedKey: false),
                       .failure(.invalidHost))
    }

    func testTheFormNeedsAPortInTheServersRange() {
        for port in ["", "80", "1023", "65536", "eighty", "8788.5", "-8788"] {
            XCTAssertEqual(ServerForm(host: "100.64.0.7", port: port, key: key).check(hasSavedKey: true),
                           .failure(.invalidPort), port)
        }
        XCTAssertEqual(try ServerForm(host: "100.64.0.7", port: " 1024 ", key: "").check(hasSavedKey: true).get().endpoint.port,
                       1024)
    }

    func testTheFormCleansTheNameAndAnEmptyNameMeansTheServersOwn() throws {
        let named = try ServerForm(name: "  Studio \n Linux ", host: "100.64.0.7", port: "8788", key: key)
            .check(hasSavedKey: false).get()
        XCTAssertEqual(named.name, "Studio Linux")
        let unnamed = try ServerForm(name: " ", host: "100.64.0.7", port: "8788", key: key).check(hasSavedKey: false).get()
        XCTAssertEqual(unnamed.name, "")
    }

    func testTheFormKeepsTheSavedKeyWhenNoneIsTyped() throws {
        XCTAssertEqual(ServerForm(host: "100.64.0.7", port: "8788", key: "").check(hasSavedKey: false),
                       .failure(.missingKey))
        let kept = try ServerForm(host: "[2001:DB8::7]", port: "8788", key: "  ").check(hasSavedKey: true).get()
        XCTAssertEqual(kept.endpoint, ServerEndpoint(host: "2001:db8::7", port: 8788))
        XCTAssertNil(kept.newKey)
    }

    func testTheFormTrimsANewKeyAndRefusesOneThatCannotWork() throws {
        let checked = try ServerForm(host: "100.64.0.7", port: "8788", key: "  \(key)\n").check(hasSavedKey: true).get()
        XCTAssertEqual(checked.newKey, key)
        XCTAssertEqual(ServerForm(host: "100.64.0.7", port: "8788", key: "vhk_a b").check(hasSavedKey: true),
                       .failure(.invalidKey))
        XCTAssertEqual(ServerForm(host: "100.64.0.7", port: "8788", key: "vhk_clé").check(hasSavedKey: true),
                       .failure(.invalidKey))
    }

    func testTheTypedKeyNeverReachesALog() {
        let form = ServerForm(name: "Studio", host: "100.64.0.7", port: "8788", key: key)
        var dumped = ""
        dump(form, to: &dumped)
        for text in [form.description, form.debugDescription, "\(form)", String(reflecting: form), dumped] {
            XCTAssertFalse(text.contains(key), text)
            XCTAssertFalse(text.contains("fakeSecret"), text)
        }
        let messages = [ServerFormError.invalidKey, .missingKey, .keychainFailed].map(\.messageKey)
        XCTAssertFalse(messages.contains { $0.contains("vhk_") })
    }

    // MARK: Helpers

    private func localized(_ locale: String) throws -> [String: String] {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Localizations/\(locale).lproj/Localizable.strings")
        guard let dictionary = NSDictionary(contentsOf: url) as? [String: String] else {
            throw XCTSkip("missing \(locale) strings at \(url.path)")
        }
        return dictionary
    }
}
