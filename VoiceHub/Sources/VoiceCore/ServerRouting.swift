import Foundation

// Speech servers (issues #52, #80): the app's speech paths ask
// `SpeechServerRouter.shared` first. When the speech servers are selected one
// of them does the work; when they are not, or every one is down, slow or
// refuses, the same request runs on this Mac at once and the fallback is
// counted (`ServerFallbackLog`).

enum ServerRouting {
    /// A transcript from a server in the form the dictation queue and the API
    /// already handle: blank text is "no speech", like the local path.
    static func transcriptionResult(_ transcript: ServerTranscript) -> TranscriptionResult {
        transcript.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? .noSpeech : .transcript(transcript.text)
    }

    /// What a dictation transcription came to.
    struct Transcription: Equatable {
        var result: TranscriptionResult
        /// The servers were selected and none could do it, and the model is
        /// not installed on this Mac: nothing was transcribed; the file is untouched.
        var backupMissing: Bool
        /// The server that made the transcript; nil when this Mac did (or nothing did).
        var server: SpeechServerRef? = nil
    }

    /// Shown when `backupMissing`; the recording is kept for a retry.
    static var backupMissingNotice: String {
        L("No speech server is available and the Whisper model isn't installed here. The recording is kept; retry when a server is back, or download a model.")
    }

    /// Transcribes a normalized recording already saved on this Mac: on the
    /// first server that answers in time when they are selected, otherwise
    /// here. The file is
    /// only read, so it is still there for this Mac (or a later retry).
    static func transcribeReporting(audioFile: String, model: STTModel, language: String, source: ServerRequestSource,
                                    canceller: TranscriptionCanceller? = nil, jobTag: String? = nil,
                                    router: SpeechServerRouter = .shared,
                                    installed: (String) -> Bool = { ModelCatalog.resolveWhisperModel($0) != nil },
                                    local: ((String, STTModel, String, TranscriptionCanceller?, String?) -> TranscriptionResult)? = nil,
                                    retryBudget: WhisperRetryBudget = .local()) -> Transcription {
        let hasModel = installed(model.rawValue)
        let attempt = router.transcribe(
            audioFile: URL(fileURLWithPath: audioFile), model: model.rawValue, language: language, source: source,
            localAvailable: hasModel,
            isCancelled: canceller.map { canceller in { canceller.isCancelled } })
        switch attempt {
        case .done(let transcript):
            return Transcription(result: transcriptionResult(transcript), backupMissing: false, server: transcript.server)
        case .cancelled:
            return Transcription(result: .cancelled, backupMissing: false)
        case .useThisMac(let fallback):
            // Servers selected but none did it, and nothing here to transcribe with.
            if fallback != nil, !hasModel {
                return Transcription(result: .failed(exitStatus: nil), backupMissing: true)
            }
            let result = local?(audioFile, model, language, canceller, jobTag)
                ?? Services.transcribe(audioFile: audioFile, model: model, language: language,
                                       canceller: canceller, jobTag: jobTag, retryBudget: retryBudget)
            return Transcription(result: result, backupMissing: false)
        }
    }

    static func transcribe(audioFile: String, model: STTModel, language: String, source: ServerRequestSource,
                           canceller: TranscriptionCanceller? = nil, jobTag: String? = nil,
                           router: SpeechServerRouter = .shared,
                           retryBudget: WhisperRetryBudget = .local()) -> TranscriptionResult {
        transcribeReporting(audioFile: audioFile, model: model, language: language, source: source,
                            canceller: canceller, jobTag: jobTag, router: router, retryBudget: retryBudget).result
    }

    /// The model an API request names. This Mac resolves it strictly; when
    /// the servers are selected, a Voice Hub model that is only missing here
    /// (it can be downloaded) is passed on, and each server resolves it
    /// strictly in turn.
    static func apiWhisperModel(_ raw: String, routesToServer: Bool,
                                installed: (String) -> STTModel? = { ModelCatalog.resolveWhisperModel($0) }) -> STTModel? {
        if let local = installed(raw) { return local }
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard routesToServer, ModelAssets.whisperAsset(forModel: name) != nil else { return nil }
        return STTModel(rawValue: name)
    }

    /// Speech from a server as WAV (the API encodes other formats here, as it
    /// does for local speech), or nil when this Mac must synthesize it.
    static func synthesizeWav(text: String, engine: JobEngine, voice: String?, source: ServerRequestSource,
                              localAvailable: Bool, isCancelled: (() -> Bool)? = nil,
                              router: SpeechServerRouter = .shared) -> ServerAttempt<Data> {
        let request = ServerSpeechRequest(text: text, engine: engine.rawValue, voice: voice, format: "wav")
        switch router.synthesize(request, source: source, localAvailable: localAvailable, isCancelled: isCancelled) {
        case .done(let speech): return .done(speech.audio)
        case .cancelled: return .cancelled
        case .useThisMac(let fallback): return .useThisMac(fallback: fallback)
        }
    }
}
