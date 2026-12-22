import Foundation
import XCTest
@testable import VoiceCore

/// A Voice Hub server for the path tests (issue #80 PR 3): a `FakeSpeechServer`
/// on loopback that answers `/health`, the Connect probes, `/server/info`
/// and speech jobs like a real one, and records every request. Down = its
/// address dials a closed port (connection refused, nothing sent).
final class FakeVoiceHub {
    /// nil: an older server (no `id` in `/health`).
    var id: String?
    /// What `/server/info` says; `.none`: `404` (an older server).
    /// `unavailable`: `503`, as a server that is restarting (#116).
    enum Info { case same, other(String), notFound, garbage, hang, unauthorized, unavailable }
    var info: Info = .same
    /// The key probe (`/voices`) is read, then closed without an answer.
    var dropsKeyProbe = false
    var name = "speech-box"
    var platform = "linux"
    /// The key this server accepts; any other is `401 invalid_key`.
    var acceptedKey: String?
    var refusal = "invalid_key"
    /// Answers every request with `403 network_closed` for that network.
    var closedNetwork: String?
    var up = true
    var reportedAddresses: [(String, String)] = []
    var models = #"{"stt":["large-v3"],"tts":{"kokoro":54,"piper":0}}"#
    var transcript = "hello from the server"
    /// Reads a speech request whole, then closes without an answer.
    var dropsSpeech = false
    /// Reads a speech request whole, then never answers (a timeout after sending).
    var hangsSpeech = false

    // #96 pairing codes. `pairingCode` nil: no window (`/health` says
    // `pairing: false`, `POST /pair` is `pairing_closed`).
    var pairingCode: String?
    var pairingTriesLeft = PairingWindow.maximumWrongCodes
    /// The key the right code hands over; it becomes `acceptedKey`.
    var pairedKey = "vhk_paired01_keyFromAPairingCodeForTests0123456789"
    /// The name `POST /pair` gives the key (`voice-hub --yes pair <name>`).
    var pairedKeyName = "my-macbook"
    /// The server ID `POST /pair` reports (default: `id`).
    var pairedServerID: String?
    /// What `/health` says about `pairing`, when it should differ from the window.
    var healthSaysPairing: Bool?
    enum PairBehaviour { case normal, notFound, dropAfterUse, failAfterUse, noPairingField }
    var pairBehaviour = PairBehaviour.normal
    /// The name `/server/info` gives the key that asked (`key.name`); nil:
    /// it gives none (as for a key without a name).
    var infoKeyName: String? = "my-macbook"
    /// Runs once, while the first `/server/info` is being answered: an edit
    /// that lands between a check's key read and its write.
    var whileAnsweringInfo: (() -> Void)?

    private(set) var server: FakeSpeechServer!

    init(id: String?, acceptedKey: String?) throws {
        self.id = id
        self.acceptedKey = acceptedKey
        server = try FakeSpeechServer { [unowned self] request in self.answer(request) }
    }

    var requests: [FakeSpeechServer.Request] { server.requests }
    /// "GET /health" lines in order.
    var log: [String] { requests.map { "\($0.method) \($0.path)" } }
    /// Requests that carried an `Authorization` header.
    var keyed: [String] { requests.filter { $0.headers["authorization"] != nil }.map { "\($0.method) \($0.path)" } }

    func stop() { server.stop() }

    private func keyOK(_ request: FakeSpeechServer.Request) -> Bool {
        guard let acceptedKey else { return false }
        return request.headers["authorization"] == "Bearer \(acceptedKey)"
    }

