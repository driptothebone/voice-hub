import AppKit
import AVFoundation
import Foundation
import VoiceHubControl

// Dictation, history and read-aloud helpers behind the control commands in
// ControlCommands+Dictation.swift (spec §3 WP-D2). Main thread only, like the
// rest of VoiceAppState.
extension VoiceAppState {

    // MARK: Dictation

    /// `dictation.start`, and the start half of `dictation.toggle`. Starts a
    /// recording exactly like the Dictate button, after the checks a person
    /// would otherwise only see as a notice in the popover.
    func startDictationForControl() -> Result<JSONValue, ControlError> {
        let decision = DictationStartPolicy.decide(
            isRecording: sttState == .recording,
            whisper: whisperReadiness,
            microphone: DoctorPermissions.microphone(AVCaptureDevice.authorizationStatus(for: .audio)))
        switch decision {
        case .alreadyRecording:
            return .success(["state": "recording"])
        case .refuse(let error):
            return .failure(error)
        case .askForMicrophone:
            // Shows the macOS prompt. If the person approves, the recording
            // starts then, and running the command again reports it.
            logDiagnostic("Control: dictation start asked for microphone access")
            startRecording()
            return .failure(ControlError(
                .needsHuman, "Approve the Microphone prompt, then run again.",
                hint: "macOS is asking whether Voice Hub may use the microphone. Click Allow."))
        case .start:
            startRecording()
            guard sttState == .recording else {
                let notice = sttNotice.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(ControlError(
                    .failed, notice.isEmpty ? "Recording didn't start." : "Recording didn't start: \(notice)",
                    hint: "Check the microphone in Settings → Audio Devices, or run: voice-hub doctor"))
            }
            logDiagnostic("Control: dictation started")
            return .success(["state": "recording"])
        }
    }

    /// What `DictationStartPolicy` needs to know about Whisper: on or off,
    /// the saved switch, and which models are on disk (file checks only).
    var whisperReadiness: WhisperReadiness {
        WhisperReadiness(
            enabled: whisperLoaded,
            switchOn: whisperDesired,
            selectedModel: sttModel.rawValue,
            selectedInstalled: ServerEntryGates.selectedModelAvailable(
                installedHere: ModelCatalog.resolveWhisperModel(sttModel.rawValue) != nil,
                routesToServer: SpeechServerRouter.shared.routesToServer),
            installedModels: ModelCatalog.availableWhisperModels().map(\.rawValue))
    }

    /// Recording in progress plus every job still queued or transcribing:
    /// what `dictation.cancel` discards.
    var cancellableDictationCount: Int {
        (sttState == .recording ? 1 : 0) + activeJobCount
    }

    /// `dictation.insert_last`: type the most recent transcript into the app
    /// in front (never Voice Hub itself) through the same guarded delivery as
    /// a dictation. `completion` runs on main.
    func insertLastTranscriptForControl(completion: @escaping (Result<JSONValue, ControlError>) -> Void) {
        guard let text = DictationControlJSON.latestTranscript(recent: recentTranscripts,
                                                               last: lastTranscription) else {
            completion(.failure(ControlError(.notFound, "There is no transcript yet.",
                                             hint: "Dictate something first.")))
            return
        }
        // Same rule as the job queue: never paste while the mic is live.
        guard sttState != .recording else {
            completion(.failure(ControlError(.busy, "A recording is in progress.",
                                             hint: "Stop it first: voice-hub dictation stop")))
            return
        }
        let target = InsertLastTarget.choose(
            frontmost: NSWorkspace.shared.frontmostApplication.map(InsertTargetCandidate.init),
            lastExternal: lastExternalApp.map(InsertTargetCandidate.init),
            ownBundleID: Bundle.main.bundleIdentifier,
            ownPID: ProcessInfo.processInfo.processIdentifier)
        guard let target else {
            completion(.failure(ControlError(.failed, "There is no app to insert into.",
                                             hint: "Click into the app where the text should go, then run it again.")))
            return
        }
        let verify = verifyBeforeInsert
        logDiagnostic("Control: insert last transcript (\(text.count) chars) into \(target.name)")
        DispatchQueue.global().async { [weak self] in
            // No fingerprint was captured for this text, so only the checks
            // about the paste physically working apply (like the Insert button).
            let outcome = Services.deliverTranscript(
                text, targetPID: target.pid, targetBundleID: target.bundleID,
                targetName: target.name, capturedFingerprint: .empty, verify: verify)
            DispatchQueue.main.async {
                let result = DictationJobOutcome(outcome)
                if case .copiedOnly = outcome { self?.sttNotice = Self.pasteBlockedNotice }
                self?.logDiagnostic("Control: insert last transcript → \(result)")
                // Answer even if the app is shutting down: the caller is waiting.
                completion(DictationControlJSON.insertResult(result, target: target.name))
            }
        }
    }

