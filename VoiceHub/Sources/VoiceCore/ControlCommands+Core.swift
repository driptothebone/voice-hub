#if canImport(AppKit)
import AppKit
#endif
import Foundation
import VoiceHubControl

/// Core control commands (vh-agent-cli spec §3 WP-A): `app.info`, `app.quit`,
/// `status`, `languages`, `storage`, `update.check`, and `api`, the in-process
/// pass-through to the HTTP API (no TCP, so it works while the Local API
/// Server is off).
enum CoreControlCommands {
    static let handlers: [String: ControlCommandHandler] = [
        "app.info": appInfo,
        "app.quit": appQuit,
        "app.open": appOpen,
        "status": status,
        "languages": languages,
        "storage": storage,
        "update.check": updateCheck,
        "api": api,
    ]

    // MARK: - app.info / app.quit

    static func appOpen(_ call: ControlCall) {
        call.onMain { state in
            state.openDashboard()
            call.reply.succeed(["opened": true])
        }
    }

    static func appInfo(_ call: ControlCall) {
        call.reply.succeed(appInfoPayload())
    }

    static func appInfoPayload(info: [String: Any]? = AppBundleInfo.infoDictionary,
                               bundleID: String? = Bundle.main.bundleIdentifier,
                               pid: Int32 = ProcessInfo.processInfo.processIdentifier) -> JSONValue {
        [
            "app": "Voice Hub",
            "version": .optional(info?["CFBundleShortVersionString"] as? String),
            "build": .optional(info?["CFBundleVersion"] as? String),
            "bundle_id": .optional(bundleID),
            "pid": .int(pid),
            "control_protocol": .int(ControlProtocol.version),
        ]
    }

    /// How the app quits; scenario tests replace it to observe the quit.
    #if canImport(AppKit)
    static var terminateApp: () -> Void = { NSApp?.terminate(nil) }
    #else
    /// The headless Linux server stops on SIGTERM (keys flushed, socket removed).
    static var terminateApp: () -> Void = { _ = kill(getpid(), SIGTERM) }
    #endif

    /// A recording in progress is not a durable job yet: quitting would lose
    /// it (queued jobs are durable and survive a quit).
    static func quitRefusal(isRecording: Bool) -> ControlError? {
        guard isRecording else { return nil }
        return ControlError(.busy, "A dictation is recording. Quitting now would lose it.",
                            hint: "Stop it first with voice-hub dictation stop (or discard it with voice-hub dictation cancel --yes), then quit.")
    }