    /// `POST /pair` as the server answers it (`PairingExchange`).
    private func pair(_ request: FakeSpeechServer.Request) -> FakeSpeechServer.Answer {
        if pairBehaviour == .notFound { return FakeSpeechServer.json(404, ["error": "not found"]) }
        guard let expected = pairingCode else {
            return .reply(status: 403, contentType: "application/json", body: PairingExchange.closedResponse.body)
        }
        guard request.headers["authorization"] == nil,
              let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
              let typed = object["code"] as? String else {
            return FakeSpeechServer.json(400, ["error": "bad request", "reason": "bad_body"])
        }
        guard PairingWindow.normalized(typed) == PairingWindow.normalized(expected) else {
            pairingTriesLeft -= 1
            if pairingTriesLeft <= 0 { pairingCode = nil }
            return FakeSpeechServer.json(403, ["error": "forbidden", "reason": "wrong_code", "tries_left": max(0, pairingTriesLeft)])
        }
        pairingCode = nil
        acceptedKey = pairedKey
        switch pairBehaviour {
        case .dropAfterUse: return .close
        case .failAfterUse:
            return FakeSpeechServer.json(500, ["error": "pairing_failed", "hint": "On the server run: voice-hub --yes pair my-macbook"])
        default:
            var body: [String: Any] = ["key": pairedKey, "key_name": pairedKeyName, "scopes": ["stt", "tts"]]
            if let reported = pairedServerID ?? id { body["server_id"] = reported }
            return FakeSpeechServer.json(200, body)
        }
    }

