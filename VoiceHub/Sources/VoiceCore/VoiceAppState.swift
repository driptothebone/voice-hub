import AppKit
import AVFoundation
import Carbon
import Combine
import Foundation
import SwiftUI

/// State for the Voice app: TTS, STT, dictation hotkey, and model selection.
/// It is a pure local engine + HTTP client and does not manage external services.
final class VoiceAppState: ObservableObject {
    // Model-enabled flags. Voice Hub owns the Settings toggles and mirrors their
    // state to the shared model file so other tools can observe or update it.
    // Preview-only: no model toggle, microphone, hotkey, or shared state writes.
    // RenderCheck needs an enabled Whisper fixture without touching the live app.
    #if DEBUG
    private var renderInjectedLevel: Float?
    /// Source-linked navigation tests only. The runner must isolate HOME,
    /// preferences and every app-data path before constructing this state.
    /// No startup registrations/listeners/workers run in this fixture.
    static var navigationFixtureConstruction = false
    /// RenderCheck only, from its environment: VOICEHUB_RENDER_ENGINE=piper
    /// selects Piper; VOICEHUB_RENDER_DOWNLOAD=<0...1> shows the model download
    /// (of VOICEHUB_RENDER_DOWNLOAD_MODEL, default large-v3).
    func configureRenderEnvironmentFixture(_ env: [String: String]) {
        if env["VOICEHUB_RENDER_ENGINE"] == "piper" {
            piperLoaded = true
            ttsEngine = .piper
            ttsVoice = Services.availablePiperVoices().first ?? ttsVoice
        }
        if let progress = env["VOICEHUB_RENDER_DOWNLOAD"].flatMap(Double.init) {
            let model = ManagedModel.model(env["VOICEHUB_RENDER_DOWNLOAD_MODEL"] ?? "") ?? .largeV3
            let total = model.expectedBytes ?? 1
            modelTask = ModelTaskStatus(model: model.id, operation: .download, phase: .download,
                                        bytes: Int64(Double(total) * min(1, max(0, progress))), total: total)
        }
        if let permission = env["VOICEHUB_RENDER_SELECTION_PERMISSION"] {
            let blocked: SelectionCapturePermission = permission == "automation" ? .automation : .accessibility
            ttsNotice = blocked.message
            selectionCapturePermission = blocked
        }
        configureRenderMacros(env)
        configureRenderKeys(env)
        if env["VOICEHUB_RENDER_JOBS"] == "demo" { configureRenderJobs() }
        switch env["VOICEHUB_RENDER_PLAYBACK"] {
        case "generating": playbackState = .generating
        case "playing": playbackState = .playing
        case "paused": playbackState = .paused
        default: break
        }
        // Hold the fixture: the playback poll otherwise reads no player files
        // and resets it to idle before the frame is captured.
        if env["VOICEHUB_RENDER_PLAYBACK"] != nil { outputBusy = true }
        if env["VOICEHUB_RENDER_RECENT"] != nil { configureRenderRecent() }
        // Synthetic warning only: no microphone, worker or live model access.
        if env["VOICEHUB_RENDER_CAPTURE"] == "failed" {
            whisperLoaded = true
            sttState = .idle
            sttNotice = Self.captureFailedMessage
        }
    }

    /// VOICEHUB_RENDER_RECENT=demo|open (RenderCheck): a Recent history of
    /// synthetic transcripts, newest first, at a spread of ages. Never saved.
    private func configureRenderRecent() {
        let samples = [
            "Send the draft before the stand-up and ask about the release notes.",
            "Remind me to check the meter on the quiet microphone.",
            "Okay.",
            "The build passed; the theme kit drift check is clean.",
            "Schedule the speech model review for Thursday afternoon.",
            "Bonjour, je serai en retard de dix minutes.",
            "Ship it once the screenshots look right in both themes.",
            "Note: Whisper large-v3 stays the default model.",
        ]
        let now = Date()
        let ages: [TimeInterval] = [40, 5 * 60, 22 * 60, 2 * 3600, 5 * 3600, 26 * 3600, 3 * 86_400, 9 * 86_400]
        // Where each was made (the Dashboard labels it): a speech server, a fallback
        // to this Mac, and entries from before the speech servers (unknown).
        let origins: [TranscriptOrigin] = [.server, .thisMac, .server, .server, .thisMac, .unknown, .unknown, .unknown]
        recentTranscripts = zip(zip(samples, ages), origins).map {
            TranscriptEntry(text: $0.0, date: now.addingTimeInterval(-$0.1), origin: $1,
                            originServer: $1 == .server ? "Studio Linux" : nil)
        }
        lastTranscription = samples[0]
    }

    /// VOICEHUB_RENDER_JOBS=demo (RenderCheck): one dictation job per visible
    /// queue state (transcribing, queued, held for Insert, failed), synthetic
    /// targets, no real audio; plus "Generating" playback so both status badges show.
    private func configureRenderJobs() {
        whisperLoaded = true
        // The failed job's recording is kept (a placeholder in RenderCheck's
        // isolated recordings folder), so its row shows Retry as in the app.
        let kept = "\(Paths.dictationRecordingsDir)/render-failed.wav"
        try? FileManager.default.createDirectory(atPath: Paths.dictationRecordingsDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: kept, contents: Data("render".utf8))
        func job(_ state: DictationJobState, _ target: String, error: String? = nil, held: Bool = false,
                 audioPath: String = "/nonexistent/render.wav") -> DictationJob {
            DictationJob(id: UUID(), state: state, audioPath: audioPath, nativePath: nil,
                         model: sttModel, language: sttLanguage, targetPID: nil, targetName: target,
                         targetBundleID: nil, insertionMode: DictationInsertionMode.paste, createdAt: Date(),
                         transcript: held ? "Render sample" : nil, error: error, needsManualInsert: held,
                         canceller: TranscriptionCanceller())
        }
        dictationJobs = [job(.transcribing, "TextEdit"), job(.queued, "Notes"),
                         job(.ready, "Mail", held: true), job(.failed, "Safari", error: L("Failed"), audioPath: kept)]
        sttState = .transcribing
        playbackState = .generating
    }

    /// VOICEHUB_RENDER_KEYS=demo seeds two keys in RenderCheck's isolated key
    /// store and shows one freshly created secret, as right after Create.
    private func configureRenderKeys(_ env: [String: String]) {
        guard env["VOICEHUB_RENDER_KEYS"] == "demo" else { return }
        _ = try? apiKeys.create(name: "desk-pi", scopes: [.stt], expiresAt: nil)
        if let created = try? apiKeys.create(name: "phone", scopes: [.tts],
                                             expiresAt: Date().addingTimeInterval(30 * 86_400)) {
            freshAPIKeySecret = FreshAPIKeySecret(name: created.key.name, secret: created.secret)
        }
        apiKeysDidChange()
        refreshServerAddress()
    }

    /// VOICEHUB_RENDER_NO_LISTENER=1 (RenderCheck): show the API as on without
    /// binding a port.
    private static var renderSuppressesListener: Bool {
        ProcessInfo.processInfo.environment["VOICEHUB_RENDER_NO_LISTENER"] == "1"
    }

    /// VOICEHUB_RENDER_MACROS=demo|conflict fills Settings › Macros. Render
    /// shortcuts are never registered or saved; a bound slot shows as working,
    /// as it does in the real app (here the installed app may hold F16).
    private func configureRenderMacros(_ env: [String: String]) {
        var bindings = macroBindings
        func key(_ code: Int, _ mods: Int) -> HotkeyConfig { HotkeyConfig(keyCode: UInt32(code), modifiers: UInt32(mods)) }
        switch env["VOICEHUB_RENDER_MACROS"] {
        case "demo", "conflict":
            bindings.set(key(kVK_F13, 0), for: MacroSlot(.toggleDictation, 1))
            bindings.set(key(kVK_ANSI_R, controlKey | optionKey), for: MacroSlot(.readSelection, 0))
            bindings.set(key(kVK_ANSI_P, controlKey | optionKey), for: MacroSlot(.pauseResume, 0))
            bindings.set(key(kVK_ANSI_S, controlKey | optionKey), for: MacroSlot(.stopSpeech, 0))
            if env["VOICEHUB_RENDER_MACROS"] == "conflict" {
                bindings.set(key(kVK_ANSI_P, controlKey | optionKey), for: MacroSlot(.stopSpeech, 1))
            }
        default:
            break
        }
        for ref in macroHotKeyRefs.values { UnregisterEventHotKey(ref) }
        macroHotKeyRefs = [:]
        macroBindings = bindings
        hotkey = bindings.primary(.toggleDictation)
        var outcome: [MacroSlot: MacroRegistration] = [:]
        for slot in MacroSlot.all where bindings.shortcut(slot) != nil {
            outcome[slot] = bindings.conflicts(for: slot).isEmpty ? .active : .duplicate
        }
        macroRegistration = outcome
        hotkeyRegistered = true
        if env["VOICEHUB_RENDER_CAPTURE"] == "1" {
            capturingMacro = MacroSlot(.readSelection, 1)
            macroCaptureProblem = .needsModifier
        }
    }

    func configureRenderFixture(recording: Bool, level: Float = 0) {
        whisperLoaded = true
        kokoroLoaded = true
        hotkeyRegistered = true
        if recording {
            renderInjectedLevel = level
            sttState = .recording
            micLevel = level
        }
    }
    #endif

    // TTS
    @Published private(set) var kokoroLoaded = false
    @Published private(set) var piperLoaded = false
    /// What the server router knows right now (selected, skipped after being
    /// unreachable). Kept current by `refreshServerRoute()`; drives `readAloudBlock`.
    @Published private(set) var serverRoute: ServerRouteState = .notSelected
    @Published var ttsEngine: TTSEngine = .kokoro
    @Published var availableTTSEngines: [TTSEngine] = [.kokoro]
    /// Whisper models actually installed (may be empty). The selection is never
    /// replaced by one of these on its own; see `sttModelChoices`.
    @Published var availableSTTModels: [STTModel] = []
    @Published var ttsVoice: String = "Emma"
    @Published var ttsText: String = ""
    @Published var playbackState: PlaybackState = .idle
    @Published var ttsNotice = "" {
        didSet { selectionCapturePermission = nil }
    }
    @Published private(set) var selectionCapturePermission: SelectionCapturePermission?
    /// True while a voice preview is playing (drives the audition button icon).
    @Published private(set) var auditioning = false


    // STT
    /// Whisper is usable right now: switched on AND a Whisper model is installed.
    @Published private(set) var whisperLoaded = false
    /// The saved Whisper switch (Settings → Models), whether or not a model is
    /// installed yet. Settings and `engines.whisper` show and change this.
    @Published private(set) var whisperDesired = ModelEnabledState.defaults.whisper
    #if DEBUG
    /// Scenario tests only: a recording "in progress" without a microphone.
    var debugSimulatedRecording = false
    var debugDispatchJob: ((DictationJob) -> Void)?
    #endif

    /// True while a dictation is being recorded (not yet a durable job).
    var isRecordingDictation: Bool {
        #if DEBUG
        if debugSimulatedRecording { return true }
        #endif
        return audioRecorder != nil || engineRecorder != nil
    }

    /// Dictation that turning Whisper off would discard: a recording in
    /// progress, or jobs still queued or transcribing (what `cancelSTT` drops).
    var hasCancellableDictation: Bool { isRecordingDictation || activeJobCount > 0 }
    @Published var sttModel: STTModel = .largeV3
    @Published var sttLanguage: String = DictationLanguages.defaultCode
    @Published var sttState: STTState = .idle
    /// The decoupled STT job queue. Capture enqueues here and frees the mic
    /// immediately; a single bounded worker drains it. `sttState` is DERIVED from
    /// the mic + this list (see refreshSTTState) so the icon/widget keep working.
    @Published private(set) var dictationJobs: [DictationJob] = [] {
        didSet { persistManifest() }
    }
    /// Control calls waiting on a job's outcome (`dictation stop --wait`,
    /// `jobs insert`). Told from the terminal paths below.
    let dictationWatchers = DictationJobWatchers()
    /// Jobs whose delivery or explicit Insert is running off main right now
    /// (main thread only). They stay `.ready` meanwhile, so this is what stops
    /// `flushReadyDeliveries` from pasting the same transcript a second time.
    private var deliveriesInFlight = Set<UUID>()
    @Published var lastTranscription: String = ""
    @Published var transcriptionCopied = false
    /// Recent dictation transcripts (newest first, last 20), for the STT
    /// "Recent" history menu. Persisted so it survives a restart.
    @Published private(set) var recentTranscripts: [TranscriptEntry] = []
    @Published var sttNotice = ""
    /// Shown when macOS refused every paste path: say where the text is and what
    /// would let Voice Hub paste for you (see docs/PERMISSIONS.md).
    static var pasteBlockedNotice: String {
        L("Couldn’t paste automatically. The text is on your clipboard: press ⌘V. To paste for you, Voice Hub needs Accessibility and Automation in Privacy & Security.")
    }
    /// The model download, repair or check in progress (one at a time), and the
    /// last message per model id for its Settings row. Changed only by
    /// VoiceAppState+Models.swift.
    @Published var modelTask: ModelTaskStatus?
    @Published var modelMessages: [String: String] = [:]
    var modelTaskHandle: ModelTaskHandle?
    var whisperInstallRunning: Bool { modelTask != nil }
    var whisperInstallProgress: Double { modelTask?.model == ManagedModel.largeV3.id ? modelTask?.fraction ?? 0 : 0 }
    var whisperInstallMessage: String { modelMessages[ManagedModel.largeV3.id] ?? "" }
    /// True while at least one dictation shortcut is registered.
    @Published var hotkeyRegistered = false
    @Published var hotkeyStatus = L("Hotkey off")
    /// The first dictation shortcut (shown on the dictation card); nil if none.
    @Published private(set) var hotkey: HotkeyConfig? = .default
    /// Settings › Macros: every action's shortcuts, and how each slot fared.
    @Published private(set) var macroBindings = MacroBindings.defaults
    @Published private(set) var macroRegistration: [MacroSlot: MacroRegistration] = [:]
    /// The slot waiting for a key press, if any.
    @Published private(set) var capturingMacro: MacroSlot?
    @Published private(set) var macroCaptureProblem: MacroShortcutProblem?
    /// A special key refused while recording (another slot holds it, or it
    /// cannot be mapped). Recording goes on.
    @Published private(set) var macroCaptureRefusal: SpecialKeyMessage?
    /// Special keys (#6): the F13–F20 key each assigned one is mapped to now,
    /// and the ones that could not be mapped.
    @Published private(set) var specialKeyPlan = SpecialKeyMappingPlan()
    /// Special keys taken out of a slot (cleared or replaced) whose Voice Hub
    /// mapping is still on a keyboard that refused or ignored the removal,
    /// with that slot (#19). Settings and the CLI say so on that slot until a
    /// later plan takes the mapping out.
    @Published private(set) var specialKeysLeftMapped: [SpecialKey: MacroSlot] = [:]
    /// Special keys a keyboard kept Voice Hub's mapping of that no slot
    /// reports: a key sent to its recording target while a slot recorded,
    /// never assigned, whose removal a keyboard refused or ignored. Settings
    /// says so under Macros until a later plan takes the mapping out.
    @Published private(set) var specialKeysKeptMapped: [SpecialKey] = []

    // PER-APP audio device selection for LOCAL STT/TTS. Empty = the machine's
    // default mic / speaker (untouched, no global change). A non-empty value is a
    // stable device UID that routes ONLY this app's capture/playback to that
    // device via AVAudioEngine + CoreAudio AUHAL — the macOS system default is
    // never modified (see AudioEngineIO.swift).
    @Published var inputDeviceUID: String = "" {
        didSet { UserDefaults.standard.set(inputDeviceUID, forKey: DefaultsKey.inputDeviceUID) }
    }
    @Published var outputDeviceUID: String = "" {
        didSet { UserDefaults.standard.set(outputDeviceUID, forKey: DefaultsKey.outputDeviceUID) }
    }

    // INTERFACE — where the app shows itself (InterfaceSurfaces).
    // Dock/menu-bar switches only choose icon presence, independently.
    // The desktop window remains usable with both off; reopening reveals it.
    // Applied live by VoiceAppDelegate observing both flags.
    @Published var showInDock: Bool = InterfaceSurfaces.load(from: .standard).dock {
        didSet { storeSurfaces(changed: .dock) }
    }
    @Published var showInMenuBar: Bool = InterfaceSurfaces.load(from: .standard).menuBar {
        didSet { storeSurfaces(changed: .menuBar) }
    }
    // Play a short, distinct system sound when a background dictation job finishes
    // (lands / needs a manual insert / fails). Useful now that jobs run
    // concurrently — you hear when one completes without watching the popover.
    // Default ON (absent key → true); toggle in Settings → Speech to Text.
    @Published var dictationChimeEnabled: Bool = {
        UserDefaults.standard.object(forKey: DefaultsKey.chimeEnabled) == nil
            ? true : UserDefaults.standard.bool(forKey: DefaultsKey.chimeEnabled)
    }() {
        didSet { UserDefaults.standard.set(dictationChimeEnabled, forKey: DefaultsKey.chimeEnabled) }
    }
    // Before auto-inserting, prove the destination is the one that was dictated
    // into (right app, right window, same page, something focused that takes
    // text) — otherwise hold the transcript for an explicit Insert. Default ON.
    //
    // The escape hatch exists because the check is a heuristic over Accessibility
    // data, and macOS apps expose wildly inconsistent trees. If some app is
    // wrongly judged "can't take text", turning this OFF restores the old
    // always-paste behavior (the target app must still be alive) rather than
    // leaving the user stuck clicking Insert forever. See `DeliveryGuard`.
    @Published var verifyBeforeInsert: Bool = {
        UserDefaults.standard.object(forKey: DefaultsKey.verifyBeforeInsert) == nil
            ? true : UserDefaults.standard.bool(forKey: DefaultsKey.verifyBeforeInsert)
    }() {
        didSet { UserDefaults.standard.set(verifyBeforeInsert, forKey: DefaultsKey.verifyBeforeInsert) }
    }
    /// Read-aloud speed for the app's own Speak paths (0.5–2.0, default 1.0).
    /// The HTTP API keeps its own default speed.
    @Published var ttsSpeed: Double = {
        let saved = UserDefaults.standard.object(forKey: "tts.speed") as? Double ?? 1.0
        return min(2.0, max(0.5, saved))
    }() {
        didSet {
            let clamped = min(2.0, max(0.5, ttsSpeed))
            if clamped != ttsSpeed { ttsSpeed = clamped; return }
            UserDefaults.standard.set(ttsSpeed, forKey: "tts.speed")
        }
    }
    /// Also copy each new dictation transcript to the clipboard (default off).
    @Published var autoCopyTranscripts: Bool = UserDefaults.standard.bool(forKey: "stt.autoCopy") {
        didSet { UserDefaults.standard.set(autoCopyTranscripts, forKey: "stt.autoCopy") }
    }
    // User-facing language: "system" (follow macOS), "en", or "fr". Applied on
    // next launch by writing the per-app AppleLanguages override.
    @Published var appLanguage: String = UserDefaults.standard.string(forKey: DefaultsKey.appLanguage) ?? "system" {
        didSet { applyLanguagePreference() }
    }
    /// True once the user changed the language this session (takes effect on relaunch).
    @Published var languageChangePending = false