    static func appQuit(_ call: ControlCall) {
        call.onMain { state in
            if let refusal = quitRefusal(isRecording: state.isRecordingDictation) {
                call.reply.fail(refusal)
                return
            }
            call.reply.succeed(["quitting": true])
            // Give the answer time to reach the caller before the app goes
            // away, and look again right before going: a recording may have
            // started meanwhile.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak state] in
                if let state, quitRefusal(isRecording: state.isRecordingDictation) != nil {
                    state.logDiagnostic("Quit requested by voice-hub cancelled: a recording started meanwhile")
                    return
                }
                terminateApp()
            }
        }
    }

    // MARK: - status

    static func status(_ call: ControlCall) {
        // File checks here on the control queue; app state on main.
        let enabled = ModelEnabledState.load()
        let ready = ModelCatalog.callableEngines(enabled: enabled)
        let savedKokoro = savedKokoroVoice()
        let info = AppBundleInfo.infoDictionary
        call.onMain { state in
            let counts = CoreStatus.jobCounts(state.dictationJobs.map { ($0.state, $0.needsManualInsert) })
            let snapshot = CoreStatus(
                version: info?["CFBundleShortVersionString"] as? String,
                build: info?["CFBundleVersion"] as? String,
                pid: ProcessInfo.processInfo.processIdentifier,
                enabled: enabled, ready: ready,
                sttModel: state.sttModel.rawValue,
                sttModelInstalled: ModelCatalog.resolveWhisperModel(state.sttModel.rawValue) != nil,
                sttLanguage: state.sttLanguage,
                ttsEngine: state.ttsEngine,
                kokoroVoice: state.ttsEngine == .kokoro ? state.ttsVoice : savedKokoro,
                piperVoice: state.ttsEngine == .piper ? state.ttsVoice : nil,
                sttState: state.sttState,
                queued: counts.queued, held: counts.held, failed: counts.failed,
                shortcut: state.hotkey?.display, shortcutRegistered: state.hotkeyRegistered,
                playback: state.playbackState,
                network: state.networkStatusJSON())
            call.reply.succeed(snapshot.json)
        }
    }

    /// The Kokoro voice saved for Speak, as a catalog name (shown while Piper
    /// is the selected engine, when the live voice is a Piper one).
    static func savedKokoroVoice() -> String {
        if let data = FileManager.default.contents(atPath: Paths.kokoroConfig),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let voice = json["voice"] as? String,
           case .resolved(let resolved) = KokoroVoiceCatalog.resolve(voice) {
            return resolved.name
        }
        return KokoroVoiceCatalog.defaultName
    }

    // MARK: - languages

    static func languages(_ call: ControlCall) {
        call.reply.succeed(languagesPayload(voices: KokoroVoiceCatalog.available))
    }

    /// Dictation languages, and the read-aloud voices per locale in catalog
    /// order (name = the catalog's group name for that locale).
    static func languagesPayload(voices: [KokoroVoice]) -> JSONValue {
        var order: [String] = []
        var names: [String: String] = [:]
        var counts: [String: Int] = [:]
        for voice in voices {
            if counts[voice.locale] == nil {
                order.append(voice.locale)
                names[voice.locale] = voice.group
            }
            counts[voice.locale, default: 0] += 1
        }
        let dictation: [JSONValue] = DictationLanguages.all.map { ["code": .string($0.code), "name": .string($0.name)] }
        let speech: [JSONValue] = order.map { locale in
            ["locale": .string(locale), "name": .string(names[locale] ?? locale), "voices": .int(counts[locale] ?? 0)]
        }
        return ["dictation": .array(dictation), "speech": .array(speech)]
    }

    // MARK: - storage

    /// Settings → Storage: transcript history and app support, excluding
    /// models. Read-only; measured here on the control queue, never on main.
    static func storage(_ call: ControlCall) {
        call.reply.succeed(storagePayload(root: URL(fileURLWithPath: Paths.appSupportDir)))
    }

    static func storagePayload(root: URL) -> JSONValue {
        let bytes = AppStorageUsage.bytes(at: root)
        return [
            "bytes": .int(Int(bytes)),
            // The same text Settings shows next to Storage.
            "size": .string(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)),
            "path": .string(root.path),
            "excludes": ["models", "whisper-runtime"],
        ]
    }

    // MARK: - update.check

    /// Whether this is the public build, and how GitHub is asked; tests
    /// replace both so no test ever contacts GitHub.
    static var isPublicBuild: () -> Bool = { UpdateCheck.isPublicBuild }
    static var askGitHub: (_ current: String, _ completion: @escaping (UpdateCheck.Outcome) -> Void) -> Void = {
        UpdateCheck.check(current: $0, completion: $1)
    }

    /// Settings → Updates → Check for Updates. Contacts GitHub only when run,
    /// and only from the public build; never downloads or installs anything.
    static func updateCheck(_ call: ControlCall) {
        let current = UpdateCheck.currentVersion
        guard isPublicBuild() else {
            call.reply.succeed(localBuildUpdatePayload(current: current, bundleID: Bundle.main.bundleIdentifier))
            return
        }
        let reply = call.reply
        askGitHub(current) { outcome in
            do { reply.succeed(try updatePayload(outcome, current: current)) } catch let error as ControlError {
                reply.fail(error)
            } catch {
                reply.fail(.internalError, "\(error)")
            }
        }
    }

    static func localBuildUpdatePayload(current: String, bundleID: String?) -> JSONValue {
        [
            "outcome": "local_build", "checked": false, "current": .string(current),
            "bundle_id": .optional(bundleID),
            "message": "This is a local build. It is updated from source, not from GitHub releases.",
        ]
    }

    /// The public build's answer. A failed check throws (exit 1 in the CLI).
    static func updatePayload(_ outcome: UpdateCheck.Outcome, current: String) throws -> JSONValue {
        switch outcome {
        case .upToDate:
            return ["outcome": "up_to_date", "checked": true, "current": .string(current),
                    "message": "Voice Hub is up to date."]
        case .updateAvailable(let version, let page):
            return ["outcome": "update_available", "checked": true, "current": .string(current),
                    "latest": .string(version), "page": .string(page.absoluteString),
                    "message": .string("Version \(version) is available.")]
        case .noPublishedRelease:
            return ["outcome": "no_published_release", "checked": true, "current": .string(current),
                    "message": "No published release found yet."]
        case .failed:
            throw ControlError(.failed, "Couldn't reach GitHub.", hint: "Check the internet connection and try again later.")
        }
    }

    // MARK: - api

    /// Every route the HTTP API serves, as "METHOD /path".
    static let apiRouteList = [
        "POST /stt", "POST /tts", "POST /v1/audio/transcriptions", "POST /v1/audio/speech",
        "GET /health", "GET /server/info", "GET /voices", "GET /jobs", "GET /jobs/<id>", "GET /jobs/<id>/result",
        "GET /v1/models", "GET /v1/audio/voices", "GET /v1/audio/models",
    ]

    /// Headers the pass-through never forwards: browser and host identity, and
    /// credentials (the control channel needs none).
    static let droppedAPIHeaders: Set<String> = ["origin", "host", "authorization", "x-voice-hub-token"]

    static func isAPIRoute(method: String, path: String) -> Bool {
        switch method {
        case "POST":
            return ["/stt", "/tts", "/v1/audio/transcriptions", "/v1/audio/speech"].contains(path)
        case "GET":
            if ["/health", "/server/info", "/voices", "/jobs", "/v1/models", "/v1/audio/voices",
                "/v1/audio/models"].contains(path) {
                return true
            }
            // /jobs/<id> and /jobs/<id>/result
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 3 || parts.count == 4, parts[0].isEmpty, parts[1] == "jobs",
                  !parts[2].isEmpty else { return false }
            return parts.count == 3 || parts[3] == "result"
        default:
            return false
        }
    }

    /// The HTTP API request for an `api` command. Throws a `ControlError`.
    static func apiRequest(args: JSONValue, body: Data) throws -> VoiceModelsServer.Request {
        guard let rawMethod = args["method"]?.stringValue, !rawMethod.isEmpty else {
            throw ControlError(.invalidArgument, "Missing method (GET or POST).")
        }
        let method = rawMethod.uppercased()
        guard method == "GET" || method == "POST" else {
            throw ControlError(.invalidArgument, "The HTTP API takes GET or POST, not \(rawMethod).")
        }
        guard let path = args["path"]?.stringValue, path.hasPrefix("/") else {
            throw ControlError(.invalidArgument, "Missing path, for example /stt.")
        }
        guard !path.contains("?"), !path.contains("#") else {
            throw ControlError(.invalidArgument, "Put query parameters in query, not in the path.")
        }
        guard isAPIRoute(method: method, path: path) else {
            throw ControlError(.notFound, "The HTTP API has no \(method) \(path).",
                               details: ["routes": .array(apiRouteList.map(JSONValue.string))])
        }
        let query = try stringMap(args["query"], name: "query", lowercaseKeys: false)
        var headers = try stringMap(args["headers"], name: "headers", lowercaseKeys: true)
        for name in droppedAPIHeaders { headers[name] = nil }
        let limit = VoiceModelsServer.maximumBodyBytes(for: path)
        guard body.count <= limit else {
            throw ControlError(.invalidArgument, limit == 0
                ? "\(method) \(path) takes no body."
                : "The body is larger than \(path) accepts (\(limit) bytes).")
        }
        return VoiceModelsServer.Request(method: method, path: path, query: query, headers: headers,
                                         body: body, caller: .control)
    }

    private static func stringMap(_ value: JSONValue?, name: String, lowercaseKeys: Bool) throws -> [String: String] {
        guard let value, !value.isNull else { return [:] }
        guard let object = value.objectValue else {
            throw ControlError(.invalidArgument, "\(name) must be an object of strings.")
        }
        var map: [String: String] = [:]
        for (rawKey, item) in object {
            let key = lowercaseKeys ? rawKey.lowercased() : rawKey
            guard !key.isEmpty else { throw ControlError(.invalidArgument, "\(name) has an empty name.") }
            guard let string = item.stringValue else {
                throw ControlError(.invalidArgument, "\(name) value for \(rawKey) must be a string.")
            }
            guard map[key] == nil else { throw ControlError(.invalidArgument, "\(name) has \(key) twice.") }
            map[key] = string
        }
        return map
    }

    static func apiResult(_ response: VoiceModelsServer.Response) -> JSONValue {
        ["status": .int(response.status), "content_type": .string(response.contentType)]
    }

    static func api(_ call: ControlCall) {
        let request: VoiceModelsServer.Request
        do {
            request = try apiRequest(args: call.args, body: call.body)
        } catch {
            call.reply.fail(error as? ControlError ?? ControlError(.internalError, "\(error)"))
            return
        }
        guard let state = call.appState else {
            call.reply.fail(.internalError, "Voice Hub is shutting down.")
            return
        }
        // handleServerRequest is built to run off the main thread (the HTTP
        // listener calls it from its own queue), so call it right here.
        forward(request, reply: call.reply, handle: state.handleServerRequest)
    }

    /// Where `api` replies are written.
    static let apiReplyQueue = DispatchQueue.global(qos: .userInitiated)

    /// Runs `request` through `handle` and writes the answer on `queue`, never
    /// on the thread that finished the request. For a synchronous /stt or /tts
    /// that thread is the job queue's worker, which starts the next waiting
    /// job only after the completion returns; writing a large reply to a
    /// `voice-hub` that reads slowly (or is suspended with Ctrl-Z) can block
    /// for up to the socket's 30 s send timeout, and would hold up every job
    /// queued behind it, such as an HTTP request from Hermes.
    static func forward(_ request: VoiceModelsServer.Request, reply: ControlReplier,
                        queue: DispatchQueue = apiReplyQueue,
                        handle: (VoiceModelsServer.Request,
                                 @escaping (VoiceModelsServer.Response) -> Void) -> Void) {
        handle(request) { response in
            queue.async { reply.succeed(apiResult(response), body: response.body) }
        }
    }
}

