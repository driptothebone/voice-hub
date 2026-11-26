import Foundation
import VoiceHubControl

/// Control commands for dictation, transcript history, the dictation job
/// queue, read-aloud and the doctor report (spec §3 WP-D2). Messages are plain
/// English: the `voice-hub` command and agents read them, not the popover.
enum DictationControlCommands {
    static let handlers: [String: ControlCommandHandler] = [
        "history.list": historyList,
        "history.show": historyShow,
        "history.copy": historyCopy,
        "history.copy_last": historyCopyLast,
        "history.clear": historyClear,
        "jobs.list": jobsList,
        "jobs.retry": jobsRetry,
        "jobs.discard": jobsDiscard,
        "jobs.insert": jobsInsert,
        "dictation.start": dictationStart,
        "dictation.stop": dictationStop,
        "dictation.toggle": dictationToggle,
        "dictation.cancel": dictationCancel,
        "dictation.insert_last": dictationInsertLast,
        "tts.speak": ttsSpeak,
        "tts.stop": ttsStop,
        "tts.pause": ttsPause,
        "tts.speak_selection": ttsSpeakSelection,
        "doctor": doctor,
    ]

    private static func reply(_ call: ControlCall, _ result: Result<JSONValue, ControlError>) {
        switch result {
        case .success(let value): call.reply.succeed(value)
        case .failure(let error): call.reply.fail(error)
        }
    }

    // MARK: History

    private static func historyList(_ call: ControlCall) {
        guard let limit = DictationControlJSON.positiveInt(call.args["limit"], default: 20) else {
            call.reply.fail(.invalidArgument, "limit must be a whole number of 1 or more.")
            return
        }
        call.onMain { state in
            let entries = state.recentTranscripts.prefix(limit).enumerated().map { offset, entry in
                DictationControlJSON.historyEntry(entry, index: offset + 1)
            }
            call.reply.succeed(["entries": .array(entries)])
        }
    }

    private static func historyShow(_ call: ControlCall) {
        call.onMain { state in
            switch DictationControlJSON.findHistoryEntry(index: call.args["index"], id: call.string("id"),
                                                         defaultIndex: nil, in: state.recentTranscripts) {
            case .success(let found):
                call.reply.succeed(["entry": DictationControlJSON.historyEntry(found.entry, index: found.index)])
            case .failure(let error):
                call.reply.fail(error)
            }
        }
    }

    /// `history.copy {index}`; no index copies the newest entry.
    private static func historyCopy(_ call: ControlCall) {
        call.onMain { state in
            switch DictationControlJSON.findHistoryEntry(index: call.args["index"], id: call.string("id"),
                                                         defaultIndex: 1, in: state.recentTranscripts) {
            case .success(let found):
                Services.copyText(found.entry.text)
                call.reply.succeed(["copied": true, "chars": .int(found.entry.text.count)])
            case .failure(let error):
                call.reply.fail(error)
            }
        }
    }

    private static func historyCopyLast(_ call: ControlCall) {
        call.onMain { state in
            guard let text = DictationControlJSON.latestTranscript(recent: state.recentTranscripts,
                                                                   last: state.lastTranscription) else {
                call.reply.fail(.notFound, "There is no transcript yet.", hint: "Dictate something first.")
                return
            }
            Services.copyText(text)
            call.reply.succeed(["copied": true, "chars": .int(text.count)])
        }
    }

    private static func historyClear(_ call: ControlCall) {
        guard call.confirmed() else { return }
        call.onMain { state in
            let count = state.recentTranscripts.count
            do {
                try state.clearTranscriptHistory()
                state.logDiagnostic("Control: cleared \(count) history entries")
                call.reply.succeed(["cleared": .int(count)])
            } catch {
                // The error text can name files; it goes to the log, not the reply.
                state.logDiagnostic("Control: history clear failed: \(error.localizedDescription)")
                call.reply.fail(.failed, "Couldn't clear the history.")
            }
        }
    }

    // MARK: Jobs

    private static func jobsList(_ call: ControlCall) {
        call.onMain { state in
            let jobs = state.dictationJobs.map { DictationControlJSON.job($0, retryable: state.canRetryJob($0.id)) }
            call.reply.succeed(["jobs": .array(jobs)])
        }
    }