    // Voice Hub's own network server (serves Whisper STT + local TTS).
    // `serverEnabled` controls only
    // the listener, never the app process.
    @Published var serverEnabled: Bool = NetworkServerStateStore.defaultEnabled
    @Published private(set) var serverAddress: String = ""
    @Published private(set) var serverListenerState: VoiceModelsServer.ListenerState = .stopped

    /// Remote networks are opt-in; explicit legacy `network` settings migrate
    /// to both switches so existing clients retain access.
    @Published var serverBindScope: ServerBindScope = NetworkLaunchOverrides.bindScope(
        environment: ProcessInfo.processInfo.environment
    ) ?? ServerBindScope.load() {
        didSet {
            guard serverBindScope != oldValue else { return }
            ServerBindScope.save(serverBindScope)
            if serverEnabled { restartModelsServer() }
        }
    }

    /// Configurable listener port. Default is the canonical 8788 so existing
    /// callers are unaffected. Clamped to 1024–65535; a change while the server is
    /// running rebinds it. Inline initializer → no spurious didSet during init.
    @Published var serverPort: Int = NetworkLaunchOverrides.port(
        environment: ProcessInfo.processInfo.environment,
        stored: UserDefaults.standard.object(forKey: "server.port") as? Int,
        default: Int(Paths.serverPort)
    ) {
        didSet {
            let clamped = min(65535, max(1024, serverPort))
            if clamped != serverPort { serverPort = clamped; return }  // re-enters, then persists
            guard serverPort != oldValue else { return }
            UserDefaults.standard.set(serverPort, forKey: "server.port")
            if serverEnabled { restartModelsServer() }
        }
    }

    /// "Require a key from this Mac too" (default off). When on, loopback HTTP
    /// clients need a named key as well; the local control channel never does.
    /// Takes effect on the next request: the listener reads it live.
    @Published var requireLocalKey: Bool = UserDefaults.standard.bool(forKey: "server.requireKeyLocal") {
        didSet {
            guard requireLocalKey != oldValue else { return }
            UserDefaults.standard.set(requireLocalKey, forKey: "server.requireKeyLocal")
            logDiagnostic("API keys: require a key from this Mac too \(requireLocalKey ? "on" : "off")")
        }
    }

    /// Thread-safe read for the listener's accept queue (UserDefaults is safe
    /// across threads; the @Published property is main-affined).
    private static func requireLocalKeyLive() -> Bool {
        UserDefaults.standard.bool(forKey: "server.requireKeyLocal")
    }

    /// Named API keys for other devices (spec §4). `VOICEHUB_SERVER_TOKEN`
    /// adds an in-memory `env-override` key for source launches and tests.
    let apiKeys = APIKeyStore(url: APIKeyStore.defaultURL,
                              environment: ProcessInfo.processInfo.environment,
                              log: { Diagnostics.log($0, to: Paths.diagnosticLog) })
    /// The one-time pairing code waiting for a device (#96), memory only.
    let pairing = PairingWindow()
    /// The keys as Settings shows them (refreshed on every change).
    @Published private(set) var apiKeyList: [APIKey] = []
    /// The secret of a key just created in Settings, shown once until dismissed.
    @Published var freshAPIKeySecret: FreshAPIKeySecret?
    /// A pairing code is waiting (#96): Local network and Tailscale are open
    /// for it even with no key. Refreshed with the keys, every second.
    @Published private(set) var pairingOpen = false
    /// Found on this network (#96): whether the listener advertises itself.
    private(set) var discoveryState: ServerDiscovery.State = .off
    private var apiKeySignature = ""
    private var apiKeyTerminateObserver: NSObjectProtocol?
    /// A key-driven rebind is waiting for requests in progress (logged once).
    private var keyRebindWaitLogged = false

    private var modelsServer: VoiceModelsServer?
    /// Queues + per-engine concurrency for network-server jobs. The light TTS
    /// engines run a couple at once so a backlog drains faster; Whisper stays at
    /// 1 (large-v3 is RAM/GPU heavy on 16 GB). All engines are per-call
    /// subprocesses, so "a 2nd instance" is just a 2nd allowed dispatch.
    /// Lazy only so the log closure can capture `self` weakly: `init` creates
    /// it on main before the HTTP listener or the control socket can reach it
    /// (a lazy var is not thread-safe, and two first uses at once could each
    /// build a JobManager and lose the jobs submitted to the other).
    lazy var jobManager = JobManager(
        caps: [.kokoro: 2, .piper: 2, .whisper: 1],
        log: { [weak self] msg in self?.logDiagnostic(msg) })


    private var hotkeyCaptureMonitor: Any?
    /// While a slot records: the recording targets Voice Hub sent the special
    /// keys to, so an unmodified press of one records that special key (#6).
    /// Never an F-key. Empty otherwise.
    private var captureSpecialKeys: [UInt32: SpecialKey] = [:]
    /// While a slot records: end the recording when Voice Hub stops being the
    /// active app, or another app becomes active (see `beginMacroCapture`).
    private var captureFocusObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    /// While a slot records: the window it records in (Settings). The
    /// recording belongs to that window: it ends when the window stops being
    /// the key window, is minimized or closes, and key presses in any other
    /// Voice Hub window (the menu-bar popover) are not for it.
    private weak var captureWindow: NSWindow?
    /// Maps special keys while the app runs. Nil until the app delegate starts
    /// it, so tests, scenarios and RenderCheck never change the key mapping.
    private var specialKeyMapping: SpecialKeyMappingController?
    private var audioRecorder: RecordingCapture?
    var makeDefaultCapture: () -> RecordingCapture = { DefaultRecordingCapture() }
    var makeDeviceCapture: () -> RecordingCapture = { EngineRecorder() }
    var resolveRecordingInput: (String) -> UInt32? = { Services.usableRecordingInput(uid: $0) }
    var recordingClock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var captureHealthTimer: Timer?
    private var captureRouteUID = ""
    private var captureDeviceID: UInt32?
    private var captureProgress: Int64 = 0
    private var captureProgressAt: TimeInterval = 0
    private var currentCaptureFailure: String?
    private static var captureFailedMessage: String {
        L("Capture failed — check microphone.")
    }
    @Published private(set) var micLevel: Float = 0
    private let micLevelMonitor = MicLevelMonitor()
    private var micMeterTimer: Timer?
    /// Surfaces (menu-bar popover, Dock window) currently showing the Retro
    /// console. S59: the meter only tracked the popover, so in Dock-window mode
    /// it never lit; a closing popover must not switch off an open window's meter.
    private var retroMeterSurfaces = MeterSurfaces()
    private var retroMeterVisible: Bool { retroMeterSurfaces.anyVisible }

    /// Meter only while a Retro console is visible and dictation is recording.
    func setRetroMeterVisible(_ visible: Bool, surface: String = "popover") {
        retroMeterSurfaces.set(visible, surface: surface)
        updateMicMeter()
    }

