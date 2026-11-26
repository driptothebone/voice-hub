#if os(Linux)
import Dispatch
import Foundation
import VoiceHubControl
#if canImport(Glibc)
import Glibc
#endif

/// The shared control and HTTP code (`VoiceAppState+API.swift`,
/// `VoiceAppState+Network.swift`, the control commands) is written against
/// `VoiceAppState`. On Linux that name is this headless coordinator: no UI,
/// no microphone, no dictation queue; only the HTTP API, named keys, the job
/// queue and the local control channel. Touch it on the main queue only,
/// exactly like the macOS app state.
typealias VoiceAppState = HeadlessVoiceHub

/// Settings the headless server reads at launch from
/// `<appSupport>/server-settings.json` (all optional). Environment overrides
/// win, as on macOS: `VOICEHUB_SERVER_ENABLED`, `VOICEHUB_SERVER_BIND`,
/// `VOICEHUB_SERVER_PORT`, `VOICEHUB_SERVER_TOKEN`.
struct HeadlessServerSettings: Codable, Equatable {
    var enabled: Bool?
    var lan: Bool?
    var tailscale: Bool?
    var port: Int?
    var requireKeyLocal: Bool?

    enum CodingKeys: String, CodingKey {
        case enabled, lan, tailscale, port
        case requireKeyLocal = "require_key_local"
    }

    static let fileName = "server-settings.json"

    static func load(appSupportDir: String = Paths.appSupportDir) -> HeadlessServerSettings {
        let url = URL(fileURLWithPath: appSupportDir).appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url),
              let settings = try? JSONDecoder().decode(HeadlessServerSettings.self, from: data) else {
            return HeadlessServerSettings()
        }
        return settings
    }

    /// `voice-hub settings set` / `network …`: rewrites only the changed key,
    /// so values that came from an environment override are never written
    /// back (as macOS saves one UserDefaults key per setting). Atomic replace.
    static func update(appSupportDir: String = Paths.appSupportDir,
                       _ change: (inout HeadlessServerSettings) -> Void) throws {
        var settings = load(appSupportDir: appSupportDir)
        change(&settings)
        let directory = URL(fileURLWithPath: appSupportDir, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(settings).write(to: directory.appendingPathComponent(fileName), options: .atomic)
    }

    /// Loopback unless a remote switch is on; the API itself is on, because
    /// running the server is the explicit choice to serve speech.
    func resolved(environment: [String: String]) -> (enabled: Bool, scope: ServerBindScope, port: Int, requireKeyLocal: Bool) {
        let enabled = NetworkLaunchOverrides.enabled(environment: environment) ?? self.enabled ?? true
        let scope = NetworkLaunchOverrides.bindScope(environment: environment)
            ?? ServerBindScope(lan: lan ?? false, tailscale: tailscale ?? false)
        let port = NetworkLaunchOverrides.port(environment: environment, stored: port, default: Int(Paths.serverPort))
        return (enabled, scope, port, requireKeyLocal ?? false)
    }
}

/// Placeholders for the dictation fields of `status`: the headless server
/// never records, so these are always empty.
struct HeadlessDictationJob {
    var state: DictationJobState
    var needsManualInsert: Bool
}

struct HeadlessShortcut {
    var display: String
}

final class HeadlessVoiceHub {
    let apiKeys: APIKeyStore
    /// The one-time pairing code waiting for a device (#96), memory only.
    let pairing = PairingWindow()
    lazy var jobManager = JobManager(
        caps: [.kokoro: 2, .piper: 2, .whisper: 1],
        log: { [weak self] message in self?.logDiagnostic(message) })