    private func answer(_ request: FakeSpeechServer.Request) -> FakeSpeechServer.Answer {
        if let closedNetwork {
            return .reply(status: 403, contentType: "application/json", body: Data(
                #"{"error":"network_closed","network":"\#(closedNetwork)","hint":"On the server run: voice-hub network \#(closedNetwork) on"}"#.utf8))
        }
        if request.method == "GET", request.path == "/health" {
            var body: [String: Any] = ["status": "ok", "whisper": true, "kokoro": true, "piper": false, "name": name,
                                       "version": "1.6.60", "app": "Voice Hub"]
            if let id { body["id"] = id; body["platform"] = platform }
            if id != nil, pairBehaviour != .noPairingField, pairBehaviour != .notFound {
                body["pairing"] = healthSaysPairing ?? (pairingCode != nil)
            }
            return FakeSpeechServer.json(200, body)
        }
        if request.method == "POST", request.path == "/pair" { return pair(request) }
        guard keyOK(request) else { return FakeSpeechServer.json(401, ["error": "unauthorized", "reason": refusal]) }
        switch (request.method, request.path) {
        case ("GET", "/voices"):
            if dropsKeyProbe { return .close }
            return FakeSpeechServer.json(200, ["engine": "kokoro", "default": "af_heart", "voices": [["id": "af_heart"]]])
        case ("POST", "/stt") where request.body.isEmpty:
            return FakeSpeechServer.json(400, ["error": "empty body"])
        case ("POST", "/stt"), ("POST", "/tts"):
            // After the whole request arrived: a failure no other path may repeat.
            if dropsSpeech { return .close }
            if hangsSpeech { return .hang }
            return request.path == "/stt" ? FakeSpeechServer.json(202, ["id": "job-1", "state": "queued"])
                : FakeSpeechServer.json(202, ["id": "job-2", "state": "queued"])
        case ("GET", "/jobs/job-1"):
            return FakeSpeechServer.json(200, ["id": "job-1", "state": "done", "text": transcript])
        case ("GET", "/jobs/job-2"):
            return FakeSpeechServer.json(200, ["id": "job-2", "state": "done"])
        case ("GET", "/jobs/job-2/result"):
            return .reply(status: 200, contentType: "audio/wav", body: ServerAudioFixtures.pcmWAV)
        case ("GET", "/server/info"):
            switch info {
            case .notFound: return FakeSpeechServer.json(404, ["error": "not found"])
            case .garbage: return .reply(status: 200, contentType: "application/json", body: Data("{not json".utf8))
            case .hang: return .hang
            case .unavailable: return FakeSpeechServer.json(503, ["error": "unavailable"])
            case .unauthorized: return FakeSpeechServer.json(401, ["error": "unauthorized", "reason": "invalid_key"])
            case .same, .other:
                if let edit = whileAnsweringInfo {
                    whileAnsweringInfo = nil
                    edit()
                }
                var reportedID = id ?? ""
                if case .other(let other) = info { reportedID = other }
                let keyName = infoKeyName.map { #""name":"\#($0)","# } ?? ""
                let list = reportedAddresses.map { #"{"network":"\#($0.1)","address":"\#($0.0)","open":true}"# }
                    .joined(separator: ",")
                let json = #"{"id":"\#(reportedID)","name":"\#(name)","platform":"\#(platform)","version":"1.6.60","port":8788,"addresses":[\#(list)],"models":\#(models),"key":{\#(keyName)"scopes":["stt","tts"],"expires_at":null}}"#
                return .reply(status: 200, contentType: "application/json", body: Data(json.utf8))
            }
        default:
            return FakeSpeechServer.json(404, ["error": "not found"])
        }
    }
}

/// The addresses of the path tests and the hubs behind them.
final class PathTestNetwork {
    private let lock = NSLock()
    private var hubs: [String: FakeVoiceHub] = [:]
    private let closedPort: Int
    var environment = SpeechServerPaths.Environment(fingerprint: "en0|198.51.100.0/24", hasTailscale: true)
    /// Every dial: host, and whether it carried a key.
    private(set) var dials: [(host: String, keyed: Bool)] = []

    init() throws { closedPort = try FakeSpeechServer.closedPort() }

    /// Every hub ever placed, so a replaced one outlives requests still in flight.
    private var retained: [FakeVoiceHub] = []

    func place(_ hub: FakeVoiceHub, at host: String) {
        lock.lock(); hubs[host] = hub; retained.append(hub); lock.unlock()
    }

    func hub(_ host: String) -> FakeVoiceHub? { lock.lock(); defer { lock.unlock() }; return hubs[host] }

    var currentEnvironment: SpeechServerPaths.Environment { lock.lock(); defer { lock.unlock() }; return environment }

    func setEnvironment(_ value: SpeechServerPaths.Environment) { lock.lock(); environment = value; lock.unlock() }

    func dialledHosts() -> [String] { lock.lock(); defer { lock.unlock() }; return dials.map(\.host) }

    /// Every dial so far, in order, and whether it carried a key.
    func dialSnapshot() -> [(host: String, keyed: Bool)] { lock.lock(); defer { lock.unlock() }; return dials }

    /// The real client, pointed at the hub placed at `endpoint.host` (or a
    /// closed port when none is there or it is down).
    func dial(_ endpoint: ServerEndpoint, _ key: String?, _ limits: ServerTimeLimits) -> SpeechServerService {
        lock.lock()
        dials.append((endpoint.host, key != nil))
        let hub = hubs[endpoint.host]
        lock.unlock()
        let port = hub.flatMap { $0.up ? $0.server.port : nil } ?? closedPort
        let target = ServerEndpoint(host: "127.0.0.1", port: port)!
        return SpeechServerPaths.clientDial(target, key, limits)
    }

    func stop() { lock.lock(); let all = retained; lock.unlock(); all.forEach { $0.stop() } }
}

/// A throwaway suite whose values are the platform's preferences
/// (`.platform`, the default) or live only in this object (`.memory`).
///
/// `.memory` is for tests of the store, writer and models that don't test
/// persistence (#16): nothing reaches the platform's preferences daemon, so
/// a write it drops or a flush it fails or stalls on a loaded machine can't
/// change their result. `synchronize()` reports saved, as there is nothing to
/// flush. Like every `Suite`, it drops writes once `ThrowawayDefaults.remove`
/// took its suite away. Tests of saving, flushing and relaunching keep
/// `.platform`.
///
/// Every speech-server test class that isn't about persistence uses
/// `.memory` (#16, #21, #29), and so does the settings registry's (#34).
/// Each checks, before its suite is removed, that nothing it wrote reached
/// the platform's preferences (`checkNothingReachedThePlatform`). A bench
/// in memory (`PairBench`, `PathTestApp`) checks in its own `close()`, so one
/// closed or replaced before `tearDown` is checked too (#34).
class TestDefaults: ThrowawayDefaults.Suite {
    enum Storage { case platform, memory }

    let storage: Storage
    private let lock = NSLock()
    private var values: [String: Any] = [:]
    private var written: Set<String> = []

    init(suite: String, storage: Storage = .platform) {
        self.storage = storage
        super.init(suiteName: suite)!
    }

    private var isMemory: Bool { storage == .memory }

    /// Every key set or removed through this object, in either storage.
    var writtenKeys: [String] { lock.lock(); defer { lock.unlock() }; return written.sorted() }

    /// nil: a key found on the platform fails the test. A test of the check
    /// itself sets it to collect those keys instead (#34).
    var reportPlatformWrite: ((String) -> Void)?

    private func wrote(_ key: String) { lock.lock(); written.insert(key); lock.unlock() }

    override func object(forKey defaultName: String) -> Any? {
        guard isMemory else { return super.object(forKey: defaultName) }
        lock.lock(); defer { lock.unlock() }
        return values[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        wrote(defaultName)
        guard isMemory else { return super.set(value, forKey: defaultName) }
        guard !ThrowawayDefaults.isRemoved(throwawaySuite) else { return }
        lock.lock(); defer { lock.unlock() }
        values[defaultName] = value
    }

    override func set(_ value: Int, forKey defaultName: String) {
        wrote(defaultName)
        isMemory ? set(value as Any?, forKey: defaultName) : super.set(value, forKey: defaultName)
    }

    override func set(_ value: Float, forKey defaultName: String) {
        wrote(defaultName)
        isMemory ? set(value as Any?, forKey: defaultName) : super.set(value, forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        wrote(defaultName)
        isMemory ? set(value as Any?, forKey: defaultName) : super.set(value, forKey: defaultName)
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        wrote(defaultName)
        isMemory ? set(value as Any?, forKey: defaultName) : super.set(value, forKey: defaultName)
    }

    override func set(_ url: URL?, forKey defaultName: String) {
        wrote(defaultName)
        isMemory ? set(url as Any?, forKey: defaultName) : super.set(url, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        wrote(defaultName)
        isMemory ? set(nil as Any?, forKey: defaultName) : super.removeObject(forKey: defaultName)
    }

    override func string(forKey defaultName: String) -> String? {
        isMemory ? object(forKey: defaultName) as? String : super.string(forKey: defaultName)
    }

    override func data(forKey defaultName: String) -> Data? {
        isMemory ? object(forKey: defaultName) as? Data : super.data(forKey: defaultName)
    }

    override func bool(forKey defaultName: String) -> Bool {
        isMemory ? object(forKey: defaultName) as? Bool ?? false : super.bool(forKey: defaultName)
    }

    override func integer(forKey defaultName: String) -> Int {
        isMemory ? object(forKey: defaultName) as? Int ?? 0 : super.integer(forKey: defaultName)
    }

    override func dictionaryRepresentation() -> [String: Any] {
        guard isMemory else { return super.dictionaryRepresentation() }
        lock.lock(); defer { lock.unlock() }
        return values
    }

    /// In memory, this suite's own domain is what was written here, so a
    /// test of what reaches the preferences still reads it (#29).
    override func persistentDomain(forName domainName: String) -> [String: Any]? {
        guard isMemory, domainName == throwawaySuite else { return super.persistentDomain(forName: domainName) }
        lock.lock(); defer { lock.unlock() }
        return values
    }

    override func synchronize() -> Bool {
        isMemory ? true : super.synchronize()
    }
}

/// A `UserDefaults` whose writes to the server list can be refused, so a
/// commit fails the way a full disk or a refused preferences write does.
final class RefusingDefaults: TestDefaults {
    var refuseList = false
    private(set) var listWrites = 0

    /// Runs at every read of the server list (set it before any other
    /// thread reads): lets a test see that a command has read the list.
    var onListRead: (() -> Void)?

    override init(suite: String, storage: Storage = .platform) { super.init(suite: suite, storage: storage) }

    override func object(forKey defaultName: String) -> Any? {
        if defaultName == SpeechServerSettingsStore.serversKey { onListRead?() }
        return super.object(forKey: defaultName)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        if defaultName == SpeechServerSettingsStore.serversKey {
            listWrites += 1
            if refuseList { return }
        }
        super.set(value, forKey: defaultName)
    }
}

/// Fires once: at the first read of the server list after `arm` saw the
/// list written again (#16, #21). Locked: the list is read from several
/// threads. A test sets it up in `RefusingDefaults.onListRead` to make the
/// platform's preferences lose a list just written, before it is read back.
final class DropOnce {
    private let lock = NSLock()
    private var armedAt: Int?
    private var done = false

    func arm(afterListWrites writes: Int) { lock.lock(); armedAt = writes; lock.unlock() }

    func fires(listWrites: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !done, let armedAt, listWrites > armedAt else { return false }
        done = true
        return true
    }

    var fired: Bool { lock.lock(); defer { lock.unlock() }; return done }
}

extension TestDefaults {
    /// The keys written through this object that the platform's preferences
    /// have for its suite, read through another object over the same name
    /// (#29). Empty for a removed suite, which can't be read any more.
    var keysOnThePlatform: [String] {
        guard !ThrowawayDefaults.isRemoved(throwawaySuite) else { return [] }
        let platform = ThrowawayDefaults.open(throwawaySuite)
        return writtenKeys.filter { platform.object(forKey: $0) != nil }
    }

    /// Fails the running test for every key of `keysOnThePlatform`: the
    /// test's preferences were to live only in memory. Call it before the
    /// suite is removed (a removed suite is not checked). A bench in memory
    /// calls it in its own `close()` (#34); one opened with `.platform` on
    /// purpose, to test saving or relaunching, does not.
    func checkNothingReachedThePlatform(file: StaticString = #filePath, line: UInt = #line) {
        for key in keysOnThePlatform {
            if let reportPlatformWrite { reportPlatformWrite(key) } else {
                XCTFail("\(key) went through the platform's preferences", file: file, line: line)
            }
        }
    }
}

extension XCTestCase {
    /// `checkNothingReachedThePlatform` for an optional suite (#29).
    func assertNothingReachedThePlatform(_ defaults: TestDefaults?, file: StaticString = #filePath, line: UInt = #line) {
        defaults?.checkNothingReachedThePlatform(file: file, line: line)
    }
}

/// One store, keys and router over a `PathTestNetwork`.
final class PathTestApp {
    static let key = "vhk_test0001_fakeSecretForTestsOnly0123456789"
    let suite = ThrowawayDefaults.newSuite("SpeechServerPathTests")
    let defaults: RefusingDefaults
    let store: SpeechServerSettingsStore
    let keys = MemoryServerKeyStore()
    let network: PathTestNetwork
    let log: ServerFallbackLog
    let paths: SpeechServerPaths
    let router: SpeechServerRouter
    let folder: URL
    let clock = ServerTestClock()

    /// - `withPaths` false: the router of #85 (one saved address per entry).
    /// - `storage`: `.memory` (the default) for a test that isn't about
    ///   persistence and must not depend on the preferences daemon
    ///   (`TestDefaults`, #16, #21, #29); `.platform` for one that is.
    init(network: PathTestNetwork, servers: [SpeechServer], location: SpeechEngineLocation = .servers,
         withPaths: Bool = true, storage: TestDefaults.Storage = .memory) throws {
        self.network = network
        defaults = ThrowawayDefaults.open(suite) { RefusingDefaults(suite: $0, storage: storage) }
        store = SpeechServerSettingsStore(defaults: defaults, notifications: NotificationCenter())
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("vhp3-paths-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        log = ServerFallbackLog(url: folder.appendingPathComponent(ServerFallbackLog.fileName), notify: false)
        try store.save(SpeechServerSettings(location: location, servers: servers))
        let store = store, keys = keys
        paths = SpeechServerPaths(
            isSelected: { store.load().location == .servers },
            servers: { store.load().servers },
            store: store,
            loadKey: { try? keys.loadKey(server: $0) },
            dial: { network.dial($0, $1, $2) },
            environment: { network.currentEnvironment },
            now: clock.read)
        router = SpeechServerRouter(
            isSelected: { store.load().location == .servers },
            servers: { store.load().servers },
            makeClient: { server in
                guard let endpoint = server.endpoint, let key = try? keys.loadKey(server: server.id) else {
                    throw SpeechServerError.notConfigured
                }
                // #85's client: pointed at the hub behind the saved address.
                let hub = network.hub(endpoint.host)
                let port = try hub.flatMap { $0.up ? $0.server.port : nil } ?? FakeSpeechServer.closedPort()
                return SpeechServerClient(endpoint: ServerEndpoint(host: "127.0.0.1", port: port)!, key: key,
                                          limits: ServerTimeLimits(connect: 1, quickRequest: 2, pollInterval: 0.05))
            },
            log: log, budget: ServerRoutingBudget(sttBase: 3, sttPerAudioSecond: 0, ttsBase: 3, ttsPerCharacter: 0, cooldown: 30),
            now: clock.read, paths: withPaths ? paths : nil)
    }

    /// Off the main thread, as a job or an HTTP request asks the router.
    func synthesize(engine: String? = "kokoro") -> ServerAttempt<ServerSynthesizedAudio> {
        let router = router
        return offMain {
            router.synthesize(ServerSpeechRequest(text: "Hello", engine: engine, voice: nil, format: "wav"),
                              source: .api, localAvailable: true)
        }
    }

    /// Off the main thread, as the pane and the control commands call it.
    var connect: OffMainConnect {
        let network = network
        return OffMainConnect(connect: SpeechServerConnect(store: store, keyStore: keys, dial: { network.dial($0, $1, $2) },
                                                           makeID: { "added-1" }))
    }

    /// Checks that nothing reached the platform's preferences (in memory),
    /// then removes the suite and the folder (#34). Again: nothing.
    func close(file: StaticString = #filePath, line: UInt = #line) {
        if defaults.storage == .memory { defaults.checkNothingReachedThePlatform(file: file, line: line) }
        ThrowawayDefaults.remove(suite)
        try? FileManager.default.removeItem(at: folder)
    }

    var saved: SpeechServer? { store.load().servers.first }
    /// The list as saved, byte for byte.
    var listBytes: Data? { defaults.data(forKey: SpeechServerSettingsStore.serversKey) }

    func recording() throws -> URL {
        let file = folder.appendingPathComponent("clip-\(UUID().uuidString).wav")
        try Data("RIFF-fake-wav-bytes".utf8).write(to: file)
        return file
    }

    /// Off the main thread, as a job or an HTTP request asks the router.
    func transcribe() throws -> ServerAttempt<ServerTranscript> {
        let router = router, audio = try recording()
        return offMain { router.transcribe(audioFile: audio, model: "large-v3", language: "en", source: .api, localAvailable: true) }
    }

    /// Waits until no round runs (background rounds finish on their own queue).
    func settle(_ seconds: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(seconds)
        // A round that is still running holds its entry's group; `check`
        // waits for it, so one more pass after a short pause settles all.
        Thread.sleep(forTimeInterval: 0.2)
        while Date() < deadline {
            if !paths.isRoundRunning { return }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTFail("a round did not finish", file: file, line: line)
    }
}