    private func updateMicMeter() {
        #if DEBUG
        if let renderInjectedLevel { micLevel = renderInjectedLevel; return }
        #endif
        micMeterTimer?.invalidate()
        micMeterTimer = nil
        let active = retroMeterVisible && (audioRecorder != nil || engineRecorder != nil)
        micLevelMonitor.setEnabled(active)
        audioRecorder?.isMeteringEnabled = active
        if !active { micLevel = 0; return }
        micLevelMonitor.onLevel = { [weak self] level in self?.micLevel = level }
        if let recorder = audioRecorder {
            micMeterTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self, weak recorder] _ in
                guard let recorder else { return }
                recorder.updateMeters()
                self?.micLevelMonitor.consume(decibels: recorder.averagePower(forChannel: 0))
            }
        }
    }
    // Original-target descriptor for the recording IN PROGRESS, snapshotted at
    // recording start and frozen into the job at enqueue time.
    private var pendingTargetPID: pid_t?
    private var pendingTargetName = ""
    private var pendingTargetBundleID: String?
    /// The specific window focused in the target app at recording start, so
    /// delivery raises that window and not a sibling window of the same app.
    private var pendingTargetWindow: AXUIElement?
    /// What that window was showing at recording start, so a navigation/tab change
    /// during transcription can be detected before pasting into it.
    private var pendingTargetFingerprint: TargetFingerprint = .empty
    // The recording currently being captured (one mic → one at a time).
    private var currentRecordingID: UUID?
    private var currentRecordingPath: String?
    private var currentNativePath: String?
    // Single bounded STT worker (serial → concurrency 1). Multiple recordings may
    // be queued; they transcribe one at a time to avoid large-v3 RAM contention.
    private let sttWorker = DispatchQueue(label: "com.driptothebone.voicehub.stt-worker")
    private var macroHotKeyRefs: [MacroSlot: EventHotKeyRef] = [:]
    private(set) var lastExternalApp: NSRunningApplication?
    private var workspaceObserver: NSObjectProtocol?
    private var piperBusy = false
    /// The read-aloud request waiting on a speech server (Stop or a newer request cancels it).
    private var serverSpeechToken: TranscriptionCanceller?
    // Per-app device routing (AVAudioEngine bound to a chosen device; never the
    // system default). nil when on the machine default path.
    private var engineRecorder: RecordingCapture?
    private var enginePlayer: EnginePlayer?
    private var outputBusy = false
    /// The long read-aloud in progress (#38), nil otherwise.
    private var longRead: LongReadSession?
    private var playbackTimer: Timer?
    private var widgetCommandTimer: Timer?
    private var widgetCommandSignature = ""
    private var networkServerStateTimer: Timer?
    private var networkServerStateSignature = ""
    private var widgetStateCancellable: AnyCancellable?
    // After a Kokoro Speak we set .generating optimistically; the script needs a
    // moment to create its lock/wav/socket on disk. Until one appears (or this
    // deadline passes) the poll must NOT downgrade back to .idle, or the badge
    // would flicker idle for the first poll tick after pressing Speak.
    private var kokoroAwaitingStart = false
    private var kokoroAwaitDeadline: Date?
    private static weak var shared: VoiceAppState?

    /// Kokoro voices come from THE canonical catalog (`kokoro-voices.json`) — the
    /// same file both synthesis scripts read — so the picker, `/voices`, `/tts`
    /// and the scripts can never disagree about what a name means. Do NOT
    /// reintroduce a hardcoded list here.
    var kokoroVoices: [Voice] {
        KokoroVoiceCatalog.available.map {
            Voice(id: $0.id, name: $0.name, language: $0.locale)
        }
    }

    /// Available Kokoro voices grouped by accent/locale for the picker.
    var kokoroVoiceGroups: [(name: String, voices: [KokoroVoice])] {
        KokoroVoiceCatalog.availableGroups
    }

    var availableVoices: [Voice] {
        switch ttsEngine {
        case .kokoro: return kokoroVoices
        case .piper: return piperVoices
        }
    }

    /// Piper voices with both the model and its required JSON configuration.
    /// `name` stays the raw id: it is the stored selection and the synth argument.
    var piperVoices: [Voice] {
        Services.availablePiperVoices().map { id in
            Voice(id: id, name: id, language: PiperVoice(id: id).group())
        }
    }

    /// Installed Piper voices grouped by language, with readable names.
    var piperVoiceGroups: [(name: String, voices: [PiperVoice])] {
        PiperVoice.groups(Services.availablePiperVoices())
    }

    /// The Piper voice behind the current selection (nil for Kokoro, or when
    /// the selected id is not installed).
    var selectedPiperVoice: PiperVoice? {
        guard ttsEngine == .piper, let id = Services.resolvePiperVoice(ttsVoice) else { return nil }
        return PiperVoice(id: id)
    }

    /// The Settings preview works for every engine whose model is on.
    var canAuditionVoice: Bool {
        switch ttsEngine {
        case .kokoro: return kokoroLoaded && ModelCatalog.kokoroAvailable()
        case .piper: return piperLoaded && piperAvailable
        }
    }

    // Engine availability (drives which Models toggles + engines the UI shows, so
    // engines with no installed runtime do not appear in the picker).
    var piperAvailable: Bool { ModelCatalog.piperAvailable() }

    var canCopyLastTranscription: Bool {
        !lastTranscription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && sttState == .idle
    }

    var whisperStatusSubtitle: String {
        guard whisperLoaded else { return L("STT model + hotkey off") }
        guard let hotkey else { return L("No dictation shortcut — add one in Settings → Speech to text") }
        return hotkeyRegistered ? L("%@ → dictation", hotkey.display) : hotkeyStatus
    }

    private enum DefaultsKey {
        static let hotkeyKeyCode = "stt.hotkeyKeyCode"
        static let hotkeyModifiers = "stt.hotkeyModifiers"
        static let inputDeviceUID = "stt.inputDeviceUID"
        static let outputDeviceUID = "tts.outputDeviceUID"
        static let appLanguage = "interface.appLanguage"
        static let chimeEnabled = "stt.chimeEnabled"
        static let verifyBeforeInsert = "stt.verifyBeforeInsert"
    }

    /// Window navigation never changes either presence preference.
    @Published var dashboardShowsSettings = false
    @Published var settingsPage: VoiceSettingsPage = .display
    /// A `voicehub://pair` link opened while Settings was not showing it
    /// (#96). Settings → Models takes it once and fills in the Add form.
    @Published var pendingPairingLink: URL?
    var revealDashboard: (() -> Void)?

    func openDashboard(settings: Bool = false, page: VoiceSettingsPage? = nil) {
        dashboardShowsSettings = settings
        if let page { settingsPage = page }
        revealDashboard?()
    }

    /// Save the two independent presence preferences, including both-off.
    private func storeSurfaces(changed surface: InterfaceSurfaces.Surface) {
        InterfaceSurfaces(dock: showInDock, menuBar: showInMenuBar).save(to: .standard)
    }

    /// Play the completion cue for a finished dictation job, if the user left the
    /// sound on. Central gate so every call site respects the setting.
    private func chime(_ kind: Services.Chime) {
        guard dictationChimeEnabled else { return }
        Services.playChime(kind)
    }

    private var modelWatcher: ModelEnabledWatcher?
    private var serverRouteObservers: [NSObjectProtocol] = []
    /// Re-reads the server route when its cool-down ends (nothing announces that).
    private var serverRouteRefresh: DispatchWorkItem?

    init(recordingTestDispatch: ((DictationJob) -> Void)? = nil) {
        #if DEBUG
        debugDispatchJob = recordingTestDispatch
        if Self.navigationFixtureConstruction {
            // Keep this partial, startup-free fixture private to its test host.
            // Publishing shared before eager jobManager creation is unsafe.
            return
        }
        #endif
        // Before anything can reach it from another thread (see jobManager).
        _ = jobManager
        VoiceAppState.shared = self
        // Once per install: the old shared token becomes a named key. Either
        // way (imported, or not importable yet) it may have turned on
        // "Require a key from this Mac too".
        apiKeys.migrateLegacyToken(defaults: .standard)
        requireLocalKey = UserDefaults.standard.bool(forKey: "server.requireKeyLocal")
        refreshAPIKeys()
        apiKeyTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: nil
        ) { [apiKeys] _ in apiKeys.flush() }
        serverEnabled = NetworkLaunchOverrides.enabled(
            environment: ProcessInfo.processInfo.environment
        ) ?? NetworkServerStateStore.loadEffective()
        NetworkServerStateStore.save(serverEnabled, source: "voice-hub")
        loadConfigs()
        applyModelEnabledState(ModelEnabledState.load(), isInitial: true)
        loadHotkeyConfig()
        serverRoute = SpeechServerRouter.shared.state()
        refreshModelCatalog()
        startServerRouteWatcher()
        // Keep the launch sweep of unused current-format Keychain items on
        // the server writer's queue. The main thread never waits on it.
        let speechSettings = SpeechServerSettingsStore()
        SpeechServerWriter.owner(of: speechSettings).enqueue(keys: KeychainServerKeyStore.shared) { _ in
            if let note = speechSettings.launchNote {
                Diagnostics.log(note, to: Paths.diagnosticLog)
            }
        }
        installHotKeyHandler()
        installFrontmostObserver()
        applyMacroRegistrations()
        startPlaybackProbe()
        startModelStateWatcher()
        startWidgetBridge()
        startNetworkServerStateWatcher()
        if serverEnabled { startModelsServer() }
        // History first: recovery can add a history-only job's transcript to
        // Recent, and that save must not replace the list before it is loaded.
        loadTranscriptHistory()
        recoverDictationJobs()
    }

    // MARK: - Network server (serves Whisper STT + local TTS)

    func setServerEnabled(_ on: Bool) {
        applyServerEnabled(on, persist: true, source: "voice-hub")
    }

    private func applyServerEnabled(_ on: Bool, persist: Bool, source: String) {
        let alreadyApplied = serverEnabled == on && ((on && modelsServer != nil) || (!on && modelsServer == nil))
        if persist {
            NetworkServerStateStore.save(on, source: source)
            networkServerStateSignature = NetworkServerStateStore.fileSignature()
        } else {
            UserDefaults.standard.set(on, forKey: "server.enabled")
        }
        guard !alreadyApplied else { return }
        serverEnabled = on
        if on { startModelsServer() } else { stopModelsServer() }
        logDiagnostic("Network server \(on ? "enabled" : "disabled") via \(source)")
    }

    private func startNetworkServerStateWatcher() {
        networkServerStateSignature = NetworkServerStateStore.fileSignature()
        networkServerStateTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkNetworkServerStateFile()
            self?.checkAPIKeys()
        }
        networkServerStateTimer?.tolerance = 0.25
    }

    private func checkNetworkServerStateFile() {
        let signature = NetworkServerStateStore.fileSignature()
        guard signature != networkServerStateSignature else { return }
        networkServerStateSignature = signature
        guard let state = NetworkServerStateStore.loadShared() else {
            NetworkServerStateStore.save(serverEnabled, source: "voice-hub")
            networkServerStateSignature = NetworkServerStateStore.fileSignature()
            return
        }
        applyServerEnabled(state.enabled, persist: false, source: state.source)
    }

    private func startModelsServer() {
        guard modelsServer == nil else { return }
        #if DEBUG
        if Self.renderSuppressesListener {
            serverListenerState = .ready
            refreshServerAddress()
            return
        }
        #endif
        let boundPort = UInt16(min(65535, max(1024, serverPort)))
        if serverBindScope.allowsRemote && !remoteMayOpen {
            logDiagnostic("Network server: Local network/Tailscale is switched on but closed: "
                          + "no usable API key yet, so only this Mac can connect. Create a key to open it.")
        }
        let server = VoiceModelsServer(
            port: boundPort, bindScope: serverBindScope,
            log: { [weak self] msg in self?.logDiagnostic(msg) },
            auth: .keys(apiKeys, pairing: pairing, requireLocalKey: { Self.requireLocalKeyLive() }),
            stateChanged: { [weak self] state in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.serverListenerState = state
                    defer { self.reconcileDiscovery() }
                    switch state {
                    case .ready:
                        self.refreshServerAddress()
                    case .starting, .failed, .stopped:
                        self.serverAddress = ""
                    }
                }
            }
        ) { [weak self] req, respond in
            guard let self else { respond(.json(["error": "server unavailable"], status: 503)); return }
            self.handleServerRequest(req, respond: respond)
        }
        server.start()
        modelsServer = server
    }

    private func stopModelsServer() {
        modelsServer?.stop()
        modelsServer = nil
        DispatchQueue.main.async {
            self.serverAddress = ""
            self.serverListenerState = .stopped
        }
    }

    /// Rebind the listener (e.g. after a port change) without touching the
    /// enabled state or the shared state file.
    private func restartModelsServer() {
        stopModelsServer()
        startModelsServer()
    }

    /// Publish the effective listener address.
    private func refreshServerAddress() {
        guard serverEnabled else { return }
        let port = serverPort   // capture on-main; @Published is main-affined
        let scope = modelsServer?.boundScope
            ?? serverBindScope.effective(hasUsableRemoteKey: remoteMayOpen)
        if scope == .loopback {
            serverAddress = "127.0.0.1:\(port)"
            return
        }
        serverAddress = "0.0.0.0:\(port)"
    }

    var serverStatusText: String {
        Self.serverStatusText(for: serverListenerState, address: serverAddress)
    }

    static func serverStatusText(for state: VoiceModelsServer.ListenerState,
                                 address: String) -> String {
        switch state {
        case .starting:
            return L("Starting…")
        case .ready:
            return address.isEmpty ? L("Resolving address…") : address
        case .failed(let message):
            return String(format: L("Port unavailable: %@"), message)
        case .stopped:
            return L("Off")
        }
    }

    var serverStatusFailed: Bool {
        if case .failed = serverListenerState { return true }
        return false
    }

    // MARK: - API keys (listener side)

    /// Call on main after any key change: refreshes Settings and reopens or
    /// closes the remote listener when the effective scope changed.
    func apiKeysDidChange() {
        refreshAPIKeys()
        reconcileServerScope()
        reconcileDiscovery()
    }

    /// Advertise on the local network while the listener is open there,
    /// with `pair=1` while a code waits (every second, and after a rebind).
    private func reconcileDiscovery() {
        let advert = ServerDiscovery.advert(server: .current, port: serverPort, bound: modelsServer?.boundScope,
                                            listenerReady: serverEnabled && serverListenerState == .ready,
                                            pairing: pairing.isOpen)
        modelsServer?.advertise(advert)
        discoveryState = modelsServer != nil && advert != nil ? .on : .off
    }

    private func refreshAPIKeys() {
        let keys = apiKeys.all()
        if keys != apiKeyList { apiKeyList = keys }
        apiKeySignature = apiKeyStateSignature()
        refreshPairingOpen()
    }

    private func refreshPairingOpen() {
        let open = pairing.isOpen
        if open != pairingOpen { pairingOpen = open }
    }

    /// Changes when a key is added, edited, used, or expires.
    private func apiKeyStateSignature(now: Date = Date()) -> String {
        let usable = apiKeys.all().filter { $0.isUsable(at: now) }.map(\.id)
        return "\(apiKeys.revision)|\(usable.joined(separator: ","))"
    }

    /// Every second: write due last-use details, notice expiries and changes
    /// made elsewhere (the control channel), and keep the listener's scope
    /// in step with the keys.
    private func checkAPIKeys() {
        apiKeys.flushIfDue()
        if apiKeyStateSignature() != apiKeySignature { refreshAPIKeys() }
        refreshPairingOpen()
        reconcileServerScope()
        reconcileDiscovery()
    }

    /// Rebinds when the switches would open (first usable key) or must close
    /// (last key revoked or expired). Requests are re-checked live either way.
    private func reconcileServerScope() {
        guard serverEnabled, let server = modelsServer else { return }
        let effective = serverBindScope.effective(hasUsableRemoteKey: remoteMayOpen)
        guard Self.keyRebindIsDue(bound: server.boundScope, effective: effective,
                                  requestsInFlight: server.requestsInFlight) else {
            if effective != server.boundScope, !keyRebindWaitLogged {
                keyRebindWaitLogged = true
                logDiagnostic("Network server: no usable API key left; other devices are already refused, "
                              + "and the listener moves to this Mac only once the requests in progress finish")
            }
            return
        }
        keyRebindWaitLogged = false
        logDiagnostic("Network server: API keys changed; rebinding for "
                      + (effective == .loopback ? "this Mac only" : "the switched-on networks"))
        restartModelsServer()
    }

    /// A rebind cancels every open connection. Opening (the first usable key,
    /// which someone just created) rebinds at once, as a new token did before.
    /// Closing (the last key revoked, or expired with nobody watching) waits,
    /// rechecked every second, until no request is in progress, so it never
    /// cuts off a long same-Mac transcription. That wait is safe: every
    /// connection and every request is checked against the live keys, so
    /// other devices are refused from the moment the last key goes.
    static func keyRebindIsDue(bound: ServerBindScope, effective: ServerBindScope, requestsInFlight: Int) -> Bool {
        guard effective != bound else { return false }
        return effective != .loopback || requestsInFlight == 0
    }

    // MARK: - Widget bridge (App Group shared state)

    /// Publish dictation status to the widget on every `sttState` change, and
    /// poll the widget's command file so its "Dictate" button can toggle us.
    private func startWidgetBridge() {
        guard VoiceWidgetBridge.isPackaged else { return }
        publishWidgetState()
        widgetStateCancellable = $sttState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.publishWidgetState() }

        widgetCommandSignature = Self.widgetCommandSignature()
        widgetCommandTimer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            self?.checkWidgetCommand()
        }
        widgetCommandTimer?.tolerance = 0.2
    }

    private func publishWidgetState() {
        let status: String
        switch sttState {
        case .idle: status = "idle"
        case .recording: status = "recording"
        case .transcribing: status = "transcribing"
        }
        VoiceWidgetBridge.publish(status: status, lastText: lastTranscription)
    }

    private static func widgetCommandSignature() -> String {
        let path = VoiceWidgetBridge.commandFilePath
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return "" }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? Int) ?? 0
        return "\(mtime)-\(size)"
    }

    private func checkWidgetCommand() {
        let sig = Self.widgetCommandSignature()
        guard sig != widgetCommandSignature else { return }
        widgetCommandSignature = sig
        guard VoiceWidgetBridge.readCommandAction() == "toggleDictation" else { return }
        VoiceWidgetBridge.clearCommand()
        widgetCommandSignature = Self.widgetCommandSignature()
        logDiagnostic("Widget command: toggleDictation (whisperLoaded=\(whisperLoaded))")
        guard whisperLoaded else {
            sttNotice = L("Enable Whisper in Settings → Models to dictate")
            return
        }
        toggleDictation()
    }

    /// Persist the language choice as a per-app `AppleLanguages` override so both
    /// SwiftUI `Text` and `NSLocalizedString` resolve to the same language after
    /// the next launch. "system" clears the override (follow macOS).
    private func applyLanguagePreference() {
        UserDefaults.standard.set(appLanguage, forKey: DefaultsKey.appLanguage)
        switch appLanguage {
        case "en", "fr":
            UserDefaults.standard.set([appLanguage], forKey: "AppleLanguages")
        default:
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
        languageChangePending = true
        logDiagnostic("Interface language set to \(appLanguage) (applies on relaunch)")
    }

    /// Relaunch the app so a language change takes effect uniformly.
    func relaunchApp() {
        let path = Bundle.main.bundlePath
        let task = Process()
        task.launchPath = "/usr/bin/open"
        task.arguments = ["-n", path]
        try? task.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }

    func logDiagnostic(_ message: String) {
        Diagnostics.log(message, to: Paths.diagnosticLog)
    }

    // MARK: - Kokoro playback state polling

    /// Poll the on-disk signals that voicehub-speak.sh / mpv leave behind so the
    /// Speak badge, Pause and Stop controls reflect reality.
    private func startPlaybackProbe() {
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.refreshPlaybackState()
        }
        playbackTimer?.tolerance = 0.1
    }

    func refreshPlaybackState() {
        // Never override engines that drive their own state: Piper and
        // the per-app device-output path (EnginePlayer) all set it directly.
        if piperBusy || outputBusy { return }

        let fm = FileManager.default
        let socketUp = fm.fileExists(atPath: Paths.mpvSocket)
        let lockUp = fm.fileExists(atPath: Paths.ttsLockFile)
        let wavUp = fm.fileExists(atPath: Paths.ttsWavFile)
        let stateRaw = try? String(contentsOfFile: Paths.ttsStateFile, encoding: .utf8)

        // Any disk signal means the script took over; past the deadline, give up.
        if socketUp || lockUp || wavUp { kokoroAwaitingStart = false }
        let awaiting: Bool
        if kokoroAwaitingStart, let dl = kokoroAwaitDeadline, Date() < dl {
            // Speak was just pressed; script hasn't touched disk yet. Hold.
            awaiting = true
        } else {
            kokoroAwaitingStart = false
            awaiting = false
        }

        let newState = PlaybackPoll.decide(
            socketUp: socketUp, stateRaw: stateRaw,
            lockUp: lockUp, wavUp: wavUp, awaitingStart: awaiting
        )
        if playbackState != newState { playbackState = newState }
    }

    /// Optimistically show generating the instant Speak is pressed (Kokoro).
    func beginKokoroPlaybackFeedback() {
        kokoroAwaitingStart = true
        kokoroAwaitDeadline = Date().addingTimeInterval(8)
        playbackState = .generating
    }

    // MARK: - Frontmost observer (speak-selection target)

    private func installFrontmostObserver() {
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
        }
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notif in
            guard let self,
                  let app = notif.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier != Bundle.main.bundleIdentifier
            else { return }
            self.lastExternalApp = app
        }
    }

    // MARK: - Config

    private func loadConfigs() {
        if let data = FileManager.default.contents(atPath: Paths.kokoroConfig),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let voice = json["voice"] as? String {
            // Normalize through the catalog: a persisted name that no longer
            // resolves (renamed, or a raw id written by another client) would
            // otherwise sit in the picker as an unselectable ghost and fail at
            // synthesis. A raw id resolves to its friendly name; anything
            // unresolvable falls back to the catalog default and is logged.
            switch KokoroVoiceCatalog.resolve(voice) {
            case .resolved(let resolved):
                ttsVoice = resolved.name
            case .unavailable(let known, let reason):
                logDiagnostic("voices: configured voice \(known.name) unavailable (\(reason)) — using \(KokoroVoiceCatalog.defaultName)")
                ttsVoice = KokoroVoiceCatalog.defaultName
            case .unknown(let requested):
                logDiagnostic("voices: configured voice \(requested.isEmpty ? "(empty)" : requested) is not in the catalog — using \(KokoroVoiceCatalog.defaultName)")
                ttsVoice = KokoroVoiceCatalog.defaultName
            }
        }
        if let data = FileManager.default.contents(atPath: Paths.wisprConfig),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let model = json["modelSize"] as? String {
                sttModel = STTModel(rawValue: model)
            }
            sttLanguage = DictationLanguages.resolve(saved: json["language"] as? String)
        }
        inputDeviceUID = UserDefaults.standard.string(forKey: DefaultsKey.inputDeviceUID) ?? ""
        outputDeviceUID = UserDefaults.standard.string(forKey: DefaultsKey.outputDeviceUID) ?? ""
    }

    private func saveSTTConfig(model: STTModel, language: String) {
        var json: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: Paths.wisprConfig),
           let existing = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = existing
        }
        json["modelSize"] = model.rawValue
        json["language"] = language

        guard JSONSerialization.isValidJSONObject(json),
              let data = try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys])
        else {
            logDiagnostic("STT config save failed: invalid JSON for \(Paths.wisprConfig)")
            return
        }
        let url = URL(fileURLWithPath: Paths.wisprConfig)
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            logDiagnostic("STT config save failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Model catalog / toggles

    /// Scan the model root and reconcile what's present. The STT selection is
    /// explicit and never changes here: a missing selected model stays selected
    /// (the picker shows it as not downloaded and dictation says how to fix it).
    func refreshModelCatalog() {
        let sttModels = ModelCatalog.availableWhisperModels()
        availableSTTModels = sttModels
        availableTTSEngines = ModelCatalog.availableTTSEngines()
        // Usable = switched on and a model present. A model appearing never
        // changes the saved switch; it only makes a switched-on Whisper usable.
        // With the speech servers selected a model need not be installed here (it is only the backup).
        let usable = ServerEntryGates.whisperUsable(switchOn: whisperDesired, hasLocalModel: !sttModels.isEmpty,
                                                routesToServer: SpeechServerRouter.shared.routesToServer)
        if usable != whisperLoaded {
            whisperLoaded = usable
            if usable {
                registerHotkey()
            } else {
                unregisterHotkey()
                if whisperDesired { keepRecordingWithoutModel() }
            }
        }

        // The TTS engine is an explicit choice too: a Piper selection whose
        // voice or runtime went missing stays selected (and shown), so Speak
        // reports the missing piece instead of silently switching engines.
        if !availableTTSEngines.contains(ttsEngine) {
            availableTTSEngines.append(ttsEngine)
        }
        logDiagnostic("Model catalog: STT=\(availableSTTModels.map(\.rawValue)) selected=\(sttModel.rawValue) TTS=\(availableTTSEngines.map(\.rawValue))")
    }

    // MARK: - Server route (issues #62, #80)

    /// Why Speak / Speak Selection can't start for the selected engine (nil =
    /// it can). With the speech servers selected no local model is needed while the server
    /// is not known to be down; the engine's switch still refuses.
    var readAloudBlock: ReadAloudBlock? {
        switch ttsEngine {
        case .kokoro:
            return ServerEntryGates.readAloudBlock(switchOn: kokoroLoaded, installedHere: ModelCatalog.kokoroAvailable(),
                                               gx: serverRoute)
        case .piper:
            return ServerEntryGates.readAloudBlock(switchOn: piperLoaded, installedHere: piperAvailable, gx: serverRoute)
        }
    }

    /// Re-reads the server route: after a cool-down starts or ends, and after any
    /// UserDefaults change (the engine location lives there). A change of
    /// location also re-checks the Whisper gate, which depends on it.
    func refreshServerRoute() {
        let state = SpeechServerRouter.shared.state()
        let locationChanged = (state == .notSelected) != (serverRoute == .notSelected)
        if state != serverRoute { serverRoute = state }
        if locationChanged { refreshModelCatalog() }
        serverRouteRefresh?.cancel()
        serverRouteRefresh = nil
        if case .coolingDown(_, let until) = state {
            let work = DispatchWorkItem { [weak self] in self?.refreshServerRoute() }
            serverRouteRefresh = work
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, until.timeIntervalSinceNow) + 0.05, execute: work)
        }
    }

    private func startServerRouteWatcher() {
        // queue nil + async: never re-enter a SwiftUI update or a defaults write.
        for name in [Notification.Name.serverRouteStateChanged, UserDefaults.didChangeNotification] {
            serverRouteObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) {
                [weak self] _ in
                DispatchQueue.main.async { self?.refreshServerRoute() }
            })
        }
    }

    /// True when at least one Whisper model is installed.
    var whisperModelInstalled: Bool {
        !ModelCatalog.availableWhisperModels().isEmpty
    }

    /// Whisper can transcribe now: the saved switch is on, `whisper-cli` is
    /// there, and the SELECTED model is on disk (dictation and `/stt` never
    /// fall back to another model). The `ready` that `status`,
    /// `models.enable whisper` and `doctor` report.
    var whisperReady: Bool {
        whisperDesired && ModelCatalog.resolveWhisperModel(sttModel.rawValue) != nil
            && FileManager.default.isExecutableFile(atPath: Paths.whisperCli)
    }

    /// The HTTP API's job queue, for "is any speech work running" checks.
    var serverJobSummary: [String: Any] { jobManager.summary() }

    // MARK: - Model-enabled state (owned here; Settings → Models toggles)

    /// Flip one model on/off from the Settings toggles. Runs Voice Hub's
    /// side-effects (hotkey / playback) via `applyModelEnabledState`, then writes
    /// the shared file so it survives relaunch and other readers see it.
    func setModelEnabled(whisper: Bool? = nil, kokoro: Bool? = nil, piper: Bool? = nil) {
        // From the saved switch, not readiness: Whisper is "off" while no
        // model is installed, but that must not overwrite what was chosen.
        var state = ModelEnabledState(
            whisper: whisperDesired, kokoro: kokoroLoaded, piper: piperLoaded)
        if let whisper { state.whisper = whisper }
        if let kokoro { state.kokoro = kokoro }
        if let piper { state.piper = piper }
        applyModelEnabledState(state, isInitial: false)
        state.save()
    }

    private func startModelStateWatcher() {
        let watcher = ModelEnabledWatcher { [weak self] state in
            self?.applyModelEnabledState(state, isInitial: false)
        }
        watcher.start()
        modelWatcher = watcher
    }

    /// Mirror the shared on/off state into the published flags and, when a model
    /// flips at runtime (another local tool rewrote the file), run Voice Hub's own
    /// side-effects: Whisper owns the dictation hotkey + recorder; a TTS engine
    /// turning off stops it if it's currently the active engine. On the initial
    /// load `init()` already handles hotkey registration, so we only mirror.
    private func applyModelEnabledState(_ state: ModelEnabledState, isInitial: Bool) {
        let wasWhisper = whisperLoaded
        let wasDesired = whisperDesired
        let wasKokoro = kokoroLoaded
        whisperDesired = state.whisper
        whisperLoaded = ServerEntryGates.whisperUsable(switchOn: state.whisper, hasLocalModel: whisperModelInstalled,
                                                   routesToServer: SpeechServerRouter.shared.routesToServer)
        kokoroLoaded = state.kokoro
        piperLoaded = state.piper

        guard !isInitial else { return }

        if whisperLoaded != wasWhisper {
            if whisperLoaded { registerHotkey() } else { unregisterHotkey() }
            logDiagnostic("Model state changed: whisper=\(whisperLoaded) (switch \(state.whisper ? "on" : "off"))")
        }
        if wasDesired, !state.whisper {
            // Whisper switched off: discard any recording + drain the STT
            // queue. Only the saved switch does this.
            if sttState != .idle || !dictationJobs.isEmpty { cancelSTT() }
        } else if wasWhisper, !whisperLoaded {
            // Noticed here when another switch changed.
            keepRecordingWithoutModel()
        }
        if !state.kokoro, wasKokoro, ttsEngine == .kokoro { stopSpeech() }
    }

    /// The last Whisper model disappeared behind Voice Hub's back during a
    /// recording while the switch stays on. Every Stop control needs Whisper,
    /// so keep what was recorded as a failed, retryable history-only job
    /// (never pasted anywhere, never sent to a transcription that can't run)
    /// instead of a recording nothing can stop.
    private func keepRecordingWithoutModel() {
        guard isRecordingDictation else { return }
        let reason = L("The Whisper model is gone, so the recording was stopped and kept. Download a model, then retry it.")
        logDiagnostic("STT: no Whisper model left while recording; keeping the recording as a job")
        stopAndEnqueue(insertion: DictationInsertionMode.none, failedBecause: reason)
        sttNotice = reason
    }

    // MARK: - Hotkeys (Settings › Macros)

    /// Saved macro shortcuts. The first launch with Macros carries over the
    /// dictation key chosen under the old single-shortcut setting.
    private func loadHotkeyConfig() {
        let defaults = UserDefaults.standard
        var legacy: HotkeyConfig?
        if let keyCode = defaults.object(forKey: DefaultsKey.hotkeyKeyCode) as? Int {
            let mods = defaults.object(forKey: DefaultsKey.hotkeyModifiers) as? Int
            legacy = HotkeyConfig(keyCode: UInt32(keyCode), modifiers: UInt32(mods ?? 0))
        }
        macroBindings = MacroBindings.load(from: defaults, legacyDictation: legacy)
        hotkey = macroBindings.primary(.toggleDictation)
    }

    private func saveHotkeyConfig() {
        let defaults = UserDefaults.standard
        macroBindings.save(to: defaults)
        // Keep the old keys pointing at the first dictation shortcut, so an older
        // build run against the same defaults still finds its key.
        if let hotkey {
            defaults.set(Int(hotkey.keyCode), forKey: DefaultsKey.hotkeyKeyCode)
            defaults.set(Int(hotkey.modifiers), forKey: DefaultsKey.hotkeyModifiers)
        }
    }

    /// Assign (or clear, with nil) one slot's shortcut and re-register.
    ///
    /// A special key is saved only once its mapping landed on every keyboard
    /// (#6): when the write fails, or does not read back as written, the slot
    /// keeps its previous shortcut, that shortcut's mapping is put back, and
    /// the refusal is returned (Settings shows it, the CLI reports it).
    ///
    /// A recording in progress ends first. While a slot records, special keys
    /// are sent to their recording targets, and what must land before a key
    /// is saved is its F-key entry, the one the shortcut fires from.
    @discardableResult
    func setMacroShortcut(_ shortcut: HotkeyConfig?, for slot: MacroSlot) -> SpecialKeyMessage? {
        endMacroCapture()
        let previous = macroBindings
        macroBindings.set(shortcut, for: slot)
        if let plan = applySpecialKeyMappings(before: previous), let key = shortcut?.special, plan.keys[key] == nil {
            let problem = plan.problems[key] ?? .unavailable
            let refusal = SpecialKeyMessage.problem(problem, shown: key.titleKey, usedBy: macroBindings.user(of: problem))
            macroBindings = previous
            applySpecialKeyMappings()
            applyMacroRegistrations()
            logDiagnostic("Macro \(slot.action.rawValue)[\(slot.index)] kept: \(key.rawValue) not mapped (\(problem))")
            return refusal
        }
        hotkey = macroBindings.primary(.toggleDictation)
        saveHotkeyConfig()
        applyMacroRegistrations()
        logDiagnostic("Macro \(slot.action.rawValue)[\(slot.index)] = \(shortcut?.display ?? "none")")
        return nil
    }

    /// Why `shortcut` cannot go into `slot`: a special key that another slot
    /// holds (the usual conflict wording), or one that cannot be mapped now.
    /// Nil for ordinary shortcuts, which keep their own rules.
    func macroShortcutRefusal(_ shortcut: HotkeyConfig?, for slot: MacroSlot) -> SpecialKeyMessage? {
        macroBindings.specialKeyRefusal(shortcut, for: slot) { [specialKeyMapping] candidate in
            specialKeyMapping?.preview(wanted: candidate.specialKeys, busyKeyCodes: candidate.ordinaryKeyCodes)
        }
    }

    // MARK: - Special keys (#6)

    /// Called once by the app delegate at launch (never by tests, scenarios
    /// or RenderCheck): from now on the assigned special keys are mapped.
    func startSpecialKeyMapping(_ system: UserKeyMappingSystem) {
        guard specialKeyMapping == nil else { return }
        specialKeyMapping = SpecialKeyMappingController(system: system, defaults: .standard)
        // Notes from the last run (#33): kept while a keyboard still refuses
        // the removal, dropped by this first plan otherwise.
        specialKeysLeftMapped = MacroBindings.loadSpecialKeysLeftMapped(from: .standard)
        applySpecialKeyMappings()
        saveHotkeyConfig()
        applyMacroRegistrations()
        system.watchServices { [weak self] in self?.keyboardsChanged() }
    }

    /// A keyboard appeared (plugged in, or a Bluetooth one reconnecting): it
    /// has none of Voice Hub's entries yet, so the mapping is planned again.
    /// The same when one went away (#19): a key it kept off may work again.
    private func keyboardsChanged() {
        let before = specialKeyPlan
        guard applySpecialKeyMappings() != nil else { return }
        guard specialKeyPlan.keys != before.keys || specialKeyPlan.problems != before.problems else { return }
        saveHotkeyConfig()
        applyMacroRegistrations()
    }

    /// Called by the app delegate when Voice Hub quits: Voice Hub's entries
    /// leave the key mapping, so the keys do their macOS function again.
    func stopSpecialKeyMapping() {
        guard let specialKeyMapping else { return }
        if !specialKeyMapping.removeAll() {
            logDiagnostic("Special keys: Voice Hub's key mapping could not be removed from every keyboard; the next launch retries")
        }
        self.specialKeyMapping = nil
    }

    /// Map the assigned special keys and drop Voice Hub's mapping for the
    /// others. While a slot records, every special key that can be is sent to
    /// its recording target instead, assigned or not, so pressing one records
    /// it (#6); the assigned ones keep their F-keys in `plan.keys`, and get
    /// them back when recording ends. Each key's F-key goes into its
    /// shortcut, never a recording target; the caller saves.
    /// `before`: the bindings before a slot changed, so a key taken out of a
    /// slot whose mapping stayed on a keyboard is reported there (#19).
    /// Nil while special keys are not being mapped (tests, RenderCheck).
    @discardableResult
    private func applySpecialKeyMappings(before: MacroBindings? = nil) -> SpecialKeyMappingPlan? {
        guard let specialKeyMapping else { return nil }
        let plan = specialKeyMapping.apply(wanted: macroBindings.specialKeys,
                                           busyKeyCodes: macroBindings.ordinaryKeyCodes,
                                           recording: capturingMacro != nil)
        specialKeyPlan = plan
        captureSpecialKeys = capturingMacro == nil ? [:] : plan.recordableKeyCodes
        let notedBefore = specialKeysLeftMapped
        specialKeysLeftMapped = macroBindings.specialKeysLeftMapped(specialKeysLeftMapped, before: before ?? macroBindings,
                                                                    stillMapped: plan.stillMapped, mapped: Set(plan.keys.keys))
        if specialKeysLeftMapped != notedBefore {
            MacroBindings.saveSpecialKeysLeftMapped(specialKeysLeftMapped, to: .standard)
        }
        specialKeysKeptMapped = MacroBindings.specialKeysKeptMapped(plan.stillMapped, leftMapped: specialKeysLeftMapped)
        for (key, problem) in plan.problems.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            logDiagnostic("Special key \(key.rawValue) not mapped: \(problem)")
        }
        for key in plan.stillMapped where !specialKeysKeptMapped.contains(key) {
            logDiagnostic("Special key \(key.rawValue) cleared, but a keyboard kept Voice Hub's mapping; retried at the next change")
        }
        for key in specialKeysKeptMapped {
            logDiagnostic("Special key \(key.rawValue): a keyboard kept Voice Hub's mapping after recording; retried at the next change")
        }
        if capturingMacro != nil {
            logDiagnostic("Special keys recordable by press: " + plan.recordable.map(\.rawValue).sorted().joined(separator: ", "))
        }
        guard !plan.keys.isEmpty else { return plan }
        macroBindings = macroBindings.withSpecialKeyCodes(plan.keys.mapValues(\.carbonKeyCode))
        hotkey = macroBindings.primary(.toggleDictation)
        logDiagnostic("Special keys mapped: " + plan.keys.map { "\($0.key.rawValue)=\($0.value.name)" }.sorted().joined(separator: ", "))
        return plan
    }

    /// Choose a special key for the slot being recorded (the keyboard menu
    /// next to it). A refused key keeps the recording going with the reason.
    func chooseSpecialKey(_ key: SpecialKey) {
        guard let slot = capturingMacro else { return }
        // Already this slot's key: kept as it is, F-key included.
        if macroBindings.shortcut(slot)?.special == key {
            endMacroCapture()
            return
        }
        let shortcut = HotkeyConfig.special(key)
        if let refusal = macroShortcutRefusal(shortcut, for: slot) {
            macroCaptureProblem = nil
            macroCaptureRefusal = refusal
            return
        }
        // Saving ends the recording, so the key's F-key entry is what lands
        // (or fails) before it is saved. Refused then: listen again, with
        // the reason.
        let window = captureWindow
        if let refusal = setMacroShortcut(shortcut, for: slot) {
            beginMacroCapture(slot, in: window)
            macroCaptureRefusal = refusal
        }
    }

    private func installHotKeyHandler() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let status = InstallEventHandler(
            GetEventDispatcherTarget(),
            { _, event, _ -> OSStatus in
                guard let appState = VoiceAppState.shared, let event else { return noErr }
                var hotKeyID = EventHotKeyID()
                let read = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                             EventParamType(typeEventHotKeyID), nil,
                                             MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
                guard read == noErr, hotKeyID.signature == VoiceAppState.hotKeySignature,
                      let slot = MacroSlot(hotKeyID: hotKeyID.id) else { return noErr }
                DispatchQueue.main.async { appState.performMacro(slot.action) }
                return noErr
            },
            1,
            &eventSpec,
            nil,
            nil
        )
        logDiagnostic("Hotkey handler install status=\(status)")
    }

    private static let hotKeySignature = OSType(0x56484642)  // "VHFB"

    /// Run one macro action. Each one works whichever engine is selected.
    func performMacro(_ action: MacroAction) {
        logDiagnostic("Macro \(action.rawValue); whisperLoaded=\(whisperLoaded); sttState=\(sttState); playback=\(playbackState)")
        switch action {
        case .toggleDictation:
            guard whisperLoaded else { return }
            toggleDictation()
        case .readSelection:
            readSelectionAloud()
        case .pauseResume:
            pauseResume()
        case .stopSpeech:
            stopSpeech()
        }
    }

    /// Register exactly the shortcuts that should be live now (dictation only
    /// while Whisper is on), and record each slot's outcome for Settings.
    private func applyMacroRegistrations() {
        for ref in macroHotKeyRefs.values { UnregisterEventHotKey(ref) }
        macroHotKeyRefs = [:]
        var outcome: [MacroSlot: MacroRegistration] = [:]
        let specialKeyCodes = specialKeyPlan.keys.mapValues(\.carbonKeyCode)
        for slot in MacroSlot.all {
            guard let shortcut = macroBindings.shortcut(slot) else { continue }
            outcome[slot] = macroBindings.conflicts(for: slot).isEmpty ? .off : .duplicate
            if slot.action.needsWhisper && !whisperLoaded { outcome[slot] = .off }
            if let key = shortcut.special, specialKeyCodes[key] == nil, let problem = specialKeyPlan.problems[key] {
                outcome[slot] = .specialKeyUnavailable(problem)
            }
        }
        if capturingMacro == nil {
            for (slot, shortcut) in macroBindings.registrable(whisperOn: whisperLoaded, specialKeyCodes: specialKeyCodes) {
                var ref: EventHotKeyRef?
                let status = RegisterEventHotKey(
                    shortcut.keyCode, shortcut.modifiers,
                    EventHotKeyID(signature: Self.hotKeySignature, id: slot.hotKeyID),
                    GetEventDispatcherTarget(), 0, &ref)
                if status == noErr, let ref {
                    macroHotKeyRefs[slot] = ref
                    outcome[slot] = .active
                } else {
                    outcome[slot] = .failed(status)
                }
                logDiagnostic("Hotkey \(slot.action.rawValue)[\(slot.index)] \(shortcut.display) register status=\(status)")
            }
        }
        macroRegistration = outcome
        let dictation = (0..<MacroBindings.slotCount).map { MacroSlot(.toggleDictation, $0) }
        hotkeyRegistered = dictation.contains { macroHotKeyRefs[$0] != nil }
        if hotkeyRegistered, let hotkey {
            hotkeyStatus = L("%@ registered", hotkey.display)
        } else if let failed = dictation.first(where: { if case .failed = outcome[$0] { return true } else { return false } }),
                  case .failed(let status) = outcome[failed], let shortcut = macroBindings.shortcut(failed) {
            hotkeyStatus = L("%@ registration failed (%@)", shortcut.display, "\(status)")
        } else {
            hotkeyStatus = L("Hotkey off")
        }
    }

    /// Whisper turned on: dictation shortcuts become live.
    func registerHotkey() { applyMacroRegistrations() }

    /// Whisper turned off: dictation shortcuts go quiet; the others stay.
    func unregisterHotkey() {
        applyMacroRegistrations()
        logDiagnostic("Dictation hotkeys off")
    }

    /// Listen for the next key press in our own window and adopt it for `slot`.
    /// A LOCAL monitor (no Accessibility permission). Live shortcuts are paused
    /// meanwhile, so pressing one that is already bound records it instead of
    /// running it. Esc cancels.
    ///
    /// The Mic, Do Not Disturb and Spotlight keys send no key code (#6), so
    /// while the slot records each one is sent to its recording target, a key
    /// no F-key or mouse button sends: pressing it records that special key
    /// (or names the slot that holds it). When recording ends, assigned keys
    /// go back to their F-keys and the others get their macOS function back.
    ///
    /// Those mappings are system-wide while the monitor is local, so the
    /// recording ends (as with Esc) when Voice Hub stops being the active app
    /// or another app becomes active: a redirected key never reaches another
    /// app. A window can also lose the keyboard while Voice Hub stays active
    /// (minimized, or the menu-bar popover opened), so the recording is tied
    /// to `window`, the one the slot was clicked in: it ends when that window
    /// is no longer the key window, is minimized or closes, and a key press
    /// in another Voice Hub window ends it too and is left to that window.
    func beginMacroCapture(_ slot: MacroSlot, in window: NSWindow? = NSApplication.shared.keyWindow) {
        endMacroCapture()
        capturingMacro = slot
        captureWindow = window
        macroCaptureProblem = nil
        macroCaptureRefusal = nil
        applySpecialKeyMappings()   // sends every special key it can to its recording target
        applyMacroRegistrations()
        let local = NotificationCenter.default
        let workspace = NSWorkspace.shared.notificationCenter
        let bundleID = Bundle.main.bundleIdentifier
        captureFocusObservers = [
            (local, local.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) {
                [weak self] _ in self?.endMacroCapture()
            }),
            // A window can take keys without Voice Hub becoming active (as
            // MenuBarPanelCloser notes), so another app activating ends it too.
            (workspace, workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
                [weak self] note in
                let activated = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier
                guard activated != bundleID else { return }
                self?.endMacroCapture()
            }),
        ]
        captureFocusObservers += Self.observeCaptureWindow(window) { [weak self] in self?.endMacroCapture() }
        hotkeyCaptureMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let slot = capturingMacro else { return event }
            guard Self.captureTakes(keyPressIn: event.window, recordingIn: captureWindow) else {
                endMacroCapture()   // typed in another window: not for the slot
                return event
            }
            if event.keyCode == UInt16(kVK_Escape) {
                endMacroCapture()
                return nil
            }
            // The key pressed, or the special key Voice Hub mapped it from.
            switch MacroBindings.keyPress(keyCode: UInt32(event.keyCode),
                                          modifiers: Self.carbonModifiers(from: event.modifierFlags),
                                          listening: captureSpecialKeys,
                                          fromJISKeyboard: Self.isJISKeyboard(event)) {
            case .keepListening(let problem):
                macroCaptureRefusal = nil
                macroCaptureProblem = problem   // keep listening for a usable one
            case .refused(let refusal):
                macroCaptureProblem = nil
                macroCaptureRefusal = refusal   // a special key with modifiers, or a JIS key (#33)
            case .record(let shortcut) where shortcut.special != nil:
                chooseSpecialKey(shortcut.special!)   // refused: keeps listening with the reason
            case .record(let shortcut):
                endMacroCapture()
                setMacroShortcut(shortcut, for: slot)
            }
            return nil
        }
    }

    /// Call `lost` when the window a slot records in stops being the key
    /// window, is minimized or closes: Voice Hub can stay the active app
    /// through all three. With no window to tie the recording to, any window
    /// losing the keyboard counts.
    static func observeCaptureWindow(_ window: NSWindow?, lost: @escaping () -> Void)
        -> [(center: NotificationCenter, token: NSObjectProtocol)] {
        let center = NotificationCenter.default
        return [NSWindow.didResignKeyNotification, NSWindow.didMiniaturizeNotification, NSWindow.willCloseNotification].map { name in
            (center, center.addObserver(forName: name, object: window, queue: .main) { _ in lost() })
        }
    }

    /// Whether a key press belongs to the recording: only one in the window
    /// the slot records in. (No such window: there is nothing to compare.)
    static func captureTakes(keyPressIn eventWindow: NSWindow?, recordingIn window: NSWindow?) -> Bool {
        guard let window else { return true }
        return eventWindow === window
    }

    func endMacroCapture() {
        if let monitor = hotkeyCaptureMonitor {
            NSEvent.removeMonitor(monitor)
            hotkeyCaptureMonitor = nil
        }
        for observer in captureFocusObservers { observer.center.removeObserver(observer.token) }
        captureFocusObservers = []
        captureWindow = nil
        let wasCapturing = capturingMacro != nil
        capturingMacro = nil
        macroCaptureProblem = nil
        macroCaptureRefusal = nil
        if wasCapturing {
            // Take out the mappings made for recording: assigned keys go back
            // to their F-keys, the others get their macOS function back.
            if applySpecialKeyMappings() != nil { saveHotkeyConfig() }
            applyMacroRegistrations()
        }
    }

    /// Whether a key press came from a Japanese (JIS) keyboard, which has
    /// keys of its own on the special keys' recording targets (#33): the
    /// keyboard type the event carries, or the last keyboard used.
    private static func isJISKeyboard(_ event: NSEvent) -> Bool {
        let type = event.cgEvent.map { Int16(truncatingIfNeeded: $0.getIntegerValueField(.keyboardEventKeyboardType)) }
            ?? Int16(LMGetKbdType())
        return KBGetLayoutType(type) == PhysicalKeyboardLayoutType(kKeyboardJIS)
    }

    private static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var mods: UInt32 = 0
        if flags.contains(.command) { mods |= UInt32(cmdKey) }
        if flags.contains(.option) { mods |= UInt32(optionKey) }
        if flags.contains(.control) { mods |= UInt32(controlKey) }
        if flags.contains(.shift) { mods |= UInt32(shiftKey) }
        return mods
    }

    // MARK: - Audio input helpers

    private func captureDictationTarget() {
        // Voice Hub must NEVER be its own dictation target. Starting dictation
        // from the popover's Dictate button (or from the widget) makes Voice Hub
        // frontmost, so the naive "frontmost app" read captured Voice Hub itself
        // and the transcript was then delivered back into our own popover —
        // observed in the wild and logged as `target=Voice Hub`. Fall back
        // to the last app the user was actually in.
        var front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier == Bundle.main.bundleIdentifier {
            logDiagnostic("STT target was Voice Hub itself — falling back to last external app")
            front = lastExternalApp
        }
        if let app = front, app.isTerminated { front = nil }

        guard let app = front else {
            pendingTargetPID = nil
            pendingTargetName = ""
            pendingTargetBundleID = nil
            pendingTargetWindow = nil
            pendingTargetFingerprint = .empty
            logDiagnostic("STT target app unavailable")
            return
        }
        let pid = app.processIdentifier
        let bundleID = app.bundleIdentifier ?? "?"
        pendingTargetPID = pid
        pendingTargetName = app.localizedName ?? bundleID
        pendingTargetBundleID = app.bundleIdentifier
        // Chromium (Brave / Opera GX / Electron) only builds its real AX tree once
        // an assistive client asks; without this the window and focus below come
        // back empty in exactly the browsers that fail today.
        Services.unlockEnhancedAccessibility(pid: pid)
        // Capture the exact focused window so a second dictation into a DIFFERENT
        // window of the same app doesn't deliver into the first window...
        pendingTargetWindow = Services.focusedWindow(pid: pid)
        // ...and what that window was showing, so a navigation/tab switch during
        // transcription is detectable at delivery.
        pendingTargetFingerprint = Services.fingerprint(pid: pid, window: pendingTargetWindow)
        logDiagnostic(Diagnostics.dictationTarget(appName: pendingTargetName, pid: pid,
            bundleID: bundleID, windowCaptured: pendingTargetWindow != nil,
            fingerprint: pendingTargetFingerprint))
    }

    /// Surface the DECIDED target on screen: flash a border around the exact
    /// window and name it in a HUD pill. Called at recording STOP — the press
    /// that selects the destination — never at start, where the destination is
    /// still unknown. A wrong target is visible before any text lands in it,
    /// so the user can cancel/re-aim instead of discovering it after the paste.
    private func announceTarget() {
        guard pendingTargetPID != nil else { return }
        let label = TargetOverlay.targetLabel(name: pendingTargetName,
                                              fingerprint: pendingTargetFingerprint)
        // Anchor the pill to the target window itself (right screen, right
        // spot); it falls back to the main screen's corner when no window
        // frame is readable.
        let frame = pendingTargetWindow.flatMap { TargetOverlay.screenFrame(of: $0) }
        TargetOverlay.showBanner("🎤 → \(label)", near: frame)
        if let window = pendingTargetWindow {
            TargetOverlay.flashWindow(window)
        }
    }

    /// S52 stop-wins retarget: re-capture the target when the recording ENDS —
    /// the stop press is the user's freshest statement of where the text goes.
    /// The start capture stays as fallback when stop can't resolve a target,
    /// and a same-app stop that couldn't read a focused window keeps the start
    /// window rather than downgrading to app-level delivery.
    private func recaptureTargetAtStop() {
        let startPID = pendingTargetPID
        let startName = pendingTargetName
        let startBundleID = pendingTargetBundleID
        let startWindow = pendingTargetWindow
        let startFingerprint = pendingTargetFingerprint

        captureDictationTarget()   // logs its own "STT target app" line

        guard StopCapturePolicy.choose(startPID: startPID, stopPID: pendingTargetPID) == .stop else {
            pendingTargetPID = startPID
            pendingTargetName = startName
            pendingTargetBundleID = startBundleID
            pendingTargetWindow = startWindow
            pendingTargetFingerprint = startFingerprint
            logDiagnostic("STT stop-capture unresolved; keeping start target \(startName)")
            return
        }

        if pendingTargetWindow == nil, pendingTargetPID == startPID, let startWindow {
            pendingTargetWindow = startWindow
            pendingTargetFingerprint = startFingerprint
        }

        var windowsEqual: Bool?
        if let a = startWindow, let b = pendingTargetWindow { windowsEqual = CFEqual(a, b) }
        if StopCapturePolicy.changed(startPID: startPID, stopPID: pendingTargetPID,
                                     windowsEqual: windowsEqual) {
            logDiagnostic("STT retargeted at stop: \(startName) → \(pendingTargetName)")
        }
    }

    // MARK: - STT (direct recording + whisper-cli)

    func toggleDictation() {
        guard whisperLoaded else { return }
        logDiagnostic("STT toggle requested; state=\(sttState)")
        switch sttState {
        case .recording:
            // Stop the active recording, enqueue it, free the mic.
            stopAndEnqueue()
        case .idle, .transcribing:
            // In .transcribing the mic is FREE (a prior job is draining in the
            // background) — so a toggle starts a NEW recording rather than
            // blocking. This keeps the mic available to record again immediately.
            startRecording()
        }
    }

    func startRecording() {
        // The selected model is never swapped for another one: say how to fix it.
        // With the speech servers selected the model need not be here; the server resolves it
        // strictly, and a failed server reports the missing backup (recording kept).
        if !ServerEntryGates.selectedModelAvailable(installedHere: selectedSTTModelInstalled,
                                                routesToServer: SpeechServerRouter.shared.routesToServer),
           let problem = sttModelProblem {
            logDiagnostic("STT: selected model \(sttModel.rawValue) is not downloaded; not recording")
            sttNotice = problem
            return
        }
        // macOS only reliably surfaces the microphone prompt via AVCaptureDevice.
        // AVAudioRecorder.record() (and AVAudioEngine) in the notDetermined state
        // just return false WITHOUT prompting for an LSUIElement menu-bar app —
        // so without this explicit request, a freshly-reset/never-granted mic can
        // never be acquired and dictation fails forever with a misleading
        // "Check Microphone permission" notice. Gate on real authorization.
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            proceedRecording()
        case .notDetermined:
            logDiagnostic("STT: mic permission notDetermined — requesting access")
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if granted {
                        self.logDiagnostic("STT: mic access granted")
                        self.proceedRecording()
                    } else {
                        self.logDiagnostic("STT: mic access denied at prompt")
                        self.sttNotice = L("Microphone access denied. Enable it in System Settings → Privacy & Security → Microphone.")
                    }
                }
            }
        case .denied, .restricted:
            logDiagnostic("STT: mic permission denied/restricted")
            sttNotice = L("Microphone access denied. Enable Voice Hub in System Settings → Privacy & Security → Microphone.")
        @unknown default:
            proceedRecording()
        }
    }

    /// The actual recording start, run only once microphone access is confirmed.
    private func proceedRecording() {
        transcriptionCopied = false
        sttNotice = ""
        // The capture here is only a FALLBACK — the target is DECIDED at stop
        // (the second press). The flash is deliberately kept at start too
        // (S53, user request): it announces no decision, it shows WHERE the
        // recording began ("I'm in this window"), pairing with the stop-press
        // announcement so both ends of a dictation are visible. No pill at
        // start — the destination is still unknown, and naming one would lie.
        captureDictationTarget()
        if let window = pendingTargetWindow {
            TargetOverlay.flashWindow(window)
        }

        // Fresh per-job paths in the durable recordings dir so this capture never
        // collides with a job still transcribing and survives until delivered.
        let id = UUID()
        try? FileManager.default.createDirectory(
            atPath: Paths.dictationRecordingsDir, withIntermediateDirectories: true)
        currentRecordingID = id
        currentRecordingPath = "\(Paths.dictationRecordingsDir)/\(id.uuidString).wav"
        currentNativePath = nil

        if inputDeviceUID.isEmpty {
            logDiagnostic("STT start requested (default mic)")
            startDefaultRecording()
        } else {
            logDiagnostic("STT start requested (selected mic, per-app)")
            startDeviceRecording(uid: inputDeviceUID)
        }
    }

    /// Record from the machine's default input via AVAudioRecorder (16 kHz mono).
    /// We do NOT change any system default here — just use whatever is current.
    private func startDefaultRecording() {
        guard let deviceID = resolveRecordingInput("") else {
            clearCurrentRecording()
            refreshSTTState()
            sttNotice = L("Recording failed — no usable microphone. Connect one, or pick a device in Settings → Speech to text.")
            return
        }
        let recPath = currentRecordingPath ?? Paths.recordingFile
        let url = URL(fileURLWithPath: recPath)
        audioRecorder = makeDefaultCapture()
        if audioRecorder?.start(deviceID: deviceID, to: url) == true {
            beginCaptureHealth(uid: "", deviceID: deviceID)
            sttState = .recording
            updateMicMeter()
            logDiagnostic("STT recording started")
        } else {
            currentCaptureFailure = Self.captureFailedMessage
            stopAndEnqueue(insertion: DictationInsertionMode.none)
            sttNotice = Self.captureFailedMessage
            logDiagnostic("STT recording failed to start (microphone permission authorized)")
        }
    }

    /// Record from a SPECIFIC input device via AVAudioEngine (per-app routing,
    /// system default untouched). Captured at native format; normalized to
    /// 16 kHz mono at the front of the worker.
    private func startDeviceRecording(uid: String) {
        guard let deviceID = resolveRecordingInput(uid) else {
            clearCurrentRecording()
            refreshSTTState()
            sttNotice = L("Selected microphone isn’t connected. Pick another in Settings → Speech to text.")
            logDiagnostic("STT aborted: selected microphone \(uid) not connected")
            return
        }
        let base = currentRecordingPath ?? Paths.recordingFile
        let nativePath = base + ".native.wav"
        currentNativePath = nativePath
        let recorder = makeDeviceCapture()
        (recorder as? EngineRecorder)?.levelMonitor = micLevelMonitor
        if recorder.start(deviceID: deviceID, to: URL(fileURLWithPath: nativePath)) {
            engineRecorder = recorder
            beginCaptureHealth(uid: uid, deviceID: deviceID)
            sttState = .recording
            updateMicMeter()
            logDiagnostic("STT recording started on selected device")
        } else {
            engineRecorder = recorder
            currentCaptureFailure = Self.captureFailedMessage
            stopAndEnqueue(insertion: DictationInsertionMode.none)
            sttNotice = Self.captureFailedMessage
            logDiagnostic("STT failed: EngineRecorder.start returned false")
        }
    }

    private func beginCaptureHealth(uid: String, deviceID: UInt32) {
        captureRouteUID = uid
        captureDeviceID = deviceID
        captureProgress = 0
        captureProgressAt = recordingClock()
        let generation = currentRecordingID
        captureHealthTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshCaptureHealth(generation: generation)
        }
        captureHealthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func refreshCaptureHealth(generation: UUID?) {
        guard currentRecordingID == generation else { return }
        refreshSTTState()
    }

    /// Sample progress, not sound level. Allow bounded startup / disk buffering.
    private func captureProblem() -> String? {
        guard let capture = engineRecorder ?? audioRecorder else { return nil }
        if capture.hasFailed || !capture.isCapturing { return Self.captureFailedMessage }
        if let id = captureDeviceID, resolveRecordingInput(captureRouteUID) != id {
            return Self.captureFailedMessage
        }
        let frames = capture.capturedFrames
        if frames > captureProgress { captureProgress = frames; captureProgressAt = recordingClock() }
        if recordingClock() - captureProgressAt >= 4 { return Self.captureFailedMessage }
        return nil
    }

    /// Stop the active recording, persist it as a job, and FREE THE MIC. The
    /// transcription runs later on the bounded worker — the user can immediately
    /// start another recording. Replaces the old synchronous
    /// stop-and-block-until-transcribed path.
    ///
    /// `insertion` `.none` (`voice-hub dictation stop` without `--insert`) keeps
    /// the transcript in Recent only: no target is decided or announced at stop
    /// and nothing is typed into another app. Returns the new job's id, or nil
    /// when nothing was recording.
    @discardableResult
    /// `failedBecause`: keep the recording as a failed (retryable) job with
    /// that error instead of queueing it for transcription.
    func stopAndEnqueue(insertion: String = DictationInsertionMode.paste, failedBecause reason: String? = nil) -> UUID? {
        logDiagnostic("STT stop requested")
        let capture = engineRecorder ?? audioRecorder
        let failure = currentCaptureFailure ?? captureProblem()
        captureHealthTimer?.invalidate()
        captureHealthTimer = nil
        if let recorder = engineRecorder {
            recorder.stop()         // finalizes the native WAV synchronously
            engineRecorder = nil
        } else {
            audioRecorder?.stop()
            audioRecorder = nil
        }
        updateMicMeter()
        let captureFailure = failure ?? (capture.map { $0.hasFailed || $0.capturedFrames == 0 } == true ? Self.captureFailedMessage : nil)
        let reason = captureFailure ?? reason
        let insertion = reason == nil ? insertion : DictationInsertionMode.none
        if let captureFailure { sttNotice = captureFailure }

        guard let id = currentRecordingID, let audioPath = currentRecordingPath else {
            logDiagnostic("STT stop with no active recording — ignoring")
            clearCurrentRecording()
            refreshSTTState()
            return nil
        }

        // Stop wins: where the user is NOW is where the text goes — and THIS
        // is the moment the target is decided, so this is when it's announced
        // (border flash + HUD pill on the actual destination). A history-only
        // job has no destination, so nothing is decided or announced.
        let inserts = insertion != DictationInsertionMode.none
        if inserts {
            recaptureTargetAtStop()
            announceTarget()
        }

        var job = DictationJob(
            id: id,
            state: reason == nil ? .queued : .failed,
            audioPath: audioPath,
            nativePath: currentNativePath,
            model: sttModel,
            language: sttLanguage,
            targetPID: inserts ? pendingTargetPID : nil,
            targetName: inserts ? pendingTargetName : "",
            targetBundleID: inserts ? pendingTargetBundleID : nil,
            insertionMode: insertion,
            createdAt: Date(),
            transcript: nil,
            error: reason,
            canceller: TranscriptionCanceller(),
            targetWindow: inserts ? pendingTargetWindow : nil,
            capturedFingerprint: inserts ? pendingTargetFingerprint : .empty)
        job.captureFailure = captureFailure

        dictationJobs.append(job)
        clearCurrentRecording()
        refreshSTTState()
        NotificationCenter.default.post(name: .dismissPopover, object: nil)
        logDiagnostic("STT enqueued job \(id.uuidString.prefix(8)) insertion=\(insertion); queue depth=\(activeJobCount)")

        // The mic is now free — release any transcripts that finished while the
        // just-ended recording was in progress.
        flushReadyDeliveries()
        if reason == nil { dispatchJob(job) }
        return id
    }

    /// Deliver any transcripts held at .ready because the mic was busy. Called
    /// whenever the mic frees (a recording ended or was discarded).
    private func flushReadyDeliveries() {
        // Only jobs deferred because the mic was busy — never a job awaiting an
        // explicit manual Insert (auto-retrying that could hit the wrong app),
        // and never one whose delivery is already running.
        for job in DictationLifecycle.autoDeliverable(dictationJobs, inFlight: deliveriesInFlight) {
            if let t = job.transcript { deliver(job.id, transcript: t) }
        }
    }

    /// True while a job's delivery or Insert is running (main thread only).
    func isDeliveryInFlight(_ id: UUID) -> Bool { deliveriesInFlight.contains(id) }

    /// Number of jobs still occupying the pipeline (queued or transcribing).
    var activeJobCount: Int { dictationJobs.filter { $0.state.isActive }.count }

    /// Enqueue a job onto the single serial worker. Serial = one transcription at
    /// a time (bounded worker), FIFO order.
    private func dispatchJob(_ job: DictationJob) {
        #if DEBUG
        if let debugDispatchJob { debugDispatchJob(job); return }
        #endif
        let audioPath = job.audioPath
        let nativePath = job.nativePath
        let model = job.model
        let language = job.language
        let canceller = job.canceller
        let id = job.id
        let tag = String(id.uuidString.prefix(8))
        let retrySlot = jobManager.whisperRetrySlot
        retrySlot.admit()
        let retryBudget = WhisperRetryBudget.local(slot: retrySlot)

        sttWorker.async { [weak self] in
            defer { retrySlot.finish() }
            guard let self else { return }
            // Skip work if the user discarded this job while it waited in line.
            if canceller.isCancelled {
                self.logDiagnostic("STT job \(tag) cancelled before start")
                return
            }
            let started = Date()
            self.logDiagnostic("STT job \(tag) started transcribing")
            DispatchQueue.main.async {
                self.updateJob(id) { $0.state = .transcribing }
                self.refreshSTTState()
            }

            // Device captures arrive at the device's native rate → resample to the
            // 16 kHz mono WAV whisper expects (default-mic path is already 16 kHz).
            // Keep the native source when normalization fails so Retry can run the
            // same conversion again instead of presenting a dead action.
            let result: TranscriptionResult
            // No speech server did it and no model is installed here to take over.
            var backupMissing = false
            // Where the transcript was made (only read when there is one).
            var origin = TranscriptOrigin.thisMac
            var originServer: String?
            if let nativePath,
               DictationLifecycle.requiresNormalization(
                   job, fileExists: FileManager.default.fileExists(atPath:)
               ) {
                let ok = Services.normalizeToWhisperWav(
                    input: nativePath,
                    output: audioPath,
                    canceller: canceller
                )
                if ok {
                    try? FileManager.default.removeItem(atPath: nativePath)
                    // The speech servers first when selected; this Mac on any server failure.
                    let routed = ServerRouting.transcribeDictation(
                        audioFile: audioPath, recordingsDir: Paths.dictationRecordingsDir, model: model,
                        language: language, canceller: canceller, jobTag: tag, retryBudget: retryBudget)
                    result = routed.transcription.result
                    backupMissing = routed.transcription.backupMissing
                    origin = routed.origin
                    originServer = routed.originServer
                } else {
                    self.logDiagnostic("STT normalize failed for job \(id.uuidString.prefix(8))")
                    result = .failed(exitStatus: nil)
                }
            } else {
                let routed = ServerRouting.transcribeDictation(
                    audioFile: audioPath, recordingsDir: Paths.dictationRecordingsDir, model: model,
                    language: language, canceller: canceller, jobTag: tag, retryBudget: retryBudget)
                result = routed.transcription.result
                backupMissing = routed.transcription.backupMissing
                origin = routed.origin
                originServer = routed.originServer
            }
            let timing = DictationTiming(seconds: Date().timeIntervalSince(started),
                                         audioSeconds: Services.audioFileSeconds(audioPath))

            let noBackup = backupMissing
            let madeOn = origin
            let madeOnServer = originServer
            DispatchQueue.main.async {
                self.handleTranscriptionResult(id, result: result, canceller: canceller, timing: timing,
                                               failureNotice: noBackup ? ServerRouting.backupMissingNotice : nil,
                                               origin: madeOn, originServer: madeOnServer)
            }
        }
    }

    /// What happens on main once a job's transcription returns: discard,
    /// fail, finish silently, keep in history, or deliver. One path for the
    /// worker and for scenario tests. `origin` says where the transcript was
    /// made (a speech server, or this Mac's models), `originServer` which
    /// server by its name in the list. Only a job still queued or
    /// transcribing takes a result: a late or second answer for a job that
    /// already has one (or was discarded) is dropped, so no transcript is
    /// recorded or delivered twice.
    func handleTranscriptionResult(_ id: UUID, result: TranscriptionResult, canceller: TranscriptionCanceller,
                                   timing: DictationTiming? = nil, failureNotice: String? = nil,
                                   origin: TranscriptOrigin = .thisMac, originServer: String? = nil) {
        let originServer = origin == .server ? originServer : nil
        let took = timing?.logText ?? ""
        guard dictationJobs.first(where: { $0.id == id })?.state.isActive == true else {
            logDiagnostic("STT job \(id.uuidString.prefix(8)) result ignored: the job is no longer waiting for one")
            return
        }
        if canceller.isCancelled {
            logDiagnostic("STT job \(id.uuidString.prefix(8)) discarded (cancelled)")
            finishJob(id, reason: .discard, outcome: .cancelled)
            return
        }
        switch Services.desktopTranscriptionDisposition(for: result) {
        case .cancelled:
            logDiagnostic("STT job \(id.uuidString.prefix(8)) discarded (cancelled result)")
            finishJob(id, reason: .discard, outcome: .cancelled)
            return
        case .failed(let exitStatus):
            let detail = exitStatus.map { " status=\($0)" } ?? ""
            logDiagnostic("STT job \(id.uuidString.prefix(8)) failed\(detail)")
            // The recording stays on disk either way (a failed job is retryable).
            let message = failureNotice ?? L("No transcription returned.")
            updateJob(id) {
                $0 = DictationLifecycle.failed($0, error: message)
            }
            sttNotice = message
            chime(.error)
            refreshSTTState()
            reportJob(id, .failed(message: failureNotice ?? "No transcription returned."))
            return
        case .finishSilently:
            logDiagnostic("STT job \(id.uuidString.prefix(8)) contained no speech")
            sttNotice = ""
            finishJob(id, reason: .success, outcome: .noSpeech)
            return
        case .deliver(let transcription):
            updateJob(id) {
                $0.state = .ready; $0.transcript = transcription; $0.origin = origin; $0.originServer = originServer
            }
            lastTranscription = transcription
            transcriptionCopied = false
            sttNotice = ""
            // Stamp with the recording's start time so "N min ago" reflects
            // when it was spoken, not when transcription happened to finish.
            let job = dictationJobs.first(where: { $0.id == id })
            let saved = recordTranscript(transcription, at: job?.createdAt ?? Date(), jobID: id, origin: origin,
                                         originServer: originServer)
            if !saved && job?.insertionMode != DictationInsertionMode.none {
                unsavedPasteHistory.insert(id)
                // The durable queue owns recovery; Recent/Copy Last must still
                // expose completed text while the separate history file fails.
                recentTranscripts = TranscriptHistoryPolicy.inserting(
                    TranscriptEntry(id: id, text: transcription, date: job?.createdAt ?? Date(), origin: origin,
                                    originServer: originServer),
                    into: recentTranscripts)
            }
            let plan = DictationReadyPolicy.plan(
                insertionMode: job?.insertionMode ?? DictationInsertionMode.paste,
                autoCopy: autoCopyTranscripts)
            if plan.copyToClipboard { Services.copyText(transcription) }
            guard plan.deliver else {
                // History-only job: it is done once it is in Recent, and only
                // then (Recent is its only copy of the text).
                guard saved else { keepUnsavedHistoryJob(id); return }
                logDiagnostic("STT job \(id.uuidString.prefix(8)) transcribed \(transcription.count) chars\(took) on \(origin.rawValue); kept in history (no insertion)")
                updateJob(id) { $0.state = .delivered }
                chime(.done)
                finishJob(id, reason: .success, outcome: .delivered(.none))
                return
            }
            logDiagnostic("STT job \(id.uuidString.prefix(8)) transcribed \(transcription.count) chars\(took) on \(origin.rawValue); delivering")
            deliver(id, transcript: transcription)
        }
    }

    /// Deliver a ready transcript to its ORIGINAL captured target (never whatever
    /// is focused now). Paste runs off-main (it sleeps + AppleScripts).
    private func deliver(_ id: UUID, transcript: String) {
        #if DEBUG
        if let debugDelivery {
            debugDelivery(id, transcript)
            return
        }
        #endif
        guard let job = dictationJobs.first(where: { $0.id == id }) else { return }
        // Never paste while the mic is live: the user is dictating into another
        // app right now, and pasting would steal focus / land in the wrong place.
        // Hold the job at .ready; flushReadyDeliveries() releases it when the mic
        // frees (target safety).
        if audioRecorder != nil || engineRecorder != nil {
            logDiagnostic("STT job \(id.uuidString.prefix(8)) ready; deferring delivery until recording stops")
            return
        }
        guard deliveriesInFlight.insert(id).inserted else {
            logDiagnostic("STT job \(id.uuidString.prefix(8)) delivery already running; not starting another")
            return
        }
        let targetPID = job.targetPID
        let targetBundleID = job.targetBundleID
        let targetName = job.targetName
        let targetWindow = job.targetWindow
        let capturedFingerprint = job.capturedFingerprint
        let verify = verifyBeforeInsert
        DispatchQueue.global().async { [weak self] in
            let outcome = Services.deliverTranscript(
                transcript, targetPID: targetPID, targetBundleID: targetBundleID,
                targetWindow: targetWindow, targetName: targetName,
                capturedFingerprint: capturedFingerprint, verify: verify)
            DispatchQueue.main.async {
                guard let self else { return }
                self.deliveriesInFlight.remove(id)
                switch outcome {
                case .insertedViaAX:
                    self.logDiagnostic("STT job \(id.uuidString.prefix(8)) inserted via AX (verified); target=\(targetName)")
                    self.updateJob(id) { $0.state = .delivered }
                    self.chime(.done)
                    self.finishJob(id, reason: .success, outcome: DictationJobOutcome(outcome))
                case .pastedViaClipboard(let status):
                    self.logDiagnostic("STT job \(id.uuidString.prefix(8)) \(status); target=\(targetName)")
                    self.updateJob(id) { $0.state = .delivered }
                    self.chime(.done)
                    self.finishJob(id, reason: .success, outcome: DictationJobOutcome(outcome))
                case .copiedOnly:
                    // Nothing was pasted: the user still has to act, so this is an
                    // "attention" outcome, not a "done" one.
                    self.logDiagnostic("STT job \(id.uuidString.prefix(8)) copied only (paste blocked); target=\(targetName)")
                    self.holdCopiedTranscript(id)
                    self.chime(.attention)
                    self.reportJob(id, DictationJobOutcome(outcome))
                case .needsManualInsert(let reason):
                    // Don't guess a target. Hold the transcript (clipboard left
                    // untouched) and surface an explicit Insert button.
                    self.logDiagnostic("STT job \(id.uuidString.prefix(8)) needs manual insert: \(reason)")
                    self.chime(.attention)
                    self.updateJob(id) {
                        $0.state = .ready
                        $0.needsManualInsert = true
                        $0.error = L("Transcript ready — %@", reason)
                    }
                    self.sttNotice = L("Transcript ready — click Insert")
                    self.refreshSTTState()
                    self.reportJob(id, DictationJobOutcome(outcome))
                }
            }
        }
    }

    /// Jobs whose text is durable in the recovery manifest, but not Recent.
    private var unsavedPasteHistory: Set<UUID> = []

    #if DEBUG
    /// Inert scenario seam: no AX, clipboard, app activation or paste.
    var debugDelivery: ((UUID, String) -> Void)?
    func debugCompleteDelivery(_ id: UUID) {
        finishJob(id, reason: .success, outcome: .delivered(.none))
    }
    #endif

    /// Clipboard fallback is recoverable, not a successfully inserted job.
    func holdCopiedTranscript(_ id: UUID) {
        sttNotice = Self.pasteBlockedNotice
        updateJob(id) {
            $0.state = .ready
            $0.needsManualInsert = true
            $0.error = Self.pasteBlockedNotice
        }
        refreshSTTState()
    }

    /// Explicit Insert uses the original target, else the last external app;
    /// both UI surfaces share this guarded, at-most-once delivery path.
    func insertNow(_ id: UUID) {
        guard let job = dictationJobs.first(where: { $0.id == id }), let text = job.transcript else { return }
        #if DEBUG
        if let debugDelivery {
            debugDelivery(id, text)
            return
        }
        #endif
        // One delivery at a time per job (a second click on a stale row, or an
        // Insert racing the automatic delivery).
        guard deliveriesInFlight.insert(id).inserted else { return }
        NotificationCenter.default.post(name: .dismissPopover, object: nil)
        updateJob(id) { $0.needsManualInsert = false }
        let originalPID = job.targetPID
        let originalBundle = job.targetBundleID
        let originalWindow = job.targetWindow
        let fallback = lastExternalApp
        let targetName = job.targetName
        let verify = verifyBeforeInsert
        logDiagnostic("STT insert-now for \(id.uuidString.prefix(8)); target=\(targetName)")
        DispatchQueue.global().async { [weak self] in
            // Give the popover a beat to close and focus to return.
            Thread.sleep(forTimeInterval: 0.2)
            // Explicit user action: they have just chosen where this should land,
            // so the captured document fingerprint is deliberately NOT enforced —
            // if they navigated on purpose, holding again would be an endless
            // loop. The frontmost and text-focus checks still apply, since those
            // are about the paste physically working.
            var outcome = Services.deliverTranscript(
                text, targetPID: originalPID, targetBundleID: originalBundle,
                targetWindow: originalWindow, targetName: targetName,
                capturedFingerprint: .empty, verify: verify)
            if case .needsManualInsert = outcome, let fb = fallback, !fb.isTerminated {
                outcome = Services.deliverTranscript(
                    text, targetPID: fb.processIdentifier, targetBundleID: fb.bundleIdentifier,
                    targetName: fb.localizedName ?? "", verify: verify)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.deliveriesInFlight.remove(id)
                switch outcome {
                case .copiedOnly:
                    self.holdCopiedTranscript(id)
                    self.reportJob(id, DictationJobOutcome(outcome))
                case .insertedViaAX, .pastedViaClipboard:
                    self.logDiagnostic("STT insert-now delivered \(id.uuidString.prefix(8))")
                    self.updateJob(id) { $0.state = .delivered }
                    self.finishJob(id, reason: .success, outcome: DictationJobOutcome(outcome))
                case .needsManualInsert(let reason):
                    // Still can't place it — copy so the user can paste by hand.
                    Services.copyText(text)
                    self.updateJob(id) { $0.needsManualInsert = true; $0.error = L("Couldn't insert — copied instead") }
                    self.sttNotice = L("Couldn't insert (%@) — copied to clipboard", reason)
                    self.refreshSTTState()
                    self.reportJob(id, DictationJobOutcome(outcome))
                }
            }
        }
    }

    /// Abort dictation: discard the recording in progress AND cancel every job
    /// still in the pipeline, without pasting anything.
    func cancelSTT() {
        if isRecordingDictation {
            logDiagnostic("STT cancel requested (recording)")
            engineRecorder?.stop()
            engineRecorder = nil
            audioRecorder?.stop()
            audioRecorder = nil
            updateMicMeter()
            if let path = currentRecordingPath { try? FileManager.default.removeItem(atPath: path) }
            if let native = currentNativePath { try? FileManager.default.removeItem(atPath: native) }
            clearCurrentRecording()
        }
        let active = dictationJobs.filter { $0.state.isActive }
        if !active.isEmpty {
            logDiagnostic("STT cancel requested (\(active.count) queued/in-flight)")
            for job in active { job.canceller.cancel() }
            for job in active { finishJob(job.id, reason: .discard, outcome: .cancelled) }
        }
        sttNotice = ""
        refreshSTTState()
        // Discarding the recording frees the mic — release any held transcripts.
        flushReadyDeliveries()
    }

    /// Cancel a single job (queued or transcribing) by id, leaving the rest.
    func cancelJob(_ id: UUID) {
        guard let job = dictationJobs.first(where: { $0.id == id }) else { return }
        job.canceller.cancel()
        logDiagnostic("STT job \(id.uuidString.prefix(8)) cancelled by user")
        finishJob(id, reason: .discard, outcome: .cancelled)
        refreshSTTState()
    }

    /// Whether a failed job still has a real source the Retry control can process.
    func canRetryJob(_ id: UUID) -> Bool {
        guard let job = dictationJobs.first(where: { $0.id == id }),
              job.state == .failed else { return false }
        return DictationLifecycle.hasRetryableSource(
            job,
            fileExists: FileManager.default.fileExists(atPath:)
        )
    }

    /// Re-enqueue a failed job to try again (its source is still on disk).
    func retryJob(_ id: UUID) {
        guard let idx = dictationJobs.firstIndex(where: { $0.id == id }),
              dictationJobs[idx].state == .failed else { return }
        if DictationLifecycle.retrySavesHistory(dictationJobs[idx]), let transcript = dictationJobs[idx].transcript {
            // The transcript exists; only saving it to Recent failed. Save
            // again rather than transcribe again.
            if recordTranscript(transcript, at: dictationJobs[idx].createdAt, jobID: id,
                                origin: dictationJobs[idx].origin ?? .unknown,
                                originServer: dictationJobs[idx].originServer) {
                logDiagnostic("STT job \(id.uuidString.prefix(8)) saved to Recent on retry")
                updateJob(id) { $0.state = .delivered; $0.error = nil }
                finishJob(id, reason: .success, outcome: .delivered(.none))
            } else {
                updateJob(id) { $0.error = Self.historyNotSavedMessage }
            }
            return
        }
        guard let retried = DictationLifecycle.retrying(
            dictationJobs[idx],
            fileExists: FileManager.default.fileExists(atPath:)
        ) else {
            logDiagnostic("STT retry for \(id.uuidString.prefix(8)) refused — source gone")
            updateJob(id) { job in
                job.error = "Recording is no longer available. Discard this job."
            }
            return
        }
        dictationJobs[idx] = retried
        logDiagnostic("STT job \(id.uuidString.prefix(8)) retrying")
        refreshSTTState()
        dispatchJob(retried)
    }

    // MARK: - STT queue helpers

    /// Mutate a job in place on the published array (main thread only).
    private func updateJob(_ id: UUID, _ mutate: (inout DictationJob) -> Void) {
        guard let idx = dictationJobs.firstIndex(where: { $0.id == id }) else { return }
        let before = dictationJobs[idx].state
        mutate(&dictationJobs[idx])
        let after = dictationJobs[idx].state
        if after != before { dictationWatchers.stateChanged(id, to: after) }
    }

    /// Remove a terminal job from the list. Successful completion and explicit
    /// discard are the only cleanup boundaries for retryable source audio.
    /// `outcome` wakes any control call waiting on the job.
    private func finishJob(_ id: UUID, reason: DictationTerminalReason?, outcome: DictationJobOutcome) {
        let job = dictationJobs.first(where: { $0.id == id })
        if reason == .success, unsavedPasteHistory.contains(id),
           let job, let text = job.transcript,
           !recordTranscript(text, at: job.createdAt, jobID: id, origin: job.origin ?? .unknown,
                             originServer: job.originServer) {
            // Delivery already ran. Retry saves only: never insert twice.
            updateJob(id) { $0.insertionMode = DictationInsertionMode.none; $0.needsManualInsert = false }
            keepUnsavedHistoryJob(id)
            return
        }
        unsavedPasteHistory.remove(id)
        if let reason, let job {
            DictationLifecycle.cleanupSource(for: job, reason: reason)
        }
        dictationJobs.removeAll { $0.id == id }
        // This queue-wide prompt is valid only while an Insert row remains.
        // Do not clear a newer microphone/history/delivery warning instead.
        if job?.needsManualInsert == true,
           sttNotice == L("Transcript ready — click Insert"),
           !dictationJobs.contains(where: { $0.state == .ready && $0.needsManualInsert }) {
            sttNotice = ""
        }
        refreshSTTState()
        dictationWatchers.finished(DictationJobReport(id: id, outcome: outcome, transcript: job?.transcript))
    }

    /// Tell waiting control calls how a job ended when it stays in the list
    /// (failed, or held for an explicit Insert).
    private func reportJob(_ id: UUID, _ outcome: DictationJobOutcome) {
        let transcript = dictationJobs.first(where: { $0.id == id })?.transcript
        dictationWatchers.finished(DictationJobReport(id: id, outcome: outcome, transcript: transcript))
    }

    /// Clear the in-progress-recording bookkeeping (does NOT delete files).
    private func clearCurrentRecording() {
        captureHealthTimer?.invalidate()
        captureHealthTimer = nil
        captureDeviceID = nil
        currentCaptureFailure = nil
        #if DEBUG
        debugSimulatedRecording = false
        #endif
        currentRecordingID = nil
        currentRecordingPath = nil
        currentNativePath = nil
        pendingTargetPID = nil
        pendingTargetName = ""
        pendingTargetBundleID = nil
        pendingTargetWindow = nil
        pendingTargetFingerprint = .empty
    }

    /// Recompute `sttState` from the mic + queue so the icon/widget/UI stay
    /// correct as jobs move through the pipeline.
    private func refreshSTTState() {
        if let problem = captureProblem() {
            currentCaptureFailure = problem
            stopAndEnqueue(insertion: DictationInsertionMode.none)
            return
        }
        let recording = audioRecorder != nil || engineRecorder != nil
        sttState = STTState.summarize(isRecording: recording, jobs: dictationJobs)
    }

    /// Write every recoverable queue entry whose source still exists. Failed jobs
    /// stay durable because the UI can retry or explicitly discard them.
    private func persistManifest() {
        let snapshots = DictationRecovery.snapshotsToPersist(
            jobs: dictationJobs,
            fileExists: FileManager.default.fileExists(atPath:)
        )
        do {
            if snapshots.isEmpty {
                try? FileManager.default.removeItem(atPath: Paths.dictationManifest)
                return
            }
            try FileManager.default.createDirectory(
                atPath: Paths.appSupportDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(snapshots)
            try data.write(to: URL(fileURLWithPath: Paths.dictationManifest), options: .atomic)
        } catch {
            logDiagnostic("STT manifest write failed: \(error.localizedDescription)")
        }
    }

    /// On launch, recover any recordings left undelivered by a prior run. Audio
    /// that had already been transcribed comes back as "ready to insert" (the
    /// original target/focus can't be trusted across a restart); audio that was
    /// still queued/transcribing is re-transcribed if Whisper is on. Files with
    /// no manifest entry (or whose job can't be recovered) are swept.
    func recoverDictationJobs() {
        let fm = FileManager.default
        let snapshots: [DictationJobSnapshot] = {
            guard let data = fm.contents(atPath: Paths.dictationManifest),
                  let decoded = try? JSONDecoder().decode([DictationJobSnapshot].self, from: data)
            else { return [] }
            return decoded
        }()

        var droppedEmptyCapture = false
        for snap in snapshots {
            let emptyCapture = DictationRecovery.isEmptyCaptureFailure(snap, fileManager: fm)
            guard emptyCapture || fm.fileExists(atPath: snap.audioPath)
                || snap.nativePath.map(fm.fileExists(atPath:)) == true else { continue }
            var job = DictationJob(
                id: snap.id,
                state: snap.recoveredState,
                audioPath: snap.audioPath,
                nativePath: snap.nativePath,
                model: STTModel(rawValue: snap.model),
                language: snap.language,
                targetPID: nil,                  // PIDs don't survive a restart
                targetName: snap.targetName,
                targetBundleID: snap.targetBundleID,
                insertionMode: snap.insertionMode,
                createdAt: snap.createdAt,
                transcript: snap.transcript,
                error: nil,
                canceller: TranscriptionCanceller())

            if emptyCapture {
                DictationLifecycle.cleanupSource(for: job, reason: .discard)
                droppedEmptyCapture = true
                logDiagnostic("STT dropped capture failure with no recorded audio at launch")
                continue
            }
            job.captureFailure = snap.captureFailure
            // Where the kept transcript was made; a manifest from before the
            // speech servers has none, so it reads as unknown.
            job.origin = snap.transcript == nil ? nil : (snap.origin ?? .unknown)
            job.originServer = snap.transcript == nil ? nil : snap.originServer
            let origin = job.origin ?? .unknown
            let originServer = job.originServer
            if let captureFailure = snap.captureFailure {
                job.state = .failed
                job.error = captureFailure
                job.insertionMode = DictationInsertionMode.none
                dictationJobs.append(job)
            } else if DictationRecovery.finishesIntoHistory(snap), let transcript = snap.transcript {
                // History-only job that was already transcribed: it is done once
                // it is in Recent (a duplicate of the newest entry is skipped),
                // never offered for Insert into another app.
                lastTranscription = transcript
                if recordTranscript(transcript, at: snap.createdAt, jobID: snap.id, origin: origin,
                                    originServer: originServer) {
                    DictationLifecycle.cleanupSource(for: job, reason: .success)
                    logDiagnostic("STT recovered history-only job \(snap.id.uuidString.prefix(8)) into Recent")
                } else {
                    // Recent couldn't be saved: keep the job, its transcript
                    // and its audio, failed and retryable.
                    dictationJobs.append(DictationLifecycle.failed(job, error: Self.historyNotSavedMessage))
                    logDiagnostic("STT recovered history-only job \(snap.id.uuidString.prefix(8)) kept: Recent could not be saved")
                }
            } else if let transcript = snap.transcript {
                // Transcribed but not delivered → hold for an explicit Insert.
                var recovered = job
                recovered.needsManualInsert = true
                recovered.error = L("Recovered — click Insert")
                dictationJobs.append(recovered)
                lastTranscription = transcript
                if !recordTranscript(transcript, at: snap.createdAt, jobID: snap.id, origin: origin,
                                     originServer: originServer) {
                    unsavedPasteHistory.insert(snap.id)
                    recentTranscripts = TranscriptHistoryPolicy.inserting(
                        TranscriptEntry(id: snap.id, text: transcript, date: snap.createdAt, origin: origin,
                                        originServer: originServer),
                        into: recentTranscripts)
                }
            } else if whisperLoaded {
                dictationJobs.append(job)
                dispatchJob(job)                 // re-transcribe; audio survived
            } else {
                var failed = job
                failed.state = .failed
                failed.error = L("Recovered, but Whisper is off")
                dictationJobs.append(failed)
            }
        }
        if !dictationJobs.isEmpty {
            logDiagnostic("STT recovered \(dictationJobs.count) job(s) from a prior run")
            refreshSTTState()
        } else if droppedEmptyCapture {
            // No append occurred to rewrite the manifest via didSet.
            persistManifest()
        }

        // Sweep orphaned audio via the pure, unit-tested policy so the shipping
        // rule and the test can never drift.
        if let entries = try? fm.contentsOfDirectory(atPath: Paths.dictationRecordingsDir) {
            let filesOnDisk = entries.map { "\(Paths.dictationRecordingsDir)/\($0)" }
            let sweep = DictationRecovery.sweepPlan(snapshots: snapshots, filesOnDisk: filesOnDisk).sweep
            for path in sweep { try? fm.removeItem(atPath: path) }
            if !sweep.isEmpty { logDiagnostic("STT swept \(sweep.count) orphaned recording file(s) at launch") }
        }
    }

    func copyLastTranscription() {
        let text = lastTranscription.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        Services.copyText(text)
        transcriptionCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.transcriptionCopied = false
        }
    }

    /// Copy a specific past transcript (from the "Recent" history menu).
    func copyTranscript(_ entry: TranscriptEntry) {
        Services.copyText(entry.text)
        transcriptionCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.transcriptionCopied = false
        }
    }

    // MARK: - Recent-transcript history (persisted, last 20)

    /// Append a finished transcript to the recent-history list and persist it.
    /// Returns false when the history file could not be written: a
    /// history-only job must then keep its transcript and audio.
    /// History-only jobs show only saved history. Paste jobs also expose their
    /// completed text in memory while the durable recovery queue retains it.
    /// The entry takes the job's id (`jobID`), so the same job is never listed
    /// twice, and `origin`, where the transcript was made.
    @discardableResult
    private func recordTranscript(_ text: String, at date: Date, jobID: UUID, origin: TranscriptOrigin,
                                  originServer: String? = nil) -> Bool {
        let previous = recentTranscripts
        recentTranscripts = TranscriptHistoryPolicy.inserting(
            TranscriptEntry(id: jobID, text: text, date: date, origin: origin, originServer: originServer),
            into: recentTranscripts)
        do {
            try saveTranscriptHistory()
            return true
        } catch {
            logDiagnostic("transcript history save failed: \(error.localizedDescription)")
            recentTranscripts = previous
            return false
        }
    }

    private func loadTranscriptHistory() {
        guard let data = FileManager.default.contents(atPath: Paths.transcriptHistoryFile),
              let list = try? JSONDecoder().decode([TranscriptEntry].self, from: data)
        else { return }
        // Trust the file order but re-cap defensively.
        recentTranscripts = Array(list.prefix(TranscriptHistoryPolicy.limit))
    }

    /// Remove only the persisted recent transcripts, not recordings or models.
    func clearTranscriptHistory() throws {
        let url = URL(fileURLWithPath: Paths.transcriptHistoryFile)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        recentTranscripts = []
    }

    private func saveTranscriptHistory() throws {
        try FileManager.default.createDirectory(
            atPath: Paths.appSupportDir, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(recentTranscripts)
        try data.write(to: URL(fileURLWithPath: Paths.transcriptHistoryFile), options: .atomic)
    }

    /// Shown on a history-only job whose transcript could not be saved.
    static var historyNotSavedMessage: String {
        L("Couldn’t save this transcript to Recent. The recording and transcript are kept: free some disk space, then retry.")
    }

    /// A history-only job whose transcript could not be saved to Recent: it
    /// stays, failed and retryable, with its transcript and audio (both kept
    /// in the manifest). It is never offered for insertion into another app.
    private func keepUnsavedHistoryJob(_ id: UUID) {
        let message = Self.historyNotSavedMessage
        updateJob(id) { $0 = DictationLifecycle.failed($0, error: message) }
        sttNotice = message
        chime(.error)
        refreshSTTState()
        logDiagnostic("STT job \(id.uuidString.prefix(8)) kept: its transcript could not be saved to Recent")
        reportJob(id, .failed(message: "Couldn't save the transcript to Recent; the recording and transcript are kept."))
    }

    func setSTTModel(_ model: STTModel) {
        sttModel = model
        saveSTTConfig(model: model, language: sttLanguage)
    }

    func setSTTLanguage(_ language: String) {
        sttLanguage = language
        saveSTTConfig(model: sttModel, language: language)
    }

    // MARK: - TTS

    func speakSelectedText() {
        let typedText = ttsText.trimmingCharacters(in: .whitespacesAndNewlines)
        ttsNotice = ""
        logDiagnostic("Speak-selection invoked; engine=\(ttsEngine); typedTextEmpty=\(typedText.isEmpty)")
        // Kokoro is a download: without it the helper would fail silently.
        // With the speech servers selected the server speaks, so this Mac need not have it.
        guard ttsEngine != .kokoro || ModelCatalog.kokoroAvailable() || SpeechServerRouter.shared.routesToServer else {
            logDiagnostic("Speak-selection: Kokoro is not downloaded; not speaking")
            ttsNotice = L("Kokoro isn't downloaded. Download it in Settings → Models.")
            return
        }

        // Acknowledge the click instantly. Even before the engine produces audio,
        // the badge flips to "Generating" and Stop becomes enabled so the button
        // visibly "does something". If nothing materializes it resets below.
        beginKokoroPlaybackFeedback()

        if !typedText.isEmpty {
            route(text: typedText, context: "typed")
            return
        }

        // Empty text → capture the current selection from the last external app.
        let frontBefore = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        let target = lastExternalApp
        let targetName = target?.localizedName ?? "(none)"
        logDiagnostic("Speak-selection (empty): frontmost-before-dismiss=\(frontBefore); lastExternalApp=\(targetName)")
        NotificationCenter.default.post(name: .dismissPopover, object: nil)
        if let target, !target.isTerminated {
            Services.activate(target)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            let frontAtCapture = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            self.logDiagnostic("Speak-selection (empty): post-activate frontmost=\(frontAtCapture); calling captureSelectedText")
            Services.captureSelectedText { [weak self] result in
                self?.completeSelectionCapture(result, context: "selection")
            }
        }
    }

    /// Macro "Read selected text aloud": speak the selection in the app that is
    /// in front. From the popover it behaves like the Speak Selection button.
    func readSelectionAloud() {
        let front = NSWorkspace.shared.frontmostApplication
        guard front?.bundleIdentifier != Bundle.main.bundleIdentifier else {
            speakSelectedText()
            return
        }
        ttsNotice = ""
        beginKokoroPlaybackFeedback()
        logDiagnostic("Read-selection shortcut: frontmost=\(front?.localizedName ?? "?")")
        // The shortcut's own modifiers are usually still held; a synthetic ⌘C
        // sent now would arrive as ⌘⌥…C. Wait (≤1 s) until they are released.
        waitForModifierRelease(deadline: Date().addingTimeInterval(1)) { [weak self] in
            Services.captureSelectedText { [weak self] result in
                self?.completeSelectionCapture(result, context: "shortcut")
            }
        }
    }

    /// Shared by the button and global shortcut. Permission failures must be
    /// visible even after selection capture dismissed the popover.
    func completeSelectionCapture(_ result: SelectedTextCaptureResult, context: String) {
        switch result {
        case .permissionBlocked(let permission):
            cancelKokoroPlaybackFeedback()
            ttsNotice = permission.message
            selectionCapturePermission = permission
            logDiagnostic("Speak-selection: permission blocked (\(permission))")
            openDashboard()
        case .failed:
            cancelKokoroPlaybackFeedback()
            ttsNotice = L("Couldn’t capture selected text. Try again, or paste text into Voice Hub.")
            openDashboard()
        case .text(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                cancelKokoroPlaybackFeedback()
                ttsNotice = L("No text selected. Highlight text in another app, then Speak Selection.")
                logDiagnostic("Speak-selection: nothing selected")
                return
            }
            route(text: trimmed, context: context)
        }
    }

    private func waitForModifierRelease(deadline: Date, then work: @escaping () -> Void) {
        let held = NSEvent.modifierFlags.intersection([.command, .option, .control, .shift])
        if held.isEmpty || Date() >= deadline {
            work()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            self?.waitForModifierRelease(deadline: deadline, then: work)
        }
    }

    /// Route resolved text to the active engine, or reset feedback on a hard stop.
    /// `voice` overrides the selected voice for this one request; it resolves
    /// strictly for the active engine (never another voice). Every path reads
    /// aloud at the Speed setting (`ttsSpeed`).
    func route(text: String, context: String, voice: String? = nil) {
        // Engine-enabled guards (apply to both default and per-app output paths).
        if ttsEngine == .piper && !piperLoaded {
            logDiagnostic("Speak (\(context)): Piper skipped (disabled)")
            cancelKokoroPlaybackFeedback()
            ttsNotice = L("Enable Piper in Settings to use it.")
            return
        }

        var override: ResolvedReadAloudVoice?
        if let voice {
            guard case .found(let resolved) = lookupReadAloudVoice(voice, engine: ttsEngine) else {
                logDiagnostic("Speak (\(context)): voice \(voice) is not a \(ttsEngine.rawValue) voice; not speaking")
                cancelKokoroPlaybackFeedback()
                ttsNotice = L("That voice isn’t available.")
                return
            }
            override = resolved
        }
        let speed = ttsSpeed

        // Engine, voice, speed and speaker are fixed here, once: a Settings
        // change while a speech server works must not change what this request becomes.
        let snapshot = ReadAloudSnapshot(engine: ttsEngine, voice: override, speed: speed,
                                         outputDeviceUID: outputDeviceUID)
        // #38: long text is read in parts, in order, with no 12,000-character
        // cap, on this Mac or on a speech server (see `LongReadPartSource`).
        if LongReadAloud.needsParts(text) {
            guard LongReadAloud.accepts(text) else {
                logDiagnostic("Speak (\(context)): refused \(text.count) characters (over the 1,000,000 limit)")
                cancelKokoroPlaybackFeedback()
                ttsNotice = L("That text is too long to read aloud (over 1,000,000 characters).")
                return
            }
            speakLong(text, context: context, snapshot: snapshot)
            return
        }
        if SpeechServerRouter.shared.routesToServer {
            speakViaServer(text, context: context, snapshot: snapshot)
            return
        }
        routeLocally(text: text, context: context, snapshot: snapshot)
    }

    /// Voice lookup for a request. With the speech servers selected, Piper's one voice id
    /// is valid although it is not downloaded here (the server resolves it strictly).
    private func lookupReadAloudVoice(_ raw: String, engine: TTSEngine) -> ReadAloudVoiceLookup {
        guard engine == .piper else { return settingsLookupVoice(raw, engine: engine) }
        return ReadAloudVoices.lookup(
            raw, engine: engine,
            piperVoices: ServerEntryGates.piperVoicesForValidation(
                installed: Services.availablePiperVoices(), routesToServer: SpeechServerRouter.shared.routesToServer,
                defaultVoice: Paths.piperDefaultVoice))
    }

    /// This Mac's own read-aloud: the selected speaker or the default path.
    /// Everything it needs comes from `snapshot`, never from live Settings.
    private func routeLocally(text: String, context: String, snapshot: ReadAloudSnapshot) {
        let override = snapshot.voice
        let speed = snapshot.speed
        let engine = snapshot.engine
        // A specific speaker is chosen → synth + play THROUGH that device only
        // (per-app, system default untouched). Empty → the machine default path.
        if !snapshot.outputDeviceUID.isEmpty {
            logDiagnostic("Speak (\(context)): routing to \(engine.rawValue) on selected speaker (per-app)")
            speakViaDevice(text, deviceUID: snapshot.outputDeviceUID, engine: engine, voice: override, speed: speed)
            return
        }

        switch engine {
        case .kokoro:
            logDiagnostic("Speak (\(context)): routing to Kokoro")
            Services.kokoroSpeakText(text, voice: override?.synthesis, speed: speed) { [weak self] failure in
                guard let self else { return }
                // The script exited without speaking: end "Generating" now and
                // say why, instead of waiting on disk signals that never come.
                self.logDiagnostic("Speak (\(context)): Kokoro produced no speech (\(failure))")
                self.cancelKokoroPlaybackFeedback()
                self.ttsNotice = Self.kokoroSpeakFailureNotice(failure)
            }
            // beginKokoroPlaybackFeedback already showed .generating; the disk
            // poll takes over from here (lock → wav → socket → idle).
        case .piper:
            logDiagnostic("Speak (\(context)): routing to Piper")
            speakPiperWithText(text, voice: override?.synthesis, speed: speed)
        }
    }

    /// Synthesize with the active engine and play it to the user-selected output
    /// device via AVAudioEngine — per-app routing, the macOS default is untouched.
    private func speakViaDevice(_ text: String, deviceUID: String, engine requestedEngine: TTSEngine? = nil,
                                voice override: ResolvedReadAloudVoice? = nil, speed: Double = 1.0) {
        guard let deviceID = Services.deviceID(forUID: deviceUID) else {
            cancelKokoroPlaybackFeedback()
            ttsNotice = L("Selected speaker isn’t connected. Pick another in Settings → Text to speech.")
            logDiagnostic("Speak: selected speaker \(deviceUID) not connected")
            return
        }
        outputBusy = true
        playbackState = .generating
        let engine = requestedEngine ?? ttsEngine
        let voice = override?.synthesis ?? ttsVoice
        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let wav: Data?
            switch engine {
            // nil = the configured voice, as before; an override is its raw id.
            case .kokoro:     wav = Services.synthesizeKokoroWav(text: text, voice: override?.synthesis, speed: speed)
            case .piper:      wav = Services.synthesizePiperWav(text: text, voice: voice.isEmpty ? nil : voice,
                                                                 speed: speed)
            }
            guard let wav else {
                DispatchQueue.main.async {
                    self.outputBusy = false
                    self.playbackState = .idle
                    self.ttsNotice = L("%@ synthesis failed.", engine.rawValue)
                }
                return
            }
            let tmp = URL(fileURLWithPath: "/tmp/voicehub-deviceout.wav")
            try? wav.write(to: tmp)
            DispatchQueue.main.async {
                self.playbackState = .playing
                let player = EnginePlayer()
                self.enginePlayer = player
                let ok = player.play(url: tmp, deviceID: deviceID) { [weak self] in
                    guard let self else { return }
                    self.enginePlayer = nil
                    self.outputBusy = false
                    self.playbackState = .idle
                }
                if !ok {
                    self.enginePlayer = nil
                    self.outputBusy = false
                    self.playbackState = .idle
                    self.ttsNotice = L("Couldn’t play to the selected speaker.")
                    self.logDiagnostic("Speak: EnginePlayer.play returned false")
                }
            }
        }
    }

    // MARK: - Voice audition

    /// The catalog entry behind the current Kokoro selection (nil for the other
    /// engines, whose voices aren't catalogued).
    var selectedKokoroVoice: KokoroVoice? {
        guard ttsEngine == .kokoro else { return nil }
        if case .resolved(let voice) = KokoroVoiceCatalog.resolve(ttsVoice) { return voice }
        return nil
    }

    /// One fixed sentence for every audition, so voices are compared on the same
    /// words rather than on whatever happens to be in the text box.
    static let auditionSentence =
        "Hello, this is Voice Hub. The quick brown fox jumps over the lazy dog."

    /// Speak the audition sentence in the SELECTED voice — passed explicitly
    /// rather than through the config file, so a preview never depends on the
    /// selection having been saved first.
    func auditionVoice() {
        guard canAuditionVoice else { return }
        if auditioning { stopSpeech(); return }
        // Kokoro and Piper both preview; each resolves the selection strictly.
        let voiceName: String
        let synthesize: (String, Double) -> Data?
        switch ttsEngine {
        case .kokoro:
            guard case .resolved(let voice) = KokoroVoiceCatalog.resolve(ttsVoice) else {
                ttsNotice = L("That voice isn’t available.")
                return
            }
            voiceName = voice.name
            synthesize = { Services.synthesizeKokoroWav(text: $0, voice: voice.id, speed: $1) }
        case .piper:
            guard let id = Services.resolvePiperVoice(ttsVoice) else {
                ttsNotice = L("That voice isn’t available.")
                return
            }
            voiceName = PiperVoice(id: id).displayName
            synthesize = { Services.synthesizePiperWav(text: $0, voice: id, speed: $1) }
        }

        auditioning = true
        outputBusy = true
        playbackState = .generating
        let deviceUID = outputDeviceUID
        let sentence = Self.auditionSentence
        let speed = ttsSpeed

        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            let wav = synthesize(sentence, speed)
            guard let wav else {
                DispatchQueue.main.async {
                    self.auditioning = false
                    self.outputBusy = false
                    self.playbackState = .idle
                    self.ttsNotice = L("Preview failed for %@.", voiceName)
                }
                return
            }
            let tmp = "/tmp/voicehub-audition.wav"
            try? wav.write(to: URL(fileURLWithPath: tmp))

            // Chosen speaker → per-app AVAudioEngine; otherwise the machine
            // default via afplay (mpv isn't vendored in the embed build).
            if !deviceUID.isEmpty, let deviceID = Services.deviceID(forUID: deviceUID) {
                DispatchQueue.main.async {
                    self.playbackState = .playing
                    let player = EnginePlayer()
                    self.enginePlayer = player
                    let ok = player.play(url: URL(fileURLWithPath: tmp), deviceID: deviceID) { [weak self] in
                        self?.finishAudition()
                    }
                    if !ok { self.finishAudition() }
                }
            } else {
                DispatchQueue.main.async { self.playbackState = .playing }
                self.playWavBlocking(tmp)
                DispatchQueue.main.async { self.finishAudition() }
            }
        }
    }

    private func finishAudition() {
        enginePlayer = nil
        auditioning = false
        outputBusy = false
        playbackState = .idle
    }

    static func kokoroSpeakFailureNotice(_ failure: KokoroSpeakFailure) -> String {
        switch failure {
        case .busy: return L("Kokoro is still reading something else. Press Stop, then try again.")
        case .timedOut: return L("Kokoro took too long and was stopped. Try a shorter text.")
        case .launchFailed, .rejectedText, .failed: return L("Kokoro couldn’t read that aloud. See Diagnostics for details.")
        }
    }

    private func cancelKokoroPlaybackFeedback() {
        kokoroAwaitingStart = false
        kokoroAwaitDeadline = nil
        if !piperBusy { playbackState = .idle }
    }

    /// Pause or resume whatever is speaking, whichever engine produced it:
    /// the per-app device player, Piper/preview playback through afplay, or the
    /// Kokoro script's player.
    func pauseResume() {
        if let player = enginePlayer {
            guard playbackState == .playing || playbackState == .paused else { return }
            playbackState = player.togglePause() ? .paused : .playing
            return
        }
        if let longRead {
            // Between parts or inside an afplay part: hold the next part and
            // freeze/unfreeze the current one.
            let pausing = !longRead.isPaused
            longRead.setPaused(pausing)
            Services.signalVoiceHubPlayback(pausing ? "-STOP" : "-CONT")
            playbackState = pausing ? .paused : .playing
            return
        }
        if piperBusy || auditioning {
            guard playbackState == .playing || playbackState == .paused else { return }
            let pausing = playbackState == .playing
            playbackState = pausing ? .paused : .playing
            Services.signalVoiceHubPlayback(pausing ? "-STOP" : "-CONT")
            return
        }
        Services.kokoroPauseResume()
    }

    func stopSpeech() {
        kokoroAwaitingStart = false
        kokoroAwaitDeadline = nil
        auditioning = false
        // Stop waiting on a speech server; its late answer is dropped.
        if let token = serverSpeechToken {
            token.cancel()
            serverSpeechToken = nil
            piperBusy = false
        }
        // Stop a long read (#38) on either machine: no further part is asked
        // of a speech server or synthesized here, and the part in flight is dropped.
        if let longRead {
            longRead.cancel()
            self.longRead = nil
            outputBusy = false
        }
        // Stop the per-app device player if it's the one running.
        if let player = enginePlayer {
            player.stop()
            enginePlayer = nil
            outputBusy = false
        }
        Services.kokoroStop()
        DispatchQueue.global().async {
            // Kokoro's afplay plays /tmp/kokoro-tts-output.wav, Piper's plays
            // /tmp/voicehub-piper.wav — the pattern must cover both. TERM first,
            // then CONT: a paused (SIGSTOP'd) afplay only receives the queued
            // TERM once continued.
            for signal in ["-TERM", "-CONT"] {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: Paths.pkill)
                p.arguments = [signal, "-f", "(mpv|afplay).*(voicehub-|kokoro-tts)"]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try? p.run()
                p.waitUntilExit()
            }
        }
        playbackState = .idle
    }

    func setVoice(_ name: String) {
        ttsVoice = name
        switch ttsEngine {
        case .kokoro:
            Services.setKokoroVoice(name)
        case .piper:
            break  // ttsVoice already holds the Piper voice id; the synth reads it
        }
    }

    /// Play a WAV synchronously via system `afplay` (present on every macOS, so it
    /// works in the embed bundle where mpv isn't vendored). Used for Piper
    /// local Speak on the default output device.
    private func playWavBlocking(_ path: String, arguments: [String]? = nil) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
        proc.arguments = arguments ?? [path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }

    // MARK: - Read aloud on a speech server

    /// A speech server synthesizes, this Mac plays: through the selected speaker
    /// (per-app) or the default output, at the saved Speed (the server API has no
    /// speed control, so it is applied when the speech is played). If the server is
    /// down, slow or refuses, this Mac reads it instead at once (counted as a
    /// fallback) with the same engine, voice and speed the request started with.
    private func speakViaServer(_ text: String, context: String, snapshot request: ReadAloudSnapshot) {
        serverSpeechToken?.cancel()
        let token = TranscriptionCanceller()
        serverSpeechToken = token
        // Fix the voice too: the selection at this moment is this request's voice
        // (the server resolves it strictly; a local fallback uses the same one).
        var snapshot = request
        if snapshot.voice == nil { snapshot.voice = selectedReadAloudVoice(for: snapshot.engine) }
        let frozen = snapshot
        // Like Piper, this request drives its own state: the Kokoro disk poll
        // stays off it until it is handed to the local path.
        piperBusy = true
        playbackState = .generating
        logDiagnostic("Speak (\(context)): routing to \(frozen.engine.rawValue) on the speech servers")
        DispatchQueue.global().async { [weak self] in
            let action = ServerReadAloud.run(
                snapshot: frozen,
                synthesize: { request in
                    ServerRouting.synthesizeWav(
                        text: text, engine: request.engine == .kokoro ? .kokoro : .piper,
                        voice: request.voice?.stored, source: .readAloud,
                        localAvailable: self?.localBackupInstalled(request) ?? false,
                        isCancelled: { token.isCancelled })
                },
                backupInstalled: { self?.localBackupInstalled($0) ?? false })
            DispatchQueue.main.async {
                // Stopped (stopSpeech reset the state) or replaced by a newer request.
                guard let self, self.serverSpeechToken === token else { return }
                self.serverSpeechToken = nil
                self.piperBusy = false
                switch action {
                case .play(let wav, let played):
                    self.playServerSpeech(wav, snapshot: played)
                case .cancelled:
                    self.playbackState = .idle
                case .readLocally(let local):
                    self.logDiagnostic("Speak (\(context)): no speech server available; reading aloud on this Mac")
                    if local.engine == .kokoro { self.beginKokoroPlaybackFeedback() }
                    self.routeLocally(text: text, context: context, snapshot: local)
                case .backupMissing(let missing):
                    self.logDiagnostic("Speak (\(context)): no speech server available and \(missing.engine.rawValue) is not installed here")
                    self.cancelKokoroPlaybackFeedback()
                    self.playbackState = .idle
                    self.ttsNotice = ServerEntryGates.readAloudUnavailableNotice(engine: missing.engine)
                }
            }
        }
    }

    /// The voice selected in Settings for `engine`, as a request voice; nil =
    /// the engine's own default.
    private func selectedReadAloudVoice(for engine: TTSEngine) -> ResolvedReadAloudVoice? {
        let stored = ttsVoice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stored.isEmpty else { return nil }
        if case .found(let resolved) = lookupReadAloudVoice(stored, engine: engine) { return resolved }
        // Piper takes the stored id as it is; an unresolved Kokoro name stays the default.
        return engine == .piper ? ResolvedReadAloudVoice(stored: stored, synthesis: stored) : nil
    }

    /// Whether this Mac could read the request itself (the backup for a speech server).
    private func localBackupInstalled(_ request: ReadAloudSnapshot) -> Bool {
        switch request.engine {
        case .kokoro:
            return ModelCatalog.kokoroAvailable()
        case .piper:
            return ServerEntryGates.piperBackupInstalled(
                voiceInstalled: Services.resolvePiperVoice(request.voice?.synthesis) != nil,
                runtimeInstalled: Services.piperPython() != nil)
        }
    }

    /// Plays speech made on a speech server (already checked to be WAV) at the
    /// request's speed, through its speaker or the default output.
    private func playServerSpeech(_ wav: Data, snapshot: ReadAloudSnapshot) {
        let deviceUID = snapshot.outputDeviceUID
        let path = NSTemporaryDirectory() + "voicehub-server-playback-\(UUID().uuidString).wav"
        let url = URL(fileURLWithPath: path)
        guard (try? wav.write(to: url)) != nil else {
            logDiagnostic("Speak: could not save the server's speech for playback")
            playbackState = .idle
            return
        }
        switch ServerReadAloud.playbackPlan(path: path, speed: snapshot.speed, outputDeviceUID: deviceUID) {
        case .selectedDevice(let rate):
            guard let deviceID = Services.deviceID(forUID: deviceUID) else {
                try? FileManager.default.removeItem(at: url)
                playbackState = .idle
                ttsNotice = L("Selected speaker isn’t connected. Pick another in Settings → Text to speech.")
                logDiagnostic("Speak: selected speaker \(deviceUID) not connected")
                return
            }
            outputBusy = true
            playbackState = .playing
            let player = EnginePlayer()
            enginePlayer = player
            let finish = { [weak self] in
                try? FileManager.default.removeItem(at: url)
                guard let self else { return }
                self.enginePlayer = nil
                self.outputBusy = false
                self.playbackState = .idle
            }
            if !player.play(url: url, deviceID: deviceID, rate: rate, onDone: finish) {
                finish()
                ttsNotice = L("Couldn’t play to the selected speaker.")
                logDiagnostic("Speak: EnginePlayer.play returned false")
            }
        case .defaultOutput(let arguments):
            piperBusy = true
            playbackState = .playing
            DispatchQueue.global().async { [weak self] in
                self?.playWavBlocking(path, arguments: arguments)
                try? FileManager.default.removeItem(at: url)
                DispatchQueue.main.async {
                    self?.piperBusy = false
                    self?.playbackState = .idle
                }
            }
        }
    }

    /// Synthesize with Piper (local, spawn-per-call) and play via afplay;
    /// `piperBusy` keeps the playback poll off it. `voice` overrides the
    /// selected voice for this request.
    private func speakPiperWithText(_ text: String, voice override: String? = nil, speed: Double = 1.0) {
        piperBusy = true
        playbackState = .generating
        let voice = override ?? ttsVoice

        DispatchQueue.global().async { [weak self] in
            guard let self else { return }
            guard let wav = Services.synthesizePiperWav(text: text, voice: voice.isEmpty ? nil : voice,
                                                        speed: speed) else {
                DispatchQueue.main.async {
                    self.piperBusy = false
                    self.playbackState = .idle
                    self.ttsNotice = L("Piper synthesis failed.")
                }
                return
            }
            let tmpFile = NSTemporaryDirectory() + "voicehub-piper-playback-\(UUID().uuidString).wav"
            try? wav.write(to: URL(fileURLWithPath: tmpFile))
            DispatchQueue.main.async { self.playbackState = .playing }

            self.playWavBlocking(tmpFile)
            try? FileManager.default.removeItem(atPath: tmpFile)
            DispatchQueue.main.async {
                self.piperBusy = false
                self.playbackState = .idle
            }
        }
    }


    /// #38: read a long text in parts, in order. A synthesizer thread prepares
    /// up to `LongReadAloud.lookAhead` parts ahead while a player thread plays
    /// them one after another, through the chosen speaker or the default one.
    /// speech servers: with the speech servers selected the parts are made there, in order, and
    /// at the first part it cannot make the rest are made on this Mac
    /// (`LongReadPartSource`). Everything comes from `snapshot`, never from
    /// live Settings, on either machine.
    private func speakLong(_ text: String, context: String, snapshot request: ReadAloudSnapshot) {
        let routesToServer = SpeechServerRouter.shared.routesToServer
        var snapshot = request
        // As for a short text on a speech server: this moment's selection is the voice
        // of every part, on a server and on this Mac if it takes over.
        if routesToServer, snapshot.voice == nil { snapshot.voice = selectedReadAloudVoice(for: snapshot.engine) }
        let frozen = snapshot
        var deviceID: AudioDeviceID?
        if !frozen.outputDeviceUID.isEmpty {
            guard let id = Services.deviceID(forUID: frozen.outputDeviceUID) else {
                cancelKokoroPlaybackFeedback()
                ttsNotice = L("Selected speaker isn’t connected. Pick another in Settings → Text to speech.")
                logDiagnostic("Speak: selected speaker \(frozen.outputDeviceUID) not connected")
                return
            }
            deviceID = id
        }
        let parts = LongReadAloud.parts(of: text)
        let engine = frozen.engine
        let speed = frozen.speed
        let kokoroVoice = frozen.voice?.synthesis
        let piperVoice = frozen.voice?.synthesis ?? ttsVoice
        let token = UUID().uuidString
        longRead?.cancel()
        let session = LongReadSession()
        longRead = session
        let source = LongReadPartSource(routesToServer: routesToServer)
        outputBusy = true
        kokoroAwaitingStart = false
        kokoroAwaitDeadline = nil
        playbackState = .generating
        logDiagnostic("Speak (\(context)): long text, \(text.count) characters in \(parts.count) parts (\(engine.rawValue)\(routesToServer ? ", on the speech servers" : ""))")

        func partURL(_ index: Int) -> URL {
            URL(fileURLWithPath: NSTemporaryDirectory() + "voicehub-long-\(token)-\(index).wav")
        }
        func removeLeftovers() {
            for index in parts.indices { try? FileManager.default.removeItem(at: partURL(index)) }
        }
        let backupInstalled: () -> Bool = { [weak self] in self?.localBackupInstalled(frozen) ?? false }

        DispatchQueue.global(qos: .userInitiated).async {
            producing: for (index, part) in parts.enumerated() {
                guard session.waitForRoom(ahead: LongReadAloud.lookAhead) else { break }
                let askedServer = source.usesServer
                let made = source.make(
                    part,
                    gx: { part in
                        ServerRouting.synthesizeWav(
                            text: part, engine: engine == .kokoro ? .kokoro : .piper,
                            voice: frozen.voice?.stored, source: .readAloud,
                            localAvailable: backupInstalled(), isCancelled: { session.isCancelled })
                    },
                    backupInstalled: backupInstalled,
                    local: { part in
                        switch engine {
                        case .kokoro: return Services.synthesizeKokoroWav(text: part, voice: kokoroVoice, speed: speed)
                        case .piper:  return Services.synthesizePiperWav(text: part, voice: piperVoice.isEmpty ? nil : piperVoice,
                                                                         speed: speed)
                        }
                    })
                if askedServer && !source.usesServer {
                    Diagnostics.log("Speak long: speech servers not used from part \(index + 1)/\(parts.count); \(source.backupWasMissing ? "\(engine.rawValue) is not installed here, stopping" : "reading the rest on this Mac")", to: Paths.diagnosticLog)
                }
                if session.isCancelled { break producing }
                func fail() {
                    Diagnostics.log("Speak long: part \(index + 1)/\(parts.count) (\(part.count) characters) failed", to: Paths.diagnosticLog)
                    session.push(nil)
                }
                switch made {
                case .cancelled:
                    break producing
                case .failed, .backupMissing:
                    fail()
                    break producing
                case .speech(let wav, let madeOnServer):
                    guard (try? wav.write(to: partURL(index))) != nil else { fail(); break producing }
                    session.push(partURL(index), madeOnServer: madeOnServer)
                }
            }
            session.finishProducing()
            if session.isCancelled { removeLeftovers() }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var played = 0
            var outcome = LongReadSession.Next.done
            while true {
                let next = session.next()
                guard case .part(let url, let madeOnServer) = next else { outcome = next; break }
                DispatchQueue.main.async {
                    guard let self, self.longRead === session else { return }
                    self.playbackState = session.isPaused ? .paused : .playing
                }
                let plan = LongReadAloud.playbackPlan(path: url.path, madeOnServer: madeOnServer, snapshot: frozen)
                self?.playLongPart(url, plan: plan, deviceID: deviceID, session: session)
                try? FileManager.default.removeItem(at: url)
                played += 1
            }
            for url in session.drainUnplayed() { try? FileManager.default.removeItem(at: url) }
            if outcome == .cancelled { removeLeftovers() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.logDiagnostic("Speak (\(context)): long text ended (\(outcome)) after \(played)/\(parts.count) parts")
                guard self.longRead === session else { return }
                self.longRead = nil
                self.enginePlayer = nil
                self.outputBusy = false
                self.playbackState = .idle
                if outcome == .failed {
                    if source.backupWasMissing {
                        self.ttsNotice = ServerEntryGates.readAloudUnavailableNotice(engine: engine)
                    } else {
                        self.ttsNotice = played == 0
                            ? L("Voice Hub couldn’t read that text aloud. See Diagnostics for details.")
                            : L("Voice Hub stopped reading after part %lld of %lld. See Diagnostics for details.",
                                played, parts.count)
                    }
                }
            }
        }
    }

    /// Plays one part and returns when it has finished, was stopped, or failed.
    /// `plan` gives the speaker path and, for server speech, the playback rate.
    private func playLongPart(_ url: URL, plan: ServerPlaybackPlan, deviceID: AudioDeviceID?, session: LongReadSession) {
        guard !session.isCancelled else { return }
        switch plan {
        case .selectedDevice(let rate):
            // Resolved before the first part; the plan only says "selected" then.
            guard let deviceID else { return }
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.longRead === session else { done.signal(); return }
                let player = EnginePlayer()
                self.enginePlayer = player
                if !player.play(url: url, deviceID: deviceID, rate: rate, onDone: { done.signal() }) {
                    self.enginePlayer = nil
                    self.logDiagnostic("Speak long: EnginePlayer.play returned false")
                    done.signal()
                }
            }
            done.wait()
            DispatchQueue.main.async { [weak self] in
                if let self, self.longRead === session { self.enginePlayer = nil }
            }
        case .defaultOutput(let arguments):
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
            proc.arguments = arguments
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            guard (try? proc.run()) != nil else { return }
            while proc.isRunning {
                if session.isCancelled {
                    proc.terminate()
                    kill(proc.processIdentifier, SIGCONT)  // a paused afplay only sees TERM once continued
                    break
                }
                usleep(100_000)
            }
            proc.waitUntilExit()
        }
    }

    private func ttsRequestTimeout(for text: String) -> TimeInterval {
        min(7200, max(240, Double(text.count) * 0.14 + 240))
    }

}

