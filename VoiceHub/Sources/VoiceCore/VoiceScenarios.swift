#if DEBUG
import AVFoundation
import Foundation
import VoiceHubControl

/// Scenario runs for `VoiceHubScenarios`, a separate process whose
/// Application Support folder, model folder, settings domain and helper paths
/// are all temporary (set before anything reads `Paths`). Each scenario builds
/// a real `VoiceAppState`, drives the real control handlers through
/// `AppControlRouter`, and returns what it observed as JSON for the
/// `ScenarioTests` to check. Debug builds only.
public enum VoiceScenarios {
    public static let names = [
        "microphone-safety", "whisper-off-busy", "history-save-failure", "history-recovery-failure", "paste-history-failure",
        "quit-while-recording", "whisper-off-without-model", "whisper-on-after-install",
        "speak-engine-name", "status-selected-model", "storage-and-update", "model-gone-engine-toggle", "speech-setup",
        "kokoro-missing", "dashboard-navigation", "copied-transcript-held", "stt-languages", "discard-manual-insert-notice",
        "gx-recordings", "server-recovery-history-failure", "capture-failure-recovery",
    ]

    /// Runs one scenario and returns its observations as JSON text.
    public static func run(_ name: String) -> String {
        // Refuse to run outside the isolated runner: stopping speech would
        // signal the real players of a Voice Hub running on this Mac.
        guard Paths.pkill == "/usr/bin/true", ProcessInfo.processInfo.environment["VOICEHUB_SOURCE_ROOT"] != nil else {
            return #"{"error":"not isolated: run scenarios through VoiceHubScenarios"}"#
        }
        silenceShortcuts()
        let result: JSONValue
        switch name {
        case "microphone-safety": result = microphoneSafety()
        case "capture-failure-recovery":
            do { result = try captureFailureRecovery() }
            catch { result = ["error": .string("capture recovery fixture failed: \(error)")] }
        case "speech-setup": result = speechSetup()
        case "stt-languages": result = sttLanguages()
        case "whisper-off-busy": result = whisperOffBusy()
        case "history-save-failure": result = historySaveFailure()
        case "paste-history-failure": result = pasteHistoryFailure()
        case "history-recovery-failure": result = historyRecoveryFailure()
        case "quit-while-recording": result = quitWhileRecording()
        case "whisper-off-without-model": result = whisperOffWithoutModel()
        case "whisper-on-after-install": result = whisperOnAfterInstall()
        case "speak-engine-name": result = speakEngineName()
        case "status-selected-model": result = statusSelectedModel()
        case "storage-and-update": result = storageAndUpdate()
        case "model-gone-engine-toggle": result = modelGoneEngineToggle()
        case "kokoro-missing": result = kokoroMissing()
        case "dashboard-navigation": result = dashboardNavigation()
        case "copied-transcript-held": result = copiedTranscriptHeld()
        case "discard-manual-insert-notice": result = discardManualInsertNotice()
        case "gx-recordings": result = serverRecordings()
        case "server-recovery-history-failure": result = serverRecoveryHistoryFailure()
        default: result = ["error": .string("unknown scenario \(name)"), "names": .array(names.map(JSONValue.string))]
        }
        return result.encodedString()
    }