    // Network server state, read by `networkStatusJSON()` (main queue).
    // A change through `settings set` / `network …` is saved to
    // server-settings.json and applied at once, like the macOS Settings pane.
    private(set) var serverEnabled: Bool
    private(set) var serverAddress = ""
    private(set) var serverListenerState: VoiceModelsServer.ListenerState = .stopped
    /// Found on this network (#96): `avahi-publish-service` while the Local
    /// network listener is open; what `network status` reports.
    private let discovery = AvahiAdvertiser(log: { Diagnostics.log($0, to: Paths.diagnosticLog) })
    private(set) var discoveryState: ServerDiscovery.State = .off
    var serverBindScope: ServerBindScope {
        didSet {
            guard serverBindScope != oldValue else { return }
            let scope = serverBindScope
            saveSettings { $0.lan = scope.lan; $0.tailscale = scope.tailscale }
            if serverEnabled { restartModelsServer() }
        }
    }
    var serverPort: Int {
        didSet {
            let clamped = min(65535, max(1024, serverPort))
            if clamped != serverPort { serverPort = clamped; return }   // re-enters, then saves
            guard serverPort != oldValue else { return }
            let port = serverPort
            saveSettings { $0.port = port }
            if serverEnabled { restartModelsServer() }
        }
    }
    var requireLocalKey: Bool {
        didSet {
            requireLocalKeyLive.set(requireLocalKey)
            guard requireLocalKey != oldValue else { return }
            let on = requireLocalKey
            saveSettings { $0.requireKeyLocal = on }
            logDiagnostic("API keys: require a key from this computer too \(on ? "on" : "off")")
        }
    }
    private let requireLocalKeyLive: LockedFlag
    private(set) var apiKeyList: [APIKey] = []
    var freshAPIKeySecret: FreshAPIKeySecret?

    // Fields `status` reports for the macOS app. Fixed on a headless server.
    var ttsEngine: TTSEngine = .kokoro
    var ttsVoice: String
    var sttState: STTState = .idle
    var playbackState: PlaybackState = .idle
    var isRecordingDictation: Bool { false }
    var dictationJobs: [HeadlessDictationJob] { [] }
    var hotkey: HeadlessShortcut? { nil }
    var hotkeyRegistered: Bool { false }
    var sttModel: STTModel { STTModel(rawValue: Self.whisperConfigString("modelSize") ?? STTModel.largeV3.rawValue) }
    var sttLanguage: String { Self.whisperConfigString("language").flatMap { $0.isEmpty ? nil : $0 } ?? DictationLanguages.defaultCode }

    // Model manager state used by VoiceAppState+Models.swift (models.*),
    // as on macOS: one download, repair or check at a time.
    var modelTask: ModelTaskStatus?
    var modelMessages: [String: String] = [:]
    var modelTaskHandle: ModelTaskHandle?
    var availableSTTModels: [STTModel] = []
    /// Whisper is usable: switched on and a Whisper model is installed.
    private(set) var whisperLoaded = false

    private var modelsServer: VoiceModelsServer?
    private var keyTimer: DispatchSourceTimer?
    private var apiKeySignature = ""
    private var keyRebindWaitLogged = false
    private let echoToStderr: Bool

    /// `apiKeys` is a test seam (a temporary store); the server uses the one
    /// in its data folder.
    init(environment: [String: String] = ProcessInfo.processInfo.environment,
         settings: HeadlessServerSettings = .load(), apiKeys: APIKeyStore? = nil,
         echoToStderr: Bool = false) {
        self.echoToStderr = echoToStderr
        let resolved = settings.resolved(environment: environment)
        serverEnabled = resolved.enabled
        serverBindScope = resolved.scope
        serverPort = resolved.port
        requireLocalKeyLive = LockedFlag(resolved.requireKeyLocal)
        requireLocalKey = resolved.requireKeyLocal
        self.apiKeys = apiKeys ?? APIKeyStore(url: APIKeyStore.defaultURL, environment: environment,
                                              log: { Diagnostics.log($0, to: Paths.diagnosticLog) })
        ttsVoice = CoreControlCommands.savedKokoroVoice()
        _ = jobManager
        refreshAPIKeys()
        refreshModelCatalog()
    }