/// The `status` result, built from values read on main (pure, tested).
struct CoreStatus {
    var version: String?
    var build: String?
    var pid: Int32
    var enabled: ModelEnabledState
    var ready: [String: Bool]
    var sttModel: String
    /// The selected Whisper model is on disk (`ModelCatalog.resolveWhisperModel`,
    /// the check dictation makes before it records). Whisper is `ready` only
    /// then: dictation never falls back to another installed model.
    var sttModelInstalled: Bool
    var sttLanguage: String
    var ttsEngine: TTSEngine
    var kokoroVoice: String?
    var piperVoice: String?
    var sttState: STTState
    var queued: Int
    var held: Int
    var failed: Int
    var shortcut: String?
    var shortcutRegistered: Bool
    var playback: PlaybackState
    var network: JSONValue

    /// queued = waiting or transcribing; held = transcript waiting for an
    /// explicit Insert; failed = failed jobs still listed.
    static func jobCounts(_ jobs: [(DictationJobState, Bool)]) -> (queued: Int, held: Int, failed: Int) {
        var counts = (queued: 0, held: 0, failed: 0)
        for (state, needsManualInsert) in jobs {
            if state.isActive { counts.queued += 1 }
            if state == .ready && needsManualInsert { counts.held += 1 }
            if state == .failed { counts.failed += 1 }
        }
        return counts
    }