    /// Exercise persisted defaults and strict API refusals without inference,
    /// a listener, or any access to the installed app's state or helpers.
    static func speechSetup() -> JSONValue {
        installFakeKokoro()   // the voice checks run once Kokoro is downloaded
        let state = VoiceAppState()
        let fresh = state.sttLanguage
        var saved: [JSONValue] = []
        for language in ["en", "fr", "es", "auto"] {
            state.setSTTLanguage(language)
            saved.append(.string(VoiceAppState().sttLanguage))
        }
        try? Data("{\"modelSize\":\"large-v3\"}".utf8).write(to: URL(fileURLWithPath: Paths.wisprConfig))
        let missing = VoiceAppState().sttLanguage
        let retired = ["pi", "per"].joined()
        func response(_ path: String, _ payload: [String: Any]) -> JSONValue {
            let request = VoiceModelsServer.Request(method: "POST", path: path, query: [:], headers: ["content-type": "application/json"],
                                                    body: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
            var result: JSONValue = .null
            state.handleServerRequest(request) { reply in
                let body = (try? JSONValue.decode(reply.body)) ?? .null
                result = ["status": .int(reply.status),
                          "error": body["error"]?["message"] ?? body["error"] ?? .null,
                          "code": body["error"]?["code"] ?? .null]
            }
            return result
        }
        return ["fresh_language": .string(fresh), "saved_languages": .array(saved),
                "missing_language": .string(missing),
                "native": response("/tts", ["text": "hello", "voice": retired + ":en_US-ljspeech-high"]),
                "openai": response("/v1/audio/speech", ["model": "tts-1", "input": "hello",
                                                          "voice": retired + ":en_US-ljspeech-high", "response_format": "wav"]),
                "retired_model": response("/v1/audio/speech", ["model": ["chatter", "box"].joined(), "input": "hello"])]
    }

    /// Reject languages through both real API adapters before model lookup,
    /// audio conversion or queue admission. No executable speech engine needed.
    static func sttLanguages() -> JSONValue {
        let state = VoiceAppState()
        var rows: [JSONValue] = []
        for language in ["xx", "en-US", "English", "EN", " en", "--help", "en", "fr", "de", "haw", "yue", "jw", "auto", ""] {
            for route in ["/stt", "/v1/audio/transcriptions"] {
                let boundary = "language-test"
                let multipart = "--\(boundary)\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nmedium\r\n"
                    + "--\(boundary)\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\n\(language)\r\n"
                    + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\n\r\naudio\r\n--\(boundary)--\r\n"
                let request = VoiceModelsServer.Request(method: "POST", path: route,
                    query: route == "/stt" ? ["language": language, "model": "medium", "async": "1"] : [:],
                    headers: ["content-type": "multipart/form-data; boundary=\(boundary)"],
                    body: Data((route == "/stt" ? "audio" : multipart).utf8))
                var row: JSONValue = ["language": .string(language), "route": .string(route)]
                state.handleServerRequest(request) { reply in
                    let body = (try? JSONValue.decode(reply.body)) ?? .null
                    row = ["language": .string(language), "route": .string(route), "status": .int(reply.status),
                           "error": body["error"]?["message"] ?? body["error"] ?? .null]
                }
                rows.append(row)
            }
        }
        var jobs = -1
        state.handleServerRequest(.init(method: "GET", path: "/jobs", query: [:], headers: [:], body: Data())) { reply in
            jobs = ((try? JSONValue.decode(reply.body))?["tracked"]?.intValue) ?? -1
        }
        return ["rows": .array(rows), "jobs": .int(jobs)]
    }

    // MARK: - Scenarios

    final class InertCapture: RecordingCapture {
        var isCapturing = false
        var capturedFrames: Int64 = 16000
        var hasFailed = false
        var starts = 0
        var acceptsStart = true
        var power: Float = -160
        var failOnStop = false
        func start(deviceID: UInt32, to url: URL) -> Bool {
            starts += 1
            // Synthetic fixture only; never user audio or an audio API.
            try? Data(repeating: 0, count: 128).write(to: url)
            isCapturing = acceptsStart
            return acceptsStart
        }
        func stop() { isCapturing = false; hasFailed = hasFailed || failOnStop }
        func averagePower(forChannel channel: Int) -> Float { power }
    }

    static func microphoneSafety() -> JSONValue {
        var rows: [JSONValue] = []
        for uid in ["", "selected"] {
            for fault in ["missing", "stopped", "lost", "write", "silent", "quiet", "start-false", "stall", "stop-race", "final-write", "empty", "switched", "timer"] {
                let state = VoiceAppState()
                let capture = InertCapture()
                capture.acceptsStart = fault != "start-false"
                capture.power = fault == "quiet" ? -80 : -160
                capture.failOnStop = fault == "final-write"
                if ["stall", "empty"].contains(fault) { capture.capturedFrames = 0 }
                var now: TimeInterval = 0
                var available = fault != "missing"
                var dispatches = 0
                state.makeDefaultCapture = { capture }
                state.makeDeviceCapture = { capture }
                var device: UInt32 = 42
                state.resolveRecordingInput = { _ in available ? device : nil }
                state.recordingClock = { now }
                state.debugDispatchJob = { _ in dispatches += 1 }
                let path = state.debugStartCapture(uid: uid)
                if fault == "stopped" { capture.isCapturing = false }
                if fault == "lost" { available = false }
                if fault == "write" { capture.hasFailed = true }
                if fault == "switched" { device = 43 }
                if fault == "stall" { now = 5 }
                if fault == "timer" { capture.isCapturing = false; pump(0.65) }
                let timerStopped = !state.isRecordingDictation
                if fault == "silent" || fault == "quiet" {
                    // Continuous writes remain healthy even with a silent meter.
                    for _ in 0..<3 {
                        now += 3; capture.capturedFrames += 48000
                        state.debugRefreshCapture()
                    }
                }
                state.debugRefreshCapture()
                let valid = fault == "silent" || fault == "quiet"
                let recordingAfterCheck = state.isRecordingDictation
                if fault == "stop-race" { capture.isCapturing = false }
                state.stopAndEnqueue(insertion: DictationInsertionMode.none)
                let job = state.dictationJobs.first { $0.audioPath == path }
                rows.append(["route": .string(uid), "fault": .string(fault),
                    "recording": .bool(recordingAfterCheck), "valid": .bool(valid),
                    "starts": .int(capture.starts), "dispatches": .int(dispatches),
                    "timer_stopped": .bool(timerStopped),
                    "state": .optional(job?.state.rawValue), "insertion": .optional(job?.insertionMode),
                    "kept": .bool(job.map { exists($0.nativePath ?? path) } ?? false),
                    "manifest": .bool(job.map { manifestIDs().contains($0.id) } ?? false),
                    "notice": .string(state.sttNotice)])
            }
        }
        // A failed partial capture must stay failed across a real manifest reload.
        installFakeWhisperModel("tiny")
        let state = VoiceAppState(recordingTestDispatch: { _ in })
        for job in state.dictationJobs { state.cancelJob(job.id) }
        let old = InertCapture()
        var dispatches = 0
        state.makeDefaultCapture = { old }
        state.resolveRecordingInput = { _ in 42 }
        state.debugDispatchJob = { _ in dispatches += 1 }
        let path = state.debugStartCapture(uid: "")
        let lateTick = state.debugCaptureHealthCallback()
        old.hasFailed = true
        state.debugRefreshCapture()
        let failedID = state.dictationJobs.last?.id
        var recoveredDispatches = 0
        let reloaded = VoiceAppState(recordingTestDispatch: { _ in recoveredDispatches += 1 })
        let recovered = reloaded.dictationJobs.first { $0.id == failedID }
        let fresh = InertCapture()
        state.makeDefaultCapture = { fresh }
        _ = state.debugStartCapture(uid: "")
        // The old adapter/delegate's late failure has no route to the new session.
        old.hasFailed = true
        fresh.hasFailed = true
        lateTick() // stale tick must not inspect/fail this different generation
        let staleTickSafe = state.isRecordingDictation
        fresh.hasFailed = false
        state.debugRefreshCapture()
        let lateSafe = state.isRecordingDictation
        state.stopAndEnqueue(insertion: DictationInsertionMode.none)
        let dispatchesBeforeRetry = recoveredDispatches
        let retry = recovered.map { job -> JSONValue in
            reloaded.retryJob(job.id)
            let retried = reloaded.dictationJobs.first { $0.id == job.id }
            return ["queued": .bool(retried?.state == .queued),
                    "safe_insertion": .bool(retried?.insertionMode == DictationInsertionMode.none),
                    "failure_cleared": .bool(retried?.captureFailure == nil),
                    "dispatches": .int(recoveredDispatches)]
        } ?? .null
        return ["rows": .array(rows), "late_safe": .bool(lateSafe && staleTickSafe), "retry": retry,
                "recovered_state": .optional(recovered?.state.rawValue),
                "recovered_dispatches": .int(dispatchesBeforeRetry),
                "recovered_kept": .bool(exists(path))]
    }

    /// Load an older manifest with both an empty capture and a recoverable partial capture.
    static func captureFailureRecovery() throws -> JSONValue {
        let fm = FileManager.default
        let folder = URL(fileURLWithPath: Paths.dictationRecordingsDir, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let emptyWAV = folder.appendingPathComponent("header-only.wav")
        let emptyFile = folder.appendingPathComponent("zero-bytes.wav")
        let partialWAV = folder.appendingPathComponent("partial-native.wav")
        let missingWAV = folder.appendingPathComponent("not-yet-normalized.wav")
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        func writeWAV(_ url: URL, frames: AVAudioFrameCount) throws {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings,
                                         commonFormat: .pcmFormatInt16, interleaved: true)
            if frames > 0 {
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
                buffer.frameLength = frames
                buffer.int16ChannelData![0].initialize(repeating: 0, count: Int(frames))
                try writer.write(from: buffer)
            }
        }
        try writeWAV(emptyWAV, frames: 0)
        try Data().write(to: emptyFile)
        try writeWAV(partialWAV, frames: 160)
        let emptyWAVHasNoFrames = Services.audioFileSeconds(emptyWAV.path) == 0
        let partialWAVHasFrames = (Services.audioFileSeconds(partialWAV.path) ?? 0) > 0
        let message = L("Capture failed — check microphone.")
        func failed(_ audio: URL, _ native: URL?) -> DictationJobSnapshot {
            DictationJobSnapshot(id: UUID(), audioPath: audio.path, nativePath: native?.path, model: "tiny",
                                 language: "en", targetName: "", targetBundleID: nil,
                                 insertionMode: DictationInsertionMode.none,
                                 createdAt: Date().addingTimeInterval(-5 * 24 * 3600),
                                 transcript: nil, captureFailure: message)
        }
        let empty = failed(emptyWAV, emptyFile)
        let partial = failed(missingWAV, partialWAV)
        let manifest = URL(fileURLWithPath: Paths.dictationManifest)
        installFakeWhisperModel("tiny")
        var dispatches = 0
        func launch() -> VoiceAppState { VoiceAppState(recordingTestDispatch: { _ in dispatches += 1 }) }
        func observe(_ state: VoiceAppState) -> JSONValue {
            let job = state.dictationJobs.first { $0.id == partial.id }
            return ["empty_job_removed": .bool(!state.dictationJobs.contains { $0.id == empty.id }),
                    "empty_files_removed": .bool(!exists(emptyWAV.path) && !exists(emptyFile.path)),
                    "partial_job_failed": .bool(job?.state == .failed && job?.error == message),
                    "partial_audio_kept": .bool(exists(partialWAV.path)),
                    "only_partial_persisted": .bool(manifestIDs() == [partial.id])]
        }
        try JSONEncoder().encode([empty, partial]).write(to: manifest)
        let first = observe(launch())
        let reloaded = launch()
        let second = observe(reloaded)
        let beforeRetry = dispatches
        reloaded.retryJob(partial.id)
        let partialRetries = reloaded.dictationJobs.first { $0.id == partial.id }?.state == .queued
        let afterRetry = dispatches

        try writeWAV(emptyWAV, frames: 0)
        try JSONEncoder().encode([empty]).write(to: manifest)
        let emptyOnly = launch()
        return ["empty_wav_has_no_frames": .bool(emptyWAVHasNoFrames), "partial_wav_has_frames": .bool(partialWAVHasFrames),
                "first_launch": first, "second_launch": second, "dispatches_before_retry": .int(beforeRetry),
                "partial_retries": .bool(partialRetries), "dispatches_after_retry": .int(afterRetry),
                "empty_only_queue_cleared": .bool(emptyOnly.dictationJobs.isEmpty),
                "empty_only_manifest_removed": .bool(!exists(manifest.path))]
    }

    /// Turning Whisper off (both commands) while a recording and queued jobs
    /// exist must refuse instead of discarding them.
    static func whisperOffBusy() -> JSONValue {
        installFakeWhisperModel("tiny")
        let state = VoiceAppState()
        let whisperOnAtStart = state.whisperLoaded
        let recording = state.debugBeginSimulatedRecording()
        let first = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.paste)
        let second = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.none)
        let files = [recording, first.audioPath, second.audioPath]
        pump(0.2)
        let viaModels = call(state, "models.enable", ["engine": "whisper", "enabled": false])
        let afterModels = dictationSnapshot(state, files: files)
        let viaSettings = call(state, "settings.set", ["key": "engines.whisper", "value": "off"])
        let afterSettings = dictationSnapshot(state, files: files)
        // Nothing to lose any more: the same command works.
        state.debugEndSimulatedRecording()
        state.cancelJob(first.id)
        state.cancelJob(second.id)
        let whenIdle = call(state, "settings.set", ["key": "engines.whisper", "value": "off"])
        return [
            "whisper_on_at_start": .bool(whisperOnAtStart),
            "models_enable": outcome(viaModels), "after_models_enable": afterModels,
            "settings_set": outcome(viaSettings), "after_settings_set": afterSettings,
            "when_idle": outcome(whenIdle), "whisper_on_after_idle_off": .bool(state.whisperLoaded),
        ]
    }

    /// The Whisper model disappears behind Voice Hub's back, then another
    /// engine's switch changes (or models-enabled.json is rewritten). The saved
    /// Whisper switch never changed, so nothing is discarded: the queued job
    /// stays, and the recording (which nothing could stop any more) becomes a
    /// history-only job.
    static func modelGoneEngineToggle() -> JSONValue {
        installFakeWhisperModel("tiny")
        let state = VoiceAppState()
        let readyAtStart = state.whisperLoaded
        let recording = state.debugBeginSimulatedRecording()
        let job = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.paste)
        let files = [recording, job.audioPath]
        pump(0.2)
        try? FileManager.default.removeItem(atPath: "\(Paths.whisperModelsDir)/ggml-tiny.bin")
        let kokoroOff = call(state, "models.enable", ["engine": "kokoro", "enabled": false])
        pump(0.5)
        let afterToggle = dictationSnapshot(state, files: files)
        let viaToggle = keptRecording(state, recording)
        // The same when a finished model download or repair rescans the catalog.
        installFakeWhisperModel("tiny")
        state.refreshModelCatalog()
        let readyAgain = state.whisperLoaded
        let second = state.debugBeginSimulatedRecording()
        try? FileManager.default.removeItem(atPath: "\(Paths.whisperModelsDir)/ggml-tiny.bin")
        state.refreshModelCatalog()
        pump(0.5)
        return [
            "whisper_on_at_start": .bool(readyAtStart),
            "kokoro_off": outcome(kokoroOff),
            "after": afterToggle,
            "recording_job": viaToggle,
            "ready_again": .bool(readyAgain),
            "after_refresh_recording": .bool(state.isRecordingDictation),
            "refresh_job": keptRecording(state, second),
        ]
    }

    static func keptRecording(_ state: VoiceAppState, _ audioPath: String) -> JSONValue {
        let kept = state.dictationJobs.first { $0.audioPath == audioPath }
        return [
            "present": .bool(kept != nil),
            "insertion": .optional(kept?.insertionMode),
            "state": .optional(kept?.state.rawValue),
            "error": .optional(kept?.error),
            "retryable": .bool(kept.map { state.canRetryJob($0.id) } ?? false),
            "audio_kept": .bool(exists(audioPath)),
            "in_manifest": .bool(kept.map { manifestIDs().contains($0.id) } ?? false),
            "notice": .string(state.sttNotice),
        ]
    }

    /// A history-only job whose transcript cannot be saved keeps its audio and
    /// transcript as a failed, retryable job; a retry once saving works again
    /// finishes it into history.
    static func historySaveFailure() -> JSONValue {
        let state = VoiceAppState()
        blockHistoryFile()
        let job = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.none)
        let text = "a history-only transcript that must not be lost"
        state.handleTranscriptionResult(job.id, result: .transcript(text), canceller: TranscriptionCanceller())
        pump(0.2)
        let kept = jobSnapshot(state, job.id, audioPath: job.audioPath)
        let listed = call(state, "jobs.list")
        unblockHistoryFile()
        let retry = call(state, "jobs.retry", ["id": .string(job.id.uuidString)])
        pump(0.3)
        return [
            "after_failed_save": kept,
            "jobs_list": outcome(listed),
            "retry": outcome(retry),
            "after_retry": jobSnapshot(state, job.id, audioPath: job.audioPath),
            "history_first": .optional(state.recentTranscripts.first?.text),
            "history_file_saved": .bool(historyFileHolds(text)),
        ]
    }

    /// Inert delivery spy; actual history, manifest and completion paths.
    static func pasteHistoryFailure() -> JSONValue {
        let state = VoiceAppState()
        state.autoCopyTranscripts = false
        blockHistoryFile()
        var rows: [JSONValue] = []
        for held in [false, true] {
            let job = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.paste)
            let text = held ? "synthetic held insert recovery" : "synthetic paste recovery"
            var deliveries = 0
            state.debugDelivery = { id, _ in
                deliveries += 1
                if held && deliveries == 1 { state.holdCopiedTranscript(id) }
                else { state.debugCompleteDelivery(id) }
            }
            state.handleTranscriptionResult(job.id, result: .transcript(text), canceller: TranscriptionCanceller())
            if held { state.insertNow(job.id) }
            var row = jobSnapshot(state, job.id, audioPath: job.audioPath).objectValue ?? [:]
            row["recent_visible"] = .bool(state.recentTranscripts.contains { $0.text == text })
            row["deliveries"] = .int(deliveries)
            unblockHistoryFile()
            state.retryJob(job.id)
            row["saved_on_retry"] = .bool(historyFileHolds(text))
            row["removed_after_retry"] = .bool(!state.dictationJobs.contains { $0.id == job.id })
            row["deliveries_after_retry"] = .int(deliveries)
            rows.append(.object(row))
            blockHistoryFile()
        }
        state.debugDelivery = nil
        return ["rows": .array(rows)]
    }

    /// The same failure while recovering a transcribed history-only job at launch.
    static func historyRecoveryFailure() -> JSONValue {
        try? FileManager.default.createDirectory(atPath: Paths.dictationRecordingsDir, withIntermediateDirectories: true)
        let id = UUID()
        let audio = "\(Paths.dictationRecordingsDir)/\(id.uuidString).wav"
        FileManager.default.createFile(atPath: audio, contents: Data("RIFF-recovered".utf8))
        let text = "a recovered transcript that must not be lost"
        let snapshot = DictationJobSnapshot(
            id: id, audioPath: audio, model: "large-v3", language: "en", targetName: "",
            targetBundleID: nil, insertionMode: DictationInsertionMode.none, createdAt: Date(), transcript: text)
        try? FileManager.default.createDirectory(atPath: Paths.appSupportDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode([snapshot]).write(to: URL(fileURLWithPath: Paths.dictationManifest))
        blockHistoryFile()
        let state = VoiceAppState()   // recovers at launch
        pump(0.2)
        return [
            "after_recovery": jobSnapshot(state, id, audioPath: audio),
            "history_count": .int(state.recentTranscripts.count),
        ]
    }

    /// A transcript a speech server made, held for Insert across a relaunch, while
    /// Recent cannot be saved: the in-memory fallback row names the server, and
    /// the later successful save (Insert) keeps that name instead of leaving a
    /// nameless same-id row (issue #80).
    static func serverRecoveryHistoryFailure() -> JSONValue {
        try? FileManager.default.createDirectory(atPath: Paths.dictationRecordingsDir, withIntermediateDirectories: true)
        let id = UUID()
        let audio = "\(Paths.dictationRecordingsDir)/\(id.uuidString).wav"
        FileManager.default.createFile(atPath: audio, contents: Data("RIFF-recovered".utf8))
        let text = "a server transcript recovered while Recent cannot be saved"
        let snapshot = DictationJobSnapshot(
            id: id, audioPath: audio, model: "large-v3", language: "en", targetName: "",
            targetBundleID: nil, insertionMode: DictationInsertionMode.paste, createdAt: Date(),
            transcript: text, origin: .server, originServer: "Studio Linux")
        try? FileManager.default.createDirectory(atPath: Paths.appSupportDir, withIntermediateDirectories: true)
        try? JSONEncoder().encode([snapshot]).write(to: URL(fileURLWithPath: Paths.dictationManifest))
        blockHistoryFile()
        let state = VoiceAppState(recordingTestDispatch: { _ in })   // recovers at launch
        pump(0.2)
        let fallback = state.recentTranscripts.first { $0.id == id }
        var result: [String: JSONValue] = [
            "held": .bool(state.dictationJobs.first { $0.id == id }?.needsManualInsert == true),
            "fallback_origin": .optional(fallback?.origin.rawValue),
            "fallback_server": .optional(fallback?.originServer),
        ]
        // Recent can be saved again; Insert finishes the job and saves it.
        unblockHistoryFile()
        state.autoCopyTranscripts = false
        state.debugDelivery = { jobID, _ in state.debugCompleteDelivery(jobID) }
        state.insertNow(id)
        pump(0.3)
        state.debugDelivery = nil
        result["job_finished"] = .bool(!state.dictationJobs.contains { $0.id == id })
        result["saved_servers"] = historyOriginServers(id)
        result["saved_rows"] = .int(historyOrigins(id).arrayValue?.count ?? 0)
        result["memory_server"] = .optional(state.recentTranscripts.first { $0.id == id }?.originServer)
        return .object(result)
    }

    /// The `origin_server` of every saved Recent entry with this id.
    static func historyOriginServers(_ id: UUID) -> JSONValue {
        guard let data = FileManager.default.contents(atPath: Paths.transcriptHistoryFile),
              let entries = try? JSONDecoder().decode([TranscriptEntry].self, from: data) else { return .array([]) }
        return .array(entries.filter { $0.id == id }.map { .optional($0.originServer) })
    }

    /// `app quit` refuses while recording, keeps working with queued durable
    /// jobs, and does not quit if a recording starts before it goes.
    static func quitWhileRecording() -> JSONValue {
        var quits = 0
        CoreControlCommands.terminateApp = { quits += 1 }
        let state = VoiceAppState()
        state.debugBeginSimulatedRecording()
        let refused = call(state, "app.quit")
        pump(0.6)
        let quitsWhileRecording = quits
        state.debugEndSimulatedRecording()
        let job = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.none)
        let allowed = call(state, "app.quit")
        pump(0.6)
        let quitsWithQueuedJob = quits
        let manifestHoldsJob = manifestIDs().contains(job.id)
        let raced = call(state, "app.quit")
        state.debugBeginSimulatedRecording()   // a recording starts before the quit lands
        pump(0.6)
        let quitsAfterRace = quits
        state.debugEndSimulatedRecording()
        // Relaunch: the queued job quit allowed comes back from the manifest.
        let relaunched = VoiceAppState()
        pump(0.2)
        let recovered = relaunched.dictationJobs.first { $0.id == job.id }
        return [
            "while_recording": outcome(refused), "quits_while_recording": .int(quitsWhileRecording),
            "with_queued_job": outcome(allowed), "quits_with_queued_job": .int(quitsWithQueuedJob),
            "manifest_holds_queued_job": .bool(manifestHoldsJob), "job_audio_kept": .bool(exists(job.audioPath)),
            "recording_started_during_quit": outcome(raced), "quits_after_race": .int(quitsAfterRace),
            "recovered_after_relaunch": .bool(recovered != nil),
            "recovered_audio": .optional(recovered?.audioPath),
            "original_audio": .string(job.audioPath),
        ]
    }

    /// Whisper off on a Mac with no model yet is saved, survives a relaunch,
    /// and a later model install does not switch Whisper back on.
    static func whisperOffWithoutModel() -> JSONValue {
        let state = VoiceAppState()
        let set = call(state, "settings.set", ["key": "engines.whisper", "value": "off"])
        let saved = ModelEnabledState.load().whisper
        let shown = call(state, "settings.get", ["key": "engines.whisper"])
        let relaunched = VoiceAppState()
        let shownAfterRelaunch = call(relaunched, "settings.get", ["key": "engines.whisper"])
        installSparseModel("large-v3", bytes: ModelAssets.whisperLargeV3.bytes)
        relaunched.didInstallModelFiles(ManagedModel.largeV3, hadWhisperModel: false)
        return [
            "set_off": outcome(set), "saved_whisper": .bool(saved),
            "get": outcome(shown), "get_after_relaunch": outcome(shownAfterRelaunch),
            "whisper_on_after_install": .bool(relaunched.whisperLoaded),
            "saved_whisper_after_install": .bool(ModelEnabledState.load().whisper),
        ]
    }

    /// Control case: Whisper left on is ready once a model is installed.
    static func whisperOnAfterInstall() -> JSONValue {
        let state = VoiceAppState()
        let before = state.whisperLoaded
        installSparseModel("large-v3", bytes: ModelAssets.whisperLargeV3.bytes)
        state.didInstallModelFiles(ManagedModel.largeV3, hadWhisperModel: false)
        return ["whisper_on_before_install": .bool(before), "whisper_on_after_install": .bool(state.whisperLoaded),
                "saved_whisper": .bool(ModelEnabledState.load().whisper)]
    }

    /// The real `tts.speak` handler's result (no speech: no helper scripts here).
    static func speakEngineName() -> JSONValue {
        installFakeKokoro()
        let state = VoiceAppState()
        let spoken = call(state, "tts.speak", ["text": "Hello", "voice": "River"])
        return ["speak": outcome(spoken)]
    }

    /// `status` with only large-v3-turbo installed: not ready while large-v3
    /// is selected, ready once turbo is selected.
    static func statusSelectedModel() -> JSONValue {
        installSparseModel("large-v3-turbo", bytes: ModelAssets.whisperLargeV3Turbo.bytes)
        let state = VoiceAppState()
        let selectedAtStart = state.sttModel.rawValue
        let withLargeV3 = call(state, "status")
        let enableWithLargeV3 = call(state, "models.enable", ["engine": "whisper", "enabled": true])
        let doctorWithLargeV3 = state.doctorDictationJSON()
        let select = call(state, "settings.set", ["key": "stt.model", "value": "large-v3-turbo"])
        let withTurbo = call(state, "status")
        let enableWithTurbo = call(state, "models.enable", ["engine": "whisper", "enabled": true])
        return [
            "selected_at_start": .string(selectedAtStart),
            "status_large_v3_selected": outcome(withLargeV3),
            "enable_large_v3_selected": outcome(enableWithLargeV3),
            "doctor_large_v3_selected": doctorWithLargeV3,
            "select_turbo": outcome(select),
            "status_turbo_selected": outcome(withTurbo),
            "enable_turbo_selected": outcome(enableWithTurbo),
            "doctor_turbo_selected": state.doctorDictationJSON(),
        ]
    }

    /// `storage` matches what Settings shows (models excluded); `update.check`
    /// on a non-public build answers without contacting GitHub.
    static func storageAndUpdate() -> JSONValue {
        let state = VoiceAppState()
        let support = URL(fileURLWithPath: Paths.appSupportDir)
        try? Data(repeating: 1, count: 4096).write(to: support.appendingPathComponent("scenario-file.bin"))
        let models = support.appendingPathComponent("Models")
        try? FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try? Data(repeating: 2, count: 1_000_000).write(to: models.appendingPathComponent("big-model.bin"))
        let storage = call(state, "storage")
        let update = call(state, "update.check")
        return [
            "storage": outcome(storage),
            "settings_figure": .int(AppStorageUsage.bytes(at: support)),
            "update_check": outcome(update),
        ]
    }

    /// Exercise the real app.open handler and navigation without a native
    /// window or changing the installed app's defaults.
    static func dashboardNavigation() -> JSONValue {
        let state = VoiceAppState()
        state.showInDock = false
        state.showInMenuBar = false
        var windows = 0
        state.revealDashboard = { windows += 1 }
        state.openDashboard(settings: true, page: .textToSpeech)
        let before = state.dashboardShowsSettings
        let opened = call(state, "app.open")
        let saved = InterfaceSurfaces.load(from: .standard)
        return ["settings_before_open": .bool(before), "open": outcome(opened),
                "settings_after_open": .bool(state.dashboardShowsSettings),
                "window_requests": .int(windows), "dock": .bool(state.showInDock),
                "menu_bar": .bool(state.showInMenuBar), "saved_dock": .bool(saved.dock),
                "saved_menu_bar": .bool(saved.menuBar)]
    }

    /// Drive the shared clipboard-fallback transition with a recovered ready
    /// transcript. Never use Services/AX or the system clipboard from a test.
    static func copiedTranscriptHeld() -> JSONValue {
        try? FileManager.default.createDirectory(atPath: Paths.dictationRecordingsDir, withIntermediateDirectories: true)
        let id = UUID()
        let audio = "\(Paths.dictationRecordingsDir)/\(id.uuidString).wav"
        FileManager.default.createFile(atPath: audio, contents: Data("RIFF-held".utf8))
        let snapshot = DictationJobSnapshot(
            id: id, audioPath: audio, model: "large-v3", language: "en", targetName: "",
            targetBundleID: nil, insertionMode: DictationInsertionMode.paste,
            createdAt: Date(), transcript: "held clipboard fallback sample")
        try? JSONEncoder().encode([snapshot]).write(to: URL(fileURLWithPath: Paths.dictationManifest))
        let state = VoiceAppState()
        func held() -> JSONValue {
            var value = jobSnapshot(state, id, audioPath: audio).objectValue ?? [:]
            value["needs_insert"] = .bool(state.dictationJobs.first { $0.id == id }?.needsManualInsert == true)
            return .object(value)
        }
        state.holdCopiedTranscript(id)
        let first = held()
        state.holdCopiedTranscript(id)
        let second = held()
        state.cancelJob(id)
        return ["first_hold": first, "second_hold": second,
                "expected_notice": .string(VoiceAppState.pasteBlockedNotice),
                "after_discard": jobSnapshot(state, id, audioPath: audio),
                "manifest_has_job": .bool(manifestIDs().contains(id))]
    }

    /// Real cancellation/removal with synthetic held jobs; no delivery services,
    /// microphone or clipboard. The banner is the localized manual-delivery
    /// result, while holdCopiedTranscript supplies the same ready/Insert state.
    static func discardManualInsertNotice() -> JSONValue {
        let state = VoiceAppState()
        state.autoCopyTranscripts = false
        let notice = L("Transcript ready — click Insert")
        state.debugDelivery = { id, _ in
            state.holdCopiedTranscript(id)
            state.sttNotice = notice
        }
        func held() -> (id: UUID, audioPath: String) {
            let job = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.paste)
            state.handleTranscriptionResult(job.id, result: .transcript("Synthetic held transcript"),
                                            canceller: TranscriptionCanceller())
            return job
        }
        let first = held()
        let second = held()
        let queued = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.paste)
        state.cancelJob(queued.id)
        let afterQueued = state.sttNotice
        state.cancelJob(first.id)
        let afterFirst = state.sttNotice
        let secondKept = state.dictationJobs.contains { $0.id == second.id && $0.needsManualInsert }
        state.cancelJob(second.id)
        let afterLast = state.sttNotice
        let idle = state.sttState == .idle
        let removed = [first, second, queued].allSatisfy { job in
            !state.dictationJobs.contains { $0.id == job.id } && !exists(job.audioPath)
        }
        let pending = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.paste)
        let withPending = held()
        state.cancelJob(withPending.id)
        let afterLastWithPending = state.sttNotice
        let pendingKept = state.dictationJobs.contains { $0.id == pending.id && $0.state == .queued }
        let withFailure = held()
        state.handleTranscriptionResult(pending.id, result: .failed(exitStatus: 1), canceller: TranscriptionCanceller())
        let failureNotice = state.sttNotice
        state.cancelJob(withFailure.id)
        let failureNoticeKept = state.sttNotice == failureNotice && !failureNotice.isEmpty
        let failedJobKept = state.dictationJobs.contains { $0.id == pending.id && $0.state == .failed }
        state.cancelJob(pending.id)
        let copied = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.paste)
        let withCopied = held()
        state.holdCopiedTranscript(copied.id)
        state.cancelJob(withCopied.id)
        let copiedNoticeKept = state.sttNotice == VoiceAppState.pasteBlockedNotice
            && state.dictationJobs.contains { $0.id == copied.id && $0.needsManualInsert }
        state.cancelJob(copied.id)
        let unrelated = L("Selected microphone isn’t connected. Pick another in Settings → Speech to text.")
        let third = held()
        state.sttNotice = unrelated
        state.cancelJob(third.id)
        let afterWarning = state.sttNotice
        state.cancelJob(UUID())
        // A worker cancellation can arrive after the row was already discarded.
        state.handleTranscriptionResult(third.id, result: .cancelled, canceller: TranscriptionCanceller())
        return ["expected_notice": .string(notice), "after_queued": .string(afterQueued),
                "after_first": .string(afterFirst), "second_kept": .bool(secondKept),
                "after_last": .string(afterLast), "idle": .bool(idle), "removed": .bool(removed),
                "after_last_with_pending": .string(afterLastWithPending), "pending_kept": .bool(pendingKept),
                "failure_notice_kept": .bool(failureNoticeKept), "failed_job_kept": .bool(failedJobKept),
                "copied_notice_kept": .bool(copiedNoticeKept),
                "expected_warning": .string(unrelated), "after_warning": .string(afterWarning),
                "after_late_callback": .string(state.sttNotice)]
    }

    /// Speech servers (#53), on the real queue, manifest and history (no network, no
    /// speech engine: results are handed in as a speech server or this Mac's backup
    /// would return them). The recording and its job are saved before the
    /// worker gets the job; a server job that drops mid-way and then fails on this
    /// Mac too keeps its audio across a relaunch and a Retry; every transcript
    /// says where it was made and is listed once; old records read as unknown.
    static func serverRecordings() -> JSONValue {
        installFakeWhisperModel("tiny")   // the relaunch re-queues instead of "Whisper is off"
        var atDispatch: [JSONValue] = []
        let state = VoiceAppState(recordingTestDispatch: { job in
            atDispatch.append(["manifest": .bool(manifestIDs().contains(job.id)),
                               "uploadable": .bool(SavedRecording.uploadable(
                                   path: job.audioPath, recordingsDir: Paths.dictationRecordingsDir) != nil)])
        })
        state.autoCopyTranscripts = false
        let capture = InertCapture()
        state.makeDefaultCapture = { capture }
        state.resolveRecordingInput = { _ in 42 }

        // 1. Save first: the real stop path, then the server answers; a second
        // answer for the same recording (the backup finishing late) is dropped.
        let path = state.debugStartCapture(uid: "")
        guard let firstID = state.stopAndEnqueue(insertion: DictationInsertionMode.none) else {
            return ["error": .string("the recording was not queued")]
        }
        state.handleTranscriptionResult(firstID, result: .transcript("made on the gx"),
                                        canceller: TranscriptionCanceller(), origin: .server)
        state.handleTranscriptionResult(firstID, result: .transcript("a second answer for the same recording"),
                                        canceller: TranscriptionCanceller(), origin: .thisMac)
        let gx: JSONValue = [
            "history_origins": historyOrigins(firstID),
            "history_texts": .array(state.recentTranscripts.filter { $0.id == firstID }.map { .string($0.text) }),
            "audio_kept": .bool(exists(path)),
            "in_manifest": .bool(manifestIDs().contains(firstID)),
        ]

        // 2. Disconnect mid-job, and this Mac's backup fails too.
        let failed = state.debugInjectQueuedJob(insertionMode: DictationInsertionMode.none)
        state.handleTranscriptionResult(failed.id, result: .failed(exitStatus: 1), canceller: TranscriptionCanceller())
        var bothFailed = jobSnapshot(state, failed.id, audioPath: failed.audioPath).objectValue ?? [:]
        bothFailed["in_manifest"] = .bool(manifestIDs().contains(failed.id))

        // 3. Relaunch: the kept recording comes back and is queued again.
        var redispatched = 0
        let relaunched = VoiceAppState(recordingTestDispatch: { _ in redispatched += 1 })
        relaunched.autoCopyTranscripts = false
        let recovered = relaunched.dictationJobs.first { $0.id == failed.id }
        let relaunch: JSONValue = [
            "present": .bool(recovered != nil), "state": .optional(recovered?.state.rawValue),
            "dispatches": .int(redispatched), "audio_kept": .bool(exists(failed.audioPath)),
        ]

        // 4. It fails both ways again, then Retry works on this Mac.
        relaunched.handleTranscriptionResult(failed.id, result: .failed(exitStatus: 1), canceller: TranscriptionCanceller())
        let retryable = relaunched.canRetryJob(failed.id)
        relaunched.retryJob(failed.id)
        let queuedAgain = relaunched.dictationJobs.first { $0.id == failed.id }?.state == .queued
        relaunched.handleTranscriptionResult(failed.id, result: .transcript("made on this mac after retry"),
                                             canceller: TranscriptionCanceller(), origin: .thisMac)
        let retry: JSONValue = [
            "retryable": .bool(retryable), "queued": .bool(queuedAgain), "dispatches": .int(redispatched),
            "history_origins": historyOrigins(failed.id), "audio_kept": .bool(exists(failed.audioPath)),
            "in_manifest": .bool(manifestIDs().contains(failed.id)),
        ]

        // 5. A crash after the server transcript reached Recent but before it was
        // delivered, next to a manifest and history from before the speech servers.
        let heldID = UUID(), oldJobID = UUID(), oldEntryID = UUID()
        let heldAudio = "\(Paths.dictationRecordingsDir)/\(heldID.uuidString).wav"
        let oldAudio = "\(Paths.dictationRecordingsDir)/\(oldJobID.uuidString).wav"
        for audio in [heldAudio, oldAudio] { FileManager.default.createFile(atPath: audio, contents: Data("RIFF-kept".utf8)) }
        let heldText = "held gx transcript"
        let snapshots = [
            DictationJobSnapshot(id: heldID, audioPath: heldAudio, model: "large-v3", language: "en", targetName: "",
                                 targetBundleID: nil, insertionMode: DictationInsertionMode.paste, createdAt: Date(),
                                 transcript: heldText, origin: .server),
            DictationJobSnapshot(id: oldJobID, audioPath: oldAudio, model: "large-v3", language: "en", targetName: "",
                                 targetBundleID: nil, insertionMode: DictationInsertionMode.none, createdAt: Date(),
                                 transcript: "an old recovered transcript"),
        ]
        try? JSONEncoder().encode(snapshots).write(to: URL(fileURLWithPath: Paths.dictationManifest))
        let history = TranscriptEntry(id: UUID(), text: "said after the held one", date: Date(), origin: .thisMac)
        var historyJSON = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(
            [history, TranscriptEntry(id: heldID, text: heldText, date: Date(), origin: .server)]))) as? [[String: Any]] ?? []
        historyJSON.append(["id": oldEntryID.uuidString, "text": "an entry from before speech servers", "date": 700_000_000])
        try? JSONSerialization.data(withJSONObject: historyJSON).write(to: URL(fileURLWithPath: Paths.transcriptHistoryFile))
        let afterCrash = VoiceAppState(recordingTestDispatch: { _ in })
        let held = afterCrash.dictationJobs.first { $0.id == heldID }
        let crash: JSONValue = [
            "held_origin": .optional(held?.origin?.rawValue), "needs_insert": .bool(held?.needsManualInsert == true),
            "held_history_origins": historyOrigins(heldID),
            "held_rows_in_recent": .int(afterCrash.recentTranscripts.filter { $0.id == heldID }.count),
            "old_entry_origin": .optional(afterCrash.recentTranscripts.first { $0.id == oldEntryID }?.origin.rawValue),
            "old_job_history_origins": historyOrigins(oldJobID),
            "manifest_origin": .optional(manifestOrigin(heldID)),
        ]
        return ["at_dispatch": .array(atDispatch), "gx": gx, "both_failed": .object(bothFailed),
                "relaunch": relaunch, "retry": retry, "crash": crash]
    }

    /// The `origin` of every saved Recent entry with this id (one per entry).
    static func historyOrigins(_ id: UUID) -> JSONValue {
        guard let data = FileManager.default.contents(atPath: Paths.transcriptHistoryFile),
              let entries = try? JSONDecoder().decode([TranscriptEntry].self, from: data) else { return .array([]) }
        return .array(entries.filter { $0.id == id }.map { .string($0.origin.rawValue) })
    }

    static func manifestOrigin(_ id: UUID) -> String? {
        guard let data = FileManager.default.contents(atPath: Paths.dictationManifest),
              let snapshots = try? JSONDecoder().decode([DictationJobSnapshot].self, from: data) else { return nil }
        return snapshots.first { $0.id == id }?.origin?.rawValue
    }

    // MARK: - Helpers

    /// Runs one control command through the real router and waits for its reply.
    static func call(_ state: VoiceAppState, _ cmd: String, _ args: JSONValue = [:],
                     timeout: TimeInterval = 15) -> ControlResult? {
        let recorder = ControlReplyRecorder()
        let request = ControlRequest(cmd: cmd, args: args)
        AppControlRouter.dispatch(ControlIncoming(request: request, body: Data(), peerUID: geteuid()),
                                  reply: recorder.replier(requestID: request.id), appState: state)
        let deadline = Date().addingTimeInterval(timeout)
        while !recorder.closed, Date() < deadline { pump(0.01) }
        return recorder.result
    }

    static func pump(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    static func outcome(_ result: ControlResult?) -> JSONValue {
        guard let result else { return ["timeout": true] }
        return ["ok": .bool(result.ok), "code": .optional(result.error?.code.rawValue),
                "message": .optional(result.error?.message), "hint": .optional(result.error?.hint),
                "result": result.result ?? .null]
    }

    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }

    static func manifestIDs() -> [UUID] {
        guard let data = FileManager.default.contents(atPath: Paths.dictationManifest),
              let snapshots = try? JSONDecoder().decode([DictationJobSnapshot].self, from: data) else { return [] }
        return snapshots.map(\.id)
    }

    static func manifestTranscript(_ id: UUID) -> String? {
        guard let data = FileManager.default.contents(atPath: Paths.dictationManifest),
              let snapshots = try? JSONDecoder().decode([DictationJobSnapshot].self, from: data) else { return nil }
        return snapshots.first { $0.id == id }?.transcript
    }

    static func dictationSnapshot(_ state: VoiceAppState, files: [String]) -> JSONValue {
        [
            "files_kept": .int(files.filter(exists).count),
            "manifest_jobs": .int(manifestIDs().count),
            "jobs": .int(state.dictationJobs.count),
            "recording": .bool(state.isRecordingDictation),
            "whisper_on": .bool(state.whisperLoaded),
            "saved_whisper": .bool(ModelEnabledState.load().whisper),
        ]
    }

    static func jobSnapshot(_ state: VoiceAppState, _ id: UUID, audioPath: String) -> JSONValue {
        let job = state.dictationJobs.first { $0.id == id }
        return [
            "present": .bool(job != nil),
            "state": .optional(job?.state.rawValue),
            "transcript": .optional(job?.transcript),
            "error": .optional(job?.error),
            "retryable": .bool(job.map { _ in state.canRetryJob(id) } ?? false),
            "audio_kept": .bool(exists(audioPath)),
            "manifest_transcript": .optional(manifestTranscript(id)),
        ]
    }

    /// Makes saving transcript history fail: a folder where the file goes.
    static func blockHistoryFile() {
        try? FileManager.default.removeItem(atPath: Paths.transcriptHistoryFile)
        try? FileManager.default.createDirectory(atPath: Paths.transcriptHistoryFile, withIntermediateDirectories: true)
    }

    static func unblockHistoryFile() {
        try? FileManager.default.removeItem(atPath: Paths.transcriptHistoryFile)
    }

    static func historyFileHolds(_ text: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: Paths.transcriptHistoryFile),
              let entries = try? JSONDecoder().decode([TranscriptEntry].self, from: data) else { return false }
        return entries.contains { $0.text == text }
    }

    /// First launch of a DMG with an empty models folder: no model ships in
    /// the app, so Kokoro is missing. `/tts`, the OpenAI route and `tts.speak`
    /// say "not installed" (with the download step), the popover notice shows,
    /// and once the files are downloaded speech is accepted again.
    static func kokoroMissing() -> JSONValue {
        let state = VoiceAppState()
        func response(_ path: String, _ payload: [String: Any]) -> JSONValue {
            let request = VoiceModelsServer.Request(method: "POST", path: path, query: [:], headers: ["content-type": "application/json"],
                                                    body: (try? JSONSerialization.data(withJSONObject: payload)) ?? Data())
            var result: JSONValue = .null
            state.handleServerRequest(request) { reply in
                let body = (try? JSONValue.decode(reply.body)) ?? .null
                result = ["status": .int(reply.status),
                          "error": body["error"]?["message"] ?? body["error"] ?? .null,
                          "hint": body["hint"] ?? .null]
            }
            return result
        }
        let available = ModelCatalog.kokoroAvailable()
        let notice = SpeechModelWarning.isNeeded(whisperInstalled: state.whisperModelInstalled, kokoroAvailable: available)
        let native = response("/tts", ["text": "hello"])
        let openAI = response("/v1/audio/speech", ["model": "tts-1", "input": "hello", "voice": "alloy",
                                                       "response_format": "wav"])
        let speak = call(state, "tts.speak", ["text": "Hello"])
        let models = call(state, "models.list")?.result?["models"]?.arrayValue?
            .first { $0["id"]?.stringValue == "kokoro" } ?? .null
        installFakeKokoro()
        state.refreshModelCatalog()
        let speakAfter = call(state, "tts.speak", ["text": "Hello", "voice": "River"])
        return ["kokoro_available": .bool(available), "notice": .bool(notice),
                "native": native, "openai": openAI, "speak": outcome(speak), "kokoro_model": models,
                "available_after_download": .bool(ModelCatalog.kokoroAvailable()),
                "speak_after_download": outcome(speakAfter)]
    }

    /// Stand-in Kokoro in the scenario's own models folder: two small files and
    /// do-nothing helpers (nothing is ever synthesized or played).
    static func installFakeKokoro() {
        try? FileManager.default.createDirectory(atPath: Paths.kokoroModelsDir, withIntermediateDirectories: true)
        for asset in [ModelAssets.kokoroModel, ModelAssets.kokoroVoices] {
            FileManager.default.createFile(atPath: ModelAssets.path(of: asset), contents: Data("stand-in".utf8))
        }
        let python = Paths.bundledPython ?? "\(Paths.kokoroDir)/venv/bin/python3"
        for helper in [python, Paths.voicehubSynth] {
            try? FileManager.default.createDirectory(atPath: (helper as NSString).deletingLastPathComponent,
                                                     withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: helper, contents: Data("#!/bin/sh\nexit 1\n".utf8),
                                           attributes: [.posixPermissions: 0o755])
        }
    }

    /// A small stand-in model file (any non-empty ggml file counts for a
    /// model without a pinned size).
    static func installFakeWhisperModel(_ name: String) {
        try? FileManager.default.createDirectory(atPath: Paths.whisperModelsDir, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: "\(Paths.whisperModelsDir)/ggml-\(name).bin", contents: Data("ggml".utf8))
    }

    /// A sparse file of a pinned model's exact size: no real disk space used.
    static func installSparseModel(_ name: String, bytes: Int64) {
        try? FileManager.default.createDirectory(atPath: Paths.whisperModelsDir, withIntermediateDirectories: true)
        let path = "\(Paths.whisperModelsDir)/ggml-\(name).bin"
        FileManager.default.createFile(atPath: path, contents: nil)
        if let handle = FileHandle(forWritingAtPath: path) {
            try? handle.truncate(atOffset: UInt64(bytes))
            try? handle.close()
        }
    }

    /// No global shortcuts from a test process.
    static func silenceShortcuts() {
        var bindings = MacroBindings.defaults
        for slot in MacroSlot.all { bindings.set(nil, for: slot) }
        bindings.save(to: .standard)
    }
}
#endif