    /// Main queue. Opens the HTTP listener (when enabled) and starts the
    /// once-a-second key check that keeps remote access in step with the keys.
    func start() {
        if serverEnabled { startModelsServer() }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.checkAPIKeys() }
        timer.resume()
        keyTimer = timer
    }

    /// Main queue.
    func stop() {
        keyTimer?.cancel()
        keyTimer = nil
        stopModelsServer()
        discoveryState = discovery.update(nil)
        apiKeys.flush()
    }

    func openDashboard() {}

    func logDiagnostic(_ message: String) {
        Diagnostics.log(message, to: Paths.diagnosticLog)
        if echoToStderr { FileHandle.standardError.write(Data("voice-hub-server: \(message)\n".utf8)) }
    }

    /// `network.api`: turn the HTTP API on or off now and at the next start.
    func setServerEnabled(_ on: Bool) {
        saveSettings { $0.enabled = on }
        guard on != serverEnabled else { return }
        serverEnabled = on
        logDiagnostic("Network server: API turned \(on ? "on" : "off")")
        if on { startModelsServer() } else { stopModelsServer() }
    }

    private func saveSettings(_ change: (inout HeadlessServerSettings) -> Void) {
        do { try HeadlessServerSettings.update(change) }
        catch { logDiagnostic("Settings: could not save \(HeadlessServerSettings.fileName): \(error.localizedDescription)") }
    }

    private func restartModelsServer() {
        stopModelsServer()
        startModelsServer()
    }

    // MARK: - HTTP listener

    private func startModelsServer() {
        guard modelsServer == nil else { return }
        let boundPort = UInt16(min(65535, max(1024, serverPort)))
        if serverBindScope.allowsRemote && !remoteMayOpen {
            logDiagnostic("Network server: Local network/Tailscale is switched on but closed: "
                          + "no usable API key yet, so only this machine can connect. Create a key to open it.")
        }
        let requireLocal = requireLocalKeyLive
        let server = VoiceModelsServer(
            port: boundPort, bindScope: serverBindScope,
            log: { [weak self] message in self?.logDiagnostic(message) },
            auth: .keys(apiKeys, pairing: pairing, requireLocalKey: { requireLocal.get() }),
            stateChanged: { [weak self] state in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.serverListenerState = state
                    defer { self.reconcileDiscovery() }
                    if case .ready = state {
                        let scope = self.modelsServer?.boundScope ?? .loopback
                        self.serverAddress = scope == .loopback ? "127.0.0.1:\(self.serverPort)" : "0.0.0.0:\(self.serverPort)"
                    } else {
                        self.serverAddress = ""
                    }
                }
            }
        ) { [weak self] request, respond in
            guard let self else { respond(.json(["error": "server unavailable"], status: 503)); return }
            self.handleServerRequest(request, respond: respond)
        }
        server.start()
        modelsServer = server
    }

    private func stopModelsServer() {
        modelsServer?.stop()
        modelsServer = nil
        serverAddress = ""
        serverListenerState = .stopped
        reconcileDiscovery()
    }

    /// Advertise while the Local network listener is open, with `pair=1`
    /// while a code waits (every second, and after each rebind).
    private func reconcileDiscovery() {
        let advert = ServerDiscovery.advert(server: .current, port: serverPort, bound: modelsServer?.boundScope,
                                            listenerReady: serverEnabled && serverListenerState == .ready,
                                            pairing: pairing.isOpen)
        discoveryState = discovery.update(advert)
    }

    // MARK: - API keys (same rules as the macOS app)

    func apiKeysDidChange() {
        refreshAPIKeys()
        reconcileServerScope()
        reconcileDiscovery()
    }

    private func refreshAPIKeys() {
        apiKeyList = apiKeys.all()
        apiKeySignature = apiKeyStateSignature()
    }

    private func apiKeyStateSignature(now: Date = Date()) -> String {
        let usable = apiKeys.all().filter { $0.isUsable(at: now) }.map(\.id)
        return "\(apiKeys.revision)|\(usable.joined(separator: ","))"
    }

    private func checkAPIKeys() {
        apiKeys.flushIfDue()
        if apiKeyStateSignature() != apiKeySignature { refreshAPIKeys() }
        reconcileServerScope()
        reconcileDiscovery()
    }

    /// Rebinds when the switches would open (first usable key) or must close
    /// (last key revoked or expired), as `VoiceAppState.reconcileServerScope`.
    private func reconcileServerScope() {
        guard serverEnabled, let server = modelsServer else { return }
        let effective = serverBindScope.effective(hasUsableRemoteKey: remoteMayOpen)
        guard Self.keyRebindIsDue(bound: server.boundScope, effective: effective,
                                  requestsInFlight: server.requestsInFlight) else {
            if effective != server.boundScope, !keyRebindWaitLogged {
                keyRebindWaitLogged = true
                logDiagnostic("Network server: no usable API key left; other devices are already refused, "
                              + "and the listener moves to this machine only once the requests in progress finish")
            }
            return
        }
        keyRebindWaitLogged = false
        logDiagnostic("Network server: API keys changed; rebinding for "
                      + (effective == .loopback ? "this machine only" : "the switched-on networks"))
        stopModelsServer()
        startModelsServer()
    }

    static func keyRebindIsDue(bound: ServerBindScope, effective: ServerBindScope, requestsInFlight: Int) -> Bool {
        guard effective != bound else { return false }
        return effective != .loopback || requestsInFlight == 0
    }

    private static func whisperConfigString(_ key: String) -> String? {
        guard let data = FileManager.default.contents(atPath: Paths.wisprConfig),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json[key] as? String
    }

    // MARK: - Models (what VoiceAppState+Models.swift needs)

    /// The saved engine switches live in `models-enabled.json`, which the
    /// HTTP API also reads per request, so they are read from there.
    var whisperDesired: Bool { ModelEnabledState.load().whisper }
    var kokoroLoaded: Bool { ModelEnabledState.load().kokoro }
    var piperLoaded: Bool { ModelEnabledState.load().piper }
    var piperAvailable: Bool { ModelCatalog.piperAvailable() }
    var whisperModelInstalled: Bool { !ModelCatalog.availableWhisperModels().isEmpty }
    /// As on macOS: the switch is on, `whisper-cli` exists and the SELECTED
    /// model is on disk.
    var whisperReady: Bool {
        whisperDesired && ModelCatalog.resolveWhisperModel(sttModel.rawValue) != nil
            && FileManager.default.isExecutableFile(atPath: Paths.whisperCli)
    }
    var serverJobSummary: [String: Any] { jobManager.summary() }
    // No dictation, no voice previews and no hotkey on the headless server.
    var activeJobCount: Int { 0 }
    var auditioning: Bool { false }
    var hasCancellableDictation: Bool { false }
    func unregisterHotkey() {}

    static let whisperOffWouldDiscardDictation = ControlError(
        .busy, "Dictation is recording or transcribing. Turning Whisper off now would discard it.")

    /// Rescan the models folder. The STT selection never changes here.
    func refreshModelCatalog() {
        availableSTTModels = ModelCatalog.availableWhisperModels()
        whisperLoaded = WhisperAvailability.usable(switchOn: whisperDesired, hasModel: !availableSTTModels.isEmpty)
    }

    func setModelEnabled(whisper: Bool? = nil, kokoro: Bool? = nil, piper: Bool? = nil) {
        var state = ModelEnabledState.load()
        if let whisper { state.whisper = whisper }
        if let kokoro { state.kokoro = kokoro }
        if let piper { state.piper = piper }
        state.save()
        refreshModelCatalog()
        logDiagnostic("Model state changed: whisper=\(state.whisper) kokoro=\(state.kokoro) piper=\(state.piper)")
    }

    /// Writes the default Whisper model to `<models>/whisper/config.json`,
    /// keeping its other keys (the macOS app's saveSTTConfig).
    func setSTTModel(_ model: STTModel) {
        saveWhisperConfig(["modelSize": model.rawValue, "language": sttLanguage])
    }

    func setSTTLanguage(_ language: String) {
        saveWhisperConfig(["modelSize": sttModel.rawValue, "language": language])
    }

    private func saveWhisperConfig(_ values: [String: String]) {
        var json: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: Paths.wisprConfig),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = existing
        }
        for (key, value) in values { json[key] = value }
        let url = URL(fileURLWithPath: Paths.wisprConfig)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
            try data.write(to: url, options: .atomic)
        } catch {
            logDiagnostic("STT config save failed: \(error.localizedDescription)")
        }
    }

    /// The `dictation` object of the doctor report: no dictation or shortcut
    /// on Linux, only the Whisper switch and readiness.
    func doctorDictationJSON() -> JSONValue {
        ["whisper_enabled": .bool(whisperDesired), "whisper_ready": .bool(whisperReady)]
    }
}

