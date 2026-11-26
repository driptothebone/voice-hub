import Foundation

// Speech servers (issues #52, #53, #55 and #80 together): the dictation
// worker's one call. It sends only a recording already saved on this Mac to
// a server (`SavedRecording.uploadable`) and says where the transcript was
// made, and on which server, so the Dashboard shows the real origin of
// every transcript.

extension ServerRouting {
    /// A dictation transcription and where it was made.
    struct DictationOutcome: Equatable {
        var transcription: Transcription
        /// `.server` only when a server made it; `.thisMac` whenever this
        /// Mac's models ran (servers not selected, all down, slow or
        /// refusing, or the file was not one to send).
        var origin: TranscriptOrigin
        /// With `.server`: the name that server had in the list.
        var originServer: String? = nil
    }

    /// Transcribes a normalized recording: on a server when they are selected
    /// and the file is a saved recording in `recordingsDir`, otherwise (or when
    /// every server fails) on this Mac. Like `transcribeReporting`, the file is
    /// only read.
    static func transcribeDictation(audioFile: String, recordingsDir: String, model: STTModel, language: String,
                                    canceller: TranscriptionCanceller? = nil, jobTag: String? = nil,
                                    router: SpeechServerRouter = .shared,
                                    installed: (String) -> Bool = { ModelCatalog.resolveWhisperModel($0) != nil },
                                    local: ((String, STTModel, String, TranscriptionCanceller?, String?) -> TranscriptionResult)? = nil,
                                    retryBudget: WhisperRetryBudget = .local()) -> DictationOutcome {
        let local = local ?? {
            Services.transcribe(audioFile: $0, model: $1, language: $2, canceller: $3, jobTag: $4,
                                retryBudget: retryBudget)
        }
        // Never upload a file that is not a saved recording: it is done here.
        guard SavedRecording.uploadable(path: audioFile, recordingsDir: recordingsDir) != nil else {
            let result = local(audioFile, model, language, canceller, jobTag)
            return DictationOutcome(transcription: Transcription(result: result, backupMissing: false), origin: .thisMac)
        }
        var ranHere = false
        let transcription = transcribeReporting(
            audioFile: audioFile, model: model, language: language, source: .dictation,
            canceller: canceller, jobTag: jobTag, router: router, installed: installed,
            local: { ranHere = true; return local($0, $1, $2, $3, $4) })
        if ranHere { return DictationOutcome(transcription: transcription, origin: .thisMac) }
        return DictationOutcome(transcription: transcription, origin: .server, originServer: transcription.server?.name)
    }
}
