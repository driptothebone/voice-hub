import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import VoiceHubCLI
import VoiceHubControl

/// A control channel that answers from canned results and records requests.
final class FakeControl: ControlTransport {
    struct Sent {
        let request: ControlRequest
        let body: Data?
        let timeout: TimeInterval?
    }

    var running = true
    var replies: [String: JSONValue] = [:]
    var bodies: [String: Data] = [:]
    var errors: [String: ControlError] = [:]
    var events: [String: [ControlEvent]] = [:]
    /// Answers every request when set (for multi-step flows).
    var handler: ((ControlRequest, Data?) throws -> ControlReply)?
    private(set) var sent: [Sent] = []

    var commands: [String] { sent.map(\.request.cmd) }

    func args(_ index: Int) -> String { sent[index].request.args.encodedString() }

    func send(_ request: ControlRequest, body: Data?, timeout: TimeInterval?,
              onEvent: (ControlEvent) -> Void) throws -> ControlReply {
        sent.append(Sent(request: request, body: body, timeout: timeout))
        guard running else { throw ControlError.notRunning() }
        if let handler { return try handler(request, body) }
        if let error = errors[request.cmd] { throw error }
        for event in events[request.cmd] ?? [] { onEvent(event) }
        guard let result = replies[request.cmd] else {
            throw ControlError(.unknownCommand, "No fake reply for \(request.cmd).")
        }
        return ControlReply(result: result, body: bodies[request.cmd] ?? Data())
    }
}

/// An HTTP API keyed by "METHOD /path"; records every request.
final class FakeHTTP: CLITransport {
    var reachable = true
    var routes: [String: HTTPReply] = [:]
    var handler: ((URLRequest) throws -> HTTPReply)?
    private(set) var requests: [URLRequest] = []

    var paths: [String] { requests.map { "\($0.httpMethod ?? "GET") \($0.url?.path ?? "")" } }