    /// Finds the job named by `args.id` (full id or a unique prefix); replies
    /// and returns nil when there is none.
    private static func lookupJob(_ call: ControlCall, in state: VoiceAppState) -> DictationJob? {
        guard let query = call.requiredString("id") else { return nil }
        switch DictationControlJSON.findID(query, in: state.dictationJobs.map(\.id), noun: "job",
                                           listHint: "voice-hub jobs list") {
        case .success(let id):
            return state.dictationJobs.first { $0.id == id }
        case .failure(let error):
            call.reply.fail(error)
            return nil
        }
    }

    private static func jobsRetry(_ call: ControlCall) {
        call.onMain { state in
            guard let job = lookupJob(call, in: state) else { return }
            guard job.state == .failed else {
                call.reply.fail(.invalidArgument, "Only a failed job can be retried. This one is \(job.state.rawValue).")
                return
            }
            let id = job.id.uuidString.lowercased()
            guard state.canRetryJob(job.id) else {
                call.reply.fail(.invalidArgument, "The recording for this job is gone, so it can't be retried.",
                                hint: "Discard it with: voice-hub jobs discard \(id) --yes")
                return
            }
            // A history-only job that already has its transcript only needs
            // saving to Recent again: no Whisper, no model.
            if DictationLifecycle.retrySavesHistory(job) {
                state.retryJob(job.id)
                if let still = state.dictationJobs.first(where: { $0.id == job.id }) {
                    call.reply.fail(.failed, still.error ?? VoiceAppState.historyNotSavedMessage,
                                    hint: "Free some disk space, then run: voice-hub jobs retry \(id)")
                } else {
                    var saved = job
                    saved.state = .delivered
                    saved.error = nil   // saved now: the old save failure no longer applies
                    call.reply.succeed(["job": DictationControlJSON.job(saved, retryable: false), "saved_to_history": true])
                }
                return
            }
            // A retry transcribes with the model the job was recorded with.
            let model = job.model.rawValue
            if let problem = DictationStartPolicy.retryProblem(
                jobID: id, jobModel: model, jobModelInstalled: ModelCatalog.resolveWhisperModel(model) != nil,
                whisper: state.whisperReadiness) {
                call.reply.fail(problem)
                return
            }
            state.retryJob(job.id)
            let updated = state.dictationJobs.first { $0.id == job.id } ?? job
            call.reply.succeed(["job": DictationControlJSON.job(updated, retryable: state.canRetryJob(job.id))])
        }
    }

    private static func jobsDiscard(_ call: ControlCall) {
        guard call.confirmed() else { return }
        call.onMain { state in
            guard let job = lookupJob(call, in: state) else { return }
            // Like the popover, which hides its discard button meanwhile: the
            // text is being typed in right now and can't be called back.
            guard !state.isDeliveryInFlight(job.id) else {
                call.reply.fail(.busy, "This transcript is being inserted right now.",
                                hint: "Check again with: voice-hub jobs list")
                return
            }
            state.cancelJob(job.id)
            call.reply.succeed(["discarded": true])
        }
    }

    /// The popover's Insert button: deliver a held transcript, answering once
    /// the delivery has finished.
    private static func jobsInsert(_ call: ControlCall) {
        call.onMain { state in
            guard let job = lookupJob(call, in: state) else { return }
            // Only a held transcript, like the popover's Insert button: a ready
            // job without the hold is already being delivered.
            guard job.needsManualInsert, job.transcript != nil else {
                let detail = job.state.isActive ? "is still \(job.state.rawValue)"
                    : job.transcript == nil ? "has no transcript" : "is already being delivered"
                call.reply.fail(.invalidArgument, "This job \(detail), so there is nothing to insert.")
                return
            }
            // A paste while dictating would land in the app being dictated into.
            guard state.sttState != .recording else {
                call.reply.fail(.busy, "A recording is in progress.", hint: "Stop it first: voice-hub dictation stop")
                return
            }
            // insertNow starts nothing for a job already being delivered, and a
            // watcher registered then would never be answered.
            guard !state.isDeliveryInFlight(job.id) else {
                call.reply.fail(.busy, "This transcript is being inserted right now.")
                return
            }
            state.dictationWatchers.watch(job.id, onOutcome: { report in
                reply(call, DictationControlJSON.insertResult(report.outcome, target: nil))
            })
            state.insertNow(job.id)
        }
    }

    // MARK: Dictation

    private static func dictationStart(_ call: ControlCall) {
        call.onMain { state in reply(call, state.startDictationForControl()) }
    }