/// A Bool read from the listener's queue and written on main.
final class LockedFlag {
    private let lock = NSLock()
    private var value: Bool

    init(_ value: Bool) { self.value = value }

    func get() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Bool) {
        lock.lock(); value = newValue; lock.unlock()
    }
}

/// The Linux control-channel commands that need no macOS app: app info and
/// quit, status, languages, storage, update check, doctor and the in-process
/// HTTP API pass-through.
/// `KeysControlCommands` adds keys and network status, `ModelsControlCommands`
/// the model manager.
enum HeadlessControlCommands {
    static let handlers: [String: ControlCommandHandler] = [
        "app.info": CoreControlCommands.appInfo,
        "app.quit": CoreControlCommands.appQuit,
        "status": CoreControlCommands.status,
        "languages": CoreControlCommands.languages,
        "storage": CoreControlCommands.storage,
        "update.check": CoreControlCommands.updateCheck,
        "api": CoreControlCommands.api,
        "doctor": HeadlessDoctor.doctor,
    ]
}

/// `voice-hub-server`: the headless Linux speech server.
public enum HeadlessServer {
    public static let usage = """
        usage: voice-hub-server

        Serves Voice Hub's HTTP API (/health, /server/info, /voices, /stt, /tts, /jobs and the
        OpenAI-compatible routes) and the local control channel used by the
        voice-hub command. Loopback only unless Local network or Tailscale is
        switched on in <data dir>/server-settings.json (or VOICEHUB_SERVER_BIND)
        and a usable API key exists (or a pairing code waits). Pair a device with:
        voice-hub --yes pair <name>; make a key for a script with: voice-hub --yes keys create <name>

        Environment: VOICEHUB_APP_SUPPORT_DIR (data dir, default
        $XDG_DATA_HOME/voicehub or ~/.local/share/voicehub), VOICEHUB_MODELS_ROOT,
        VOICEHUB_SERVER_PORT (8788), VOICEHUB_SERVER_BIND (loopback|lan|tailscale|network),
        VOICEHUB_SERVER_ENABLED, VOICEHUB_SERVER_TOKEN, VOICEHUB_WHISPER_CLI,
        VOICEHUB_FFMPEG, VOICEHUB_FFPROBE, VOICEHUB_SOURCE_ROOT (the VoiceHub/
        folder of the source tree: helper scripts, voice catalog, Info-Voice.plist).
        """