#if DEBUG
// MARK: - Scenario test hooks (debug builds only)

/// Hooks for `VoiceHubScenarios`, the isolated process the scenario tests
/// run: they stand in for a microphone and a transcription engine so the real
/// control handlers and dictation pipeline can be driven end to end.
extension VoiceAppState {
    /// Inject only the hardware boundary; exercise the real start/stop owner.
    func debugStartCapture(uid: String) -> String {
        let path = debugBeginSimulatedRecording()
        debugSimulatedRecording = false
        if uid.isEmpty { startDefaultRecording() } else { startDeviceRecording(uid: uid) }
        return path
    }
    func debugRefreshCapture() { refreshSTTState() }
    func debugCaptureHealthCallback() -> () -> Void {
        let generation = currentRecordingID
        return { [weak self] in self?.refreshCaptureHealth(generation: generation) }
    }
    /// A recording "in progress": its audio file exists, nothing is captured.
    @discardableResult
    func debugBeginSimulatedRecording() -> String {
        try? FileManager.default.createDirectory(atPath: Paths.dictationRecordingsDir,
                                                 withIntermediateDirectories: true)
        let id = UUID()
        let path = "\(Paths.dictationRecordingsDir)/\(id.uuidString).wav"
        FileManager.default.createFile(atPath: path, contents: Data("RIFF-recording".utf8))
        currentRecordingID = id
        currentRecordingPath = path
        debugSimulatedRecording = true
        return path
    }

    func debugEndSimulatedRecording() {
        debugSimulatedRecording = false
        clearCurrentRecording()
    }

    /// A durable queued job with its audio on disk, not handed to the worker.
    @discardableResult
    func debugInjectQueuedJob(insertionMode: String) -> (id: UUID, audioPath: String) {
        try? FileManager.default.createDirectory(atPath: Paths.dictationRecordingsDir,
                                                 withIntermediateDirectories: true)
        let id = UUID()
        let path = "\(Paths.dictationRecordingsDir)/\(id.uuidString).wav"
        FileManager.default.createFile(atPath: path, contents: Data("RIFF-queued".utf8))
        dictationJobs.append(DictationJob(
            id: id, state: .queued, audioPath: path, nativePath: nil, model: sttModel,
            language: sttLanguage, targetPID: nil, targetName: "", targetBundleID: nil,
            insertionMode: insertionMode, createdAt: Date(), transcript: nil, error: nil,
            canceller: TranscriptionCanceller()))
        refreshSTTState()
        return (id, path)
    }
}
#endif