    /// `dictation.stop {insert, wait}`. Without `insert` the transcript only
    /// goes to history; with `wait` the answer comes once the job has ended.
    private static func dictationStop(_ call: ControlCall) {
        let insert = call.bool("insert") ?? false
        let wait = call.bool("wait") ?? false
        call.onMain { state in
            guard state.sttState == .recording else {
                call.reply.fail(.invalidArgument, "Not recording.", hint: "Start one with: voice-hub dictation start")
                return
            }
            let mode = insert ? DictationInsertionMode.paste : DictationInsertionMode.none
            guard let id = state.stopAndEnqueue(insertion: mode) else {
                call.reply.fail(.failed, "The recording couldn't be saved.")
                return
            }
            let jobID = DictationControlJSON.id(id)
            guard wait else {
                call.reply.succeed(["job_id": jobID, "state": "queued"])
                return
            }
            // Registered in the same main-queue turn as the enqueue, so no
            // state change from the worker can slip past.
            call.reply.event("state", ["job_id": jobID, "state": "queued"])
            state.dictationWatchers.watch(id, onState: { jobState in
                call.reply.event("state", ["job_id": jobID, "state": .string(jobState.rawValue)])
            }, onOutcome: { report in
                reply(call, DictationControlJSON.stopResult(report))
            })
        }
    }

    /// Same as pressing the dictation shortcut.
    private static func dictationToggle(_ call: ControlCall) {
        call.onMain { state in
            guard state.sttState == .recording else {
                reply(call, state.startDictationForControl())
                return
            }
            guard let id = state.stopAndEnqueue() else {
                call.reply.fail(.failed, "The recording couldn't be saved.")
                return
            }
            call.reply.succeed(["state": "queued", "job_id": DictationControlJSON.id(id)])
        }
    }

    private static func dictationCancel(_ call: ControlCall) {
        guard call.confirmed() else { return }
        call.onMain { state in
            let count = state.cancellableDictationCount
            state.cancelSTT()
            call.reply.succeed(["cancelled": .int(count)])
        }
    }

    private static func dictationInsertLast(_ call: ControlCall) {
        call.onMain { state in
            state.insertLastTranscriptForControl { result in reply(call, result) }
        }
    }

    // MARK: Read aloud

    private static func ttsSpeak(_ call: ControlCall) {
        guard let text = call.requiredString("text") else { return }
        let voice = call.string("voice")
        call.onMain { state in reply(call, state.speakForControl(text: text, voice: voice)) }
    }

    private static func ttsStop(_ call: ControlCall) {
        call.onMain { state in
            state.stopSpeech()
            call.reply.succeed(["stopped": true])
        }
    }

    private static func ttsPause(_ call: ControlCall) {
        call.onMain { state in call.reply.succeed(state.togglePlaybackPauseForControl()) }
    }

    /// `voice-hub speak --selection` (#101 parity): exactly the Speak
    /// button: the Speak box's text, else the selection in the app used
    /// last. `{started, source: "speak_box"|"selection"}`; a refusal the
    /// button shows at once (Kokoro not downloaded) is `unavailable`.
    private static func ttsSpeakSelection(_ call: ControlCall) {
        call.onMain { state in
            let typed = !state.ttsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            state.speakSelectedText()
            guard state.ttsNotice.isEmpty else {
                call.reply.fail(.unavailable, state.ttsNotice, hint: "voice-hub models list")
                return
            }
            call.reply.succeed(["started": true, "source": typed ? "speak_box" : "selection"])
        }
    }

    // MARK: Doctor

    private static func doctor(_ call: ControlCall) {
        call.onMain { state in
            state.permissionsJSON { permissions in
                let models = state.modelsJSON()
                let network = state.networkStatusJSON()
                let dictation = state.doctorDictationJSON()
                let issues = DoctorIssues.compute(permissions: permissions, models: models,
                                                  network: network, dictation: dictation)
                let info = Bundle.main.infoDictionary
                let app: JSONValue = [
                    "version": .optional(info?["CFBundleShortVersionString"] as? String),
                    "build": .optional(info?["CFBundleVersion"] as? String),
                    "bundle_id": .optional(Bundle.main.bundleIdentifier),
                    "running": true,
                ]
                call.reply.succeed([
                    "app": app,
                    "permissions": permissions,
                    "models": models,
                    "network": network,
                    "dictation": dictation,
                    "issues": .array(issues.map(\.json)),
                ])
            }
        }
    }
}

// MARK: - Pure helpers (unit-tested)