    /// Runs until SIGINT or SIGTERM. Call before anything reads `Paths`.
    public static func run(arguments: [String]) -> Never {
        if arguments.dropFirst().contains(where: { $0 == "--help" || $0 == "-h" }) {
            print(usage)
            exit(0)
        }
        if let unknown = arguments.dropFirst().first {
            FileHandle.standardError.write(Data("voice-hub-server: unknown argument \(unknown)\n\(usage)\n".utf8))
            exit(2)
        }
        signal(SIGPIPE, SIG_IGN)
        locateSourceRoot()
        loadBundleInfo()
        let hub = HeadlessVoiceHub(echoToStderr: true)
        let control = AppControlService(appState: hub)
        var signalSources: [DispatchSourceSignal] = []
        for number in [SIGINT, SIGTERM] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                hub.logDiagnostic("stopping (signal \(number))")
                control.stop()
                hub.stop()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
        DispatchQueue.main.async {
            hub.logDiagnostic("starting; data in \(Paths.appSupportDir)")
            hub.start()
            control.start()
        }
        withExtendedLifetime(signalSources) { dispatchMain() }
    }

    /// The headless server finds its helper scripts (helper_supervisor.py,
    /// kokoro-synth.sh, kokoro-voices.json) and Info-Voice.plist in the source
    /// tree's VoiceHub/ folder: VOICEHUB_SOURCE_ROOT, else the working
    /// directory, else the nearest ancestor of the executable that has them
    /// (a `swift build` binary lives in VoiceHub/.build/<config>/).
    static func locateSourceRoot(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard environment["VOICEHUB_SOURCE_ROOT"] == nil else { return }
        let marker = "helper_supervisor.py"
        let fm = FileManager.default
        var candidates = [fm.currentDirectoryPath, fm.currentDirectoryPath + "/VoiceHub"]
        if let executable = try? fm.destinationOfSymbolicLink(atPath: "/proc/self/exe") {
            var directory = URL(fileURLWithPath: executable).deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(directory.path)
                // linux/install.sh: <prefix>/bin/voice-hub-server + <prefix>/share/voice-hub
                // (not share/voicehub, which is the data folder when the prefix is ~/.local).
                candidates.append(directory.appendingPathComponent("share/voice-hub").path)
                directory.deleteLastPathComponent()
            }
        }
        if let found = candidates.first(where: { fm.fileExists(atPath: "\($0)/\(marker)") }) {
            setenv("VOICEHUB_SOURCE_ROOT", found, 1)
        }
    }

    static func loadBundleInfo() {
        guard AppBundleInfo.infoDictionary?["CFBundleShortVersionString"] == nil,
              let root = ProcessInfo.processInfo.environment["VOICEHUB_SOURCE_ROOT"],
              let data = FileManager.default.contents(atPath: "\(root)/Info-Voice.plist"),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return }
        AppBundleInfo.infoDictionary = plist
    }
}
#endif