    // MARK: Whisper off

    /// Turning Whisper off cancels dictation in progress (`cancelSTT`), so the
    /// commands refuse while there is any instead of discarding it unasked.
    static let whisperOffWouldDiscardDictation = ControlError(
        .busy, "Dictation is recording or transcribing. Turning Whisper off now would discard it.",
        hint: "Finish it with: voice-hub dictation stop, or discard it with: voice-hub dictation cancel --yes")

    // MARK: Read aloud

    /// `tts.speak`: read `text` aloud like the Speak button (engine, speaker
    /// and speed from Settings). An explicit voice is resolved strictly and
    /// applies to this request only.
    func speakForControl(text raw: String, voice requested: String?) -> Result<JSONValue, ControlError> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .failure(ControlError(.invalidArgument, "Nothing to read: the text is empty."))
        }
        guard LongReadAloud.accepts(text) else {
            return .failure(ControlError(
                .invalidArgument,
                "The text is too long. Voice Hub reads up to \(LongReadAloud.maximumCharacters) characters at a time."))
        }
        let engine = ttsEngine
        switch engine {
        case .kokoro where !ServerEntryGates.kokoroMayStart(installedHere: ModelCatalog.kokoroAvailable(),
                                                        routesToServer: SpeechServerRouter.shared.routesToServer):
            return .failure(ControlError(.unavailable, "Kokoro is not downloaded.",
                                         hint: "Download it with: voice-hub models download kokoro"))
        case .kokoro where !kokoroLoaded:
            return .failure(ControlError(.unavailable, "Kokoro is turned off.",
                                         hint: "Turn it on with: voice-hub models enable kokoro"))
        case .piper where !piperLoaded:
            return .failure(ControlError(.unavailable, "Piper is turned off.",
                                         hint: "Turn it on with: voice-hub models enable piper"))
        default:
            break
        }

        // `override` is the strictly resolved id handed to route(); `shown` is
        // what the result reports.
        var override: String?
        let shown: String
        let wanted = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch engine {
        case .kokoro:
            if wanted.isEmpty {
                shown = selectedKokoroVoice?.name ?? ttsVoice
            } else {
                switch DictationControlJSON.resolveKokoroVoice(wanted) {
                case .success(let voice):
                    override = voice.id
                    shown = voice.name
                case .failure(let error):
                    return .failure(error)
                }
            }
        case .piper:
            if wanted.isEmpty {
                shown = Services.resolvePiperVoice(ttsVoice) ?? ttsVoice
            } else {
                // With the speech servers selected, Piper's one voice is valid even when it
                // is not downloaded here; anything else stays unknown.
                let known = ServerEntryGates.piperVoicesForValidation(
                    installed: Services.availablePiperVoices(), routesToServer: SpeechServerRouter.shared.routesToServer,
                    defaultVoice: Paths.piperDefaultVoice)
                guard let id = Services.resolvePiperVoice(wanted) ?? known.first(where: { $0 == wanted }) else {
                    return .failure(DictationControlJSON.unknownVoice(wanted, available: known))
                }
                override = id
                shown = id
            }
        }

        ttsNotice = ""
        beginKokoroPlaybackFeedback()
        logDiagnostic("Control: speak \(text.count) chars; engine=\(engine.rawValue) voice=\(shown)")
        route(text: text, context: "control", voice: override)
        // route() reports hard stops (speaker not connected, engine off) as a
        // notice right away; say so instead of claiming it is speaking.
        let notice = ttsNotice.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notice.isEmpty {
            return .failure(ControlError(.failed, notice))
        }
        return .success(["speaking": true, "engine": .string(engine.wireName), "voice": .string(shown)])
    }

    /// `tts.pause`: pause or resume whatever is speaking, then report the state.
    func togglePlaybackPauseForControl() -> JSONValue {
        pauseResume()
        // Kokoro's pause flips its state file synchronously; re-read it so the
        // answer is the new state, not the one from before the toggle.
        refreshPlaybackState()
        return ["state": .string(DictationControlJSON.playback(playbackState))]
    }

    // MARK: Doctor

    /// The `dictation` object of the doctor report.
    func doctorDictationJSON() -> JSONValue {
        [
            "shortcut": .optional(hotkey?.display),
            "registered": .bool(hotkeyRegistered),
            "whisper_enabled": .bool(whisperDesired),
            "whisper_ready": .bool(whisperReady),
        ]
    }
}

extension InsertTargetCandidate {
    init(_ app: NSRunningApplication) {
        self.init(pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                  name: app.localizedName ?? app.bundleIdentifier ?? "app",
                  isTerminated: app.isTerminated)
    }
}