/// JSON shapes, lookups and result mapping for the WP-D2 commands. Pure: no
/// app state, no clipboard, no macOS approvals.
enum DictationControlJSON {
    /// Ids go out lowercase; lookups accept any case.
    static func id(_ uuid: UUID) -> JSONValue { .string(uuid.uuidString.lowercased()) }

    static func historyEntry(_ entry: TranscriptEntry, index: Int) -> JSONValue {
        [
            "index": .int(index),
            "id": id(entry.id),
            "date": ControlTime.string(entry.date),
            "text": .string(entry.text),
            "chars": .int(entry.text.count),
            "origin": .string(entry.origin.rawValue),
            // The speech server's name in the list, with origin `server`.
            "origin_server": .optional(entry.originServer),
        ]
    }

    /// One queue row. Never includes the transcript itself.
    static func job(_ job: DictationJob, retryable: Bool) -> JSONValue {
        [
            "id": id(job.id),
            "state": .string(job.state.rawValue),
            "created_at": ControlTime.string(job.createdAt),
            "target": job.targetName.isEmpty ? .null : .string(job.targetName),
            "needs_insert": .bool(job.needsManualInsert),
            "retryable": .bool(retryable),
            "error": .optional(job.error),
            "chars": job.transcript.map { .int($0.count) } ?? .null,
            "insertion": .string(job.insertionMode),
        ]
    }

    /// Wire names shared with `status.playback`.
    static func playback(_ state: PlaybackState) -> String {
        switch state {
        case .idle: return "idle"
        case .generating: return "generating"
        case .playing: return "playing"
        case .paused: return "paused"
        }
    }

    /// The transcript `copy_last` and `insert_last` act on: the newest Recent
    /// entry, else the last transcript of this session (a recovered one).
    static func latestTranscript(recent: [TranscriptEntry], last: String) -> String? {
        if let newest = recent.first?.text, !newest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return newest
        }
        let trimmed = last.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : last
    }

    /// A whole number ≥ 1 (a JSON number, or a string of digits); absent or
    /// null gives `default`; anything else is nil.
    static func positiveInt(_ value: JSONValue?, default fallback: Int) -> Int? {
        guard let value, !value.isNull else { return fallback }
        let parsed = value.intValue ?? value.stringValue.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard let parsed, parsed >= 1 else { return nil }
        return parsed
    }

    /// A full id (any case) or a unique prefix of at least 4 characters.
    static func findID(_ query: String, in ids: [UUID], noun: String, listHint: String) -> Result<UUID, ControlError> {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else {
            return .failure(ControlError(.invalidArgument, "Missing \(noun) id."))
        }
        if let exact = ids.first(where: { $0.uuidString.lowercased() == wanted }) { return .success(exact) }
        let matches = wanted.count >= 4 ? ids.filter { $0.uuidString.lowercased().hasPrefix(wanted) } : []
        switch matches.count {
        case 1: return .success(matches[0])
        case 0: return .failure(ControlError(.notFound, "No \(noun) \(query).", hint: listHint))
        default:
            return .failure(ControlError(.invalidArgument, "\(query) matches more than one \(noun); give more of the id.",
                                         hint: listHint))
        }
    }

    /// History entry by `index` (1 = newest) or `id`. With neither, takes
    /// `defaultIndex`, or fails when there is none.
    static func findHistoryEntry(index: JSONValue?, id: String?, defaultIndex: Int?,
                                 in entries: [TranscriptEntry]) -> Result<(index: Int, entry: TranscriptEntry), ControlError> {
        let hint = "List them with: voice-hub history list"
        if let id, !id.trimmingCharacters(in: .whitespaces).isEmpty {
            return findID(id, in: entries.map(\.id), noun: "history entry", listHint: hint).map { match in
                let position = entries.firstIndex { $0.id == match } ?? 0
                return (position + 1, entries[position])
            }
        }
        let wanted: Int
        if let index, !index.isNull {
            guard let parsed = positiveInt(index, default: 1) else {
                return .failure(ControlError(.invalidArgument, "The entry number must be 1 or more (1 is the newest)."))
            }
            wanted = parsed
        } else if let defaultIndex {
            wanted = defaultIndex
        } else {
            return .failure(ControlError(.invalidArgument, "Give an entry number (1 is the newest) or an id."))
        }
        guard !entries.isEmpty else {
            return .failure(ControlError(.notFound, "The history is empty.", hint: "Dictate something first."))
        }
        guard wanted <= entries.count else {
            return .failure(ControlError(.notFound, "There is no entry \(wanted); the history has \(entries.count).",
                                         hint: hint))
        }
        return .success((wanted, entries[wanted - 1]))
    }

    /// `dictation.stop --wait` result for a finished job.
    static func stopResult(_ report: DictationJobReport) -> Result<JSONValue, ControlError> {
        let jobID = id(report.id)
        func done(_ delivery: String, text: String?, reason: String? = nil) -> Result<JSONValue, ControlError> {
            .success(["job_id": jobID, "text": .string(text ?? ""), "delivery": .string(delivery),
                      "reason": .optional(reason)])
        }
        switch report.outcome {
        case .delivered(let delivery): return done(delivery.rawValue, text: report.transcript)
        case .held(let reason): return done("held", text: report.transcript, reason: reason)
        case .noSpeech: return done("no_speech", text: "")
        case .failed(let message):
            return .failure(ControlError(.failed, message,
                                         hint: "Retry it with: voice-hub jobs retry \(report.id.uuidString.lowercased())",
                                         details: ["job_id": jobID]))
        case .cancelled:
            return .failure(ControlError(.failed, "The dictation was cancelled.", details: ["job_id": jobID]))
        }
    }

    /// `jobs.insert` / `dictation.insert_last` result. `target` names the app
    /// (insert_last only).
    static func insertResult(_ outcome: DictationJobOutcome, target: String?) -> Result<JSONValue, ControlError> {
        var result: [String: JSONValue] = [:]
        if let target { result["target"] = .string(target) }
        switch outcome {
        case .delivered(let delivery):
            result["outcome"] = .string(delivery.rawValue)
            result["reason"] = .null
        case .held(let reason):
            result["outcome"] = "held"
            result["reason"] = .string(reason)
        case .cancelled:
            return .failure(ControlError(.failed, "The job was discarded before it could be inserted."))
        case .failed(let message):
            return .failure(ControlError(.failed, message))
        case .noSpeech:
            return .failure(ControlError(.failed, "There was no speech to insert."))
        }
        return .success(.object(result))
    }

    /// Strict Kokoro voice lookup for `tts.speak`: a friendly name or raw id,
    /// never a different voice.
    static func resolveKokoroVoice(_ requested: String) -> Result<KokoroVoice, ControlError> {
        switch KokoroVoiceCatalog.resolve(requested) {
        case .resolved(let voice):
            return .success(voice)
        case .unavailable(let voice, let reason):
            return .failure(ControlError(.notFound, "The voice \(voice.name) isn't available in this build: \(reason)",
                                         hint: "List voices with: voice-hub voices",
                                         details: ["available": .array(KokoroVoiceCatalog.availableNames.map(JSONValue.string))]))
        case .unknown:
            return .failure(unknownVoice(requested, available: KokoroVoiceCatalog.availableNames))
        }
    }

    static func unknownVoice(_ requested: String, available: [String]) -> ControlError {
        ControlError(.notFound, "There is no voice called \(requested).",
                     hint: "List voices with: voice-hub voices",
                     details: ["available": .array(available.map(JSONValue.string))])
    }
}