    static func name(_ state: STTState) -> String {
        switch state {
        case .idle: return "idle"
        case .recording: return "recording"
        case .transcribing: return "transcribing"
        }
    }

    static func name(_ state: PlaybackState) -> String {
        switch state {
        case .idle: return "idle"
        case .generating: return "generating"
        case .playing: return "playing"
        case .paused: return "paused"
        }
    }

    var json: JSONValue {
        let whisper: JSONValue = [
            "enabled": .bool(enabled.whisper), "ready": .bool((ready["whisper"] ?? false) && sttModelInstalled),
            "model": .string(sttModel), "model_installed": .bool(sttModelInstalled), "language": .string(sttLanguage),
        ]
        let kokoro: JSONValue = [
            "enabled": .bool(enabled.kokoro), "ready": .bool(ready["kokoro"] ?? false),
            "selected": .bool(ttsEngine == .kokoro), "voice": .optional(kokoroVoice),
        ]
        let piper: JSONValue = [
            "enabled": .bool(enabled.piper), "ready": .bool(ready["piper"] ?? false),
            "selected": .bool(ttsEngine == .piper), "voice": .optional(piperVoice),
        ]
        let dictation: JSONValue = [
            "state": .string(Self.name(sttState)),
            "queued": .int(queued), "held": .int(held), "failed": .int(failed),
            "shortcut": .optional(shortcut), "shortcut_registered": .bool(shortcutRegistered),
        ]
        let app: JSONValue = ["version": .optional(version), "build": .optional(build), "pid": .int(pid)]
        return [
            "app": app,
            "engines": ["whisper": whisper, "kokoro": kokoro, "piper": piper],
            "dictation": dictation,
            "playback": .string(Self.name(playback)),
            "network": network,
        ]
    }
}