    func send(_ request: URLRequest) throws -> HTTPReply {
        requests.append(request)
        guard reachable else { throw ControlError(.notRunning, "Nothing answered.") }
        if let handler { return try handler(request) }
        let key = "\(request.httpMethod ?? "GET") \(request.url?.path ?? "")"
        return routes[key] ?? HTTPReply(status: 404, contentType: "application/json", body: Data(#"{"error":"not found"}"#.utf8))
    }
}

final class FakeSystem: CLISystem {
    var homeDirectory = "/tmp/vh-test-home"
    var executablePath: String? = "/opt/vh-test/bin/voice-hub"
    var timeZone = TimeZone(identifier: "Europe/Paris")!
    /// 2026-10-03T18:00:00Z.
    var clock = Date(timeIntervalSince1970: 1_791_050_400)
    var files: [String: Data] = [:]
    var directories: Set<String> = []
    var runStatus: Int32 = 0
    var onRun: ((String, [String]) -> Void)?
    var onSleep: (() -> Void)?
    private(set) var runs: [(String, [String])] = []
    private(set) var sleeps: [TimeInterval] = []
    private(set) var removed: [String] = []

    func now() -> Date { clock }

    func sleep(_ seconds: TimeInterval) {
        sleeps.append(seconds)
        clock = clock.addingTimeInterval(seconds)
        onSleep?()
    }

    func fileExists(_ path: String) -> Bool { files[path] != nil || directories.contains(path) }

    /// Every path `readFile` was asked for (credential files must not be read before consent).
    private(set) var reads: [String] = []

    func readFile(_ path: String) throws -> Data {
        reads.append(path)
        guard let data = files[path] else { throw CocoaError(.fileNoSuchFile) }
        return data
    }

    func fileSize(_ path: String) -> Int? { files[path]?.count }
    func writeFile(_ data: Data, to path: String) throws { files[path] = data }

    func removeFile(_ path: String) {
        files[path] = nil
        removed.append(path)
    }

    /// Files made by `createPrivateFile` (mode 600 on a real system).
    private(set) var privateFiles: Set<String> = []
    /// Makes `writePrivateFile` fail (a full disk).
    var failPrivateWrites = false

    func createPrivateOutput(_ path: String) throws -> CLIPrivateOutput {
        guard files[path] == nil, !directories.contains(path) else { throw CocoaError(.fileWriteFileExists) }
        files[path] = Data()
        privateFiles.insert(path)
        return FakePrivateOutput(system: self, path: path)
    }

    func temporaryFilePath(extension ext: String) -> String { "/tmp/vh-test/speech.\(ext)" }

    func run(_ executable: String, _ arguments: [String]) throws -> Int32 {
        runs.append((executable, arguments))
        onRun?(executable, arguments)
        return runStatus
    }
}

/// The fake's private output: a path in `FakeSystem.files`. Identity and
/// replacement are tested against the real filesystem (CLIPrivateOutputTests).
final class FakePrivateOutput: CLIPrivateOutput {
    private let system: FakeSystem
    private let path: String

    init(system: FakeSystem, path: String) {
        self.system = system
        self.path = path
    }

    func write(_ data: Data) throws {
        guard !system.failPrivateWrites, system.privateFiles.contains(path), system.files[path] != nil else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        system.files[path] = data
    }

    func close() {}
    func discard() { system.removeFile(path) }
}

final class RecordingConsole: CLIConsole {
    var out = ""
    var err = ""
    var stdinIsTerminal = false
    var stderrIsTerminal = false
    var input: [String] = []

    func writeOut(_ text: String) { out += text }
    func writeErr(_ text: String) { err += text }

    func readLine() -> String? { input.isEmpty ? nil : input.removeFirst() }
}

struct CLIRun {
    let code: Int32
    let out: String
    let err: String
}

/// Runs the real command against the fakes above.
final class CLIHarness {
    let control = FakeControl()
    let http = FakeHTTP()
    let system = FakeSystem()
    let console = RecordingConsole()
    var environment: [String: String] = ["VOICEHUB_CONTROL_SOCKET": "/tmp/vh-test/control.sock"]
    /// `voice-hub cli …` as on macOS (true) or Linux (false); nil = this platform's.
    var linksCommandLineTool: Bool?
    /// `voice-hub servers …` as on macOS (true) or Linux (false); nil = this platform's.
    var managesSpeechServers: Bool?
    private(set) var socketPaths: [String] = []

    @discardableResult
    func run(_ arguments: [String]) -> CLIRun {
        console.out = ""
        console.err = ""
        let runner = CLIRunner(environment: environment, console: console, system: system, http: http,
                               makeControl: { [unowned self] path in
                                   self.socketPaths.append(path)
                                   return self.control
                               })
        if let linksCommandLineTool { runner.linksCommandLineTool = linksCommandLineTool }
        if let managesSpeechServers { runner.managesSpeechServers = managesSpeechServers }
        let code = runner.run(arguments)
        return CLIRun(code: code, out: console.out, err: console.err)
    }
}

/// The app's real result shapes: copied from what a running copy of Voice
/// Hub 1.6.43 sent (`--json` output, which is the app's JSON plus "ok") and
/// checked against the app's handlers (ControlCommands+*.swift, VoiceAppState+
/// Models/Network/Permissions.swift). Kept as the canonical text (sorted keys,
/// compact) so golden tests can compare the command's output with it. Network
/// addresses are documentation addresses, not a real network.
enum Fixtures {
    static func value(_ json: String) -> JSONValue {
        do { return try JSONValue.decode(Data(json.utf8)) } catch { fatalError("Bad fixture JSON: \(error)\n\(json)") }
    }

    static let appInfoJSON = #"{"app":"Voice Hub","build":"1.6.43","bundle_id":"com.driptothebone.voicehub","control_protocol":1,"pid":53519,"version":"1.6.43"}"#
    static let appInfo = value(appInfoJSON)

    /// `network.status`: API on and ready, Local network switched on but no key yet.
    static let networkJSON = #"{"api":{"address":"127.0.0.1:8788","enabled":true,"error":null,"state":"ready"},"keys":{"active":0,"total":0},"lan":{"addresses":["192.0.2.5","192.0.2.6"],"open":false,"reason":"no_keys","switch":true},"loopback":{"open":true},"port":8788,"require_key_local":false,"tailscale":{"addresses":["100.64.0.5"],"open":false,"reason":"switch_off","switch":false}}"#
    static let network = value(networkJSON)

    static let statusJSON = #"{"app":{"build":"1.6.43","pid":53519,"version":"1.6.43"},"dictation":{"failed":0,"held":1,"queued":0,"shortcut":"F16","shortcut_registered":true,"state":"idle"},"engines":{"kokoro":{"enabled":true,"ready":true,"selected":true,"voice":"Emma"},"piper":{"enabled":false,"ready":false,"selected":false,"voice":null},"whisper":{"enabled":true,"language":"en","model":"large-v3","model_installed":true,"ready":true}},"network":\#(networkJSON),"playback":"idle"}"#
    static let status = value(statusJSON)

    static let keyInfoJSON = #"{"created_at":"2026-10-03T18:00:00Z","ephemeral":false,"expires_at":null,"id":"3f9a1c2e","last_client":null,"last_used_at":null,"legacy":false,"name":"desk-pi","revoked_at":null,"scopes":["stt"],"status":"active"}"#
    static let keyInfo = value(keyInfoJSON)

    static let settingJSON = #"{"allowed":null,"applies":"live","default":1,"description":"Settings → Text to Speech → Speed. How fast Voice Hub reads aloud: Speak, Speak Selection, the read-selection shortcut and voice previews. 1.0 is normal speed; values are rounded to the nearest 0.05. The local API always uses normal speed.","key":"tts.speed","max":2,"min":0.5,"section":"Text to Speech","step":0.05,"title":"Speed","type":"number","value":1.25}"#
    static let setting = value(settingJSON)

    static let modelJSON = #"{"bundled":false,"bytes":3095033483,"default":true,"downloadable":true,"enabled":true,"engine":"whisper","id":"large-v3","installed":true,"kind":"stt","optional":false,"removable":true,"selected":true,"size_on_disk":3095033483,"title":"Whisper large-v3","verified":true,"verified_at":"2026-10-03T18:00:00Z"}"#
    static let model = value(modelJSON)

    /// `models.list` with every model the app lists (Piper not installed).
    static let modelsListJSON = #"{"install":{"bytes":null,"model":null,"operation":null,"phase":null,"running":false,"total":null},"models":[\#(modelJSON),{"bundled":false,"bytes":1624555275,"default":false,"downloadable":true,"enabled":true,"engine":"whisper","id":"large-v3-turbo","installed":true,"kind":"stt","optional":true,"removable":true,"selected":false,"size_on_disk":1624555275,"title":"Whisper large-v3-turbo","verified":null,"verified_at":null},{"bundled":false,"bytes":353746785,"default":true,"downloadable":true,"enabled":true,"engine":"kokoro","id":"kokoro","installed":true,"kind":"tts","optional":false,"removable":true,"selected":true,"size_on_disk":353746785,"title":"Kokoro","verified":null,"verified_at":null},{"bundled":false,"bytes":null,"default":false,"downloadable":false,"enabled":false,"engine":"piper","id":"piper","installed":false,"kind":"tts","optional":true,"removable":false,"selected":false,"size_on_disk":null,"title":"Piper","verified":null,"verified_at":null,"voices":[]}],"selected_stt":"large-v3"}"#
    static let modelsList = value(modelsListJSON)

    /// `doctor` permissions on a Mac where everything is allowed.
    static let permissionsJSON = #"{"accessibility":{"action":null,"status":"granted"},"automation":{"action":null,"note":null,"status":"granted"},"firewall":{"note":"If you turn on Local network or Tailscale access and other devices can't connect, allow Voice Hub in System Settings → Network → Firewall → Options.","status":"on","stealth":false},"gatekeeper":{"note":"The app is running, so macOS already allowed it to open.","status":"passed"},"keychain":{"note":"Voice Hub keeps no passwords or keys in the Keychain.","status":"not_used"},"local_network":{"note":"macOS doesn't let apps check this. If devices on your network can't reach Voice Hub, open System Settings → Privacy & Security → Local Network and turn on Voice Hub.","status":"unknown"},"microphone":{"action":null,"status":"granted"}}"#

    static let doctorJSON = #"{"app":{"build":"1.6.43","bundle_id":"com.driptothebone.voicehub","running":true,"version":"1.6.43"},"dictation":{"registered":true,"shortcut":"F16","whisper_enabled":true},"issues":[],"models":\#(modelsListJSON),"network":\#(networkJSON),"permissions":\#(permissionsJSON)}"#
    static let doctor = value(doctorJSON)

    /// `models.verify kokoro`: two files, so `sha256` is null and each file's
    /// digest is in `assets`.
    static let kokoroVerifiedJSON = #"{"assets":[{"id":"kokoro-model","sha256":"7d5df8ecf7d4b1878015a32686053fd0eebe2bc377234608764cc0ef3636a6c5"},{"id":"kokoro-voices","sha256":"bca610b8308e8d99f32e6fe4197e7ec01679264efed0cac9140fe9c29f1fbf7d"}],"model":"kokoro","sha256":null,"verified":true}"#

    /// A minimal RIFF/WAVE header with no samples.
    static let wav = Data("RIFF".utf8) + Data([36, 0, 0, 0]) + Data("WAVEfmt ".utf8) + Data(repeating: 0, count: 24)
}

func jsonBody(_ value: JSONValue, status: Int = 200) -> HTTPReply {
    HTTPReply(status: status, contentType: "application/json", body: value.encoded())
}