/// What speech to text needs, read from the app on the main thread and judged
/// by `DictationStartPolicy`. Plain values, so every case is tested.
struct WhisperReadiness: Equatable {
    /// Whisper is on right now (`whisperLoaded`). It is off when the person
    /// switched it off, and also whenever no Whisper model is downloaded.
    var enabled: Bool
    /// The saved Settings → Models → Whisper switch. It stays on while no
    /// model is downloaded, and Whisper turns on by itself after a download.
    var switchOn: Bool
    var selectedModel: String
    var selectedInstalled: Bool
    /// Every Whisper model on disk that can be used.
    var installedModels: [String]
}

/// When `dictation.start` may start a recording. Pure so every refusal is
/// tested without a microphone or a macOS approval.
enum DictationStartPolicy {
    enum Decision: Equatable {
        case alreadyRecording
        case start
        /// The microphone was never approved: show the macOS prompt.
        case askForMicrophone
        case refuse(ControlError)
    }

    /// `microphone` is a `DoctorPermissions.microphone` status string.
    static func decide(isRecording: Bool, whisper: WhisperReadiness, microphone: String) -> Decision {
        if isRecording { return .alreadyRecording }
        if let problem = whisperProblem(whisper) { return .refuse(problem) }
        switch microphone {
        case "denied":
            return .refuse(ControlError(.needsHuman, "Voice Hub isn't allowed to use the microphone.",
                                        hint: DoctorPermissions.microphoneAction("denied")))
        case "restricted":
            return .refuse(ControlError(.needsHuman, "Microphone access is restricted on this Mac.",
                                        hint: DoctorPermissions.microphoneAction("restricted")))
        case "not_determined":
            return .askForMicrophone
        default:
            return .start
        }
    }

    /// Why speech to text can't transcribe right now, or nil when it can. A
    /// missing model comes before the switch: without a model, Whisper is off
    /// for that reason alone and `voice-hub models enable whisper` fails too.
    static func whisperProblem(_ whisper: WhisperReadiness) -> ControlError? {
        let selected = whisper.selectedModel
        guard whisper.selectedInstalled else {
            let others = whisper.installedModels.filter { $0.caseInsensitiveCompare(selected) != .orderedSame }
            // Only the pinned models (large-v3, large-v3-turbo) can be downloaded.
            let downloadable = ManagedModel.model(selected)?.engine == "whisper"
            let fallback = STTModel.largeV3.rawValue
            let message: String
            var hint: String
            if let installed = others.first {
                message = "The selected Whisper model \(selected) isn't downloaded."
                let pick = "voice-hub settings set stt.model \(installed)"
                hint = downloadable
                    ? "Download it with: voice-hub models download \(selected), or pick an installed model with: \(pick)"
                    : "Pick an installed model with: \(pick)"
            } else {
                message = "The Whisper model \(selected) isn't downloaded, so speech to text can't run."
                hint = downloadable ? "Download it with: voice-hub models download \(selected)"
                    : "Download \(fallback) with: voice-hub models download \(fallback), then pick it with: voice-hub settings set stt.model \(fallback)"
            }
            if needsEnableAfterDownload(whisper) { hint += enableAfterwards }
            return ControlError(.unavailable, message, hint: hint)
        }
        guard whisper.enabled else { return turnedOff }
        return nil
    }

    /// Why a failed dictation job can't be transcribed again, or nil when it
    /// can. A retry uses the model the job was recorded with
    /// (`DictationJob.model`), not the current selection, so only that model
    /// matters and picking another one doesn't help. `jobModelInstalled` is
    /// `ModelCatalog.resolveWhisperModel(jobModel) != nil`, the check the
    /// transcription itself makes.
    static func retryProblem(jobID: String, jobModel: String, jobModelInstalled: Bool,
                             whisper: WhisperReadiness) -> ControlError? {
        guard jobModelInstalled else {
            let message = "This job was recorded with the Whisper model \(jobModel), which isn't on this Mac now."
            guard ManagedModel.model(jobModel)?.engine == "whisper" else {
                return ControlError(.unavailable, message,
                                    hint: "Voice Hub can't download it. Discard the job with: voice-hub jobs discard \(jobID) --yes")
            }
            var hint = "Download it with: voice-hub models download \(jobModel)"
            if needsEnableAfterDownload(whisper) { hint += enableAfterwards }
            return ControlError(.unavailable, message, hint: hint + "; then retry it with: voice-hub jobs retry \(jobID)")
        }
        guard whisper.enabled else { return turnedOff }
        return nil
    }

    /// A download makes Whisper usable only when its saved switch is on
    /// (`WhisperAvailability.usable`); a switch that is off stays off.
    private static func needsEnableAfterDownload(_ whisper: WhisperReadiness) -> Bool {
        !whisper.switchOn
    }

    private static let enableAfterwards = "; then turn speech to text on with: voice-hub models enable whisper"

    private static let turnedOff = ControlError(.unavailable, "Speech to text (Whisper) is turned off.",
                                                hint: "Turn it on with: voice-hub models enable whisper")
}

/// An app `dictation.insert_last` could type into.
struct InsertTargetCandidate: Equatable {
    let pid: pid_t
    let bundleID: String?
    let name: String
    let isTerminated: Bool
}

enum InsertLastTarget {
    /// The app in front, unless it is Voice Hub itself (the popover or the
    /// Dock window), then the last other app the person used. Never Voice Hub.
    static func choose(frontmost: InsertTargetCandidate?, lastExternal: InsertTargetCandidate?,
                       ownBundleID: String?, ownPID: pid_t) -> InsertTargetCandidate? {
        func usable(_ candidate: InsertTargetCandidate?) -> InsertTargetCandidate? {
            guard let candidate, !candidate.isTerminated, candidate.pid != ownPID else { return nil }
            if let ownBundleID, candidate.bundleID == ownBundleID { return nil }
            return candidate
        }
        return usable(frontmost) ?? usable(lastExternal)
    }
}
